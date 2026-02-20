#!/bin/bash

# Configuration
MANAGER_URL="http://localhost:8000"
SHARED_MODELS_DIR="swarmapp_shared_models"

# Helper: Python-equivalent hash generation to safely target specific users
get_safe_username() {
    local email=$(echo "$1" | tr '[:upper:]' '[:lower:]')
    local safe_email=$(echo "$email" | sed 's/[^a-z0-9]/-/g')
    local email_hash=$(echo -n "$email" | md5sum | cut -c1-6)
    echo "${safe_email}-${email_hash}"
}

get_container_name() {
    echo "swarmui-user-$(get_safe_username "$1")"
}

show_help() {
    echo "SwarmUI Multi-User Administrator Script"
    echo "Usage: ./manage.sh [COMMAND] [TARGET]"
    echo ""
    echo "Container Management:"
    echo "  start [user_email|all]      - Start container(s)"
    echo "  stop [user_email|all]       - Stop container(s)"
    echo "  restart [user_email|all]    - Restart container(s)"
    echo "  delete [user_email|all]     - Delete container(s) (Keeps data volumes!)"
    echo "  logs [user_email|manager]   - Tail logs for a user or the main proxy manager"
    echo ""
    echo "Data Management (WARNING: Destructive):"
    echo "  prune-volumes [user_email]  - Deletes ALL saved data/settings for a specific user"
    echo "  wipe-shared-models          - Deletes EVERYTHING in the shared models directory"
    echo ""
    echo "Updates (Calls API Endpoints):"
    echo "  update-image                - Triggers /recreate_containers (Image update mode)"
    echo "  update-git                  - Triggers /git_pull_all (Git update mode)"
    echo ""
}

COMMAND=$1
TARGET=$2

if [ -z "$COMMAND" ]; then
    show_help
    exit 1
fi

case "$COMMAND" in
    start)
        if [ "$TARGET" == "all" ]; then
            docker start $(docker ps -a -q --filter "name=swarmui-user-") 2>/dev/null || echo "No containers found."
        elif [ -n "$TARGET" ]; then
            docker start $(get_container_name "$TARGET")
        else
            echo "Please specify a user_email or 'all'."
        fi
        ;;
    stop)
        if [ "$TARGET" == "all" ]; then
            docker stop $(docker ps -q --filter "name=swarmui-user-") 2>/dev/null || echo "No containers found."
        elif [ -n "$TARGET" ]; then
            docker stop $(get_container_name "$TARGET")
        else
            echo "Please specify a user_email or 'all'."
        fi
        ;;
    restart)
        if [ "$TARGET" == "all" ]; then
            docker restart $(docker ps -q --filter "name=swarmui-user-") 2>/dev/null || echo "No containers found."
        elif [ -n "$TARGET" ]; then
            docker restart $(get_container_name "$TARGET")
        else
            echo "Please specify a user_email or 'all'."
        fi
        ;;
    delete)
        if [ "$TARGET" == "all" ]; then
            docker rm -f $(docker ps -a -q --filter "name=swarmui-user-") 2>/dev/null || echo "No containers found."
        elif [ -n "$TARGET" ]; then
            docker rm -f $(get_container_name "$TARGET")
        else
            echo "Please specify a user_email or 'all'."
        fi
        ;;
    logs)
        if [ "$TARGET" == "manager" ]; then
            docker logs -f swarm-manager
        elif [ -n "$TARGET" ]; then
            docker logs -f $(get_container_name "$TARGET")
        else
            echo "Please specify a user_email or 'manager'."
        fi
        ;;
    prune-volumes)
        if [ -z "$TARGET" ]; then
            echo "ERROR: Please specify a user_email to delete their volume."
            exit 1
        fi
        if [ "$TARGET" == "all" ]; then
             echo "ERROR: Refusing to delete ALL user data at once for safety. Specify a single email."
             exit 1
        fi
        read -p "Are you sure you want to permanently delete data for $TARGET? (y/N): " confirm
        if [[ $confirm == [yY] || $confirm == [yY][eE][sS] ]]; then
            SAFE_USER=$(get_safe_username "$TARGET")
            docker rm -f "swarmui-user-$SAFE_USER" 2>/dev/null
            docker volume rm "swarmui_${SAFE_USER}_Root"
            echo "Deleted user data for $TARGET."
        else
            echo "Aborted."
        fi
        ;;
    wipe-shared-models)
        read -p "DANGER! Are you sure you want to delete ALL shared models? (y/N): " confirm
        if [[ $confirm == [yY] || $confirm == [yY][eE][sS] ]]; then
            rm -rf "$SHARED_MODELS_DIR"/*
            echo "Shared models directory wiped clean."
        else
            echo "Aborted."
        fi
        ;;
    update-image)
        echo "Calling Manager to Recreate Containers..."
        curl -X POST "$MANAGER_URL/manager/recreate_containers"
        echo ""
        ;;
    update-git)
        echo "Calling Manager to Git Pull All..."
        curl -X POST "$MANAGER_URL/manager/git_pull_all"
        echo ""
        ;;
    *)
        echo "Unknown command: $COMMAND"
        show_help
        exit 1
        ;;
esac