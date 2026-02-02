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
HF_TOKEN = os.getenv("HF_TOKEN", "")

# Resources
GPU_COUNT = int(os.getenv("GPU_COUNT", "1"))
HOST_UID = int(os.getenv("HOST_UID", "1000"))
HOST_GID = int(os.getenv("HOST_GID", "1000"))
CONTAINER_MEM_LIMIT = os.getenv("CONTAINER_MEMORY_LIMIT", "32g")
CONTAINER_SHM_SIZE = os.getenv("CONTAINER_SHM_SIZE", "16g")
USE_SHARED_MODELS = os.getenv("USE_SHARED_MODELS", "true").lower() in ("true", "1", "yes")
IDLE_TIMEOUT = 3600  # Stop container after 1 hour (3600s) of inactivity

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
    """Generates a safe, unique identifier for the user based on email."""
    if not email:
        return "anonymous"
    safe_email = re.sub(r"[^a-zA-Z0-9]", "-", email.lower())
    email_hash = hashlib.md5(email.encode()).hexdigest()[:6]
    return f"{safe_email}-{email_hash}"

def assign_gpu(container_name: str) -> int:
    """Simple load balancer for GPUs."""
    if container_name in gpu_assignments:
        return gpu_assignments[container_name]
    
    loads = {i: 0 for i in range(GPU_COUNT)}
    for gid in gpu_assignments.values():
        loads[gid] = loads.get(gid, 0) + 1
    
    gpu_id = min(loads, key=loads.get)
    gpu_assignments[container_name] = gpu_id
    return gpu_id

def get_or_create_container(user_email: str):
    """Finds an existing container for the user or spawns a new one."""
    safe_user = get_safe_username(user_email)
    container_name = f"swarmui-user-{safe_user}"

    # Update activity timestamp whenever we touch the container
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

    # Standard Volumes
    volumes = {
        get_vol_name("Data"): {"bind": "/SwarmUI/Data", "mode": "rw"},
        get_vol_name("Output"): {"bind": "/SwarmUI/Output", "mode": "rw"},
        get_vol_name("dlbackend"): {"bind": "/SwarmUI/dlbackend", "mode": "rw"},
        # IMPORTANT: User always gets their own PRIVATE Models folder (RW)
        get_vol_name("Models"): {"bind": "/SwarmUI/Models", "mode": "rw"}
    }

    # Shared Models are mounted to a sidecar folder (Read-Only)
    # The wrapper script will symlink these into the main Models folder
    if USE_SHARED_MODELS:
        models_host_path = f"{HOST_PROJECT_ROOT}/Models"
        os.makedirs(models_host_path, exist_ok=True)
        volumes[models_host_path] = {"bind": "/SwarmUI/Data/SharedModels", "mode": "ro"}

    gpu_id = assign_gpu(container_name)

    try:
        # Note: CAP_SYS_ADMIN removed (wrapper now uses symlinks)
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
                "HF_TOKEN": HF_TOKEN, 
                "NVIDIA_VISIBLE_DEVICES": str(gpu_id),
                "GPU_MEMORY_FRACTION": os.getenv("GPU_MEMORY_FRACTION", "0.9"),
                "PUID": str(HOST_UID),
                "PGID": str(HOST_GID),
            },
            volumes=volumes,
            mem_limit=CONTAINER_MEM_LIMIT,
            shm_size=CONTAINER_SHM_SIZE,
            restart_policy={"Name": "unless-stopped"},
        )
        logger.info(f"Created container {container_name} on GPU {gpu_id}")
        return container_name, "starting"
    except Exception as e:
        logger.error(f"Failed to create container: {e}")
        gpu_assignments.pop(container_name, None)
        return None, str(e)

# ============================================
# BACKGROUND TASKS
# ============================================

async def cull_idle_containers():
    """Periodically stops containers that haven't been used recently."""
    logger.info(f"Idle culler started. Timeout: {IDLE_TIMEOUT}s")
    while True:
        await asyncio.sleep(60) # Check every minute
        now = time.time()
        to_remove = []
        
        for name, timestamp in list(last_activity.items()):
            if now - timestamp > IDLE_TIMEOUT:
                try:
                    # Check if it's actually running before trying to stop
                    try:
                        container = client.containers.get(name)
                        if container.status == "running":
                            logger.info(f"Culling idle container: {name}")
                            container.stop()
                    except docker.errors.NotFound:
                        pass # Already gone

                    # Release GPU assignment
                    if name in gpu_assignments:
                        del gpu_assignments[name]
                    
                    to_remove.append(name)
                except Exception as e:
                    logger.error(f"Failed to cull {name}: {e}")
        
        for name in to_remove:
            del last_activity[name]

def rebuild_state():
    """Recover GPU assignments from running containers on startup."""
    logger.info("Rebuilding state from Docker...")
    try:
        containers = client.containers.list(filters={"name": "swarmui-user-"})
        for c in containers:
            try:
                # Recover GPU ID from Env vars
                env = c.attrs['Config']['Env']
                gpu_env = next((s for s in env if s.startswith("NVIDIA_VISIBLE_DEVICES=")), None)
                
                if gpu_env:
                    gid = int(gpu_env.split("=")[1])
                    gpu_assignments[c.name] = gid
                    # Prevent immediate culling
                    last_activity[c.name] = time.time()
                    logger.info(f"Recovered {c.name} on GPU {gid}")
            except Exception as e:
                logger.warning(f"Could not recover state for {c.name}: {e}")
    except Exception as e:
        logger.error(f"Failed to rebuild state: {e}")

@app.on_event("startup")
async def startup_event():
    rebuild_state()
    asyncio.create_task(cull_idle_containers())

# ============================================
# PROXY LOGIC
# ============================================

async def proxy_request(request: Request, target: str):
    """Forwards HTTP requests from the Manager to the User Container."""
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
    
    # Update activity for culling logic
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

    # Update activity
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
                        last_activity[container_name] = time.time() # Keep alive on activity
                        if "text" in msg: await backend_ws.send(msg["text"])
                        elif "bytes" in msg: await backend_ws.send(msg["bytes"])
                        elif msg["type"] == "websocket.disconnect": break
                except: pass

            async def forward_out():
                try:
                    async for message in backend_ws:
                        last_activity[container_name] = time.time() # Keep alive on activity
                        if isinstance(message, str): await websocket.send_text(message)
                        else: await websocket.send_bytes(message)
                except: pass

            await asyncio.gather(forward_in(), forward_out())

    except Exception as e:
        logger.error(f"WS Error {container_name}: {e}")
    finally:
        try: await websocket.close() 
        except: pass