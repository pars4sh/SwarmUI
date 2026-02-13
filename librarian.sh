#!/bin/bash

# Configuration
CORE_DIR="/SwarmUI"
SHARED_MOUNT="/SharedModels"
STAGING_DIR="$SHARED_MOUNT/.staging"
LOG_FILE="$CORE_DIR/wrapper_monitor.log"

umask 000

log() {
    echo "[Librarian] $1"
    if [ -f "$LOG_FILE" ]; then echo "[Librarian] $1" >> "$LOG_FILE"; fi
}

cleanup_debris() {
    for bad_dir in "$CORE_DIR/Models/Shared" "$CORE_DIR/Models/swarmapp_shared_models"; do
        if [ -d "$bad_dir" ]; then
            log "Removing legacy directory: $bad_dir"
            rm -rf "$bad_dir"
        fi
    done
}

repair_corruption() {
    # Removes 0-byte files from shared storage caused by previous full-disk errors
    find "$SHARED_MOUNT" -type f -size 0 -exec rm -f {} \; -print | while read corrupted; do
        log "Deleted corrupt (0-byte) file: $corrupted"
    done
}

promote_local_files() {
    local cat=$1
    local local_dir="$CORE_DIR/Models/$cat"
    local shared_dir="$SHARED_MOUNT/$cat"

    find "$local_dir" -type f -not -lname '*' \
        -not -name '*.tmp' -not -name '*.download' -not -name '*.part' -not -name '*.crdownload' \
        | while read -r local_file; do
        
        # 1. LOCK CHECK (Requires psmisc)
        if fuser -s "$local_file" 2>/dev/null; then continue; fi

        # 2. STABILITY CHECK (10 seconds)
        # Prevents moving files that are actively downloading but buffering
        s1=$(stat -c%s "$local_file")
        sleep 10
        s2=$(stat -c%s "$local_file")

        if [ "$s1" != "$s2" ]; then continue; fi
        if fuser -s "$local_file" 2>/dev/null; then continue; fi

        rel_path="${local_file#$local_dir/}"
        final_dest="$shared_dir/$rel_path"
        final_dest_dir=$(dirname "$final_dest")
        
        if [ ! -d "$final_dest_dir" ]; then
            mkdir -p "$final_dest_dir"; chmod 777 "$final_dest_dir"
        fi

        staging_file="$STAGING_DIR/${rel_path//\//_}_$(date +%s)_$RANDOM"

        # Duplicate Check
        if [ -f "$final_dest" ]; then
            local_size="$s2"
            shared_size=$(stat -c%s "$final_dest")

            if [ "$shared_size" -eq 0 ] && [ "$local_size" -gt 0 ]; then
                log "CORRUPTION: Overwriting 0-byte shared model '$rel_path'."
            elif [ "$local_size" -eq "$shared_size" ]; then
                # Safe Link (Delete local, link to shared)
                rm -f "$local_file"
                ln -sf "$final_dest" "$local_file"
                continue
            fi
        else
            log "Publishing new model: $rel_path"
        fi

        # Atomic Move
        if cp "$local_file" "$staging_file"; then
            chmod 666 "$staging_file"
            if mv "$staging_file" "$final_dest"; then
                rm -f "$local_file"
                ln -sf "$final_dest" "$local_file"
                log "Published '$rel_path'"
            else
                rm -f "$staging_file"
            fi
        else
            rm -f "$staging_file"
        fi
    done
}

sync_shared_files() {
    local cat=$1
    local local_dir="$CORE_DIR/Models/$cat"
    local shared_dir="$SHARED_MOUNT/$cat"

    find "$shared_dir" -type f | while read -r shared_file; do
        if [ ! -s "$shared_file" ]; then continue; fi

        rel_path="${shared_file#$shared_dir/}"
        link_target="$local_dir/$rel_path"
        link_target_dir=$(dirname "$link_target")

        if [ ! -d "$link_target_dir" ]; then mkdir -p "$link_target_dir"; fi

        if [ ! -e "$link_target" ]; then
            ln -sf "$shared_file" "$link_target"
        fi
    done
}

# --- INIT ---
if [ ! -d "$SHARED_MOUNT" ]; then exit 1; fi
mkdir -p "$STAGING_DIR"
chmod 777 "$STAGING_DIR"
cleanup_debris

CATEGORIES=("Embeddings" "Lora" "Stable-Diffusion" "VAE" "clip" "clip_vision" "controlnet" "diffusion_models" "latent_upscale_models" "model_patches" "style_models" "tensorrt" "text_encoders" "unet" "upscale_models")

for cat in "${CATEGORIES[@]}"; do
    mkdir -p "$CORE_DIR/Models/$cat"
    mkdir -p "$SHARED_MOUNT/$cat"
    chmod 777 "$SHARED_MOUNT/$cat"
done

# --- MODES ---

if [ "$1" == "restore" ]; then
    log "Mode: RESTORE (Syncing Shared->Local only)..."
    repair_corruption
    for cat in "${CATEGORIES[@]}"; do
        sync_shared_files "$cat"
    done
    log "Restore complete."
    exit 0
fi

if [ "$1" == "watch" ]; then
    log "Mode: WATCH (Full Sync)..."
    LAST_DISK_WARN=0
    while true; do
        if command -v df >/dev/null; then
            usage=$(df "$SHARED_MOUNT" | awk 'NR==2 {print $5}' | sed 's/%//')
            if [ "$usage" -gt 90 ]; then
                NOW=$(date +%s)
                if [ $((NOW - LAST_DISK_WARN)) -gt 300 ]; then
                    log "WARNING: Shared Storage is ${usage}% full!"
                    LAST_DISK_WARN=$NOW
                fi
            fi
        fi

        for cat in "${CATEGORIES[@]}"; do
            promote_local_files "$cat"
            sync_shared_files "$cat"
        done
        sleep 10
    done
fi