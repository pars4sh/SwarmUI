import httpx
import asyncio
import websockets
import time
from fastapi import FastAPI, Request, WebSocket
from fastapi.responses import HTMLResponse, JSONResponse
from starlette.responses import StreamingResponse
from starlette.background import BackgroundTask
from fastapi.templating import Jinja2Templates
from fastapi.staticfiles import StaticFiles

from config import logger, gpu_assignments, last_activity, ALLOWED_DOMAINS
from docker_ops import (
    client, get_or_create_container, get_safe_username,
    rebuild_state, ensure_shared_storage, cull_idle_containers
)

app = FastAPI()

app.mount("/static", StaticFiles(directory="static"), name="static")
templates = Jinja2Templates(directory="templates")

@app.on_event("startup")
async def startup_event():
    rebuild_state()
    ensure_shared_storage()
    asyncio.create_task(cull_idle_containers())

# ============================================
# SECURITY HELPERS
# ============================================

def is_authorized_email(email: str) -> bool:
    """Checks if the email belongs to an allowed domain."""
    if email == "dev@local":
        return True
    return any(email.lower().endswith(f"@{domain.lower()}") for domain in ALLOWED_DOMAINS)

# ============================================
# ADMIN UPDATE ROUTES
# ============================================

@app.api_route("/manager/recreate_containers", methods=["POST", "GET"])
async def recreate_containers(request: Request):
    removed_count = 0
    try:
        containers = client.containers.list(all=True, filters={"name": "swarmui-user-"})
        for c in containers:
            try:
                c.stop(timeout=10)
                c.remove()
                removed_count += 1
                name = c.name
                if name in gpu_assignments: del gpu_assignments[name]
                if name in last_activity: del last_activity[name]
            except Exception as e:
                logger.warning(f"Failed to remove {c.name}: {e}")
        
        return JSONResponse({"success": True, "message": f"Successfully removed {removed_count} user containers."})
    except Exception as e:
        return JSONResponse({"error": str(e)}, 500)


@app.api_route("/manager/git_pull_all", methods=["POST", "GET"])
async def git_pull_all(request: Request):
    updated = 0
    try:
        containers = client.containers.list(filters={"name": "swarmui-user-"})
        for c in containers:
            try:
                c.exec_run("git pull", workdir="/SwarmUI")
                c.exec_run("bash -c 'echo yes > src/bin/must_rebuild'", workdir="/SwarmUI")
                c.exec_run("bash -c 'echo \"Process should end now\" >> /SwarmUI/wrapper_monitor.log'")
                c.exec_run("killall dotnet") 
                updated += 1
            except Exception as e:
                logger.warning(f"Failed to update {c.name}: {e}")
        
        return JSONResponse({"success": True, "message": f"Sent 'git pull' and 'restart' signals to {updated} containers."})
    except Exception as e:
        return JSONResponse({"error": str(e)}, 500)

# ============================================
# PROXY ROUTER
# ============================================

async def proxy_request(request: Request, target: str):
    url = f"http://{target}:7801{request.url.path}"
    if request.url.query:
        url += f"?{request.url.query}"

    async_client = httpx.AsyncClient(timeout=3600.0, follow_redirects=False)

    try:
        headers = dict(request.headers)
        headers.pop("host", None)
        headers.pop("content-length", None)
        
        req = async_client.build_request(
            request.method,
            url,
            headers=headers,
            content=await request.body(),
        )

        r = await async_client.send(req, stream=True)

        async def cleanup():
            await r.aclose()
            await async_client.aclose()

        return StreamingResponse(
            r.aiter_bytes(),
            status_code=r.status_code,
            headers=r.headers,
            background=BackgroundTask(cleanup)
        )

    except (httpx.ConnectError, httpx.ConnectTimeout, httpx.ReadError):
        await async_client.aclose()
        return None 

    except Exception as e:
        logger.error(f"Proxy error: {e}")
        await async_client.aclose()
        return JSONResponse({"error": "Container connection failed"}, 502)


def loading_page(request: Request, user: str, gpu_id: int):
    return templates.TemplateResponse(
        request=request,
        name="loading.html",
        context={"user": user, "gpu_id": gpu_id},
        status_code=503
    )

@app.api_route("/{path:path}", methods=["GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"])
async def proxy(request: Request, path: str):
    if path.startswith("admin/"):
        return JSONResponse({"error": "Admin route not found"}, 404)

    user_email = (
        request.headers.get("X-Auth-Request-Email") or 
        request.headers.get("X-Forwarded-Email") or 
        "dev@local"
    )

    # EMAIL DOMAIN SECURITY CHECK
    if not is_authorized_email(user_email):
        logger.warning(f"Unauthorized access attempt from: {user_email}")
        return HTMLResponse(
            "<h1>Access Denied</h1><p>Only authorized university domains are permitted to access this resource.</p>", 
            status_code=403
        )

    container_name, status_msg = get_or_create_container(user_email)
    
    if container_name:
        last_activity[container_name] = time.time()

    if not container_name:
        return HTMLResponse(f"<h1>Error</h1><p>{status_msg}</p>", 500)

    if status_msg == "starting":
        return loading_page(request, get_safe_username(user_email), gpu_assignments.get(container_name, 0))

    response = await proxy_request(request, container_name)
    
    if response is None:
        return loading_page(request, get_safe_username(user_email), gpu_assignments.get(container_name, 0))

    return response

@app.websocket("/{path:path}")
async def ws_proxy(websocket: WebSocket, path: str):
    user_email = (
        websocket.headers.get("X-Auth-Request-Email") or 
        websocket.headers.get("X-Forwarded-Email") or 
        "dev@local"
    )
    
    # WEBSOCKET SECURITY CHECK
    if not is_authorized_email(user_email):
        await websocket.close(code=4003)
        return

    container_name, _ = get_or_create_container(user_email)

    if not container_name:
        await websocket.close(code=1011)
        return

    last_activity[container_name] = time.time()
    await websocket.accept()

    query = websocket.scope.get("query_string", b"").decode()
    backend_url = f"ws://{container_name}:7801/{path}"
    if query: backend_url += f"?{query}"

    try:
        async with websockets.connect(
            backend_url,
            ping_interval=None, 
            ping_timeout=None,
            close_timeout=60, 
            max_size=100 * 1024 * 1024,
        ) as backend_ws:
            
            async def forward_in():
                try:
                    while True:
                        msg = await websocket.receive()
                        last_activity[container_name] = time.time() 
                        if "text" in msg: await backend_ws.send(msg["text"])
                        elif "bytes" in msg: await backend_ws.send(msg["bytes"])
                        elif msg["type"] == "websocket.disconnect": break
                except: pass

            async def forward_out():
                try:
                    async for message in backend_ws:
                        last_activity[container_name] = time.time()
                        if isinstance(message, str): await websocket.send_text(message)
                        else: await websocket.send_bytes(message)
                except: pass

            await asyncio.gather(forward_in(), forward_out())

    except Exception as e:
        logger.error(f"WS Error {container_name}: {e}")
    finally:
        try: await websocket.close() 
        except: pass