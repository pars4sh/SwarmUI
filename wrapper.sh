#!/bin/bash

PUID=${PUID:-1000}
PGID=${PGID:-1000}

echo "[Wrapper] Starting SwarmUI Container (UID: $PUID, GID: $PGID)..."

# =========================================================================
# NEW STRATEGY: Mount src at higher level to avoid cross-mount rename issues
# =========================================================================

# Ensure persistent storage exists
mkdir -p /SwarmUI/Data/src_persistent

# Copy src tree to persistent storage on first run
if [ ! -f /SwarmUI/Data/src_persistent/.initialized ]; then
    echo "[Wrapper] First run - copying src tree to persistent storage..."
    cp -r /SwarmUI/src/* /SwarmUI/Data/src_persistent/ 2>/dev/null || true
    touch /SwarmUI/Data/src_persistent/.initialized
fi

# Create critical subdirs if missing
mkdir -p /SwarmUI/Data/src_persistent/Extensions/.deleted
mkdir -p /SwarmUI/Data/src_persistent/BuiltinExtensions/ComfyUIBackend/DLNodes/.deleted
mkdir -p /SwarmUI/Data/src_persistent/BuiltinExtensions/ComfyUIBackend/CustomWorkflows

chown -R $PUID:$PGID /SwarmUI/Data/src_persistent

# Bind mount the entire src tree
mount --bind /SwarmUI/Data/src_persistent /SwarmUI/src

# =========================================================================

# Ensure other folders
mkdir -p /SwarmUI/Data/Backends /SwarmUI/Data/Settings
chown -R $PUID:$PGID /SwarmUI/dlbackend /SwarmUI/Data /SwarmUI/Output 2>/dev/null || true
chmod -R 777 /SwarmUI/Data 

# Disable buggy API nodes
API_NODES_DIR="/SwarmUI/dlbackend/ComfyUI/comfy_api_nodes"
if [ -d "$API_NODES_DIR" ]; then
    mv "$API_NODES_DIR" "${API_NODES_DIR}.disabled" 2>/dev/null || true
fi

# Git fix
cd /SwarmUI
if ! git status > /dev/null 2>&1; then
    echo "[Wrapper] Creating dummy git metadata..."
    git config --global init.defaultBranch main
    git config --global user.email "bot@swarmui"
    git config --global user.name "SwarmUI Bot"
    git config --global --add safe.directory '*'
    rm -rf .git
    git init
    touch .git-dummy
    git add .git-dummy
    git commit -m "Dummy"
    git tag v0.0.1-dummy
    chown -R $PUID:$PGID .git
fi
cd - >/dev/null

echo "[Wrapper] Launching SwarmUI..."

cleanup() {
    if [ -n "$PID" ]; then kill -TERM "$PID" 2>/dev/null; wait "$PID"; fi
    exit 0
}
trap cleanup SIGTERM SIGINT

while true; do
    gosu $PUID:$PGID bash /SwarmUI/launchtools/docker-standard-inner.sh --no_git_update &
    PID=$!
    wait $PID
    echo "[Wrapper] Restarting in 2 seconds..."
    sleep 2
done