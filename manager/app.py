import os
import re
import httpx
import docker
import asyncio
import logging
import hashlib
import time
from fastapi import FastAPI, Request, WebSocket
from fastapi.responses import HTMLResponse, JSONResponse
from starlette.responses import StreamingResponse
from starlette.background import BackgroundTask
import websockets

# ============================================
# CONFIGURATION
# ============================================
NETWORK_NAME = os.getenv("NETWORK_NAME", "swarmui_internal")
IMAGE_NAME = "swarmui_worker_image:latest"
HOST_PROJECT_ROOT = os.getenv("HOST_PROJECT_ROOT", os.getcwd())

# Resources
GPU_COUNT = int(os.getenv("GPU_COUNT", "1"))
HOST_UID = int(os.getenv("HOST_UID", "1000"))
HOST_GID = int(os.getenv("HOST_GID", "1000"))
CONTAINER_MEM_LIMIT = os.getenv("CONTAINER_MEMORY_LIMIT", "32g")
CONTAINER_SHM_SIZE = os.getenv("CONTAINER_SHM_SIZE", "16g")
IDLE_TIMEOUT = 3600

# Shared Storage Config
SHARED_MODELS_DIR = "swarmapp_shared_models"
# Use host bind mount path so pre-downloaded models are immediately available
SHARED_MODELS_HOST_PATH = f"{HOST_PROJECT_ROOT}/{SHARED_MODELS_DIR}"
SWARM_UPDATE_MODE = os.getenv("SWARM_UPDATE_MODE", "image")

# ============================================
# MANAGER SETUP
# ============================================
client = docker.from_env()
app = FastAPI()
logging.basicConfig(level=logging.INFO, format="%(asctime)s - %(levelname)s - %(message)s")
logger = logging.getLogger("Manager")

gpu_assignments = {}
last_activity = {}

def get_safe_username(email: str) -> str:
    if not email:
        return "anonymous"
    safe_email = re.sub(r"[^a-zA-Z0-9]", "-", email.lower())
    email_hash = hashlib.md5(email.encode()).hexdigest()[:6]
    return f"{safe_email}-{email_hash}"

def assign_gpu(container_name: str) -> int:
    if container_name in gpu_assignments:
        return gpu_assignments[container_name]
    
    loads = {i: 0 for i in range(GPU_COUNT)}
    for gid in gpu_assignments.values():
        loads[gid] = loads.get(gid, 0) + 1
    
    gpu_id = min(loads, key=loads.get)
    gpu_assignments[container_name] = gpu_id
    return gpu_id

def ensure_shared_storage():
    internal_path = f"/SwarmUI_Root/{SHARED_MODELS_DIR}"
    try:
        if not os.path.exists(internal_path):
            logger.info(f"Creating shared models directory at {internal_path}")
            os.makedirs(internal_path, exist_ok=True)
            os.chmod(internal_path, 0o777)
        else:
            current_mode = os.stat(internal_path).st_mode & 0o777
            if current_mode != 0o777:
                 os.chmod(internal_path, 0o777)
    except Exception as e:
        logger.warning(f"Could not ensure shared storage permissions: {e}")

def get_or_create_container(user_email: str):
    safe_user = get_safe_username(user_email)
    container_name = f"swarmui-user-{safe_user}"
    last_activity[container_name] = time.time()

    try:
        container = client.containers.get(container_name)
        if container.status != "running":
            try:
                container.start()
            except Exception as e:
                logger.warning(f"Container {container_name} found but failed to start: {e}")
                return None, str(e)
        return container_name, "ready"
    except docker.errors.NotFound:
        pass 

    def get_vol_name(sub): return f"swarmui_{safe_user}_{sub}"
    
    ensure_shared_storage()

    volumes = {
        # Private User Data
        get_vol_name("Root"): {"bind": "/SwarmUI", "mode": "rw"},
        # Shared Models (Host bind mount - RW so librarian can promote)
        SHARED_MODELS_HOST_PATH: {"bind": "/SharedModels", "mode": "rw"}
    }

    gpu_id = assign_gpu(container_name)

    try:
        client.containers.run(
            image=IMAGE_NAME,
            name=container_name,
            detach=True,
            network=NETWORK_NAME,
            device_requests=[
                docker.types.DeviceRequest(
                    device_ids=[str(gpu_id)], capabilities=[["gpu"]]
                )
            ],
            extra_hosts={"host.docker.internal": "host-gateway"},
            environment={
                "NVIDIA_VISIBLE_DEVICES": str(gpu_id),
                "GPU_MEMORY_FRACTION": os.getenv("GPU_MEMORY_FRACTION", "0.4"),
                "PUID": str(HOST_UID),
                "PGID": str(HOST_GID),
                "SWARM_UPDATE_MODE": SWARM_UPDATE_MODE,
            },
            volumes=volumes,
            mem_limit=CONTAINER_MEM_LIMIT,
            cpu_period=100000,
            cpu_quota=200000,
            shm_size=CONTAINER_SHM_SIZE,
            restart_policy={"Name": "unless-stopped"},
        )
        logger.info(f"Created container {container_name} on GPU {gpu_id}")
        return container_name, "starting"
    except Exception as e:
        logger.error(f"Failed to create container: {e}")
        gpu_assignments.pop(container_name, None)
        return None, str(e)

async def cull_idle_containers():
    logger.info(f"Idle culler started. Timeout: {IDLE_TIMEOUT}s")
    while True:
        await asyncio.sleep(60)
        now = time.time()
        to_remove = []
        for name, timestamp in list(last_activity.items()):
            if now - timestamp > IDLE_TIMEOUT:
                try:
                    try:
                        container = client.containers.get(name)
                        if container.status == "running":
                            logger.info(f"Culling idle container: {name}")
                            container.stop()
                    except docker.errors.NotFound:
                        pass 

                    if name in gpu_assignments:
                        del gpu_assignments[name]
                    
                    to_remove.append(name)
                except Exception as e:
                    logger.error(f"Failed to cull {name}: {e}")
        
        for name in to_remove:
            del last_activity[name]

def rebuild_state():
    logger.info("Rebuilding state from Docker...")
    try:
        containers = client.containers.list(filters={"name": "swarmui-user-"})
        for c in containers:
            try:
                env = c.attrs['Config']['Env']
                gpu_env = next((s for s in env if s.startswith("NVIDIA_VISIBLE_DEVICES=")), None)
                
                if gpu_env:
                    gid = int(gpu_env.split("=")[1])
                    gpu_assignments[c.name] = gid
                    last_activity[c.name] = time.time()
                    logger.info(f"Recovered {c.name} on GPU {gid}")
            except Exception as e:
                logger.warning(f"Could not recover state for {c.name}: {e}")
    except Exception as e:
        logger.error(f"Failed to rebuild state: {e}")

@app.on_event("startup")
async def startup_event():
    rebuild_state()
    ensure_shared_storage()
    asyncio.create_task(cull_idle_containers())

# ============================================
# ADMIN UPDATE ROUTES
# ============================================

@app.api_route("/manager/recreate_containers", methods=["POST", "GET"])
async def recreate_containers(request: Request):
    """
    For IMAGE update mode: Drops all user containers (keeps volumes).
    When users refresh, they get a fresh container matching the latest Docker image.
    """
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
        
        return JSONResponse({
            "success": True, 
            "message": f"Successfully removed {removed_count} user containers. Their personal Data/Models are safe on volumes. Updates will automatically apply on next connection."
        })
    except Exception as e:
        return JSONResponse({"error": str(e)}, 500)


@app.api_route("/manager/git_pull_all", methods=["POST", "GET"])
async def git_pull_all(request: Request):
    """
    For GIT update mode: Reaches into all active containers, pulls the latest master code,
    and restarts their backend process seamlessly without destroying the container.
    """
    updated = 0
    try:
        containers = client.containers.list(filters={"name": "swarmui-user-"})
        for c in containers:
            try:
                # Tell the container to pull latest master and set rebuild flag
                c.exec_run("git pull", workdir="/SwarmUI")
                c.exec_run("bash -c 'echo yes > src/bin/must_rebuild'", workdir="/SwarmUI")
                
                # Trigger the wrapper.sh watchdog to restart the process gracefully
                c.exec_run("bash -c 'echo \"Process should end now\" >> /SwarmUI/wrapper_monitor.log'")
                # Fallback kill command using killall since we installed psmisc in Dockerfile
                c.exec_run("killall dotnet") 
                
                updated += 1
            except Exception as e:
                logger.warning(f"Failed to update {c.name}: {e}")
        
        return JSONResponse({
            "success": True, 
            "message": f"Sent 'git pull' and 'restart' signals to {updated} active containers."
        })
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

def loading_page(user: str, gpu_id: int):
    return HTMLResponse(
        f"""<!DOCTYPE html>
<html><head>
    <meta http-equiv="refresh" content="2">
    <title>Starting Workspace...</title>
    <style>
        body {{ background: #121212; color: #e0e0e0; font-family: sans-serif; 
               display: flex; align-items: center; justify-content: center; height: 100vh; margin: 0; }}
        .box {{ text-align: center; background: #1e1e1e; padding: 40px; border-radius: 8px; }}
        .spinner {{ border: 4px solid #333; border-top: 4px solid #007bff; border-radius: 50%; 
                   width: 40px; height: 40px; animation: spin 1s linear infinite; margin: 20px auto; }}
        @keyframes spin {{ 0% {{ transform: rotate(0deg); }} 100% {{ transform: rotate(360deg); }} }}
    </style>
</head><body>
    <div class="box">
        <h3>Starting Workspace</h3>
        <p>User: {user}</p>
        <div class="spinner"></div>
        <p>GPU {gpu_id} assigned.</p>
        <p><small>Please wait while the server initializes...</small></p>
    </div>
    <script>
        setTimeout(function(){{ location.reload(); }}, 2000);
    </script>
</body></html>""",
        status_code=503,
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

    container_name, status_msg = get_or_create_container(user_email)
    
    if container_name:
        last_activity[container_name] = time.time()

    if not container_name:
        return HTMLResponse(f"<h1>Error</h1><p>{status_msg}</p>", 500)

    if status_msg == "starting":
        return loading_page(get_safe_username(user_email), gpu_assignments.get(container_name, 0))

    response = await proxy_request(request, container_name)
    
    if response is None:
        return loading_page(get_safe_username(user_email), gpu_assignments.get(container_name, 0))

    return response

@app.websocket("/{path:path}")
async def ws_proxy(websocket: WebSocket, path: str):
    user_email = (
        websocket.headers.get("X-Auth-Request-Email") or 
        websocket.headers.get("X-Forwarded-Email") or 
        "dev@local"
    )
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