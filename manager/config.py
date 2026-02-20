import os
import json
import logging

# ============================================
# JSON CONFIGURATION LOADER
# ============================================
config_file = "config.json"
config_data = {}

if os.path.exists(config_file):
    with open(config_file, "r") as f:
        config_data = json.load(f)

def get_config(key, default):
    # Env vars (from .env/docker-compose) take highest priority, then config.json, then default
    return os.getenv(key, config_data.get(key, default))

# ============================================
# CONFIGURATION & ENVIRONMENT
# ============================================
NETWORK_NAME = get_config("NETWORK_NAME", "swarmui_internal")
IMAGE_NAME = get_config("IMAGE_NAME", "swarmui_worker_image:latest")
HOST_PROJECT_ROOT = get_config("HOST_PROJECT_ROOT", os.getcwd())

# Resources
GPU_COUNT = int(get_config("GPU_COUNT", 1))
HOST_UID = int(get_config("HOST_UID", 1000))
HOST_GID = int(get_config("HOST_GID", 1000))
CONTAINER_MEM_LIMIT = get_config("CONTAINER_MEMORY_LIMIT", "32g")
CONTAINER_SHM_SIZE = get_config("CONTAINER_SHM_SIZE", "16g")
IDLE_TIMEOUT = int(get_config("IDLE_TIMEOUT", 3600))

# Shared Storage Config
SHARED_MODELS_DIR = get_config("SHARED_MODELS_DIR", "swarmapp_shared_models")
SHARED_MODELS_HOST_PATH = f"{HOST_PROJECT_ROOT}/{SHARED_MODELS_DIR}"
SWARM_UPDATE_MODE = get_config("SWARM_UPDATE_MODE", "image")

# Security
ALLOWED_DOMAINS = get_config("ALLOWED_DOMAINS", ["uni-rostock.de"])
# If it's a string from env, split it; if it's already a list from json, keep it
if isinstance(ALLOWED_DOMAINS, str):
    ALLOWED_DOMAINS = [d.strip() for d in ALLOWED_DOMAINS.split(",")]

# ============================================
# LOGGING SETUP
# ============================================
logging.basicConfig(level=logging.INFO, format="%(asctime)s - %(levelname)s - %(message)s")
logger = logging.getLogger("Manager")

# ============================================
# GLOBAL STATE
# ============================================
gpu_assignments = {}
last_activity = {}