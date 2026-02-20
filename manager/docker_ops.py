import os
import re
import hashlib
import time
import docker
import asyncio
from config import (
    logger, gpu_assignments, last_activity, GPU_COUNT, 
    SHARED_MODELS_DIR, SHARED_MODELS_HOST_PATH, 
    IMAGE_NAME, NETWORK_NAME, HOST_UID, HOST_GID, 
    SWARM_UPDATE_MODE, CONTAINER_MEM_LIMIT, CONTAINER_SHM_SIZE,
    IDLE_TIMEOUT
)

client = docker.from_env()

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