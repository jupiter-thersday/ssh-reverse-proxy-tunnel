#!/usr/bin/env bash
# Keepalive + auto-reconnect SSH reverse proxy tunnel daemon.
#
# Configuration via environment variables:
#   TUNNEL_REMOTE_HOST        SSH host alias or user@ip (required)
#   TUNNEL_REMOTE_PORT        Remote loopback port to bind (default: 17890)
#   TUNNEL_MODE               "local-tun" (default) or "host-port"
#   TUNNEL_LOCAL_PROXY_PORT   Local asyncio proxy port for local-tun mode (default: 17891)
#   TUNNEL_HOST_PROXY_HOST    Override proxy host in host-port mode (default: dynamic default gateway)
#   TUNNEL_HOST_PROXY_PORT    Host proxy port in host-port mode (default: 7897)
#   TUNNEL_RECONNECT_DELAY    Seconds between reconnect attempts (default: 5)
#   TUNNEL_PROXY_SCRIPT       Path to local-tun-proxy.py (default: sibling script)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REMOTE_HOST="${TUNNEL_REMOTE_HOST:?Set TUNNEL_REMOTE_HOST to your SSH host alias or user@host}"
REMOTE_PORT="${TUNNEL_REMOTE_PORT:-17890}"
TUNNEL_MODE="${TUNNEL_MODE:-local-tun}"
LOCAL_PROXY_PORT="${TUNNEL_LOCAL_PROXY_PORT:-17891}"
HOST_PROXY_PORT="${TUNNEL_HOST_PROXY_PORT:-7897}"
RECONNECT_DELAY="${TUNNEL_RECONNECT_DELAY:-5}"
PROXY_SCRIPT="${TUNNEL_PROXY_SCRIPT:-${SCRIPT_DIR}/local-tun-proxy.py}"

SAFE_NAME="$(printf '%s' "${REMOTE_HOST}" | tr -c 'A-Za-z0-9._-' '_')"
STATE_DIR="${HOME}/.local/state/ssh-reverse-tunnel-${SAFE_NAME}"
PID_FILE="${STATE_DIR}/tunnel.pid"
LOG_FILE="${STATE_DIR}/tunnel.log"

mkdir -p "${STATE_DIR}"

log_msg() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

resolve_target() {
    if [[ "${TUNNEL_MODE}" == "local-tun" ]]; then
        echo "127.0.0.1:${LOCAL_PROXY_PORT}"
        return
    fi
    local host="${TUNNEL_HOST_PROXY_HOST:-}"
    if [[ -z "${host}" ]]; then
        host="$(ip route show default 2>/dev/null | awk '{print $3; exit}')"
        host="${host:-127.0.0.1}"
    fi
    echo "${host}:${HOST_PROXY_PORT}"
}

is_running() {
    [[ -f "${PID_FILE}" ]] || return 1
    local pid
    pid="$(cat "${PID_FILE}" 2>/dev/null || true)"
    [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null
}

run_loop() {
    local proxy_pid=""
    local ssh_pid=""

    ensure_local_proxy() {
        [[ "${TUNNEL_MODE}" == "local-tun" ]] || return 0
        if [[ -n "${proxy_pid}" ]] && kill -0 "${proxy_pid}" 2>/dev/null; then
            return 0
        fi
        log_msg "Starting local TUN forward proxy on 127.0.0.1:${LOCAL_PROXY_PORT}"
        TUNNEL_LOCAL_PROXY_PORT="${LOCAL_PROXY_PORT}" python3 "${PROXY_SCRIPT}" &
        proxy_pid=$!
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            if (echo > "/dev/tcp/127.0.0.1/${LOCAL_PROXY_PORT}") >/dev/null 2>&1; then
                return 0
            fi
            sleep 0.2
        done
        log_msg "WARN: Local proxy did not become ready on 127.0.0.1:${LOCAL_PROXY_PORT}"
    }

    cleanup() {
        log_msg "Received stop signal, shutting down tunnel..."
        if [[ -n "${ssh_pid}" ]] && kill -0 "${ssh_pid}" 2>/dev/null; then
            kill "${ssh_pid}" 2>/dev/null || true
            wait "${ssh_pid}" 2>/dev/null || true
        fi
        if [[ -n "${proxy_pid}" ]] && kill -0 "${proxy_pid}" 2>/dev/null; then
            kill "${proxy_pid}" 2>/dev/null || true
            wait "${proxy_pid}" 2>/dev/null || true
        fi
        rm -f "${PID_FILE}"
        exit 0
    }
    trap cleanup INT TERM

    while true; do
        ensure_local_proxy

        local target target_host target_port
        target="$(resolve_target)"
        target_host="${target%:*}"
        target_port="${target##*:}"

        if ! (echo > "/dev/tcp/${target_host}/${target_port}") >/dev/null 2>&1; then
            log_msg "WARN: Proxy target ${target} unreachable, retrying in ${RECONNECT_DELAY}s..."
            sleep "${RECONNECT_DELAY}" &
            wait $! || true
            continue
        fi

        log_msg "Starting reverse tunnel (${TUNNEL_MODE}): ${REMOTE_HOST}:127.0.0.1:${REMOTE_PORT} -> ${target}"
        ssh -N \
            -o BatchMode=yes \
            -o ServerAliveInterval=15 \
            -o ServerAliveCountMax=3 \
            -o ExitOnForwardFailure=yes \
            -o ConnectTimeout=10 \
            -o StrictHostKeyChecking=accept-new \
            -R "127.0.0.1:${REMOTE_PORT}:${target}" \
            "${REMOTE_HOST}" &
        ssh_pid=$!
        local rc=0
        wait "${ssh_pid}" || rc=$?
        ssh_pid=""
        log_msg "Tunnel exited (code=${rc}), reconnecting in ${RECONNECT_DELAY}s..."
        sleep "${RECONNECT_DELAY}" &
        wait $! || true
    done
}

cmd_start() {
    if is_running; then
        echo "Tunnel (${REMOTE_HOST}) is already running (PID $(cat "${PID_FILE}"))."
        return 0
    fi
    rm -f "${PID_FILE}"
    setsid "$0" _daemon </dev/null >>"${LOG_FILE}" 2>&1 &
    local pid=$!
    echo "${pid}" > "${PID_FILE}"
    sleep 2
    if is_running; then
        echo "Tunnel (${REMOTE_HOST}) started (PID ${pid})."
        echo "Log: ${LOG_FILE}"
    else
        echo "Failed to start tunnel (${REMOTE_HOST}). Recent logs:"
        tail -n 20 "${LOG_FILE}" 2>/dev/null || true
        return 1
    fi
}

cmd_stop() {
    if ! is_running; then
        rm -f "${PID_FILE}"
        echo "Tunnel (${REMOTE_HOST}) is not running."
        return 0
    fi
    local pid
    pid="$(cat "${PID_FILE}")"
    kill "${pid}" 2>/dev/null || true
    for _ in 1 2 3 4 5; do
        kill -0 "${pid}" 2>/dev/null || break
        sleep 0.5
    done
    if kill -0 "${pid}" 2>/dev/null; then
        kill -9 "${pid}" 2>/dev/null || true
    fi
    rm -f "${PID_FILE}"
    echo "Tunnel (${REMOTE_HOST}) stopped."
}

cmd_status() {
    local target target_host target_port
    target="$(resolve_target)"
    target_host="${target%:*}"
    target_port="${target##*:}"

    echo "Mode               : ${TUNNEL_MODE}"
    echo "Local proxy target : ${target}"
    if (echo > "/dev/tcp/${target_host}/${target_port}") >/dev/null 2>&1; then
        echo "Local proxy status : REACHABLE"
    else
        echo "Local proxy status : UNREACHABLE"
    fi

    if is_running; then
        echo "Daemon status      : RUNNING (PID $(cat "${PID_FILE}"))"
    else
        echo "Daemon status      : STOPPED"
    fi

    if ssh -o BatchMode=yes -o ConnectTimeout=5 "${REMOTE_HOST}" "(echo > /dev/tcp/127.0.0.1/${REMOTE_PORT}) >/dev/null 2>&1" 2>/dev/null; then
        echo "Remote port ${REMOTE_PORT}  : LISTENING on ${REMOTE_HOST}"
    else
        echo "Remote port ${REMOTE_PORT}  : NOT LISTENING on ${REMOTE_HOST}"
    fi
}

case "${1:-status}" in
    start)   cmd_start ;;
    stop)    cmd_stop ;;
    restart) cmd_stop; cmd_start ;;
    status)  cmd_status ;;
    run)     run_loop ;;
    _daemon) run_loop ;;
    logs)    tail -n 50 -f "${LOG_FILE}" ;;
    *)
        echo "Usage: $(basename "$0") {start|stop|restart|status|run|logs}"
        exit 1
        ;;
esac
