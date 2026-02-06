#!/bin/bash

PUID=${PUID:-1000}
PGID=${PGID:-1000}

# Define the Persistent Running Directory (Now the Root)
CORE_DIR="/SwarmUI"
# Define the Cache Directory (Where Dockerfile put the code)
CACHE_DIR="/swarmapp_cached"
LOG_MONITOR="$CORE_DIR/wrapper_monitor.log"

echo "[Wrapper] Starting SwarmUI..."

# =========================================================================
# 1. CORE SYNC
# =========================================================================
echo "[Wrapper] Syncing application core from Cache to Root..."

# Sync core files (Excluding user data)
# FIXED: Removed exclusions for 'launchtools' and scripts so Swarm can find extension lists and install scripts.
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

EXT_DIR="$CORE_DIR/src/Extensions"
mkdir -p "$EXT_DIR"

# =========================================================================
# 2. SOURCE CODE PATCHING
# =========================================================================

# Patch 1: AdminAPI.cs (Fix "Invalid Argument" on Docker Bind Mounts)
ADMIN_API_FILE="$CORE_DIR/src/WebAPI/AdminAPI.cs"
if [ -f "$ADMIN_API_FILE" ]; then
    echo "[Wrapper] Patching AdminAPI.cs at $ADMIN_API_FILE..."
    sed -i 's/Directory.Move(path, path + ".delete");/Directory.Delete(path, true); return new JObject() { ["success"] = true };/' "$ADMIN_API_FILE"
else
    echo "[Wrapper] WARNING: Could not find AdminAPI.cs at $ADMIN_API_FILE"
fi

# Patch 2: Program.cs (Force Exit on Restart)
# Fixes the hang where the process stays alive even after "Process should end now"
PROGRAM_FILE="$CORE_DIR/src/Core/Program.cs"
if [ -f "$PROGRAM_FILE" ]; then
    echo "[Wrapper] Patching Program.cs at $PROGRAM_FILE..."
    # Matches Logs.Info("Process should end now."); and appends System.Environment.Exit(0);
    sed -i 's/Logs\.Info("Process should end now\.");/Logs.Info("Process should end now."); System.Environment.Exit(0);/' "$PROGRAM_FILE"
else
    echo "[Wrapper] WARNING: Could not find Program.cs at $PROGRAM_FILE"
fi

# =========================================================================
# 3. MANUAL OVERRIDE (Backup Plan)
# =========================================================================
find "$EXT_DIR" -mindepth 2 -maxdepth 2 -name "REMOVE" | while read file; do
    DIR_TO_KILL=$(dirname "$file")
    echo "[Wrapper] MANUAL OVERRIDE: Deleting $DIR_TO_KILL"
    rm -rf "$DIR_TO_KILL"
done

rm -rf "$EXT_DIR/.deleted"
mkdir -p "$EXT_DIR/.deleted"
chmod -R 777 "$EXT_DIR"

# =========================================================================
# 4. DATA & CONFIG LINKING
# =========================================================================
# Ensure folders exist
mkdir -p "$CORE_DIR/Data" "$CORE_DIR/Models" "$CORE_DIR/Output"

# =========================================================================
# 5. PERMISSIONS & GIT
# =========================================================================
echo "[Wrapper] Fixing permissions..."
# FIXED: Do not use recursive chown on root. Target specific writable folders.
mkdir -p "$CORE_DIR/Data/Settings" "$CORE_DIR/Data/Backends"
chown -R $PUID:$PGID "$CORE_DIR/src" "$CORE_DIR/Output" "$CORE_DIR/Models" "$CORE_DIR/Data/Settings" "$CORE_DIR/Data/Backends"
# Non-recursive chown for Data to allow writing to the root of Data
chown $PUID:$PGID "$CORE_DIR/Data" 2>/dev/null || true
chmod -R 777 "$EXT_DIR"

cd "$CORE_DIR"
git config --global --add safe.directory '*'

# Dummy Repo Setup
if ! git status > /dev/null 2>&1; then
    echo "[Wrapper] Creating dummy git metadata..."
    git config --global init.defaultBranch main
    git config --global user.email "bot@swarmui"
    git config --global user.name "SwarmUI Bot"
    rm -rf .git
    git init
    git remote add origin https://github.com/mcmonkeyprojects/SwarmUI.git
    touch .git-dummy
    git add .git-dummy
    git commit -m "Dummy"
    # FIXED: Create a local branch named 'origin' to satisfy 'git rev-list HEAD..origin' check
    git branch -f origin HEAD
    git update-ref refs/remotes/origin/main HEAD
    chown -R $PUID:$PGID .git
fi

# =========================================================================
# 6. RUN LOOP WITH WATCHDOG
# =========================================================================
PROJECT_FILE=$(find "$CORE_DIR/src" -name "SwarmUI.csproj" | head -n 1)
echo "[Wrapper] Launching from Persistent Root: $CORE_DIR"

cleanup() {
    if [ -n "$PID" ]; then kill -TERM "$PID" 2>/dev/null; wait "$PID"; fi
    exit 0
}
trap cleanup SIGTERM SIGINT

while true; do
    echo "[Wrapper] Building SwarmUI..."
    gosu $PUID:$PGID dotnet build "$PROJECT_FILE" -c Release -o "$CORE_DIR/src/bin/Release/net8.0"
    
    DLL_PATH="$CORE_DIR/src/bin/Release/net8.0/SwarmUI.dll"

    if [ ! -f "$DLL_PATH" ]; then
        echo "CRITICAL ERROR: Build succeeded but $DLL_PATH not found."
        sleep 10
        continue
    fi

    echo "[Wrapper] Launching SwarmUI Core..."
    
    # Reset monitor log
    : > "$LOG_MONITOR"
    chown $PUID:$PGID "$LOG_MONITOR"

    # Start SwarmUI in background, redirecting output to both Console and Log Monitor
    # We use >(tee ...) to split the stream so we can watch it in real-time.
    # We also redirect Stdin (< /dev/null) to prevent console read hangs.
    gosu $PUID:$PGID dotnet "$DLL_PATH" --launch_mode none --host 0.0.0.0 --port 7801 --no_git_update < /dev/null > >(tee "$LOG_MONITOR") 2>&1 &
    PID=$!

    # --- WATCHDOG START ---
    (
        while kill -0 "$PID" 2>/dev/null; do
            if grep -q "Process should end now" "$LOG_MONITOR"; then
                echo "[Wrapper Watchdog] Shutdown signal detected. Waiting 5s..."
                sleep 5
                if kill -0 "$PID" 2>/dev/null; then
                    echo "[Wrapper Watchdog] Process hung. Killing PID $PID..."
                    kill -9 "$PID"
                fi
                break
            fi
            sleep 1
        done
    ) &
    # --- WATCHDOG END ---

    wait $PID
    echo "[Wrapper] Process exited. Restarting in 2 seconds..."
    sleep 2
done