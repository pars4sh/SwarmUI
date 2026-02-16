#!/bin/bash

PUID=${PUID:-1000}
PGID=${PGID:-1000}

CORE_DIR="/SwarmUI"
CACHE_DIR="/swarmapp_cached"
LOG_MONITOR="$CORE_DIR/wrapper_monitor.log"
SWARM_UPDATE_MODE="${SWARM_UPDATE_MODE:-image}"

# Helper
wlog() {
    echo "[Wrapper] $1"
    if [ -f "$LOG_MONITOR" ]; then echo "[Wrapper] $1" >> "$LOG_MONITOR"; fi
}

wlog "Starting SwarmUI..."
wlog "Update Mode: $SWARM_UPDATE_MODE"

# 1. DEPENDENCY FIX
if pip3 show numpy >/dev/null 2>&1; then
    NUMPY_VER=$(pip3 show numpy | grep Version | cut -d' ' -f2)
    if [[ "$NUMPY_VER" == 2.* ]]; then
        wlog "Downgrading incompatible Numpy $NUMPY_VER..."
        pip3 install "numpy<2" --upgrade --force-reinstall --break-system-packages
    fi
else
    pip3 install "numpy<2" --break-system-packages
fi

# 2. CORE SYNC
if [ "$SWARM_UPDATE_MODE" = "git" ] && [ -f "$CORE_DIR/src/SwarmUI.csproj" ]; then
    wlog "Git Mode active. Skipping Rsync."
else
    wlog "Syncing core from Cache..."
    rsync -a --no-o --no-g --delete \
        --exclude "src/Extensions" \
        --exclude "Data" \
        --exclude "Output" \
        --exclude "Models" \
        --exclude "dlbackend" \
        --exclude ".git" \
        --exclude ".github" \
        --exclude ".vscode" \
        --exclude "src/bin" \
        --exclude "src/obj" \
        --exclude "wrapper.sh" \
        --exclude "wrapper_monitor.log" \
        --exclude "Dockerfile" \
        --exclude "docker-compose.yml" \
        --exclude "Caddyfile" \
        --exclude "requirements.txt" \
        --exclude "env.txt" \
        --exclude "*.md" \
        --exclude "*.sln" \
        "$CACHE_DIR/" "$CORE_DIR/"

fi

mkdir -p "$CORE_DIR/src/Extensions" "$CORE_DIR/dlbackend" "$CORE_DIR/Data/Settings" "$CORE_DIR/Data/Backends" "$CORE_DIR/Models" "$CORE_DIR/Output"

# 4. GIT & PERMISSIONS
cd "$CORE_DIR"
git config --global --add safe.directory '*'
git config --global core.fileMode false

if [ "$SWARM_UPDATE_MODE" = "git" ]; then
    if [ ! -d ".git" ] || [ -f ".git-dummy" ]; then
        wlog "Initializing REAL Git..."
        rm -rf .git .git-dummy
        git config --global init.defaultBranch master
        git init
        git remote add origin https://github.com/mcmonkeyprojects/SwarmUI.git
        git fetch origin
        git reset --hard origin/master
        git branch --set-upstream-to=origin/master master
    fi
    if ! git rev-parse --verify origin/HEAD >/dev/null 2>&1; then
        git remote set-head origin master
    fi
    chown -R $PUID:$PGID .git
else
    if ! git status > /dev/null 2>&1; then
        wlog "Initializing Dummy Git..."
        git config --global init.defaultBranch main
        git config --global user.email "bot@swarmui"
        git config --global user.name "SwarmUI Bot"
        rm -rf .git
        git init
        git remote add origin https://github.com/mcmonkeyprojects/SwarmUI.git
        touch .git-dummy
        git add .git-dummy
        git commit -m "Dummy"
        git branch -f origin HEAD
        git update-ref refs/remotes/origin/main HEAD
        chown -R $PUID:$PGID .git
    fi
fi

# 3. CRITICAL PATCH: Fix Extension Uninstall
# We force this patch every time. It replaces the 'Move' command (which fails in Docker) with a direct 'Delete'.
ADMIN_API="$CORE_DIR/src/WebAPI/AdminAPI.cs"
if [ -f "$ADMIN_API" ]; then
    wlog "Patching AdminAPI.cs to fix Docker Volume uninstallation bug..."
    # Matches: Directory.Move(path, path + ".delete");
    # Replaces with: Directory.Delete(path, true); return new JObject() { ["success"] = true };
    sed -i 's/Directory\.Move(.*path \+ "\.delete");/Directory.Delete(path, true); return new JObject() { ["success"] = true };/' "$ADMIN_API"
    sed -i 's/Directory.Move(path, path + ".delete");/Directory.Delete(path, true); return new JObject() { ["success"] = true };/' "$ADMIN_API"

else
    wlog "WARNING: AdminAPI.cs not found at $ADMIN_API - Cannot apply uninstall patch!"
fi

# =========================================================================
# 3. MANUAL OVERRIDE (Backup Plan)
# =========================================================================
EXT_DIR="$CORE_DIR/src/Extensions"
find "$EXT_DIR" -mindepth 2 -maxdepth 2 -name "REMOVE" | while read file; do
    DIR_TO_KILL=$(dirname "$file")
    echo "[Wrapper] MANUAL OVERRIDE: Deleting $DIR_TO_KILL"
    rm -rf "$DIR_TO_KILL"
done

rm -rf "$EXT_DIR/.delete"
mkdir -p "$EXT_DIR/.delete"
chmod -R 777 "$EXT_DIR"

# 5. LIBRARIAN RESTORE
if [ -f "/librarian.sh" ]; then
    wlog "Librarian: Restoring shared models..."
    /librarian.sh restore
elif [ -f "./librarian.sh" ]; then
    wlog "Librarian: Restoring shared models (Local)..."
    ./librarian.sh restore
fi

# 6. FIX PERMISSIONS
chown -R $PUID:$PGID "$CORE_DIR/src" "$CORE_DIR/Output" "$CORE_DIR/Models" "$CORE_DIR/dlbackend" "$CORE_DIR/Data/Settings" "$CORE_DIR/Data/Backends"
chown $PUID:$PGID "$CORE_DIR/Data" 2>/dev/null || true

# 7. RUN LOOP
PROJECT_FILE=$(find "$CORE_DIR/src" -name "SwarmUI.csproj" | head -n 1)

cleanup() {
    wlog "Stopping..."
    if [ -n "$PID" ]; then kill -TERM "$PID" 2>/dev/null; wait "$PID"; fi
    if [ -n "$LIB_PID" ]; then kill -TERM "$LIB_PID" 2>/dev/null; fi
    exit 0
}
trap cleanup SIGTERM SIGINT

while true; do
    wlog "Building SwarmUI..."
    # Explicit output path to ensure extensions find the reference assembly
    gosu $PUID:$PGID dotnet build "$PROJECT_FILE" -c Release -o "$CORE_DIR/src/bin/live_release"
    
    DLL_PATH="$CORE_DIR/src/bin/live_release/SwarmUI.dll"
    if [ ! -f "$DLL_PATH" ]; then
        echo "CRITICAL ERROR: Build failed. Retrying..."
        sleep 10
        continue
    fi
    
    # Symlink for compat
    if [ ! -e "$CORE_DIR/src/bin/Release/net8.0" ]; then
        mkdir -p "$CORE_DIR/src/bin/Release"
        ln -sf "$CORE_DIR/src/bin/live_release" "$CORE_DIR/src/bin/Release/net8.0"
    fi

    wlog "Launching SwarmUI Core..."
    : > "$LOG_MONITOR"
    chown $PUID:$PGID "$LOG_MONITOR"
    
    gosu $PUID:$PGID dotnet "$DLL_PATH" --launch_mode none --host 0.0.0.0 --port 7801 --no_git_update < /dev/null > >(tee -a "$LOG_MONITOR") 2>&1 &
    PID=$!

    if [ -f "/librarian.sh" ]; then
        wlog "Librarian: Starting active watch..."
        /librarian.sh watch &
        LIB_PID=$!
    elif [ -f "./librarian.sh" ]; then
        ./librarian.sh watch &
        LIB_PID=$!
    fi

    # Watchdog
    (
        while kill -0 "$PID" 2>/dev/null; do
            if grep -q "Process should end now" "$LOG_MONITOR"; then
                wlog "Watchdog: Restart signal detected."
                sleep 5
                if kill -0 "$PID" 2>/dev/null; then kill -9 "$PID"; fi
                break
            fi
            sleep 1
        done
    ) &

    wait $PID
    if [ -n "$LIB_PID" ]; then kill -TERM "$LIB_PID" 2>/dev/null; fi
    wlog "Process exited. Restarting in 5s..."
    sleep 5
done