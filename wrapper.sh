#!/bin/bash

PUID=${PUID:-1000}
PGID=${PGID:-1000}

# Define the Persistent Running Directory
CORE_DIR="/SwarmUI/Data/Core"
LOG_MONITOR="$CORE_DIR/wrapper_monitor.log"

echo "[Wrapper] Starting SwarmUI..."

# =========================================================================
# 1. CORE SYNC
# =========================================================================
echo "[Wrapper] Syncing application core..."
mkdir -p "$CORE_DIR"

# Sync core files (Excluding user data)
# We exclude 'dlbackend' to prevent deleting installed backends (ComfyUI)
rsync -a --no-o --no-g --delete \
    --exclude "src/Extensions" \
    --exclude "Data" \
    --exclude "Output" \
    --exclude "Models" \
    --exclude "dlbackend" \
    --exclude ".git" \
    /SwarmUI/ "$CORE_DIR/"

EXT_DIR="$CORE_DIR/src/Extensions"
mkdir -p "$EXT_DIR"

# =========================================================================
# 2. SOURCE CODE PATCHING
# =========================================================================
# Using explicit paths as confirmed by user structure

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
if [ ! -L "$CORE_DIR/Models" ]; then ln -s /SwarmUI/Models "$CORE_DIR/Models"; fi
if [ ! -L "$CORE_DIR/Output" ]; then ln -s /SwarmUI/Output "$CORE_DIR/Output"; fi

mkdir -p "$CORE_DIR/Data" /SwarmUI/Data/Settings /SwarmUI/Data/Backends
for d in Settings Backends; do
    if [ ! -L "$CORE_DIR/Data/$d" ]; then
        rm -rf "$CORE_DIR/Data/$d"
        ln -s "/SwarmUI/Data/$d" "$CORE_DIR/Data/$d"
    fi
done

# =========================================================================
# 5. SHARED MODELS
# =========================================================================
SHARED_MODELS_DIR="/SwarmUI/Data/SharedModels"
USER_MODELS_DIR="/SwarmUI/Models"
if [ -d "$SHARED_MODELS_DIR" ]; then
    echo "[Wrapper] Integrating Shared Models..."
    find "$SHARED_MODELS_DIR" -mindepth 1 -maxdepth 1 -type d | while read dir; do
        dirname=$(basename "$dir")
        mkdir -p "$USER_MODELS_DIR/$dirname"
        target_link="$USER_MODELS_DIR/$dirname/Shared"
        if [ ! -L "$target_link" ]; then ln -s "$dir" "$target_link"; fi
    done
fi

# =========================================================================
# 6. PERMISSIONS & GIT
# =========================================================================
echo "[Wrapper] Fixing permissions..."
chown -R $PUID:$PGID "$CORE_DIR"
chown -R $PUID:$PGID /SwarmUI/Models /SwarmUI/Output /SwarmUI/Data/Settings /SwarmUI/Data/Backends
chmod -R 777 "$EXT_DIR"

cd "$CORE_DIR"
git config --global --add safe.directory '*'

# Dummy Repo Setup - Fixes "fatal: ambiguous argument"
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
    # Silence the HEAD..origin error by creating a fake remote ref
    git update-ref refs/remotes/origin/main HEAD
    chown -R $PUID:$PGID .git
fi

# =========================================================================
# 7. RUN LOOP WITH WATCHDOG
# =========================================================================
PROJECT_FILE=$(find "$CORE_DIR/src" -name "SwarmUI.csproj" | head -n 1)
echo "[Wrapper] Launching from Persistent Core: $CORE_DIR"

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
    # Monitors the log file for the exit signal and kills the process if it hangs.
    (
        while kill -0 "$PID" 2>/dev/null; do
            # Check if the "Process should end now" message appears in the log
            if grep -q "Process should end now" "$LOG_MONITOR"; then
                echo "[Wrapper Watchdog] Shutdown signal detected in logs."
                echo "[Wrapper Watchdog] Waiting 5 seconds for clean exit..."
                sleep 5
                if kill -0 "$PID" 2>/dev/null; then
                    echo "[Wrapper Watchdog] Process hung! Force killing PID $PID..."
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