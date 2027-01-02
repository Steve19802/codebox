#!/bin/bash
set -e

# Hidden workspace paths (--exclude / .codeboxignore, one per line in
# CODEBOX_EXCLUDES) that are still visible: a directory with entries or a
# non-empty file. codebox.sh covers each with an empty read-only mount, but
# under Sysbox the workspace bind mount can end up on top of those mounts.
codebox_exposed_excludes() {
    local rel path
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        path="${CODEBOX_WORKSPACE:-$PWD}/$rel"
        if [ -d "$path" ]; then
            [ -z "$(ls -A -- "$path" 2>/dev/null)" ] || printf '%s\n' "$rel"
        elif [ -s "$path" ]; then
            printf '%s\n' "$rel"
        fi
    done <<< "${CODEBOX_EXCLUDES:-}"
}

codebox_require_hidden_excludes() {
    local exposed
    exposed=$(codebox_exposed_excludes)
    if [ -n "$exposed" ]; then
        echo "🛑 Error: these workspace paths should be hidden but are visible in the container:" >&2
        printf '%s\n' "$exposed" | sed 's/^/   /' >&2
        echo "   Refusing to start." >&2
        exit 1
    fi
}

# History isolation (HISTORY_ISOLATION=workspace): codebox.sh covers the
# shared history stores with this workspace's copies, each marked with
# .codebox-history holding CODEBOX_HISTORY_KEY. A missing or different marker
# means the shared store shows through (a runtime that orders the nested
# mounts differently), so other projects' history would be visible.
codebox_require_private_history() {
    local dir exposed=""
    [ -n "${CODEBOX_HISTORY_KEY:-}" ] || return 0
    while IFS= read -r dir; do
        [ -n "$dir" ] || continue
        if [ "$(cat -- "$dir/.codebox-history" 2>/dev/null)" != "$CODEBOX_HISTORY_KEY" ]; then
            exposed="$exposed$dir"$'\n'
        fi
    done <<< "${CODEBOX_HISTORY_DIRS:-}"
    if [ -n "$exposed" ]; then
        echo "🛑 Error: these paths should hold only this workspace's history but show the shared store:" >&2
        printf '%s' "$exposed" | sed 's/^/   /' >&2
        echo "   Refusing to start. Set HISTORY_ISOLATION=shared to start without history isolation." >&2
        exit 1
    fi
}

# Docker-in-Docker (ENABLE_DOCKER=true under Sysbox): codebox.sh starts the
# container as root so a private Docker daemon can run here, isolated from the
# host daemon. Start it, then re-run this script as the non-root user.
if [ "${CODEBOX_DOCKERD:-}" = "1" ] && [ "$(id -u)" = "0" ]; then
    # Cover hidden paths the runtime left visible, before anything else runs.
    # The user this script drops to has no capabilities, so cannot unmount them.
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        path="${CODEBOX_WORKSPACE:-$PWD}/$rel"
        if [ -d "$path" ]; then
            mount -t tmpfs -o ro,size=4k,mode=0555 codebox-hidden "$path" \
                || echo "⚠️  Warning: could not hide $rel" >&2
        else
            { mount --bind /dev/null "$path" && mount -o remount,bind,ro "$path"; } \
                || echo "⚠️  Warning: could not hide $rel" >&2
        fi
    done < <(codebox_exposed_excludes)
    unset rel path
    codebox_require_hidden_excludes

    dockerd_log=/var/log/codebox-dockerd.log
    dockerd > "$dockerd_log" 2>&1 &
    dockerd_pid=$!
    dockerd_ready=false
    for _ in $(seq 1 150); do
        if ! kill -0 "$dockerd_pid" 2>/dev/null; then
            break
        fi
        if docker info >/dev/null 2>&1; then
            dockerd_ready=true
            break
        fi
        sleep 0.2
    done
    if [ "$dockerd_ready" != true ]; then
        echo "⚠️  Warning: Docker daemon did not start; 'docker' will be unavailable. Last log lines:" >&2
        tail -n 20 "$dockerd_log" >&2 || true
    fi
    user="${CODEBOX_USER:-dev}"
    export HOME="$(getent passwd "$user" | cut -d: -f6)"
    export USER="$user" LOGNAME="$user"
    unset CODEBOX_DOCKERD
    exec setpriv --reuid "$(id -u "$user")" --regid "$(id -g "$user")" --init-groups -- "$0" "$@"
fi

codebox_require_hidden_excludes
codebox_require_private_history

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

# Same for the exchange token used by codebox-put/-get/-ls
if [ -n "${CODEBOX_EXCHANGE_TOKEN:-}" ]; then
    (
        umask 077
        mkdir -p "$HOME/.codebox"
        printf '%s' "$CODEBOX_EXCHANGE_TOKEN" > "$HOME/.codebox/exchange-token"
    ) || echo "⚠️  Warning: could not store the exchange token for codebox-put/-get/-ls" >&2
fi

# And the tools service token used by codebox-tools
if [ -n "${CODEBOX_TOOLS_TOKEN:-}" ]; then
    (
        umask 077
        mkdir -p "$HOME/.codebox"
        printf '%s' "$CODEBOX_TOOLS_TOKEN" > "$HOME/.codebox/tools-token"
    ) || echo "⚠️  Warning: could not store the tools token for codebox-tools" >&2
fi

# Tell the agent about this instance (ephemeral container, what persists, which
# codebox tools apply). Kept in the container's filesystem, never in the
# workspace or a host-mounted config dir.
codebox_env_file="$HOME/.codebox/environment.md"
if command -v codebox-context >/dev/null 2>&1; then
    codebox-context || true
else
    echo "⚠️  Warning: codebox-context not found; the agent will not be told about the codebox environment" >&2
fi

if [ -f "$codebox_env_file" ]; then
    # Merged into any OPENCODE_CONFIG_CONTENT the user set; OpenCode unions
    # "instructions" across config layers.
    user_config="${OPENCODE_CONFIG_CONTENT:-}"
    [ -n "$user_config" ] || user_config='{}'
    if printf '%s' "$user_config" | jq -e 'type == "object"' >/dev/null 2>&1; then
        if merged=$(printf '%s' "$user_config" | jq -c --arg f "$codebox_env_file" \
            '.instructions = ((.instructions // []) | if type == "array" then . else [.] end
                              | if index([$f]) then . else . + [$f] end)'); then
            export OPENCODE_CONFIG_CONTENT="$merged"
        else
            echo "⚠️  Warning: could not add the codebox environment to OPENCODE_CONFIG_CONTENT" >&2
        fi
    else
        echo "⚠️  Warning: OPENCODE_CONFIG_CONTENT is not a valid JSON object; leaving it untouched (the agent will not be told about the codebox environment)" >&2
    fi
    unset user_config merged
fi

# Without a global AGENTS.md, OpenCode falls back to ~/.claude/CLAUDE.md, which is
# the host's when the Claude CLI is enabled. Only in an ephemeral config dir.
if [ "${CODEBOX_OPENCODE_CONFIG:-}" = "ephemeral" ]; then
    opencode_agents="${OPENCODE_CONFIG_DIR:-$HOME/.config/opencode}/AGENTS.md"
    if [ ! -e "$opencode_agents" ]; then
        {
            mkdir -p "$(dirname "$opencode_agents")" \
            && printf '%s\n' "<!-- Created by codebox so OpenCode does not fall back to ~/.claude/CLAUDE.md. Ephemeral: discarded with the container. -->" > "$opencode_agents"
        } 2>/dev/null || echo "⚠️  Warning: could not create $opencode_agents; OpenCode may load ~/.claude/CLAUDE.md" >&2
    fi
    unset opencode_agents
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

# Launch Claude Code when codebox.sh routes it through this script (Docker mode)
# The system prompt survives /compact, so the environment notes go there.
if [ "${CODEBOX_MODE:-opencode}" = "claude" ]; then
    if [ -f "$codebox_env_file" ]; then
        for arg in "$@"; do
            case "$arg" in
                --append-system-prompt|--append-system-prompt=*|--append-system-prompt-file|--append-system-prompt-file=*)
                    exec claude "$@" ;;
            esac
        done
        exec claude --append-system-prompt-file "$codebox_env_file" "$@"
    fi
    exec claude "$@"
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
