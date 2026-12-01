#!/usr/bin/env bash

# Metin2 Singleplayer - Fedora / Linux launcher
# Starts the server via podman-compose (or docker compose) and launches the Windows client via Wine.

set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DOCKER_DIR="${SCRIPT_DIR}/Serwer/linux-port/docker"
COMPOSE_FILE="${DOCKER_DIR}/docker-compose.yml"
CLIENT_EXE="${SCRIPT_DIR}/Klient/metin2client.exe"
COOP_TOOL="${SCRIPT_DIR}/Serwer/linux-port/tools/coop.py"

case "${1:-play}" in
    coop)
        shift
        exec python3 "$COOP_TOOL" "$@"
        ;;
    join)
        shift
        python3 "$COOP_TOOL" join "$@" || exit $?
        if ! command -v wine >/dev/null 2>&1; then
            echo "Error: wine was not found. Install it with: sudo dnf install wine"
            exit 1
        fi
        cd -- "${SCRIPT_DIR}/Klient" || exit 1
        exec wine metin2client.exe
        ;;
    update)
        shift
        exec sh "${SCRIPT_DIR}/Serwer/linux-port/tools/update.sh" "$@"
        ;;
    menu)
        while true; do
            echo
            echo "Metin2 Singleplayer — Fedora"
            echo "1) Play local world"
            echo "2) COOP / play with friends"
            echo "3) Check server updates"
            echo "4) Install server updates"
            echo "5) Stop local server"
            echo "q) Quit"
            read -r -p "> " choice
            case "$choice" in
                1) exec "$0" play ;;
                2) exec "$0" coop ;;
                3) exec "$0" update check ;;
                4) exec "$0" update run ;;
                5) exec "$0" stop-local ;;
                q|Q) exit 0 ;;
                *) echo "Choose 1, 2, 3, 4, 5, or q." ;;
            esac
        done
        ;;
    stop-local)
        python3 "$COOP_TOOL" stop || exit $?
        if command -v podman-compose >/dev/null 2>&1; then
            (cd -- "$DOCKER_DIR" && podman-compose stop game mariadb)
        elif command -v docker >/dev/null 2>&1; then
            (cd -- "$DOCKER_DIR" && docker compose stop game mariadb)
        else
            echo "Error: neither podman-compose nor docker compose was found."
            exit 1
        fi
        exit $?
        ;;
    play|--help|-h)
        ;;
    *)
        echo "Usage: ./launcher.sh [menu|play|update [check|run]|coop [command]|join <invite-code>|stop-local]"
        echo "  coop check | host lan|internet|vpn --address IP | add NAME | invite LOGIN | world-code | friends | passwords | stop"
        exit 2
        ;;
esac

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    echo "Usage: ./launcher.sh [menu|play|update [check|run]|coop [command]|join <invite-code>|stop-local]"
    echo "COOP: ./launcher.sh coop check | host lan|internet|vpn --address IP | add NAME | invite LOGIN | world-code | stop"
    exit 0
fi

if [[ ! -f "$COMPOSE_FILE" ]]; then
    echo "Error: docker-compose.yml not found at: $COMPOSE_FILE"
    exit 1
fi

if [[ ! -f "$CLIENT_EXE" ]]; then
    echo "Error: metin2client.exe not found at: $CLIENT_EXE"
    exit 1
fi

if command -v podman-compose >/dev/null 2>&1; then
    COMPOSE_CMD=(podman-compose)
elif command -v docker >/dev/null 2>&1; then
    COMPOSE_CMD=(docker compose)
else
    echo "Error: Neither podman-compose nor docker was found."
    echo "Install podman-compose on Fedora with: sudo dnf install podman-compose"
    exit 1
fi

if ! command -v wine >/dev/null 2>&1; then
    echo "Error: wine was not found."
    echo "Install wine on Fedora with: sudo dnf install wine"
    exit 1
fi

if [[ ! -f "${DOCKER_DIR}/.env" && -f "${DOCKER_DIR}/.env.example" ]]; then
    cp "${DOCKER_DIR}/.env.example" "${DOCKER_DIR}/.env"
fi

# A normal single-player start listens only on this computer. COOP explicitly
# widens the bind after securing the shipped admin/test accounts.
python3 "$COOP_TOOL" ensure-local || exit $?

echo "Starting Metin2 server containers..."
# Start the game stack only. The optional web panels in this packaged tree
# have incomplete build contexts; including every Compose service makes
# podman-compose fail before the game server can start.
(cd -- "$DOCKER_DIR" && "${COMPOSE_CMD[@]}" up -d mariadb game) || {
    echo "Failed to start server containers."
    exit 1
}

echo "Launching Metin2 client via Wine..."
cd -- "${SCRIPT_DIR}/Klient" || exit 1
wine metin2client.exe
