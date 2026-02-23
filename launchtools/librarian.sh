#!/bin/bash

# Configuration
CORE_DIR="/SwarmUI"
SHARED_MOUNT="/SharedModels"
STAGING_DIR="$SHARED_MOUNT/.staging"
LOG_FILE="$CORE_DIR/wrapper_monitor.log"
HIDDEN_FILE="$CORE_DIR/Data/.hidden_models"
KNOWN_LINKS_FILE="/tmp/.librarian_known_links"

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
    find "$SHARED_MOUNT" -type f -size 0 -exec rm -f {} \; -print | while read corrupted; do
        log "Deleted corrupt (0-byte) file: $corrupted"
    done
}

# =========================================================================
# HIDDEN MODELS (Per-User Delete Tracking)
# =========================================================================

init_hidden() {
    if [ ! -f "$HIDDEN_FILE" ]; then
        touch "$HIDDEN_FILE"
        chmod 666 "$HIDDEN_FILE"
    fi
}

is_hidden() {
    local entry="$1/$2"
    grep -qFx "$entry" "$HIDDEN_FILE" 2>/dev/null
}

hide_model() {
    local entry="$1/$2"
    if ! grep -qFx "$entry" "$HIDDEN_FILE" 2>/dev/null; then
        echo "$entry" >> "$HIDDEN_FILE"
        log "Hidden model: $entry"
    fi
}

mark_known() {
    local entry="$1/$2"
    if ! grep -qFx "$entry" "$KNOWN_LINKS_FILE" 2>/dev/null; then
        echo "$entry" >> "$KNOWN_LINKS_FILE"
    fi
}

is_known() {
    local entry="$1/$2"
    grep -qFx "$entry" "$KNOWN_LINKS_FILE" 2>/dev/null
}

detect_deletions() {
    local cat=$1
    local local_dir="$CORE_DIR/Models/$cat"
    local shared_dir="$SHARED_MOUNT/$cat"

    find "$shared_dir" -type f | while read -r shared_file; do
        if [ ! -s "$shared_file" ]; then continue; fi

        rel_path="${shared_file#$shared_dir/}"
        link_target="$local_dir/$rel_path"

        if [ -e "$link_target" ] || [ -L "$link_target" ]; then
            mark_known "$cat" "$rel_path"
        else
            if is_known "$cat" "$rel_path" && ! is_hidden "$cat" "$rel_path"; then
                hide_model "$cat" "$rel_path"
            fi
        fi
    done
}

# =========================================================================
# CORE FUNCTIONS
# =========================================================================

intercept_downloads() {
    local cat=$1
    local local_dir="$CORE_DIR/Models/$cat"
    local shared_dir="$SHARED_MOUNT/$cat"

    # Find local files (including temps) that are not symlinks
    find "$local_dir" -type f -not -lname '*' 2>/dev/null | while read -r local_file; do
        rel_path="${local_file#$local_dir/}"
        # Strip common temporary extensions to find the true target name
        clean_rel_path=$(echo "$rel_path" | sed -E 's/(\.tmp|\.download|\.part|\.crdownload)$//')
        base_name=$(basename "$clean_rel_path")

        # Look anywhere in the shared directory for this exact file name
        shared_match=$(find "$shared_dir" -type f -name "$base_name" | head -n 1)

        if [ -n "$shared_match" ] && [ -s "$shared_match" ]; then
            # We found the file in a subfolder (or root) of the shared pool!
            true_rel_path="${shared_match#$shared_dir/}"
            local entry="$cat/$true_rel_path"
            
            if is_hidden "$cat" "$true_rel_path"; then
                log "Intercepted redundant download for hidden model: $base_name."
            else
                log "Intercepted redundant download for existing model: $base_name."
            fi
            
            # Instantly delete the local temp file to abort the redundant download
            rm -f "$local_file"
            
            # Unhide the true model
            sed -i "\|^${entry}$|d" "$HIDDEN_FILE"
            
            # Restore the symlink to the shared file in its true subfolder location
            mkdir -p "$(dirname "$local_dir/$true_rel_path")"
            ln -sf "$shared_match" "$local_dir/$true_rel_path"
            mark_known "$cat" "$true_rel_path"

            # If SwarmUI tried to download it to a different path (like root), link it there too to prevent confusion
            if [ "$clean_rel_path" != "$true_rel_path" ]; then
                mkdir -p "$(dirname "$local_dir/$clean_rel_path")"
                ln -sf "$shared_match" "$local_dir/$clean_rel_path"
                mark_known "$cat" "$clean_rel_path"
            fi
        fi
    done
}

promote_local_files() {
    local cat=$1
    local local_dir="$CORE_DIR/Models/$cat"
    local shared_dir="$SHARED_MOUNT/$cat"

    find "$local_dir" -type f -not -lname '*' \
        -not -name '*.tmp' -not -name '*.download' -not -name '*.part' -not -name '*.crdownload' \
        | while read -r local_file; do
        
        if fuser -s "$local_file" 2>/dev/null; then continue; fi

        s1=$(stat -c%s "$local_file")
        # 30 Second delay to support large/stalling downloads
        sleep 30
        s2=$(stat -c%s "$local_file")

        if [ "$s1" != "$s2" ]; then continue; fi
        if fuser -s "$local_file" 2>/dev/null; then continue; fi

        rel_path="${local_file#$local_dir/}"
        base_name=$(basename "$rel_path")
        
        # Check if this file already exists ANYWHERE in the shared category folder
        shared_match=$(find "$shared_dir" -type f -name "$base_name" | head -n 1)

        if [ -n "$shared_match" ] && [ -f "$shared_match" ]; then
            true_rel_path="${shared_match#$shared_dir/}"
            local_size="$s2"
            shared_size=$(stat -c%s "$shared_match")

            if [ "$shared_size" -eq 0 ] && [ "$local_size" -gt 0 ]; then
                log "CORRUPTION: Overwriting 0-byte shared model '$true_rel_path'."
                final_dest="$shared_match"
            elif [ "$local_size" -eq "$shared_size" ]; then
                rm -f "$local_file"
                mkdir -p "$(dirname "$local_dir/$true_rel_path")"
                ln -sf "$shared_match" "$local_dir/$true_rel_path"
                
                if [ "$rel_path" != "$true_rel_path" ]; then
                    ln -sf "$shared_match" "$local_file"
                fi
                
                local entry="$cat/$true_rel_path"
                if grep -qFx "$entry" "$HIDDEN_FILE" 2>/dev/null; then
                    sed -i "\|^${entry}$|d" "$HIDDEN_FILE"
                    log "Unhidden model (re-downloaded exact match): $entry"
                fi
                continue
            else
                # Discard local duplicate to protect the shared file from overwrites
                log "CONFLICT: Shared model '$true_rel_path' already exists with a different size ($shared_size vs $local_size). Discarding local duplicate to prevent overwrites."
                rm -f "$local_file"
                mkdir -p "$(dirname "$local_dir/$true_rel_path")"
                ln -sf "$shared_match" "$local_dir/$true_rel_path"
                
                if [ "$rel_path" != "$true_rel_path" ]; then
                    ln -sf "$shared_match" "$local_file"
                fi
                
                local entry="$cat/$true_rel_path"
                if grep -qFx "$entry" "$HIDDEN_FILE" 2>/dev/null; then
                    sed -i "\|^${entry}$|d" "$HIDDEN_FILE"
                    log "Unhidden model (re-downloaded conflict): $entry"
                fi
                continue
            fi
        else
            final_dest="$shared_dir/$rel_path"
            log "Publishing new model: $rel_path"
        fi
        
        final_dest_dir=$(dirname "$final_dest")
        if [ ! -d "$final_dest_dir" ]; then
            mkdir -p "$final_dest_dir"; chmod 777 "$final_dest_dir"
        fi

        staging_file="$STAGING_DIR/${rel_path//\//_}_$(date +%s)_$RANDOM"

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

        if is_hidden "$cat" "$rel_path"; then
            continue
        fi

        if [ ! -d "$link_target_dir" ]; then mkdir -p "$link_target_dir"; fi

        if [ ! -e "$link_target" ]; then
            ln -sf "$shared_file" "$link_target"
        fi

        if [ -e "$link_target" ] || [ -L "$link_target" ]; then
            mark_known "$cat" "$rel_path"
        fi
    done
}

# --- INIT ---
if [ ! -d "$SHARED_MOUNT" ]; then exit 1; fi
mkdir -p "$STAGING_DIR"
chmod 777 "$STAGING_DIR"
init_hidden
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

    : > "$KNOWN_LINKS_FILE"
    for cat in "${CATEGORIES[@]}"; do
        local_dir="$CORE_DIR/Models/$cat"
        shared_dir="$SHARED_MOUNT/$cat"
        find "$shared_dir" -type f 2>/dev/null | while read -r shared_file; do
            if [ ! -s "$shared_file" ]; then continue; fi
            rel_path="${shared_file#$shared_dir/}"
            link_target="$local_dir/$rel_path"
            if [ -e "$link_target" ] || [ -L "$link_target" ]; then
                echo "$cat/$rel_path" >> "$KNOWN_LINKS_FILE"
            fi
        done
    done
    log "Baseline snapshot: $(wc -l < "$KNOWN_LINKS_FILE") known links"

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
            intercept_downloads "$cat"
            detect_deletions "$cat"
            promote_local_files "$cat"
            sync_shared_files "$cat"
        done
        sleep 10
    done
fi