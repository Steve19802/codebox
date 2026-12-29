#!/bin/bash
set -e

# OpenCode removes OPENCODE_SERVER_PASSWORD from the shells it starts for the
# agent, so keep a private copy for codebox-send. It lives in the container's
# filesystem (not a host mount) and disappears with the container.
if [ -n "${OPENCODE_SERVER_PASSWORD:-}" ]; then
    (
        umask 077
        mkdir -p "$HOME/.codebox"
        printf '%s' "$OPENCODE_SERVER_PASSWORD" > "$HOME/.codebox/server-password"
    ) || echo "⚠️  Warning: could not store the server password for codebox-send" >&2
fi

# Check if the first argument is bash (for bash mode)
if [ "$1" = "bash" ] || [ "$1" = "/bin/bash" ]; then
    exec "$@"
fi

# Launch Antigravity CLI (agy) when selected by codebox.sh
if [ "${CODEBOX_MODE:-opencode}" = "agy" ] && command -v agy >/dev/null 2>&1; then
    echo "---------------------------------------------------------------"
    echo "⏳ Initializing Antigravity CLI (agy), please wait..."
    echo "---------------------------------------------------------------"
    echo ""
    exec agy "$@"
fi

# Show loading message for OpenCode mode
echo "---------------------------------------------------------------"
echo "⏳ Initializing OpenCode, please wait..."
echo "---------------------------------------------------------------"
echo ""

# Exposed mode (codebox --expose): run an OpenCode server from the workspace
# folder, reachable by other containers on the network, and attach the TUI to
# it. Sessions created remotely without a location default to the server's
# working directory, so they land in this workspace.
if [ -n "${CODEBOX_SERVE_PORT:-}" ]; then
    if [ -z "${OPENCODE_SERVER_PASSWORD:-}" ]; then
        echo "🛑 Error: exposed mode requires OPENCODE_SERVER_PASSWORD" >&2
        exit 1
    fi
    export OPENCODE_PASSWORD="${OPENCODE_PASSWORD:-$OPENCODE_SERVER_PASSWORD}"
    serve_log="$HOME/.local/state/opencode/codebox-serve.log"
    opencode serve --hostname 0.0.0.0 --port "$CODEBOX_SERVE_PORT" > "$serve_log" 2>&1 &
    serve_pid=$!
    serve_ready=false
    for _ in $(seq 1 150); do
        if ! kill -0 "$serve_pid" 2>/dev/null; then
            echo "🛑 Error: OpenCode server exited during startup; see $serve_log" >&2
            tail -n 20 "$serve_log" >&2 || true
            exit 1
        fi
        # Any HTTP status (401 included) means the server is listening
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 1 "http://127.0.0.1:${CODEBOX_SERVE_PORT}/" || true)
        if [ -n "$code" ] && [ "$code" != "000" ]; then
            serve_ready=true
            break
        fi
        sleep 0.2
    done
    if [ "$serve_ready" != true ]; then
        echo "🛑 Error: OpenCode server did not start listening within 30s; see $serve_log" >&2
        exit 1
    fi
    exec opencode --server "http://127.0.0.1:${CODEBOX_SERVE_PORT}" "$@"
fi

# Execute opencode with all arguments
exec opencode "$@"
