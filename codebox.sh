#!/usr/bin/env bash
set -Eeuo pipefail

# Always surface a useful error message on unexpected failures
trap 'exit_error "🛑 Error: unexpected failure at line $LINENO while running: $BASH_COMMAND"' ERR

# Helper function to print error and exit
exit_error() {
    local message="$1"
    echo "--------------------------------------------------------------------------------" >&2
    echo "$message" >&2
    echo "--------------------------------------------------------------------------------" >&2
    exit 1
}

# Docker cleanup helper to control storage growth
run_docker_prune() {
    local prune_max_age="$1"

    echo "---------------------------------------------------------------"
    echo "🧹 Pruning unused Docker cache and dangling images..."
    echo "   Cache max age: ${prune_max_age}"
    echo "---------------------------------------------------------------"

    if ! docker image prune -f --filter "dangling=true" >/dev/null; then
        echo "⚠️  Warning: docker image prune failed; continuing"
    fi

    if ! docker builder prune -f --filter "until=${prune_max_age}" >/dev/null; then
        echo "⚠️  Warning: docker builder prune failed; continuing"
    fi

    echo "✅ Docker prune complete"
    echo ""
}

# Read a key from .env (returns empty if missing). A trailing CR and one pair
# of matching surrounding quotes are removed.
read_env_value() {
    local key="$1"
    local env_file="$OPENCODE_DOCKER_DIR/.env"
    local value
    [ -f "$env_file" ] || return 0
    value=$(grep -m1 "^${key}=" "$env_file" 2>/dev/null | cut -d= -f2- || true)
    value="${value%$'\r'}"
    if [ ${#value} -ge 2 ]; then
        case "$value" in
            \"*\"|\'*\') value="${value:1:${#value}-2}" ;;
        esac
    fi
    printf '%s\n' "$value"
}

# Revision of the scripts baked into the image (must match the Dockerfile's
# CODEBOX_IMAGE_REV); a mismatch triggers a rebuild so changes are picked up.
CODEBOX_IMAGE_REV=18

# Lowercase a name and reduce it to a network alias: [a-z0-9-], no leading,
# trailing or repeated dashes, at most 63 characters.
sanitize_alias() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' \
        | sed -E 's/-+/-/g; s/^-+//' | cut -c1-63 | sed -E 's/-+$//'
}

# Print the full IDs of agent containers (running or created) on network $1
list_agent_ids() {
    docker ps -a -q --no-trunc \
        --filter label=codebox.role=agent --filter "label=codebox.network=$1" \
        --filter status=running --filter status=created 2>/dev/null || true
}

# Print the aliases of agent containers (running or created) on network $1
list_agent_aliases() {
    docker ps -a \
        --filter label=codebox.role=agent --filter "label=codebox.network=$1" \
        --filter status=running --filter status=created \
        --format '{{.Label "codebox.alias"}}' 2>/dev/null || true
}

# Print the first free alias on network $1 for base alias $2: the base, then
# base-2, base-3, ... An alias is taken when an agent on the network uses it,
# a container named codebox-<alias> exists, or (with a tokens directory in $3)
# a token file for it exists.
resolve_free_alias() {
    local net="$1" base="$2" tokens_dir="${3:-}" n=1 candidate suffix taken
    taken=$(list_agent_aliases "$net")
    while [ "$n" -le 999 ]; do
        candidate="$base"
        if [ "$n" -gt 1 ]; then
            suffix="-$n"
            candidate="${base:0:$((63 - ${#suffix}))}"
            candidate="${candidate%-}$suffix"
        fi
        if ! grep -qxF "$candidate" <<< "$taken" \
            && { [ -z "$tokens_dir" ] || [ ! -e "$tokens_dir/$candidate" ]; } \
            && ! docker container inspect "codebox-$candidate" >/dev/null 2>&1; then
            printf '%s\n' "$candidate"
            return 0
        fi
        n=$((n + 1))
    done
    exit_error "🛑 Error: could not find a free network alias for '$base' on '$net'; pass one with --alias NAME"
}

# Remove token files whose alias has no agent container on network $1. Files
# younger than a minute are kept: a concurrent launch writes its token just
# before creating its container.
cleanup_stale_tokens() {
    local net="$1" tokens_dir="$2" live file
    live=$(list_agent_aliases "$net")
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        grep -qxF "$(basename "$file")" <<< "$live" || rm -f "$file"
    done < <(find "$tokens_dir" -maxdepth 1 -type f -mmin +1 2>/dev/null || true)
}

# Write token $2 to file $1 (mode 600); fails if the file already exists
write_exchange_token() {
    ( umask 077 && set -C && printf '%s' "$2" > "$1" ) 2>/dev/null && chmod 600 "$1"
}

# Remove container $1 and wait until its name is free again
_remove_container_wait() {
    local _
    docker rm -f "$1" >/dev/null 2>&1 || true
    for _ in $(seq 1 50); do
        docker container inspect "$1" >/dev/null 2>&1 || return 0
        sleep 0.2
    done
    return 1
}

# Settings of the exchange started by ensure_exchange (set by main)
EXCHANGE_IMAGE=""
EXCHANGE_PORT_VALUE=""
EXCHANGE_RETENTION_VALUE=""
EXCHANGE_MAX_FILE_SIZE_VALUE=""
EXCHANGE_HOST_DIR=""

# Make sure the exchange container for network $1 runs and answers /health.
# A running exchange built from another image revision is replaced when no
# agent other than container $2 is on the network. Returns non-zero (after a
# warning) when the exchange cannot be used.
ensure_exchange() {
    local net="$1" self_id="${2:-}"
    local name="codebox-exchange-$net" info state="" rev others _
    info=$(docker container inspect --format '{{.State.Status}}|{{index .Config.Labels "codebox.image_rev"}}' "$name" 2>/dev/null || true)
    if [ -n "$info" ]; then
        state="${info%%|*}"
        rev="${info#*|}"
        if [ "$state" != "running" ]; then
            _remove_container_wait "$name" || true
            state=""
        elif [ "$rev" != "$CODEBOX_IMAGE_REV" ]; then
            others=$(list_agent_ids "$net" | grep -vxF "${self_id:-<none>}" || true)
            if [ -z "$others" ]; then
                echo "🔄 Restarting exchange '$name' (image rev ${rev:-none} → $CODEBOX_IMAGE_REV)"
                docker stop "$name" >/dev/null 2>&1 || true
                _remove_container_wait "$name" || true
                state=""
            else
                echo "⚠️  Warning: exchange '$name' runs image rev ${rev:-none} (current: $CODEBOX_IMAGE_REV) and is still"
                echo "    used by other instances; reusing it. It is replaced once they have all exited."
            fi
        fi
    fi

    if [ -z "$state" ]; then
        if ! EXCHANGE_PORT="$EXCHANGE_PORT_VALUE" \
            EXCHANGE_RETENTION="$EXCHANGE_RETENTION_VALUE" \
            EXCHANGE_MAX_FILE_SIZE="$EXCHANGE_MAX_FILE_SIZE_VALUE" \
            docker run -d --rm \
                --name "$name" \
                --network "$net" \
                --network-alias codebox-exchange \
                --label codebox.role=exchange \
                --label "codebox.network=$net" \
                --label "codebox.image_rev=$CODEBOX_IMAGE_REV" \
                --user "$(id -u):$(id -g)" \
                --cap-drop ALL \
                --security-opt no-new-privileges \
                --read-only \
                --tmpfs /tmp \
                -v "$EXCHANGE_HOST_DIR/data:/data" \
                -v "$EXCHANGE_HOST_DIR/tokens:/tokens:ro" \
                -v "$EXCHANGE_HOST_DIR/audit:/audit" \
                -e EXCHANGE_PORT \
                -e EXCHANGE_RETENTION \
                -e EXCHANGE_MAX_FILE_SIZE \
                --entrypoint python3 \
                "$EXCHANGE_IMAGE" /usr/local/lib/codebox/exchange.py >/dev/null; then
            # A concurrent launch may have started it first
            if [ "$(docker container inspect --format '{{.State.Status}}' "$name" 2>/dev/null || true)" != "running" ]; then
                echo "⚠️  Warning: could not start the exchange '$name'; continuing without file sharing"
                return 1
            fi
        fi
    fi

    for _ in $(seq 1 30); do
        if docker exec "$name" python3 -c "import urllib.request,sys; urllib.request.urlopen('http://127.0.0.1:${EXCHANGE_PORT_VALUE}/health', timeout=1)" >/dev/null 2>&1; then
            return 0
        fi
        [ "$(docker container inspect --format '{{.State.Status}}' "$name" 2>/dev/null || true)" = "running" ] || break
        sleep 0.5
    done
    echo "⚠️  Warning: the exchange '$name' is not healthy; continuing without file sharing. Last log lines:"
    docker logs --tail 20 "$name" 2>&1 || true
    return 1
}

# State for launch_exit_cleanup (set by main once the tokens are written)
CLEANUP_NETWORK=""
CLEANUP_TOKEN_FILE=""
CLEANUP_TOOLS_TOKEN_FILE=""
CLEANUP_TOOLS_SERVICE=false
CLEANUP_CONTAINER_ID=""

# EXIT trap: remove this instance's tokens and a container that was created
# but never started; stop the exchange when no agent remains on the network,
# and the tools service when no agent uses it, starting either again if an
# agent appeared meanwhile.
launch_exit_cleanup() {
    trap - ERR
    set +e
    [ -n "$CLEANUP_TOKEN_FILE" ] && rm -f "$CLEANUP_TOKEN_FILE"
    [ -n "$CLEANUP_TOOLS_TOKEN_FILE" ] && rm -f "$CLEANUP_TOOLS_TOKEN_FILE"
    if [ -n "$CLEANUP_CONTAINER_ID" ] \
        && [ "$(docker container inspect --format '{{.State.Status}}' "$CLEANUP_CONTAINER_ID" 2>/dev/null)" = "created" ]; then
        docker rm -f "$CLEANUP_CONTAINER_ID" >/dev/null 2>&1
    fi
    local name
    if [ -n "$CLEANUP_NETWORK" ]; then
        name="codebox-exchange-$CLEANUP_NETWORK"
        if [ -z "$(list_agent_ids "$CLEANUP_NETWORK")" ] \
            && docker container inspect "$name" >/dev/null 2>&1; then
            docker stop "$name" >/dev/null 2>&1
            if [ -n "$(list_agent_ids "$CLEANUP_NETWORK")" ]; then
                _remove_container_wait "$name"
                ensure_exchange "$CLEANUP_NETWORK" >/dev/null 2>&1
            fi
        fi
    fi
    if [ "$CLEANUP_TOOLS_SERVICE" = true ]; then
        name="$TOOLS_SERVICE_NAME"
        if [ -z "$(list_tools_agent_ids)" ] \
            && docker container inspect "$name" >/dev/null 2>&1; then
            docker stop -t 15 "$name" >/dev/null 2>&1
            if [ -n "$(list_tools_agent_ids)" ]; then
                _remove_container_wait "$name"
                ensure_tools_service >/dev/null 2>&1
            fi
        fi
    fi
    return 0
}

# Print the audit files to read: the one of network $1, or all of them
_exchange_audit_files() {
    local root="$1" net="$2" file
    if [ -n "$net" ]; then
        [ -f "$root/$net/audit/audit.jsonl" ] && printf '%s\n' "$root/$net/audit/audit.jsonl"
        return 0
    fi
    for file in "$root"/*/audit/audit.jsonl; do
        [ -f "$file" ] && printf '%s\n' "$file"
    done
    return 0
}

# Escape a string for use in a grep -E pattern
_ere_escape() {
    printf '%s' "$1" | sed -e 's/[][\.*^$?+(){}|/]/\\&/g'
}

# codebox exchange status|stop [NET]|audit [...]
exchange_command() {
    local root="$HOME/.local/share/codebox/exchange"
    local sub="${1:-}"
    [ $# -gt 0 ] && shift
    case "$sub" in
        status)
            local exchanges agents nets net line
            exchanges=$(docker ps -a --filter label=codebox.role=exchange \
                --format '{{.Label "codebox.network"}}\t{{.Names}}\t{{.Status}}\t{{.Label "codebox.image_rev"}}' 2>/dev/null || true)
            agents=$(docker ps -a --filter label=codebox.role=agent \
                --filter status=running --filter status=created \
                --format '{{.Label "codebox.network"}}\t{{.Label "codebox.alias"}}\t{{.Names}}\t{{.Status}}' 2>/dev/null || true)
            nets=$( { cut -f1 <<< "$exchanges"; cut -f1 <<< "$agents"; } | grep -v '^$' | sort -u || true)
            if [ -z "$nets" ]; then
                echo "No exchange or codebox instance on any network."
                return 0
            fi
            while IFS= read -r net; do
                echo "Network: $net"
                line=$(awk -F'\t' -v n="$net" '$1==n' <<< "$exchanges" | head -n1)
                if [ -n "$line" ]; then
                    echo "  Exchange: $(cut -f2 <<< "$line") ($(cut -f3 <<< "$line"), image rev $(cut -f4 <<< "$line"))"
                else
                    echo "  Exchange: not running"
                fi
                echo "  Data:     $root/$net"
                line=$(awk -F'\t' -v n="$net" '$1==n { printf "    %-24s %-28s %s\n", $2, $3, $4 }' <<< "$agents")
                if [ -n "$line" ]; then
                    echo "  Instances (alias, container, status):"
                    printf '%s\n' "$line"
                else
                    echo "  Instances: none"
                fi
            done <<< "$nets"
            ;;
        stop)
            local names name net
            if [ $# -gt 0 ]; then
                names="codebox-exchange-$1"
                docker container inspect "$names" >/dev/null 2>&1 \
                    || exit_error "🛑 Error: no exchange is running for network '$1'"
            else
                names=$(docker ps -a --filter label=codebox.role=exchange --format '{{.Names}}' 2>/dev/null || true)
            fi
            if [ -z "$names" ]; then
                echo "No exchange is running."
                return 0
            fi
            while IFS= read -r name; do
                net="${name#codebox-exchange-}"
                if [ -n "$(list_agent_ids "$net")" ]; then
                    echo "⚠️  Warning: instances on '$net' are still running; they lose file sharing until the next codebox launch there"
                fi
                docker stop "$name" >/dev/null 2>&1 || docker rm -f "$name" >/dev/null 2>&1 || true
                echo "🛑 Stopped $name"
            done <<< "$names"
            ;;
        audit)
            local net="" alias="" name="" json=false files
            while [ $# -gt 0 ]; do
                case "$1" in
                    --net) [ $# -ge 2 ] || exit_error "🛑 Error: --net requires a network name"; net="$2"; shift 2 ;;
                    --alias) [ $# -ge 2 ] || exit_error "🛑 Error: --alias requires an alias"; alias="$2"; shift 2 ;;
                    --name) [ $# -ge 2 ] || exit_error "🛑 Error: --name requires a text"; name="$2"; shift 2 ;;
                    --json) json=true; shift ;;
                    *) exit_error "🛑 Error: unknown option for 'codebox exchange audit': $1" ;;
                esac
            done
            files=$(_exchange_audit_files "$root" "$net")
            if [ -z "$files" ]; then
                echo "No audit log found${net:+ for network '$net'} under $root"
                return 0
            fi
            if command -v jq >/dev/null 2>&1; then
                local filter='select(($alias == "" or .alias == $alias) and ($name == "" or ((.name // "") | contains($name))))'
                local file
                if [ "$json" = true ]; then
                    while IFS= read -r file; do
                        jq -c --arg alias "$alias" --arg name "$name" "$filter" "$file"
                    done <<< "$files"
                else
                    {
                        printf 'NETWORK\tTIME\tALIAS\tACTION\tSTATUS\tNAME\tVERSION\tSIZE\tREMOTE\n'
                        while IFS= read -r file; do
                            jq -r --arg alias "$alias" --arg name "$name" \
                                --arg net "$(basename "$(dirname "$(dirname "$file")")")" \
                                "$filter"' | [$net, .time, (.alias // "-"), .action, ((.status // "-") | tostring), (.name // "-"), ((.version // "-") | tostring), ((.size // "-") | tostring), (.remote // "-")] | @tsv' "$file"
                        done <<< "$files"
                    } | if command -v column >/dev/null 2>&1; then column -t -s $'\t'; else cat; fi
                fi
            else
                local alias_re="" name_re="" file
                [ -n "$alias" ] && alias_re="\"alias\": ?\"$(_ere_escape "$alias")\""
                [ -n "$name" ] && name_re="\"name\": ?\"[^\"]*$(_ere_escape "$name")"
                while IFS= read -r file; do
                    grep -E -- "${alias_re:-.}" "$file" | grep -E -- "${name_re:-.}" || true
                done <<< "$files"
            fi
            ;;
        ""|-h|--help|help)
            echo "Usage: codebox exchange status                 Show exchanges and instance aliases per network"
            echo "       codebox exchange stop [NET]             Stop all exchanges, or the one of network NET"
            echo "       codebox exchange audit [--net NET] [--alias A] [--name TEXT] [--json]"
            echo "                                               Show the audit log (all networks by default)"
            ;;
        *)
            exit_error "🛑 Error: unknown exchange command '$sub' (expected status, stop or audit)"
            ;;
    esac
}

# Shared tools store: one directory per Ubuntu release and architecture of
# the image, since installed packages and binaries only run there
TOOLS_ROOT="$HOME/.local/share/codebox/tools"
TOOLS_CONTAINER_DIR="/opt/codebox/tools"
TOOLS_STORE_DIR=""

# Set TOOLS_STORE_DIR to the store of image $1 ($TOOLS_ROOT/<codename>-<arch>).
# The platform is read from the image once per image ID and cached. Returns
# non-zero when the image does not exist or cannot be inspected.
resolve_tools_store() {
    local image="$1" image_id platform cache="$HOME/.cache/codebox/tools-platforms"
    TOOLS_STORE_DIR=""
    image_id=$(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null) || return 1
    [ -n "$image_id" ] || return 1
    platform=$(awk -v id="$image_id" '$1==id {print $2; exit}' "$cache" 2>/dev/null || true)
    if ! [[ "$platform" =~ ^[a-z0-9]+-[a-z0-9]+$ ]]; then
        platform=$(docker run --rm --network none --user "$(id -u):$(id -g)" \
            --cap-drop ALL --security-opt no-new-privileges --entrypoint sh "$image" \
            -c '. /etc/os-release; echo "$VERSION_CODENAME-$(dpkg --print-architecture)"' 2>/dev/null) || return 1
        [[ "$platform" =~ ^[a-z0-9]+-[a-z0-9]+$ ]] || return 1
        if mkdir -p "$(dirname "$cache")" 2>/dev/null; then
            { tail -n 19 "$cache" 2>/dev/null || true; printf '%s %s\n' "$image_id" "$platform"; } > "$cache.tmp.$$" \
                && mv -f "$cache.tmp.$$" "$cache" || rm -f "$cache.tmp.$$"
        fi
    fi
    TOOLS_STORE_DIR="$TOOLS_ROOT/$platform"
}

# Tools service: a container that installs catalog tools into the store on
# behalf of agents, which reach it through a UNIX socket in a shared directory
# (no shared network, so unrelated instances cannot reach each other). Agents
# using it carry the label codebox.tools_key=<key>, and their token is in
# tokens/<key>.json.
TOOLS_SERVICE_NAME="codebox-tools"
TOOLS_SERVICE_DIR="$TOOLS_ROOT/service"
TOOLS_SOCKET_CONTAINER_DIR="/run/codebox-tools"
TOOLS_SOCKET_CONTAINER_PATH="$TOOLS_SOCKET_CONTAINER_DIR/tools.sock"
# Settings of the service started by ensure_tools_service (set by main)
TOOLS_SERVICE_IMAGE=""
TOOLS_SERVICE_STORE=""
TOOLS_SERVICE_BUILTIN=""
TOOLS_SERVICE_MAX_SIZE=""
# Recipes proposed by agents, queued by the service for review on the host
TOOLS_PROPOSALS_DIR="$TOOLS_SERVICE_DIR/proposals"
TOOLS_PROPOSAL_ID_RE='^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{6}$'
TOOLS_NAME_RE='^[a-z0-9][a-z0-9._-]{0,63}$'

# Print size $1 (<number>[K|M|G|T], binary units, a plain number is bytes) in
# bytes; fails when it is not a valid size
_size_to_bytes() {
    local mult=1 n bytes
    [[ "$1" =~ ^([1-9][0-9]{0,17})([KMGT]?)$ ]] || return 1
    n="${BASH_REMATCH[1]}"
    case "${BASH_REMATCH[2]}" in
        K) mult=1024 ;;
        M) mult=$((1024 * 1024)) ;;
        G) mult=$((1024 * 1024 * 1024)) ;;
        T) mult=$((1024 * 1024 * 1024 * 1024)) ;;
    esac
    bytes=$((n * mult))
    if [ "$bytes" -le 0 ] || [ $((bytes / mult)) -ne "$n" ]; then
        return 1
    fi
    printf '%s\n' "$bytes"
}

# Print byte count $1 in a short human form (e.g. 1.5G)
_human_size() {
    awk -v b="$1" 'BEGIN {
        split("B K M G T P", u, " "); i = 1
        while (b >= 1024 && i < 6) { b /= 1024; i++ }
        if (i == 1) printf "%dB\n", b
        else if (b == int(b)) printf "%d%s\n", b, u[i]
        else printf "%.1f%s\n", b, u[i]
    }'
}

# Print quota $1 (bytes, empty = unlimited) for messages
_tools_quota_label() {
    if [ -n "$1" ]; then _human_size "$1"; else echo "unlimited"; fi
}

# Set TOOLS_MAX_SIZE_VALUE (as written) and TOOLS_MAX_SIZE_BYTES (empty =
# unlimited) from TOOLS_MAX_SIZE. Priority: 1. shell environment, 2. .env
resolve_tools_max_size() {
    TOOLS_MAX_SIZE_VALUE="${TOOLS_MAX_SIZE:-}"
    [ -n "$TOOLS_MAX_SIZE_VALUE" ] || TOOLS_MAX_SIZE_VALUE=$(read_env_value TOOLS_MAX_SIZE)
    TOOLS_MAX_SIZE_BYTES=""
    if [ -n "$TOOLS_MAX_SIZE_VALUE" ]; then
        TOOLS_MAX_SIZE_BYTES=$(_size_to_bytes "$TOOLS_MAX_SIZE_VALUE") \
            || exit_error "🛑 Error: TOOLS_MAX_SIZE must be empty or <number>[K|M|G|T], e.g. 50G (got: $TOOLS_MAX_SIZE_VALUE)"
    fi
}

# Print the disk usage of directory $1 in bytes (empty when unknown)
_dir_size_bytes() {
    local out
    out=$(du -sb "$1" 2>/dev/null | awk 'NR==1 && $1 ~ /^[0-9]+$/ {print $1}') || true
    if [ -z "$out" ]; then
        # du without -b (macOS)
        out=$(du -sk "$1" 2>/dev/null | awk 'NR==1 && $1 ~ /^[0-9]+$/ {print $1 * 1024}') || true
    fi
    [ -z "$out" ] || printf '%s\n' "$out"
}

# Print the full IDs of agent containers (running or created) using the service
list_tools_agent_ids() {
    docker ps -a -q --no-trunc --filter label=codebox.tools_key \
        --filter status=running --filter status=created 2>/dev/null || true
}

# Remove token files (and leftover temporary files) whose key has no agent
# container. Files younger than a minute are kept: a concurrent launch writes
# its token just before creating its container.
cleanup_stale_tools_tokens() {
    local tokens_dir="$1" live file key
    live=$(docker ps -a --filter label=codebox.tools_key \
        --filter status=running --filter status=created \
        --format '{{.Label "codebox.tools_key"}}' 2>/dev/null || true)
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        key=$(basename "$file")
        key="${key%.json}"
        grep -qxF "$key" <<< "$live" || rm -f "$file"
    done < <(find "$tokens_dir" -maxdepth 1 -type f -mmin +1 2>/dev/null || true)
}

# Print $1 as a JSON string (quotes, backslashes and control characters escaped)
_json_string() {
    local s="$1" bs='\' q='"' i c hex
    s="${s//"$bs"/"$bs$bs"}"
    s="${s//"$q"/"$bs$q"}"
    s="${s//$'\n'/"${bs}n"}"
    s="${s//$'\t'/"${bs}t"}"
    s="${s//$'\r'/"${bs}r"}"
    for i in $(seq 1 31); do
        printf -v hex '%02x' "$i"
        printf -v c "\\x$hex"
        [[ "$s" == *"$c"* ]] && s="${s//"$c"/"${bs}u00$hex"}"
    done
    printf '"%s"' "$s"
}

# Write the token file $1 (mode 600, atomically) for token $2, instance name
# $3 and container workspace $4. Fails if the file already exists.
write_tools_token() {
    local file="$1" tmp
    tmp="$(dirname "$file")/.tmp.$(basename "$file").$$"
    [ ! -e "$file" ] || return 1
    ( umask 077 && set -C \
        && printf '{"token": %s, "instance": %s, "workspace": %s}\n' \
            "$(_json_string "$2")" "$(_json_string "$3")" "$(_json_string "$4")" > "$tmp" ) 2>/dev/null \
        && chmod 600 "$tmp" && mv -f "$tmp" "$file" && return 0
    rm -f "$tmp"
    return 1
}

# True when the tools service answers on its socket
_tools_service_ready() {
    [ -S "$TOOLS_SERVICE_DIR/run/tools.sock" ] \
        && docker exec "$TOOLS_SERVICE_NAME" python3 -c "import socket; s = socket.socket(socket.AF_UNIX); s.settimeout(1); s.connect('$TOOLS_SOCKET_CONTAINER_PATH')" >/dev/null 2>&1
}

# Make sure the tools service runs for store $TOOLS_SERVICE_STORE and answers
# on its socket. A running service built from another image revision, or
# writing to another store, is replaced when no agent other than container $1
# uses it. Returns non-zero (after a warning) when this instance cannot use it.
ensure_tools_service() {
    local self_id="${1:-}" name="$TOOLS_SERVICE_NAME" info state="" rev="" store="" max="" others _
    info=$(docker container inspect --format '{{.State.Status}}|{{index .Config.Labels "codebox.image_rev"}}|{{index .Config.Labels "codebox.tools_store"}}|{{index .Config.Labels "codebox.tools_max_size"}}' "$name" 2>/dev/null || true)
    if [ -n "$info" ]; then
        IFS='|' read -r state rev store max <<< "$info"
        [ "$max" != "<no value>" ] || max=""
        if [ "$state" != "running" ]; then
            _remove_container_wait "$name" || true
            state=""
        elif [ "$rev" != "$CODEBOX_IMAGE_REV" ] || [ "$store" != "$TOOLS_SERVICE_STORE" ] \
            || [ "$max" != "$TOOLS_SERVICE_MAX_SIZE" ]; then
            others=$(list_tools_agent_ids | grep -vxF "${self_id:-<none>}" || true)
            if [ -z "$others" ]; then
                local why=()
                [ "$rev" = "$CODEBOX_IMAGE_REV" ] || why+=("image rev ${rev:-none} → $CODEBOX_IMAGE_REV")
                [ "$store" = "$TOOLS_SERVICE_STORE" ] || why+=("store ${store:-none} → $TOOLS_SERVICE_STORE")
                [ "$max" = "$TOOLS_SERVICE_MAX_SIZE" ] \
                    || why+=("quota $(_tools_quota_label "$max") → $(_tools_quota_label "$TOOLS_SERVICE_MAX_SIZE")")
                echo "🔄 Restarting the tools service ($(IFS=,; echo "${why[*]}" | sed 's/,/, /g'))"
                docker stop -t 15 "$name" >/dev/null 2>&1 || true
                _remove_container_wait "$name" || true
                state=""
            elif [ "$store" != "$TOOLS_SERVICE_STORE" ]; then
                echo "⚠️  Warning: the tools service writes to $store and is still used by other instances;"
                echo "    this instance (store: $TOOLS_SERVICE_STORE) cannot install tools until they have all exited."
                return 1
            elif [ "$rev" != "$CODEBOX_IMAGE_REV" ]; then
                echo "⚠️  Warning: the tools service runs image rev ${rev:-none} (current: $CODEBOX_IMAGE_REV) and is still"
                echo "    used by other instances; reusing it. It is replaced once they have all exited."
            else
                echo "⚠️  Warning: the tools service runs with the quota $(_tools_quota_label "$max") (TOOLS_MAX_SIZE now: $(_tools_quota_label "$TOOLS_SERVICE_MAX_SIZE"))"
                echo "    and is still used by other instances; reusing it. It is replaced once they have all exited."
            fi
        fi
    fi

    if [ -z "$state" ]; then
        # A socket left by a service that did not exit cleanly (unless a
        # concurrent launch has just started a new one)
        docker container inspect "$name" >/dev/null 2>&1 || rm -f "$TOOLS_SERVICE_DIR/run/tools.sock"
        local proxy_args=() quota_args=() var
        for var in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY GITHUB_TOKEN; do
            [ -n "${!var:-}" ] && proxy_args+=(-e "$var")
        done
        [ -z "$TOOLS_SERVICE_MAX_SIZE" ] || quota_args=(--max-store-size "$TOOLS_SERVICE_MAX_SIZE")
        if ! docker run -d --rm \
                --name "$name" \
                --init \
                --label codebox.role=tools-service \
                --label "codebox.image_rev=$CODEBOX_IMAGE_REV" \
                --label "codebox.tools_store=$TOOLS_SERVICE_STORE" \
                --label "codebox.tools_platform=$(basename "$TOOLS_SERVICE_STORE")" \
                --label "codebox.tools_max_size=$TOOLS_SERVICE_MAX_SIZE" \
                --user "$(id -u):$(id -g)" \
                --cap-drop ALL \
                --security-opt no-new-privileges \
                --read-only \
                --tmpfs /tmp \
                -v "$TOOLS_SERVICE_STORE:$TOOLS_CONTAINER_DIR" \
                -v "$TOOLS_SERVICE_BUILTIN:/opt/codebox/recipes/builtin:ro" \
                -v "$TOOLS_ROOT/recipes:/opt/codebox/recipes/user:ro" \
                -v "$TOOLS_SERVICE_DIR/run:$TOOLS_SOCKET_CONTAINER_DIR" \
                -v "$TOOLS_SERVICE_DIR/tokens:/tokens:ro" \
                -v "$TOOLS_SERVICE_DIR/audit:/audit" \
                -v "$TOOLS_PROPOSALS_DIR:/proposals" \
                "${proxy_args[@]}" \
                --entrypoint python3 \
                "$TOOLS_SERVICE_IMAGE" /usr/local/lib/codebox/tools-service.py \
                --socket "$TOOLS_SOCKET_CONTAINER_PATH" \
                --tokens /tokens \
                --audit /audit \
                --proposals /proposals \
                --store "$TOOLS_CONTAINER_DIR" \
                --recipes /opt/codebox/recipes/builtin:/opt/codebox/recipes/user \
                "${quota_args[@]}" >/dev/null; then
            # A concurrent launch may have started it first
            if [ "$(docker container inspect --format '{{.State.Status}}' "$name" 2>/dev/null || true)" != "running" ]; then
                echo "⚠️  Warning: could not start the tools service; agents cannot install tools in this session"
                return 1
            fi
        fi
    fi

    for _ in $(seq 1 20); do
        _tools_service_ready && return 0
        [ "$(docker container inspect --format '{{.State.Status}}' "$name" 2>/dev/null || true)" = "running" ] || break
        sleep 0.5
    done
    echo "⚠️  Warning: the tools service is not answering; agents cannot install tools in this session. Last log lines:"
    docker logs --tail 20 "$name" 2>&1 || true
    return 1
}

# codebox tools service status|stop
tools_service_command() {
    local sub="${1:-}" name="$TOOLS_SERVICE_NAME"
    case "$sub" in
        status)
            local info agents status rev store max quota pending
            info=$(docker ps -a --filter "name=^${name}\$" \
                --format '{{.Status}}|{{.Label "codebox.image_rev"}}|{{.Label "codebox.tools_store"}}|{{.Label "codebox.tools_max_size"}}' 2>/dev/null | head -n1 || true)
            agents=$(docker ps -a --filter label=codebox.tools_key \
                --filter status=running --filter status=created \
                --format '{{.Names}}\t{{.Status}}' 2>/dev/null || true)
            resolve_tools_max_size
            quota="unlimited"
            [ -z "$TOOLS_MAX_SIZE_BYTES" ] || quota="$TOOLS_MAX_SIZE_VALUE ($TOOLS_MAX_SIZE_BYTES bytes)"
            if [ -n "$info" ]; then
                IFS='|' read -r status rev store max <<< "$info"
                [ "$max" != "<no value>" ] || max=""
                echo "Tools service: $name ($status)"
                echo "  Image rev: $rev"
                echo "  Store:     $store"
                if [ "$max" = "$TOOLS_MAX_SIZE_BYTES" ]; then
                    echo "  Quota:     $quota (TOOLS_MAX_SIZE, agent installs)"
                else
                    [ -z "$max" ] || max="$(_human_size "$max") ($max bytes)"
                    echo "  Quota:     ${max:-unlimited} (TOOLS_MAX_SIZE now: $quota; applied when the service restarts)"
                fi
            else
                echo "Tools service: not running"
                echo "  Quota:     $quota (TOOLS_MAX_SIZE, agent installs)"
            fi
            echo "  Socket:    $TOOLS_SERVICE_DIR/run/tools.sock (agents: $TOOLS_SOCKET_CONTAINER_PATH)"
            echo "  Audit:     $TOOLS_SERVICE_DIR/audit"
            pending=$(_tools_proposal_ids | grep -c . || true)
            echo "  Proposals: $pending pending (codebox tools proposals)"
            if [ -n "$agents" ]; then
                echo "  Instances using it: $(grep -c . <<< "$agents")"
                awk -F'\t' '{ printf "    %-28s %s\n", $1, $2 }' <<< "$agents"
            else
                echo "  Instances using it: 0"
            fi
            ;;
        stop)
            if ! docker container inspect "$name" >/dev/null 2>&1; then
                echo "The tools service is not running."
                return 0
            fi
            if [ -n "$(list_tools_agent_ids)" ]; then
                echo "⚠️  Warning: instances using the tools service are still running; they cannot install tools until"
                echo "    the next codebox launch starts it again"
            fi
            docker stop -t 15 "$name" >/dev/null 2>&1 || docker rm -f "$name" >/dev/null 2>&1 || true
            echo "🛑 Stopped $name"
            ;;
        ""|-h|--help|help)
            echo "Usage: codebox tools service status             Show the tools service and the instances using it"
            echo "       codebox tools service stop               Stop the tools service (installed tools are kept)"
            ;;
        *)
            exit_error "🛑 Error: unknown tools service command '$sub' (expected status or stop)"
            ;;
    esac
}

# codebox tools audit [--name TEXT] [--instance NAME] [--json]
tools_audit_command() {
    local name="" instance="" json=false files file
    while [ $# -gt 0 ]; do
        case "$1" in
            --name) [ $# -ge 2 ] || exit_error "🛑 Error: --name requires a text"; name="$2"; shift 2 ;;
            --instance) [ $# -ge 2 ] || exit_error "🛑 Error: --instance requires an instance name"; instance="$2"; shift 2 ;;
            --json) json=true; shift ;;
            *) exit_error "🛑 Error: unknown option for 'codebox tools audit': $1" ;;
        esac
    done
    files=$(find "$TOOLS_SERVICE_DIR/audit" -maxdepth 1 -type f -name '*.jsonl' 2>/dev/null | sort || true)
    if [ -z "$files" ]; then
        echo "No audit log found under $TOOLS_SERVICE_DIR/audit"
        return 0
    fi
    if command -v jq >/dev/null 2>&1; then
        local filter='select(($instance == "" or .instance == $instance) and ($name == "" or ((.name // "") | tostring | contains($name))))'
        if [ "$json" = true ]; then
            while IFS= read -r file; do
                jq -c --arg instance "$instance" --arg name "$name" "$filter" "$file"
            done <<< "$files"
        else
            {
                printf 'TIME\tINSTANCE\tACTION\tSTATUS\tNAME\tVERSION\tDETAIL\n'
                while IFS= read -r file; do
                    jq -r --arg instance "$instance" --arg name "$name" \
                        "$filter"' | [(.time // "-"), (.instance // "-"), (.action // "-"), ((.status // "-") | tostring), (.name // "-"), ((.version // "-") | tostring), ((.error // .reason // .detail // "-") | tostring)] | @tsv' "$file"
                done <<< "$files"
            } | if command -v column >/dev/null 2>&1; then column -t -s $'\t'; else cat; fi
        fi
    else
        local instance_re="" name_re=""
        [ -n "$instance" ] && instance_re="\"instance\": ?\"$(_ere_escape "$instance")\""
        [ -n "$name" ] && name_re="\"name\": ?\"[^\"]*$(_ere_escape "$name")"
        while IFS= read -r file; do
            grep -E -- "${instance_re:-.}" "$file" | grep -E -- "${name_re:-.}" || true
        done <<< "$files"
    fi
}

# Append a host action to the tools audit log (same format as the service):
# action $1, tool name $2, status $3 (ok|error), seconds $4, error $5,
# proposal ID $6 (empty values are written as null). Never fails the caller.
_tools_audit_host() {
    local dir="$TOOLS_SERVICE_DIR/audit" file v fields=() line
    for v in "$2" "$5" "$6"; do
        if [ -n "$v" ]; then fields+=("$(_json_string "$v")"); else fields+=(null); fi
    done
    printf -v line '{"time": "%s", "instance": "host", "workspace": null, "action": %s, "name": %s, "version": null, "status": %s, "seconds": %s, "error": %s, "id": %s}' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(_json_string "$1")" "${fields[0]}" "$(_json_string "$3")" "${4:-0}" "${fields[1]}" "${fields[2]}"
    file="$dir/$(date -u +%Y-%m).jsonl"
    if mkdir -p "$dir" 2>/dev/null && chmod 700 "$TOOLS_SERVICE_DIR" "$dir" 2>/dev/null \
        && ( umask 077 && printf '%s\n' "$line" >> "$file" ) 2>/dev/null && chmod 600 "$file" 2>/dev/null; then
        return 0
    fi
    echo "⚠️  Warning: could not write the audit log $file" >&2
    return 0
}

# Replace terminal control characters (C0 except tab and newline, DEL, C1)
# with '?', for text that comes from agents
_terminal_safe() {
    LC_ALL=C sed -e "s/$(printf '\302')[$(printf '\200')-$(printf '\237')]/?/g" \
        | LC_ALL=C tr '\000-\010\013-\037\177' '?'
}

# Helpers reading proposal metadata without jq: python3 <mode> ARGS
# (list FILE..., json FILE..., get KEY FILE, meta FILE, summary < JSON)
_TOOLS_PY='
import json, sys

def text(v):
    if v is None or v == "":
        return "-"
    if isinstance(v, (dict, list)):
        return json.dumps(v)
    return str(v)

def items(v):
    if v is None:
        return []
    if isinstance(v, list):
        return [text(x) for x in v]
    if isinstance(v, dict):
        return ["%s=%s" % (k, text(x)) for k, x in v.items()]
    return [text(v)]

def one_line(v, width=0):
    s = " ".join(text(v).split()) or "-"
    return s[:width - 3] + "..." if width and len(s) > width else s

def load(path):
    try:
        with open(path) as f:
            m = json.load(f)
    except (OSError, ValueError):
        return None
    return m if isinstance(m, dict) else None

mode, args = sys.argv[1], sys.argv[2:]
if mode == "list":
    for path in args:
        m = load(path)
        if m is None:
            continue
        s = m.get("summary") if isinstance(m.get("summary"), dict) else {}
        print("\t".join([one_line(m.get("id")), one_line(m.get("time")), one_line(m.get("instance")),
                         one_line(m.get("name")), str(len(s.get("warnings") or [])),
                         one_line(m.get("message"), 60)]))
elif mode == "json":
    for path in args:
        m = load(path)
        if m is not None:
            print(json.dumps(m, separators=(",", ":")))
elif mode == "get":
    m = load(args[1]) or {}
    v = m.get(args[0])
    print("" if v is None else text(v))
elif mode == "meta":
    m = load(args[0]) or {}
    msg = text(m.get("message")).replace("\n", "\n             ")
    print("  Tool:      " + text(m.get("name")))
    print("  From:      %s (workspace %s)" % (text(m.get("instance")), text(m.get("workspace"))))
    print("  Time:      " + text(m.get("time")))
    print("  SHA-256:   " + text(m.get("sha256")))
    print("  Message:   " + msg)
elif mode == "summary":
    try:
        d = json.load(sys.stdin)
    except ValueError:
        d = None
    s = d.get("summary") if isinstance(d, dict) and isinstance(d.get("summary"), dict) else d
    if not isinstance(s, dict):
        print("  (no summary)")
        sys.exit(0)
    c = s.get("checksum")
    if isinstance(c, dict):
        extra = ", ".join("%s %s" % (k, text(x)) for k, x in c.items() if k != "kind")
        c = text(c.get("kind")) + (" (%s)" % extra if extra else "")
    elif c is None:
        c = "none"
    cmds = s.get("commands")
    if isinstance(cmds, dict):
        cmds = ["%s -> %s" % (k, " ".join(map(text, x)) if isinstance(x, list) else text(x)) for k, x in cmds.items()]
    url = text(s.get("url"))
    if s.get("url_source") not in (None, "", "url"):
        url += " (from %s)" % text(s.get("url_source"))
    print("  Tool:            " + text(s.get("name")))
    print("  Description:     " + text(s.get("description")))
    print("  Default version: " + text(s.get("default_version")))
    print("  Architectures:   " + (", ".join(items(s.get("arch"))) or "-"))
    print("  Format:          " + text(s.get("format")))
    print("  Download URL:    " + url)
    print("  Checksum:        " + text(c))
    print("  Commands:        " + ("\n                   ".join(items(cmds)) or "none"))
    print("  Ubuntu packages: " + (", ".join(items(s.get("debs"))) or "none"))
    env = items(s.get("env"))
    print("  Environment:     " + ("\n                   ".join(env) or "none"))
    print("  Notes:           " + text(s.get("notes")))
    w = items(s.get("warnings"))
    if w:
        print("  WARNINGS (%d):" % len(w))
        for x in w:
            print("    \u26a0\ufe0f  " + x)
    else:
        print("  Warnings:        none")
'

# jq definitions matching the python helpers above
_TOOLS_JQ_DEFS='
def text: if . == null or . == "" then "-" elif type == "array" or type == "object" then tojson else tostring end;
def items: if . == null then [] elif type == "array" then map(text) elif type == "object" then to_entries | map("\(.key)=\(.value | text)") else [text] end;
def joined(none): items | if length == 0 then none else join(", ") end;
def one_line(w): text | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "") | if . == "" then "-" elif w > 0 and length > w then .[:w - 3] + "..." else . end;
'
_TOOLS_JQ_SUMMARY='
(if type == "object" and (.summary | type) == "object" then .summary else . end) as $s
| if ($s | type) != "object" then "  (no summary)" else
  "  Tool:            \($s.name | text)",
  "  Description:     \($s.description | text)",
  "  Default version: \($s.default_version | text)",
  "  Architectures:   \($s.arch | joined("-"))",
  "  Format:          \($s.format | text)",
  "  Download URL:    \($s.url | text)\(if ($s.url_source // "url") != "url" then " (from \($s.url_source | text))" else "" end)",
  "  Checksum:        \($s.checksum | if type == "object" then (.kind | text) + (to_entries | map(select(.key != "kind") | "\(.key) \(.value | text)") | if length > 0 then " (\(join(", ")))" else "" end) elif . == null then "none" else text end)",
  "  Commands:        \($s.commands | if type == "object" then to_entries | map("\(.key) -> \(.value | if type == "array" then map(text) | join(" ") else text end)") else items end | if length == 0 then "none" else join("\n                   ") end)",
  "  Ubuntu packages: \($s.debs | joined("none"))",
  "  Environment:     \($s.env | items | if length == 0 then "none" else join("\n                   ") end)",
  "  Notes:           \($s.notes | text)",
  ($s.warnings | items | if length == 0 then "  Warnings:        none" else "  WARNINGS (\(length)):", (.[] | "    ⚠️  \(.)") end)
  end
'

# Print the IDs of the pending proposals, newest first
_tools_proposal_ids() {
    local entry id
    [ -d "$TOOLS_PROPOSALS_DIR" ] || return 0
    for entry in "$TOOLS_PROPOSALS_DIR"/*; do
        id="${entry##*/}"
        [[ "$id" =~ $TOOLS_PROPOSAL_ID_RE ]] || continue
        if [ -d "$entry" ] && [ ! -L "$entry" ] && [ -f "$entry/meta.json" ]; then
            printf '%s\n' "$id"
        fi
    done | sort -r
    return 0
}

# Print the JSON field $1 (a string) of file $2: jq, python3, or a plain
# match of the first "key": "value" (only for values validated afterwards)
_tools_meta_get() {
    if command -v jq >/dev/null 2>&1; then
        jq -r --arg k "$1" '.[$k] // empty | tostring' "$2" 2>/dev/null || true
    elif command -v python3 >/dev/null 2>&1; then
        python3 -I -c "$_TOOLS_PY" get "$1" "$2" 2>/dev/null || true
    else
        grep -o "\"$1\": *\"[^\"]*\"" "$2" 2>/dev/null | head -n1 | sed -e 's/^[^:]*: *"//' -e 's/"$//' || true
    fi
}

# Set PROPOSAL_DIR and PROPOSAL_NAME for proposal ID $1, or exit with an error
_tools_load_proposal() {
    local id="$1"
    [[ "$id" =~ $TOOLS_PROPOSAL_ID_RE ]] \
        || exit_error "🛑 Error: invalid proposal ID '$id' (see codebox tools proposals)"
    PROPOSAL_DIR="$TOOLS_PROPOSALS_DIR/$id"
    if [ ! -d "$PROPOSAL_DIR" ] || [ -L "$PROPOSAL_DIR" ]; then
        exit_error "🛑 Error: no pending proposal '$id' (see codebox tools proposals)"
    fi
    local f
    for f in meta.json recipe.toml; do
        if [ ! -f "$PROPOSAL_DIR/$f" ] || [ -L "$PROPOSAL_DIR/$f" ]; then
            exit_error "🛑 Error: proposal '$id' is incomplete ($f missing); remove it with codebox tools reject $id"
        fi
    done
    PROPOSAL_NAME=$(_tools_meta_get name "$PROPOSAL_DIR/meta.json")
    [[ "$PROPOSAL_NAME" =~ $TOOLS_NAME_RE ]] \
        || exit_error "🛑 Error: proposal '$id' has an invalid tool name; remove it with codebox tools reject $id"
}

# Render the review summary in the JSON on stdin (a summary, or installer
# output carrying one)
_tools_render_summary() {
    if command -v jq >/dev/null 2>&1; then
        jq -r "$_TOOLS_JQ_DEFS$_TOOLS_JQ_SUMMARY" 2>/dev/null || echo "  (summary unreadable)"
    elif command -v python3 >/dev/null 2>&1; then
        python3 -I -c "$_TOOLS_PY" summary 2>/dev/null || echo "  (summary unreadable)"
    else
        echo "  (install jq or python3 for a formatted summary; raw JSON follows)"
        sed -e 's/^/  /'
        echo ""
    fi | _terminal_safe
}

# Re-validate recipe file $1 (a host path) as tool $2 with the installer, in a
# container without network. Sets CHECK_STATUS (exit status, or "unavailable"
# with the reason in CHECK_OUTPUT), CHECK_OUTPUT (stdout) and CHECK_ERRORS.
_tools_check_recipe() {
    local file="$1" name="$2" errfile
    CHECK_OUTPUT=""
    CHECK_ERRORS=""
    if ! _tools_image_check; then
        CHECK_STATUS="unavailable"
        CHECK_OUTPUT="$TOOLS_IMAGE_ERROR"
        return 0
    fi
    errfile=$(mktemp "${TMPDIR:-/tmp}/codebox-check.XXXXXX")
    CHECK_STATUS=0
    CHECK_OUTPUT=$(_tools_installer --ro --mount "$(dirname "$file"):/proposal" -- \
        check "/proposal/$(basename "$file")" --name "$name" --json --require-recipe-checksum 2>"$errfile") \
        || CHECK_STATUS=$?
    CHECK_ERRORS=$(cat "$errfile")
    rm -f "$errfile"
}

# Print the errors of a failed check (from its JSON output, else stderr)
_tools_print_check_errors() {
    local errors=""
    if command -v jq >/dev/null 2>&1; then
        errors=$(printf '%s' "$CHECK_OUTPUT" | jq -r '(.errors // .error // empty) | if type == "array" then .[] else . end | tostring' 2>/dev/null || true)
    fi
    [ -n "$errors" ] || errors="$CHECK_ERRORS"
    [ -n "$errors" ] || errors="$CHECK_OUTPUT"
    printf '%s\n' "${errors:-(no details; installer exit status $CHECK_STATUS)}" | sed -e 's/^/    /' | _terminal_safe
}

# codebox tools proposals [--json]
tools_proposals_command() {
    local json=false ids id files=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) json=true; shift ;;
            *) exit_error "🛑 Error: unknown option for 'codebox tools proposals': $1" ;;
        esac
    done
    ids=$(_tools_proposal_ids)
    if [ -z "$ids" ]; then
        [ "$json" = true ] || echo "No pending proposals (agents propose recipes with codebox-tools propose FILE)."
        return 0
    fi
    while IFS= read -r id; do
        files+=("$TOOLS_PROPOSALS_DIR/$id/meta.json")
    done <<< "$ids"
    if [ "$json" = true ]; then
        if command -v jq >/dev/null 2>&1; then
            for id in "${files[@]}"; do jq -c . "$id" 2>/dev/null || true; done
        elif command -v python3 >/dev/null 2>&1; then
            python3 -I -c "$_TOOLS_PY" json "${files[@]}"
        else
            for id in "${files[@]}"; do tr -d '\n' < "$id"; echo; done
        fi
        return 0
    fi
    {
        printf 'ID\tTIME\tINSTANCE\tNAME\tWARNINGS\tMESSAGE\n'
        if command -v jq >/dev/null 2>&1; then
            for id in "${files[@]}"; do
                jq -r "$_TOOLS_JQ_DEFS"'[(.id | one_line(0)), (.time | one_line(0)), (.instance | one_line(0)), (.name | one_line(0)), ((.summary.warnings // []) | length | tostring), (.message | one_line(60))] | @tsv' "$id" 2>/dev/null || true
            done
        elif command -v python3 >/dev/null 2>&1; then
            python3 -I -c "$_TOOLS_PY" list "${files[@]}"
        else
            for id in "${files[@]}"; do
                printf '%s\t-\t%s\t%s\t?\t(install jq or python3 for details)\n' "$(basename "$(dirname "$id")")" \
                    "$(_tools_meta_get instance "$id" | tr -d '\t')" "$(_tools_meta_get name "$id" | tr -d '\t')"
            done
        fi
    } | _terminal_safe | if command -v column >/dev/null 2>&1; then column -t -s $'\t'; else cat; fi
    echo ""
    echo "Review one with: codebox tools show ID, then codebox tools approve ID or codebox tools reject ID"
}

# codebox tools show ID
tools_show_command() {
    [ $# -eq 1 ] || exit_error "🛑 Error: usage: codebox tools show ID"
    local id="$1" PROPOSAL_DIR PROPOSAL_NAME CHECK_STATUS CHECK_OUTPUT CHECK_ERRORS
    _tools_load_proposal "$id"
    echo "Proposal $id"
    if command -v jq >/dev/null 2>&1; then
        jq -r "$_TOOLS_JQ_DEFS"'"  Tool:      \(.name | text)",
            "  From:      \(.instance | text) (workspace \(.workspace | text))",
            "  Time:      \(.time | text)",
            "  SHA-256:   \(.sha256 | text)",
            "  Message:   \(.message | text | gsub("\n"; "\n             "))"' "$PROPOSAL_DIR/meta.json" 2>/dev/null \
            || echo "  (meta.json unreadable)"
    elif command -v python3 >/dev/null 2>&1; then
        python3 -I -c "$_TOOLS_PY" meta "$PROPOSAL_DIR/meta.json"
    else
        sed -e 's/^/  /' "$PROPOSAL_DIR/meta.json"
        echo ""
    fi | _terminal_safe
    echo ""

    _tools_check_recipe "$PROPOSAL_DIR/recipe.toml" "$PROPOSAL_NAME"
    if [ "$CHECK_STATUS" = "unavailable" ]; then
        echo "⚠️  Could not re-validate the recipe with the installer:"
        printf '%s\n' "$CHECK_OUTPUT" | sed -e 's/^🛑 Error: //' -e 's/^ *//' -e 's/^/    /'
        echo ""
        echo "Review summary (stored by the service when it was proposed)"
        _tools_render_summary < "$PROPOSAL_DIR/meta.json"
    elif [ "$CHECK_STATUS" -eq 0 ]; then
        echo "Review summary (re-validated now by the installer: ✅ valid)"
        printf '%s' "$CHECK_OUTPUT" | _tools_render_summary
    else
        echo "🛑 The installer now REJECTS this recipe (approve will refuse it):"
        _tools_print_check_errors
        echo ""
        echo "Review summary (stored by the service when it was proposed)"
        _tools_render_summary < "$PROPOSAL_DIR/meta.json"
    fi
    echo ""

    echo "----- recipe.toml -----"
    _terminal_safe < "$PROPOSAL_DIR/recipe.toml"
    echo "-----------------------"

    local user="$TOOLS_ROOT/recipes/$PROPOSAL_NAME.toml" builtin="$OPENCODE_DOCKER_DIR/tools/recipes/$PROPOSAL_NAME.toml" against=""
    if [ -f "$user" ]; then
        against="$user"
        echo ""
        echo "Diff against your recipe $user (approve needs --force to replace it):"
        [ ! -f "$builtin" ] || echo "(a built-in recipe '$PROPOSAL_NAME' exists too; yours overrides it)"
    elif [ -f "$builtin" ]; then
        against="$builtin"
        echo ""
        echo "Diff against the built-in recipe $builtin (approving overrides it):"
    fi
    if [ -n "$against" ]; then
        diff -u -L "current: $against" -L "proposal: $id" "$against" "$PROPOSAL_DIR/recipe.toml" | _terminal_safe || true
    fi
}

# codebox tools approve ID [--force]
tools_approve_command() {
    local id="" force=false
    while [ $# -gt 0 ]; do
        case "$1" in
            --force) force=true; shift ;;
            -*) exit_error "🛑 Error: unknown option for 'codebox tools approve': $1" ;;
            *) [ -z "$id" ] || exit_error "🛑 Error: usage: codebox tools approve ID [--force]"; id="$1"; shift ;;
        esac
    done
    [ -n "$id" ] || exit_error "🛑 Error: usage: codebox tools approve ID [--force]"
    local PROPOSAL_DIR PROPOSAL_NAME CHECK_STATUS CHECK_OUTPUT CHECK_ERRORS
    _tools_load_proposal "$id"
    local name="$PROPOSAL_NAME" recipes="$TOOLS_ROOT/recipes"
    local target="$recipes/$name.toml" builtin="$OPENCODE_DOCKER_DIR/tools/recipes/$name.toml"
    if [ -e "$target" ] && [ "$force" != true ]; then
        exit_error "🛑 Error: you already have a recipe '$name' ($target).
   See the differences with: codebox tools show $id
   Replace it with: codebox tools approve $id --force"
    fi

    # Validate the copy that gets installed, so later edits cannot slip in
    mkdir -p "$recipes"
    local tmpdir
    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/codebox-approve.XXXXXX")
    if ! cp "$PROPOSAL_DIR/recipe.toml" "$tmpdir/recipe.toml"; then
        rm -rf "$tmpdir"
        exit_error "🛑 Error: could not read $PROPOSAL_DIR/recipe.toml"
    fi
    chmod 755 "$tmpdir"
    chmod 644 "$tmpdir/recipe.toml"
    _tools_check_recipe "$tmpdir/recipe.toml" "$name"
    if [ "$CHECK_STATUS" = "unavailable" ]; then
        rm -rf "$tmpdir"
        exit_error "🛑 Error: cannot validate the proposal before approving it:
   ${CHECK_OUTPUT#🛑 Error: }"
    elif [ "$CHECK_STATUS" -ne 0 ]; then
        echo "🛑 The installer rejects this recipe:" >&2
        _tools_print_check_errors >&2
        rm -rf "$tmpdir"
        _tools_audit_host approve "$name" error 0 "recipe failed validation" "$id"
        exit_error "🛑 Error: proposal '$id' was not approved (it stays pending; reject it with codebox tools reject $id)"
    fi

    local tmp="$recipes/.tmp-approve-$name.$$"
    if ! cp "$tmpdir/recipe.toml" "$tmp" || ! chmod 644 "$tmp" || ! mv -f "$tmp" "$target"; then
        rm -f "$tmp"
        rm -rf "$tmpdir"
        _tools_audit_host approve "$name" error 0 "could not write $target" "$id"
        exit_error "🛑 Error: could not write $target"
    fi
    rm -rf "$tmpdir"
    rm -rf "${PROPOSAL_DIR:?}"
    _tools_audit_host approve "$name" ok 0 "" "$id"
    echo "✅ Approved: recipe '$name' saved as $target"
    if [ -f "$builtin" ]; then
        echo "⚠️  It overrides the built-in recipe '$name' ($builtin)."
    fi
    echo "Next: install it from the agent (codebox-tools install $name) or here (codebox tools install $name)."
}

# codebox tools reject ID
tools_reject_command() {
    [ $# -eq 1 ] || exit_error "🛑 Error: usage: codebox tools reject ID"
    local id="$1" name=""
    [[ "$id" =~ $TOOLS_PROPOSAL_ID_RE ]] \
        || exit_error "🛑 Error: invalid proposal ID '$id' (see codebox tools proposals)"
    local dir="$TOOLS_PROPOSALS_DIR/$id"
    if [ ! -d "$dir" ] || [ -L "$dir" ]; then
        exit_error "🛑 Error: no pending proposal '$id' (see codebox tools proposals)"
    fi
    [ ! -f "$dir/meta.json" ] || name=$(_tools_meta_get name "$dir/meta.json")
    [[ "$name" =~ $TOOLS_NAME_RE ]] || name=""
    rm -rf "${dir:?}"
    _tools_audit_host reject "$name" ok 0 "" "$id"
    echo "🗑️  Rejected proposal $id${name:+ ($name)}"
}

# codebox tools prune [--keep N] [--dry-run] [--yes]
tools_prune_command() {
    local keep_args=() dry_run=false yes=false
    while [ $# -gt 0 ]; do
        case "$1" in
            --keep)
                [ $# -ge 2 ] && [[ "$2" =~ ^[0-9]+$ ]] || exit_error "🛑 Error: --keep requires a number"
                keep_args=(--keep "$2"); shift 2 ;;
            --dry-run) dry_run=true; shift ;;
            -y|--yes) yes=true; shift ;;
            *) exit_error "🛑 Error: unknown option for 'codebox tools prune': $1" ;;
        esac
    done
    _tools_image_check || exit_error "$TOOLS_IMAGE_ERROR"
    local status=0
    _tools_installer -- prune "${keep_args[@]}" --dry-run || status=$?
    [ "$status" -eq 0 ] || exit "$status"
    [ "$dry_run" = false ] || return 0
    if [ "$yes" != true ]; then
        if [ ! -t 0 ]; then
            exit_error "🛑 Error: not pruning without confirmation; rerun with --yes"
        fi
        local answer=""
        read -r -p "Remove these? [y/N] " answer || answer=""
        case "$answer" in
            y|Y|yes|YES) ;;
            *) echo "Nothing removed."; return 0 ;;
        esac
    fi
    local start=$SECONDS
    _tools_installer --tty -- prune "${keep_args[@]}" || status=$?
    if [ "$status" -eq 0 ]; then
        _tools_audit_host prune "" ok "$((SECONDS - start))" "" ""
    else
        _tools_audit_host prune "" error "$((SECONDS - start))" "installer exit status $status" ""
        exit "$status"
    fi
}

TOOLS_IMAGE=""
TOOLS_IMAGE_ERROR=""

# Set TOOLS_IMAGE (the image of a normal launch; ENABLE_DOCKER selects the
# variant) and TOOLS_STORE_DIR. Unless $1 is "any-rev", the image must also
# be current and the built-in recipes present; the store and recipe
# directories are then created. On failure, sets TOOLS_IMAGE_ERROR and
# returns non-zero.
_tools_image_check() {
    local enable_docker="${ENABLE_DOCKER:-}" image_env image_uid image_gid image_rev
    [ -n "$enable_docker" ] || enable_docker=$(read_env_value ENABLE_DOCKER)
    TOOLS_IMAGE="opencode-dev:latest"
    [ "$enable_docker" != "true" ] || TOOLS_IMAGE="opencode-dev:docker"
    image_env=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$TOOLS_IMAGE" 2>/dev/null || true)
    if [ -z "$image_env" ]; then
        TOOLS_IMAGE_ERROR="🛑 Error: the codebox image '$TOOLS_IMAGE' does not exist yet.
   Run codebox once (in any project) to build it, then retry."
        return 1
    fi
    if ! resolve_tools_store "$TOOLS_IMAGE"; then
        TOOLS_IMAGE_ERROR="🛑 Error: could not read the Ubuntu release and architecture of the image '$TOOLS_IMAGE'"
        return 1
    fi
    [ "${1:-}" != "any-rev" ] || return 0

    image_uid=$(printf '%s\n' "$image_env" | awk -F= '$1=="UID"{print $2; exit}')
    image_gid=$(printf '%s\n' "$image_env" | awk -F= '$1=="GID"{print $2; exit}')
    image_rev=$(printf '%s\n' "$image_env" | awk -F= '$1=="CODEBOX_IMAGE_REV"{print $2; exit}')
    if [ "$image_rev" != "$CODEBOX_IMAGE_REV" ] || [ "$image_uid" != "$(id -u)" ] || [ "$image_gid" != "$(id -g)" ]; then
        TOOLS_IMAGE_ERROR="🛑 Error: the codebox image '$TOOLS_IMAGE' is outdated (image rev: ${image_rev:-none}, current: $CODEBOX_IMAGE_REV;
   UID/GID: ${image_uid:-none}/${image_gid:-none}, current: $(id -u)/$(id -g)).
   Run codebox once (in any project) to rebuild it, then retry."
        return 1
    fi
    if [ ! -d "$OPENCODE_DOCKER_DIR/tools/recipes" ]; then
        TOOLS_IMAGE_ERROR="🛑 Error: built-in recipes not found at $OPENCODE_DOCKER_DIR/tools/recipes"
        return 1
    fi
    if ! mkdir -p "$TOOLS_STORE_DIR" "$TOOLS_ROOT/recipes"; then
        TOOLS_IMAGE_ERROR="🛑 Error: could not create $TOOLS_STORE_DIR"
        return 1
    fi
}

# Run the installer with the arguments after "--" in a short-lived container
# from TOOLS_IMAGE (see _tools_image_check), as the user with no capabilities.
# Options: --tty (interactive when on a terminal), --ro (store read-only, no
# network), --mount SRC:DST (extra read-only mount).
_tools_installer() {
    local run_args=(--rm --init) store_mode="" var
    while [ $# -gt 0 ]; do
        case "$1" in
            --tty)
                if [ -t 0 ] && [ -t 1 ]; then
                    run_args+=(-it -e TERM="${TERM:-xterm}")
                fi
                shift ;;
            --ro) store_mode=":ro"; run_args+=(--network none); shift ;;
            --mount) run_args+=(-v "$2:ro"); shift 2 ;;
            --) shift; break ;;
            *) exit_error "🛑 Error: _tools_installer: unknown option $1" ;;
        esac
    done
    if [ -z "$store_mode" ]; then
        for var in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY GITHUB_TOKEN; do
            [ -n "${!var:-}" ] && run_args+=(-e "$var")
        done
    fi
    docker run "${run_args[@]}" \
        --user "$(id -u):$(id -g)" \
        --cap-drop ALL \
        --security-opt no-new-privileges \
        -v "$TOOLS_STORE_DIR:$TOOLS_CONTAINER_DIR$store_mode" \
        -v "$OPENCODE_DOCKER_DIR/tools/recipes:/opt/codebox/recipes/builtin:ro" \
        -v "$TOOLS_ROOT/recipes:/opt/codebox/recipes/user:ro" \
        --entrypoint python3 \
        "$TOOLS_IMAGE" /usr/local/lib/codebox/tools-installer.py \
        --store "$TOOLS_CONTAINER_DIR" \
        --recipes /opt/codebox/recipes/builtin:/opt/codebox/recipes/user \
        "$@"
}

# codebox tools install|list|recipes|remove|default|repair|path|proposals|show|
# approve|reject|prune|service|audit
# Installer commands run in a short-lived container from the codebox image,
# with the store mounted read-write at the path agents see it (read-only) at.
tools_command() {
    local sub="${1:-}"
    [ $# -gt 0 ] && shift
    case "$sub" in
        install|list|recipes|remove|default|repair|path) ;;
        service) tools_service_command "$@"; return 0 ;;
        audit) tools_audit_command "$@"; return 0 ;;
        proposals) tools_proposals_command "$@"; return 0 ;;
        show) tools_show_command "$@"; return 0 ;;
        approve) tools_approve_command "$@"; return 0 ;;
        reject) tools_reject_command "$@"; return 0 ;;
        prune) tools_prune_command "$@"; return 0 ;;
        ""|-h|--help|help)
            echo "Usage: codebox tools recipes [--json]                List the recipes that can be installed"
            echo "       codebox tools install NAME[@VERSION] [--sha256 HASH]"
            echo "                                                     Download and install a tool into the store"
            echo "       codebox tools list [--json]                   List the installed tools"
            echo "       codebox tools default NAME@VERSION            Make VERSION the default of NAME"
            echo "       codebox tools remove NAME@VERSION             Remove an installed version"
            echo "       codebox tools prune [--keep N] [--dry-run] [--yes]"
            echo "                                                     Remove old versions (shows them, then asks)"
            echo "       codebox tools repair                          Apply newer installer fixes to installed tools"
            echo "       codebox tools path                            Print the store directory on the host"
            echo "       codebox tools proposals [--json]              List the recipes agents proposed"
            echo "       codebox tools show ID                         Review a proposal (summary, recipe, diff)"
            echo "       codebox tools approve ID [--force]            Save a proposal as your recipe (--force replaces one)"
            echo "       codebox tools reject ID                       Discard a proposal"
            echo "       codebox tools service status|stop             Show or stop the service agents install through"
            echo "       codebox tools audit [--name TEXT] [--instance NAME] [--json]"
            echo "                                                     Show what agents asked the service to do"
            echo "Agents see the store read-only at $TOOLS_CONTAINER_DIR (TOOLS_ENABLED in .env), can install"
            echo "catalog tools with codebox-tools install NAME[@VERSION] (TOOLS_AGENT_INSTALL in .env, quota:"
            echo "TOOLS_MAX_SIZE) and propose new recipes with codebox-tools propose FILE."
            echo "User recipes: $TOOLS_ROOT/recipes (override built-in recipes by name)"
            return 0
            ;;
        *)
            exit_error "🛑 Error: unknown tools command '$sub' (expected install, list, recipes, remove, default, prune, repair, path, proposals, show, approve, reject, service or audit)"
            ;;
    esac

    if [ "$sub" = "path" ]; then
        _tools_image_check any-rev || exit_error "$TOOLS_IMAGE_ERROR"
        printf '%s\n' "$TOOLS_STORE_DIR"
        return 0
    fi
    _tools_image_check || exit_error "$TOOLS_IMAGE_ERROR"

    # Host installs ignore the agents' quota, but say when it is already reached
    if [ "$sub" = "install" ]; then
        resolve_tools_max_size
        if [ -n "$TOOLS_MAX_SIZE_BYTES" ]; then
            local used
            used=$(_dir_size_bytes "$TOOLS_STORE_DIR")
            if [ -n "$used" ] && [ "$used" -gt "$TOOLS_MAX_SIZE_BYTES" ]; then
                echo "⚠️  Warning: the store uses $(_human_size "$used"), more than TOOLS_MAX_SIZE ($TOOLS_MAX_SIZE_VALUE);"
                echo "    agents cannot install tools until you free space (codebox tools prune, codebox tools remove)."
            fi
        fi
    fi

    local status=0
    _tools_installer --tty -- "$sub" "$@" || status=$?
    exit "$status"
}

# Fill the caller's DISPLAY_ARGS array with docker run arguments that forward
# the host display session (used for clipboard access inside the container).
# Mode: auto (default) | wayland | x11 | both | none
# auto forwards every available session: clients such as OpenTUI need X11 as a
# fallback on compositors without a data-control protocol (e.g. GNOME/Mutter).
build_display_args() {
    local mode="${1:-auto}"
    local wayland_display="${WAYLAND_DISPLAY:-}"
    local x_display="${DISPLAY:-}"
    local runtime_dir="${XDG_RUNTIME_DIR:-}"
    DISPLAY_ARGS=()

    case "$mode" in
        auto)
            if [ -n "$wayland_display" ] && [ -n "$runtime_dir" ] && [ -S "$runtime_dir/$wayland_display" ]; then
                _add_wayland_display_args
            fi
            if [ -n "$x_display" ]; then
                _add_x11_display_args
            fi
            ;;
        wayland) _add_wayland_display_args ;;
        x11) _add_x11_display_args ;;
        both)
            _add_wayland_display_args
            _add_x11_display_args
            ;;
        none) ;;
        *)
            echo "⚠️  Warning: unknown DISPLAY_FORWARDING value '$mode' (expected auto, wayland, x11, both, none); skipping"
            ;;
    esac
}

# Helpers read wayland_display, x_display and runtime_dir from build_display_args' locals
# (bash dynamic scoping) and append to DISPLAY_ARGS.
_add_wayland_display_args() {
    if [ -z "$wayland_display" ] || [ -z "$runtime_dir" ]; then
        echo "⚠️  Warning: Wayland forwarding requested but WAYLAND_DISPLAY or XDG_RUNTIME_DIR is unset; skipping"
        return 0
    fi
    DISPLAY_ARGS+=(
        -e WAYLAND_DISPLAY="$wayland_display"
        -e XDG_RUNTIME_DIR="/tmp"
        -v "$runtime_dir/$wayland_display:/tmp/$wayland_display"
    )
}

# Remove per-launch cookie files that no existing container (running or stopped) mounts.
_cleanup_codebox_xauth() {
    local xauth_dir="$1" file
    local mounted
    mounted=$(docker ps -aq 2>/dev/null \
        | xargs -r docker inspect --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' 2>/dev/null)
    for file in "$xauth_dir"/Xauthority.*; do
        [ -e "$file" ] || continue
        grep -qxF "$file" <<< "$mounted" || rm -f "$file"
    done
}

_add_x11_display_args() {
    if [ -z "$x_display" ]; then
        echo "⚠️  Warning: X11 forwarding requested but DISPLAY is unset; skipping"
        return 0
    fi
    DISPLAY_ARGS+=(
        -e DISPLAY="$x_display"
        -v /tmp/.X11-unix:/tmp/.X11-unix:ro
    )
    # The host Xauthority entries are bound to the host name, which differs
    # inside the container. Write a copy of the cookie for this display with
    # the address family set to "wildcard" (ffff) so it matches any host.
    # Each launch gets its own file: a shared file would be rewritten under
    # containers that already bind-mount it, breaking their X11 auth.
    local host_xauth="${XAUTHORITY:-$HOME/.Xauthority}"
    local container_xauth="/tmp/.codebox.Xauthority"
    if command -v xauth >/dev/null 2>&1 && [ -f "$host_xauth" ]; then
        local xauth_dir="${runtime_dir:-$HOME/.cache}/codebox-xauth"
        mkdir -p "$xauth_dir" && chmod 700 "$xauth_dir"
        _cleanup_codebox_xauth "$xauth_dir"
        local codebox_xauth
        codebox_xauth=$(mktemp "$xauth_dir/Xauthority.XXXXXX")
        if XAUTHORITY="$host_xauth" xauth nlist "$x_display" 2>/dev/null \
                | sed -e 's/^..../ffff/' \
                | xauth -f "$codebox_xauth" nmerge - 2>/dev/null \
                && [ -s "$codebox_xauth" ]; then
            DISPLAY_ARGS+=(
                -e XAUTHORITY="$container_xauth"
                -v "$codebox_xauth:$container_xauth:ro"
            )
        else
            rm -f "$codebox_xauth"
            echo "⚠️  Warning: could not extract an X11 cookie for $x_display; clipboard access may fail"
        fi
    elif [ -f "$host_xauth" ]; then
        echo "⚠️  Warning: xauth not found on host; mounting $host_xauth as-is (may not match container host name)"
        DISPLAY_ARGS+=(
            -e XAUTHORITY="$container_xauth"
            -v "$host_xauth:$container_xauth:ro"
        )
    fi
}

# Fill the caller's EXCLUDE_ARGS array with docker run arguments that hide
# workspace paths from the container, and EXCLUDED_PATHS with the hidden
# workspace-relative paths. Paths come from the arguments (--exclude) and from
# <workspace>/.codeboxignore (one path or glob per line, # comments). Each
# path is covered by an empty read-only mount: a tmpfs for directories,
# /dev/null for files. .codeboxignore itself is mounted read-only so the
# container cannot change what the next launch hides.
build_exclude_args() {
    local workspace_dir="$1" container_workdir="$2"
    shift 2
    local ignore_file="$workspace_dir/.codeboxignore"
    local entries=("$@") line entry match real_ws resolved rel kind
    local candidates=() kinds=() i j skip
    EXCLUDE_ARGS=()
    EXCLUDED_PATHS=()

    if [ -f "$ignore_file" ] && [ ! -L "$ignore_file" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%$'\r'}"
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [ -z "$line" ] && continue
            [[ "$line" == \#* ]] && continue
            entries+=("$line")
        done < "$ignore_file"
    fi
    real_ws=$(realpath "$workspace_dir" 2>/dev/null || readlink -f "$workspace_dir")

    for entry in "${entries[@]}"; do
        local matches=()
        if [[ "$entry" == *[\*\?\[]* ]]; then
            while IFS= read -r -d '' match; do
                matches+=("$match")
            done < <(cd "$workspace_dir" && shopt -s nullglob && { shopt -s globstar 2>/dev/null || true; } && IFS= && for match in $entry; do printf '%s\0' "$match"; done)
            if [ ${#matches[@]} -eq 0 ]; then
                echo "⚠️  Warning: exclude pattern '$entry' matches nothing; skipping"
                continue
            fi
        else
            matches=("$entry")
        fi

        for match in "${matches[@]}"; do
            case "$match" in
                /*) ;;
                *) match="$workspace_dir/$match" ;;
            esac
            if [ ! -e "$match" ]; then
                echo "⚠️  Warning: excluded path '$entry' does not exist; skipping"
                continue
            fi
            resolved=$(realpath "$match" 2>/dev/null || readlink -f "$match")
            if [ "$resolved" = "$real_ws" ]; then
                exit_error "🛑 Error: cannot exclude the workspace root ('$entry')"
            fi
            case "$resolved" in
                "$real_ws"/*) rel="${resolved#"$real_ws"/}" ;;
                *) exit_error "🛑 Error: excluded path '$entry' resolves outside the workspace ($resolved)" ;;
            esac
            if [[ "$rel" == *:* ]]; then
                exit_error "🛑 Error: excluded path '$rel' contains ':', which Docker mounts do not support"
            fi
            kind=file
            [ -d "$resolved" ] && kind=dir
            candidates+=("$rel")
            kinds+=("$kind")
        done
    done

    for i in "${!candidates[@]}"; do
        rel="${candidates[$i]}"
        skip=false
        for j in "${!candidates[@]}"; do
            [ "$i" = "$j" ] && continue
            # Drop duplicates (keep the first) and paths inside an excluded directory
            if [ "${candidates[$j]}" = "$rel" ] && [ "$j" -lt "$i" ]; then
                skip=true
            elif [ "${kinds[$j]}" = dir ] && [[ "$rel" == "${candidates[$j]}"/* ]]; then
                skip=true
            fi
        done
        [ "$skip" = true ] && continue

        if [ "${kinds[$i]}" = dir ]; then
            EXCLUDE_ARGS+=(--tmpfs "$container_workdir/$rel:ro,size=4k,mode=0555")
        else
            EXCLUDE_ARGS+=(-v "/dev/null:$container_workdir/$rel:ro")
        fi
        EXCLUDED_PATHS+=("$rel")

        if command -v git >/dev/null 2>&1 \
            && [ -n "$(git --literal-pathspecs -C "$real_ws" ls-files -- "$rel" 2>/dev/null || true)" ]; then
            echo "⚠️  Warning: excluded path '$rel' is tracked by git; inside the container git"
            echo "    reports its files as deleted. Do not commit those deletions from codebox."
        fi
    done

    # Project files codebox reads at launch are mounted read-only so the
    # container cannot change the next launch. A symlink is never mounted:
    # Docker would mount its target, which the agent could point at any host file.
    local project_file project_path hidden
    for project_file in .codeboxignore "$PROJECT_SETTINGS_FILE"; do
        project_path="$workspace_dir/$project_file"
        if [ -L "$project_path" ]; then
            echo "⚠️  Warning: $project_file is a symlink; codebox ignores it and does not mount it read-only"
            continue
        fi
        [ -f "$project_path" ] || continue
        hidden=false
        for rel in "${EXCLUDED_PATHS[@]}"; do
            [ "$rel" = "$project_file" ] && hidden=true
        done
        if [ "$hidden" = false ]; then
            EXCLUDE_ARGS+=(-v "$project_path:$container_workdir/$project_file:ro")
        fi
    done
}

# Per-project settings: KEY=VALUE lines in .codebox.env at the project root,
# read on the host at launch (the container sees the file read-only). Only
# keys in PROJECT_SETTINGS_KEYS are honoured; they override .env, and a shell
# variable overrides both.
PROJECT_SETTINGS_FILE=".codebox.env"
PROJECT_SETTINGS_KEYS=(GPU_ENABLED)

# Warn once about lines of the project settings file that codebox ignores
check_project_settings() {
    local file="$1/$PROJECT_SETTINGS_FILE" line key known
    [ -f "$file" ] && [ ! -L "$file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        [ -z "$line" ] && continue
        [[ "$line" == \#* ]] && continue
        if [[ ! "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]]; then
            echo "⚠️  Warning: $PROJECT_SETTINGS_FILE: ignoring line '$line' (expected KEY=VALUE)"
            continue
        fi
        key="${BASH_REMATCH[1]}"
        known=false
        for k in "${PROJECT_SETTINGS_KEYS[@]}"; do
            [ "$k" = "$key" ] && known=true
        done
        if [ "$known" = false ]; then
            echo "⚠️  Warning: $PROJECT_SETTINGS_FILE: ignoring $key (a project can only set: ${PROJECT_SETTINGS_KEYS[*]})"
        fi
    done < "$file"
}

# Print a key from the project settings file (empty if missing or not allowed),
# unquoted like read_env_value
read_project_value() {
    local file="$1/$PROJECT_SETTINGS_FILE" key="$2" value k allowed=false
    for k in "${PROJECT_SETTINGS_KEYS[@]}"; do
        [ "$k" = "$key" ] && allowed=true
    done
    [ "$allowed" = true ] && [ -f "$file" ] && [ ! -L "$file" ] || return 0
    value=$(grep -m1 "^[[:space:]]*${key}=" "$file" 2>/dev/null | cut -d= -f2- || true)
    value="${value%$'\r'}"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    if [ ${#value} -ge 2 ]; then
        case "$value" in
            \"*\"|\'*\') value="${value:1:${#value}-2}" ;;
        esac
    fi
    printf '%s\n' "$value"
}

# Set GPU_ARGS (docker run arguments) and GPU_KIND (nvidia, intel, amd or dri)
# for GPU_TYPE $1: auto (NVIDIA when the NVIDIA Container Toolkit can use it,
# otherwise the /dev/dri render devices), nvidia or dri. Warns and leaves both
# empty when no usable GPU is found.
build_gpu_args() {
    local type="$1" nvidia_gpu=false toolkit=false dev gid vendor
    local gids=()
    GPU_ARGS=()
    GPU_KIND=""

    # Linux drivers create the device files. WSL2 has none: the GPU comes
    # through /dev/dxg, and the Windows NVIDIA driver provides libcuda and
    # nvidia-smi in /usr/lib/wsl/lib (not always on PATH)
    local smi
    if [ -e /dev/nvidiactl ] || [ -e /proc/driver/nvidia/version ]; then
        nvidia_gpu=true
    elif [ -e /dev/dxg ] && compgen -G "/usr/lib/wsl/lib/libcuda.so*" >/dev/null; then
        nvidia_gpu=true
    else
        for smi in nvidia-smi /usr/lib/wsl/lib/nvidia-smi nvidia-smi.exe; do
            if command -v "$smi" >/dev/null 2>&1 && "$smi" -L 2>/dev/null | grep -q '^GPU '; then
                nvidia_gpu=true
                break
            fi
        done
    fi
    if command -v nvidia-container-cli >/dev/null 2>&1 \
        || command -v nvidia-container-runtime-hook >/dev/null 2>&1 \
        || docker info 2>/dev/null | grep -Eq '^ *Runtimes:.* nvidia( |$)|nvidia\.com/gpu'; then
        toolkit=true
    fi
    if [ "$type" = nvidia ] || { [ "$type" = auto ] && [ "$nvidia_gpu" = true ]; }; then
        if [ "$nvidia_gpu" = true ] && [ "$toolkit" = true ]; then
            # graphics adds the driver's OpenGL/EGL/Vulkan libraries, compute CUDA/OptiX
            GPU_ARGS=(--gpus all -e NVIDIA_DRIVER_CAPABILITIES=compute,utility,graphics)
            GPU_KIND=nvidia
            return 0
        fi
        if [ "$nvidia_gpu" = false ]; then
            echo "⚠️  Warning: GPU_TYPE=nvidia but no NVIDIA driver was found on this machine"
        else
            echo "⚠️  Warning: found an NVIDIA GPU but not the NVIDIA Container Toolkit, which Docker needs to pass it"
            echo "    through: https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/"
        fi
        if [ "$type" = nvidia ]; then
            echo "    Starting without a GPU."
            return 0
        fi
    fi

    local nodes=()
    for dev in /dev/dri/renderD* /dev/dri/card*; do
        [ -c "$dev" ] && nodes+=("$dev")
    done
    if [ ${#nodes[@]} -eq 0 ]; then
        echo "⚠️  Warning: GPU_ENABLED=true but no usable GPU was found (no NVIDIA GPU listed by nvidia-smi or"
        echo "    driver files, no /dev/dri devices); starting without a GPU"
        return 0
    fi
    GPU_ARGS=(--device /dev/dri)
    vendor=$(cat /sys/class/drm/renderD128/device/vendor 2>/dev/null || true)
    case "$vendor" in
        0x8086) GPU_KIND=intel ;;
        0x1002) GPU_KIND=amd ;;
        *) GPU_KIND=dri ;;
    esac
    # AMD compute (ROCm/HIP) also needs the kernel fusion driver
    if [ "$GPU_KIND" = amd ] && [ -c /dev/kfd ]; then
        GPU_ARGS+=(--device /dev/kfd)
        nodes+=(/dev/kfd)
    fi
    # With all capabilities dropped, access follows the device files' groups
    # (render, video): add their host group IDs to the container user
    for dev in "${nodes[@]}"; do
        gid=$(stat -c %g "$dev" 2>/dev/null) || continue
        [ "$gid" = 0 ] && continue
        [[ " ${gids[*]} " == *" $gid "* ]] && continue
        gids+=("$gid")
        GPU_ARGS+=(--group-add "$gid")
    done
}

# Set OC_STATE_INSTANCE_DIR (caller's local) to a host state directory private
# to this launch. OpenCode v2 registers its background service in
# <state>/service.json with a container-local URL and PID; sharing that file
# between containers makes every instance kill and replace the others'
# service. The directory is keyed by workspace path so UI state (prompt
# history, recent models, open session tabs) persists per project; a numbered
# slot is used when a running container already mounts it. Files missing from
# the instance are seeded from the project's main slot, or from the shared
# state root. With isolate=true only settings (no prompt history, recent
# files or tabs, which span projects) are seeded from the shared state root.
resolve_oc_state_instance_dir() {
    local state_root="$1" workspace_dir="$2" workspace_name="$3" isolate="${4:-false}"
    local key base dir n=1 mounted file seed_src seed_files
    key=$(workspace_history_key "$workspace_dir" "$workspace_name")
    base="$state_root/instances/$key"
    mounted=$(docker ps -q 2>/dev/null \
        | xargs -r docker inspect --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' 2>/dev/null || true)
    dir="$base"
    while grep -qxF "$dir" <<< "$mounted"; do
        n=$((n + 1))
        dir="${base}-${n}"
    done
    seed_src="$state_root"
    if [ "$dir" != "$base" ] && [ -d "$base" ]; then
        seed_src="$base"
    fi
    mkdir -p "$dir"
    seed_files=(kv.json model.json prompt-history.jsonl frecency.jsonl
        latest/tui/tabs.json latest/tui/session-list.json latest/tui/highlights.json)
    if [ "$isolate" = true ]; then
        if [ "$seed_src" = "$state_root" ]; then
            seed_files=(kv.json model.json latest/tui/highlights.json)
            # Nothing from other projects was copied, so nothing to clean
            [ -e "$dir/prompt-history.jsonl" ] || [ -e "$dir/frecency.jsonl" ] \
                || [ -e "$dir/latest/tui/tabs.json" ] || : > "$dir/.codebox-isolated"
        else
            seed_files+=(.codebox-isolated)
        fi
    fi
    for file in "${seed_files[@]}"; do
        if [ -f "$seed_src/$file" ] && [ ! -e "$dir/$file" ]; then
            mkdir -p "$(dirname "$dir/$file")"
            cp -p "$seed_src/$file" "$dir/$file"
        fi
    done
    # Mount points for the shared lock directory (created here so Docker does
    # not create them as root)
    mkdir -p "$dir/locks" "$state_root/locks"
    OC_STATE_INSTANCE_DIR="$dir"
}

# Print the per-workspace key: <folder name>-<checksum of the host path>
workspace_history_key() {
    local slug
    slug=$(printf '%s' "$2" | tr -c 'A-Za-z0-9._-' '_')
    printf '%s-%s' "$slug" "$(printf '%s' "$1" | cksum | cut -d' ' -f1)"
}

# Run history-migrate.py (baked into IMAGE) in a short-lived container, as
# the user with no capabilities and no network. Arguments: mounts as
# SRC:DST pairs, then "--", then the script's arguments.
_history_migrate() {
    local image="$1" mounts=()
    shift
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do
        mounts+=(-v "$1")
        shift
    done
    shift
    docker run --rm \
        --user "$(id -u):$(id -g)" \
        --cap-drop ALL \
        --security-opt no-new-privileges \
        --network none \
        "${mounts[@]}" \
        --entrypoint python3 \
        "$image" -I /usr/local/lib/codebox/history-migrate.py "$@"
}

# Write DIR/.codebox-history with the history key; entrypoint.sh refuses to
# start unless every private history mount shows it. Rewritten at each
# launch so age-based cleanups (Claude Code) never remove it.
_history_mark() {
    printf '%s\n' "$HISTORY_KEY" > "$1/.codebox-history"
}

# HISTORY_ISOLATION=workspace: give this workspace private copies of its
# OpenCode data dir and Claude Code history, copied once from the shared host
# stores (which are left untouched), and set the mount arguments. Sets the
# caller's HISTORY_KEY, HISTORY_DIR, OC_DATA_MOUNT_ARGS,
# CLAUDE_HISTORY_MOUNT_ARGS and HISTORY_CHECK_DIRS (container paths whose
# marker entrypoint.sh checks). Logins stay shared: auth.json is mounted from
# the shared data dir, and Claude Code's credentials and settings stay in the
# shared config dir.
prepare_history_isolation() {
    local image="$1" claude_src="$2"
    local home="/home/${USERNAME}" oc_private claude_private tmp file d

    HISTORY_KEY=$(workspace_history_key "$WORKSPACE_DIR" "$(basename "$WORKSPACE_DIR")")
    HISTORY_DIR="$HOME/.local/share/codebox/history/$HISTORY_KEY"
    mkdir -p "$HISTORY_DIR"
    chmod 700 "$HOME/.local/share/codebox/history" "$HISTORY_DIR"

    # State dir created before isolation: seeded from the shared state
    if [ -n "$OC_STATE_INSTANCE_DIR" ] && [ ! -e "$OC_STATE_INSTANCE_DIR/.codebox-isolated" ]; then
        _history_migrate "$image" "$OC_STATE_INSTANCE_DIR:/state" -- state /state "$CONTAINER_WORKDIR" \
            || exit_error "🛑 Error: could not clean the OpenCode state in $OC_STATE_INSTANCE_DIR
   Set HISTORY_ISOLATION=shared to start without history isolation."
        : > "$OC_STATE_INSTANCE_DIR/.codebox-isolated"
    fi

    # OpenCode data dir. Migrated into a temporary dir and renamed, so a
    # concurrent launch or an interrupted copy never leaves a partial one.
    oc_private="$HISTORY_DIR/opencode${OC_DIR_SUFFIX}"
    if [ ! -e "$oc_private/.codebox-history" ]; then
        echo "📚 Copying this workspace's OpenCode history out of the shared store (one time)..."
        tmp="$HISTORY_DIR/.opencode${OC_DIR_SUFFIX}.tmp.$$"
        rm -rf "$tmp"
        mkdir -p "$tmp"
        if ! _history_migrate "$image" "$HOST_OC_DATA:/src" "$tmp:/dst" -- opencode /src /dst "$CONTAINER_WORKDIR"; then
            rm -rf "$tmp"
            exit_error "🛑 Error: could not copy this workspace's OpenCode history from $HOST_OC_DATA
   Set HISTORY_ISOLATION=shared to start without history isolation."
        fi
        _history_mark "$tmp"
        # A dir without the marker is not one of ours: keep it aside
        if [ -e "$oc_private" ] && [ ! -e "$oc_private/.codebox-history" ]; then
            mv "$oc_private" "$oc_private.old.$$"
        fi
        if [ -e "$oc_private" ]; then
            rm -rf "$tmp"
        else
            mv "$tmp" "$oc_private"
        fi
        echo ""
    fi
    _history_mark "$oc_private"
    OC_DATA_MOUNT_ARGS=(-v "${oc_private}:${home}/.local/share/opencode")
    HISTORY_CHECK_DIRS="${home}/.local/share/opencode"
    # Shared logins. Mount points are created here so Docker does not create
    # them as root.
    for file in auth.json mcp-auth.json; do
        if [ "$file" = auth.json ] && [ ! -e "$HOST_OC_DATA/$file" ]; then
            (umask 077; printf '{}\n' > "$HOST_OC_DATA/$file")
        fi
        if [ -f "$HOST_OC_DATA/$file" ]; then
            [ -f "$oc_private/$file" ] || (umask 077; : > "$oc_private/$file")
            OC_DATA_MOUNT_ARGS+=(-v "$HOST_OC_DATA/$file:${home}/.local/share/opencode/$file")
        fi
    done

    # Claude Code: the config dir stays shared; its history paths are covered
    # with per-workspace ones. A custom config dir gets its own copy.
    CLAUDE_HISTORY_MOUNT_ARGS=()
    [ -n "$claude_src" ] || return 0
    if [ "$claude_src" = "$HOME/.claude" ]; then
        claude_private="$HISTORY_DIR/claude"
    else
        claude_private="$HISTORY_DIR/claude-$(printf '%s' "$claude_src" | cksum | cut -d' ' -f1)"
    fi
    # Revision of the Claude Code copy: a copy made by an older revision is
    # completed once (rev 2 added the workspace's subdirectories).
    local claude_copy_rev=2
    if [ -e "$claude_private/.codebox-history" ] \
            && [ "$(cat "$claude_private/.codebox-copy-rev" 2>/dev/null)" != "$claude_copy_rev" ]; then
        echo "📚 Adding this workspace's subfolder Claude Code history from the shared store (one time)..."
        _history_migrate "$image" "$claude_src:/src:ro" "$claude_private:/dst" "$WORKSPACE_DIR:$CONTAINER_WORKDIR:ro" \
            -- claude /src /dst "$CONTAINER_WORKDIR" \
            || exit_error "🛑 Error: could not copy this workspace's Claude Code history from $claude_src
   Set HISTORY_ISOLATION=shared to start without history isolation."
        printf '%s\n' "$claude_copy_rev" > "$claude_private/.codebox-copy-rev"
        echo ""
    fi
    if [ ! -e "$claude_private/.codebox-history" ]; then
        echo "📚 Copying this workspace's Claude Code history out of the shared store (one time)..."
        tmp="$HISTORY_DIR/.$(basename "$claude_private").tmp.$$"
        rm -rf "$tmp"
        mkdir -p "$tmp"
        if ! _history_migrate "$image" "$claude_src:/src:ro" "$tmp:/dst" "$WORKSPACE_DIR:$CONTAINER_WORKDIR:ro" \
                -- claude /src /dst "$CONTAINER_WORKDIR"; then
            rm -rf "$tmp"
            exit_error "🛑 Error: could not copy this workspace's Claude Code history from $claude_src
   Set HISTORY_ISOLATION=shared to start without history isolation."
        fi
        _history_mark "$tmp"
        printf '%s\n' "$claude_copy_rev" > "$tmp/.codebox-copy-rev"
        # A dir without the marker is not one of ours: keep it aside
        if [ -e "$claude_private" ] && [ ! -e "$claude_private/.codebox-history" ]; then
            mv "$claude_private" "$claude_private.old.$$"
        fi
        if [ -e "$claude_private" ]; then
            rm -rf "$tmp"
        else
            mv "$tmp" "$claude_private"
        fi
        echo ""
    fi
    _history_mark "$claude_private"
    for d in projects sessions shell-snapshots paste-cache file-history todos plans session-env; do
        mkdir -p "$claude_private/$d" "$claude_src/$d"
        _history_mark "$claude_private/$d"
        CLAUDE_HISTORY_MOUNT_ARGS+=(-v "$claude_private/$d:${home}/.claude/$d")
        HISTORY_CHECK_DIRS="$HISTORY_CHECK_DIRS"$'\n'"${home}/.claude/$d"
    done
    [ -e "$claude_private/history.jsonl" ] || (umask 077; : > "$claude_private/history.jsonl")
    [ -e "$claude_src/history.jsonl" ] || (umask 077; : > "$claude_src/history.jsonl")
    CLAUDE_HISTORY_MOUNT_ARGS+=(-v "$claude_private/history.jsonl:${home}/.claude/history.jsonl")
    CLAUDE_HISTORY_PRIVATE="$claude_private"
}

# OpenCode Docker script - run from any directory
# Usage: codebox [options] [tool-arguments]
#        codebox exchange status|stop [NET]|audit [--net NET] [--alias A] [--name TEXT] [--json]
#                           Manage the file exchange of PROJECT_NETWORK instances
#        codebox tools recipes|install NAME[@VERSION]|list|default NAME@VERSION|remove NAME@VERSION|path
#        codebox tools service status|stop, codebox tools audit [--name TEXT] [--instance NAME] [--json]
#                           Manage the shared tools store (read-only for agents) and the
#                           service agents install catalog tools through
# Options:
#   -n, --name NAME    Use NAME as the container root directory (temporary override)
#   -u, --update       Rebuild docker and update OpenCode before starting container
#   -b, --bash         Open an interactive bash session instead of running a tool
#   -o, --oauth        Enable OAuth callback port (127.0.0.1:1455) for OpenAI sign-in
#   -p, --prune        Prune unused Docker build cache and dangling images before start
#   -a, --agy          Launch Antigravity CLI (agy) instead of OpenCode
#   -c, --claude       Launch Claude Code CLI instead of OpenCode
#       --claude-config DIR  Use DIR as the host Claude config dir (overrides HOST_CLAUDE_CONFIG_DIR)
#       --opencode     Launch OpenCode (overrides DEFAULT_LAUNCHER)
#       --standalone   Start OpenCode v2 with --standalone (overrides OPENCODE_V2_STANDALONE)
#       --no-standalone  Start OpenCode v2 without --standalone (overrides OPENCODE_V2_STANDALONE)
#   -e, --expose       Let other codebox instances on PROJECT_NETWORK send prompts to this one (v2)
#       --alias NAME   Name of this instance on PROJECT_NETWORK (default: workspace folder name)
#       --exclude PATH Hide a workspace file or folder from the container (repeatable;
#                      also read from <workspace>/.codeboxignore)
#   -f, --force        Continue even in protected directories
#   -h, --help         Show this help and tool help
#
# Launcher selection (DEFAULT_LAUNCHER in .env, default: opencode):
#   opencode | agy | claude. Per-session flags take precedence.
#
# Channel selection (OPENCODE_CHANNEL in .env, default: v1):
#   v1 = stable OpenCode; v2 = beta OpenCode. Switching channels rewrites the
#   image (build-time toggle), so it is configured in .env rather than a flag.
#   With v2, OPENCODE_V2_STANDALONE=true (default: false) starts OpenCode with
#   --standalone; override per session with --standalone / --no-standalone.
main() {
    # Path to your OpenCode Docker installation (script directory)
    local SCRIPT_SOURCE="${BASH_SOURCE[0]}"
    local SCRIPT_PATH=""
    if command -v realpath >/dev/null 2>&1; then
        SCRIPT_PATH=$(realpath "$SCRIPT_SOURCE")
    else
        SCRIPT_PATH=$(readlink -f "$SCRIPT_SOURCE")
    fi
    local OPENCODE_DOCKER_DIR="$(dirname "$SCRIPT_PATH")"

    if [ -z "$OPENCODE_DOCKER_DIR" ]; then
        exit_error "🛑 Error: failed to resolve OpenCode Docker directory"
    fi

    if [ "${1:-}" = "exchange" ]; then
        shift
        command -v docker >/dev/null 2>&1 || exit_error "🛑 Error: Docker is not installed or not on PATH."
        exchange_command "$@"
        exit 0
    fi
    if [ "${1:-}" = "tools" ]; then
        shift
        command -v docker >/dev/null 2>&1 || exit_error "🛑 Error: Docker is not installed or not on PATH."
        tools_command "$@"
        exit 0
    fi

    # Parse command line arguments first
    local CLI_CODEBOX_NAME=""
    local OPENCODE_ARGS=()
    local UPDATE_REQUESTED=false
    local HELP_REQUESTED=false
    local BASH_MODE=false
    local FORCE_MODE=false
    local OAUTH_ENABLED=false
    local PRUNE_REQUESTED=false
    local AGY_MODE=false
    local CLAUDE_MODE=false
    local CLI_CLAUDE_CONFIG_DIR=""
    local OPENCODE_MODE=false
    local STANDALONE_OVERRIDE=""
    local EXPOSE_MODE=false
    local CLI_ALIAS=""
    local CLI_EXCLUDES=()

    while [[ $# -gt 0 ]]; do
        case $1 in
            -n|--name)
                CLI_CODEBOX_NAME="$2"
                shift 2
                ;;
            -u|--update)
                UPDATE_REQUESTED=true
                shift
                ;;
            -b|--bash)
                BASH_MODE=true
                shift
                ;;
            -o|--oauth)
                OAUTH_ENABLED=true
                shift
                ;;
            -p|--prune)
                PRUNE_REQUESTED=true
                shift
                ;;
            -a|--agy)
                AGY_MODE=true
                shift
                ;;
            -c|--claude)
                CLAUDE_MODE=true
                shift
                ;;
            --claude-config)
                [ $# -ge 2 ] || exit_error "🛑 Error: --claude-config requires a directory argument"
                CLI_CLAUDE_CONFIG_DIR="$2"
                shift 2
                ;;
            --opencode)
                OPENCODE_MODE=true
                shift
                ;;
            --standalone)
                STANDALONE_OVERRIDE=true
                shift
                ;;
            --no-standalone)
                STANDALONE_OVERRIDE=false
                shift
                ;;
            -e|--expose)
                EXPOSE_MODE=true
                shift
                ;;
            --alias)
                [ $# -ge 2 ] || exit_error "🛑 Error: --alias requires a name argument"
                CLI_ALIAS="$2"
                shift 2
                ;;
            --exclude)
                [ $# -ge 2 ] || exit_error "🛑 Error: --exclude requires a path argument"
                CLI_EXCLUDES+=("$2")
                shift 2
                ;;
            -f|--force)
                FORCE_MODE=true
                shift
                ;;
            -h|--help)
                HELP_REQUESTED=true
                OPENCODE_ARGS+=("$1")
                shift
                ;;
            *)
                OPENCODE_ARGS+=("$1")
                shift
                ;;
        esac
    done

    if [ "$HELP_REQUESTED" = true ]; then
        echo "---------------------------------------------------------------"
        echo "📦 codebox - OpenCode Docker Launcher"
        echo "---------------------------------------------------------------"
        echo "Usage: codebox [options] [tool-arguments]"
        echo "       codebox exchange status|stop [NET]|audit [--net NET] [--alias A] [--name TEXT] [--json]"
        echo "       codebox tools recipes|install NAME[@VERSION]|list|default NAME@VERSION|remove NAME@VERSION|path"
        echo "       codebox tools prune [--keep N] [--dry-run] [--yes], codebox tools repair"
        echo "       codebox tools proposals [--json]|show ID|approve ID [--force]|reject ID"
        echo "       codebox tools service status|stop, codebox tools audit [--name TEXT] [--instance NAME] [--json]"
        echo "Options:"
        echo "  -n, --name NAME    Use NAME as the container root directory (temporary override)"
        echo "  -u, --update       Rebuild docker and update OpenCode before starting container"
        echo "  -b, --bash         Open an interactive bash session instead of running a tool"
        echo "  -o, --oauth        Enable OAuth callback port (127.0.0.1:1455) for OpenAI sign-in"
        echo "  -p, --prune        Prune unused Docker build cache and dangling images before start"
        echo "  -a, --agy          Launch Antigravity CLI (agy) instead of OpenCode"
        echo "  -c, --claude       Launch Claude Code CLI instead of OpenCode"
        echo "      --claude-config DIR  Use DIR as the host Claude config dir (overrides HOST_CLAUDE_CONFIG_DIR)"
        echo "      --opencode     Launch OpenCode (overrides DEFAULT_LAUNCHER)"
        echo "      --standalone   Start OpenCode v2 with --standalone (overrides OPENCODE_V2_STANDALONE)"
        echo "      --no-standalone  Start OpenCode v2 without --standalone (overrides OPENCODE_V2_STANDALONE)"
        echo "  -e, --expose       Let other codebox instances on PROJECT_NETWORK send prompts to this one (v2)"
        echo "      --alias NAME   Name of this instance on PROJECT_NETWORK (default: workspace folder name)"
        echo "      --exclude PATH Hide a workspace file or folder from the container (repeatable;"
        echo "                     also read from <workspace>/.codeboxignore)"
        echo "  -f, --force        Continue even in protected directories"
        echo "  -h, --help         Show this help and tool help"
        echo "---------------------------------------------------------------"
        echo "Launcher (set DEFAULT_LAUNCHER in .env): opencode (default), agy, claude"
        echo "Channel  (set OPENCODE_CHANNEL in .env): v1 = stable (default), v2 = beta"
        echo "v2 start (set OPENCODE_V2_STANDALONE in .env): false (default) or true"
        echo "Runtime  (set CODEBOX_RUNTIME in .env): default runc, or sysbox-runc"
        echo "Docker   (set ENABLE_DOCKER in .env): isolated Docker inside codebox (runs under sysbox-runc)"
        echo "Exchange (set EXCHANGE_ENABLED in .env): file sharing on PROJECT_NETWORK, true (default) or false"
        echo "         manage it with: codebox exchange status|stop [NET]|audit"
        echo "Tools    (set TOOLS_ENABLED in .env): shared tools store, read-only at $TOOLS_CONTAINER_DIR, true (default) or false"
        echo "         manage it with: codebox tools recipes|install|list|default|remove|prune|path|service|audit"
        echo "         agents install catalog tools (set TOOLS_AGENT_INSTALL in .env): true (default) or false,"
        echo "         up to TOOLS_MAX_SIZE (e.g. 50G, default unlimited), and propose recipes that you review"
        echo "         with: codebox tools proposals|show|approve|reject"
        echo "GPU      (set GPU_ENABLED in .env or the project's .codebox.env): pass the GPU through, false (default)"
        echo "         or true; GPU_TYPE in .env picks how: auto (default), nvidia (NVIDIA Container Toolkit) or dri"
        echo "---------------------------------------------------------------"
    fi

    if ! command -v docker >/dev/null 2>&1; then
        echo "---------------------------------------------------------------"
        echo "🛑 Error: Docker is not installed or not on PATH." >&2
        echo "   Install Docker and ensure the 'docker' CLI is available before running codebox." >&2
        echo "---------------------------------------------------------------"
        exit 1
    fi

    # IMPORTANT: Capture current directory BEFORE any operations
    local WORKSPACE_DIR="$PWD"
    local PROTECTED_DIRS=("$HOME")

    # Load additional protected directories from .env if present
    if [ -f "$OPENCODE_DOCKER_DIR/.env" ]; then
        local PROTECTED_DIRS_ENV=$(read_env_value PROTECTED_DIRS)
        if [ -n "$PROTECTED_DIRS_ENV" ]; then
            # Split colon-separated paths and add to PROTECTED_DIRS array
            IFS=':' read -ra ADDITIONAL_DIRS <<< "$PROTECTED_DIRS_ENV"
            for dir in "${ADDITIONAL_DIRS[@]}"; do
                if [ -n "$dir" ]; then
                    PROTECTED_DIRS+=("$dir")
                fi
            done
        fi
    fi

    # Check if running in a protected directory
    NEEDS_FORCE=false
    FORCE_REASON=""

    # Check exact matches with PROTECTED_DIRS (e.g., $HOME itself)
    for PROTECTED_DIR in "${PROTECTED_DIRS[@]}"; do
        if [ "$WORKSPACE_DIR" = "$PROTECTED_DIR" ]; then
            NEEDS_FORCE=true
            FORCE_REASON="Running in protected directory: $PROTECTED_DIR"
            break
        fi
    done

    # Check if WORKSPACE_DIR is outside $HOME (parent or sibling)
    if [ "$NEEDS_FORCE" = false ]; then
        case "$WORKSPACE_DIR" in
            "$HOME"/*)
                # Inside HOME - safe, no force needed
                ;;
            *)
                # Outside HOME - requires force
                NEEDS_FORCE=true
                FORCE_REASON="Running outside your home directory"
                ;;
        esac
    fi

    # Enforce or warn
    if [ "$NEEDS_FORCE" = true ]; then
        if [ "$FORCE_MODE" = true ]; then
            echo "---------------------------------------------------------------"
            echo "⚠️  Running in 'force' mode, use caution."
            echo "    Reason: $FORCE_REASON"
            echo "---------------------------------------------------------------"
            echo ""
        else
            echo "---------------------------------------------------------------"
            echo "⚠️  $FORCE_REASON"
            echo "    This can be dangerous. To continue anyway, rerun with:"
            echo "    codebox --force"
            echo "---------------------------------------------------------------"
            echo ""
            exit 1
        fi
    fi

    # Capture hostname and working directory name for dynamic container path
    local WORKSPACE_NAME="$(basename "$WORKSPACE_DIR")"
    local CONTAINER_HOSTNAME="$(hostname)"

    # Auto-detect current user's UID/GID
    export USER_UID=$(id -u)
    export USER_GID=$(id -g)

    # Username in container (from .env or default). The shell's USERNAME is
    # deliberately ignored: many hosts export it with the login name.
    local USERNAME=$(read_env_value USERNAME)
    USERNAME="${USERNAME:-dev}"

    # Check if OpenCode Docker directory exists
    if [ ! -d "$OPENCODE_DOCKER_DIR" ]; then
        exit_error "🛑 Error: OpenCode Docker directory not found at $OPENCODE_DOCKER_DIR"
    fi

    # Derive RELATIVE_PATH from OPENCODE_DOCKER_DIR relative to $HOME
    local RELATIVE_PATH=""
    if [[ "$OPENCODE_DOCKER_DIR" == "$HOME/"* ]]; then
        RELATIVE_PATH="${OPENCODE_DOCKER_DIR#"$HOME"/}"
        if [ -z "$RELATIVE_PATH" ]; then
            exit_error "🛑 Error: OPENCODE_DOCKER_DIR must be inside \$HOME and include at least one subdirectory"
        fi
    else
        exit_error "🛑 Error: OPENCODE_DOCKER_DIR must be under \$HOME to derive RELATIVE_PATH"
    fi

    # Resolve the OpenCode release channel (v1 = stable, v2 = beta).
    # The channel is a build-time toggle: switching it rewrites the image.
    local OPENCODE_CHANNEL=$(read_env_value OPENCODE_CHANNEL)
    OPENCODE_CHANNEL="${OPENCODE_CHANNEL:-v1}"
    if [ "$OPENCODE_CHANNEL" != "v1" ] && [ "$OPENCODE_CHANNEL" != "v2" ]; then
        exit_error "🛑 Error: OPENCODE_CHANNEL must be 'v1' or 'v2' (got: $OPENCODE_CHANNEL)"
    fi

    # Whether OpenCode v2 starts with --standalone (runtime option, no rebuild).
    # Priority: 1. --standalone/--no-standalone flags, 2. .env, 3. false
    local OPENCODE_V2_STANDALONE=$(read_env_value OPENCODE_V2_STANDALONE)
    OPENCODE_V2_STANDALONE="${OPENCODE_V2_STANDALONE:-false}"
    if [ "$OPENCODE_V2_STANDALONE" != "true" ] && [ "$OPENCODE_V2_STANDALONE" != "false" ]; then
        exit_error "🛑 Error: OPENCODE_V2_STANDALONE must be 'true' or 'false' (got: $OPENCODE_V2_STANDALONE)"
    fi
    if [ -n "$STANDALONE_OVERRIDE" ]; then
        OPENCODE_V2_STANDALONE="$STANDALONE_OVERRIDE"
    fi

    # OpenCode v2 uses isolated host data/state/cache dirs so it cannot mutate
    # the v1 session database or other stable data.
    local OC_DIR_SUFFIX=""
    if [ "$OPENCODE_CHANNEL" = "v2" ]; then
        OC_DIR_SUFFIX="2"
    fi
    local HOST_OC_DATA="$HOME/.local/share/opencode${OC_DIR_SUFFIX}"
    local HOST_OC_STATE="$HOME/.local/state/opencode${OC_DIR_SUFFIX}"
    local HOST_OC_CACHE="$HOME/.cache/opencode${OC_DIR_SUFFIX}"

    # Create required host directories for OpenCode
    if [ ! -d "$HOST_OC_DATA" ] || [ ! -d "$HOST_OC_STATE" ] || [ ! -d "$HOST_OC_CACHE" ]; then
        echo "------------------------------------------------------------------------"
        echo "📁 Missing OpenCode directories used to maintain data and state across sessions..."
        if [ ! -d "$HOST_OC_DATA" ]; then
            echo "  - Creating directory  [OCData]: ${HOST_OC_DATA}"
            mkdir -p "$HOST_OC_DATA"
        fi
        if [ ! -d "$HOST_OC_STATE" ]; then
            echo "  - Creating directory [OCState]: ${HOST_OC_STATE}"
            mkdir -p "$HOST_OC_STATE"
        fi
        if [ ! -d "$HOST_OC_CACHE" ]; then
            echo "  - Creating directory [OCCache]: ${HOST_OC_CACHE}"
            mkdir -p "$HOST_OC_CACHE"
        fi
        echo "------------------------------------------------------------------------"
        echo ""
    fi

    # Session history visible to this instance: workspace = only this
    # workspace's (per-workspace copies, see prepare_history_isolation),
    # shared = every project's. Priority: 1. shell environment, 2. .env,
    # 3. workspace
    local HISTORY_ISOLATION_VALUE="${HISTORY_ISOLATION:-}"
    if [ -z "$HISTORY_ISOLATION_VALUE" ]; then
        HISTORY_ISOLATION_VALUE=$(read_env_value HISTORY_ISOLATION)
    fi
    HISTORY_ISOLATION_VALUE="${HISTORY_ISOLATION_VALUE:-workspace}"
    if [ "$HISTORY_ISOLATION_VALUE" != "workspace" ] && [ "$HISTORY_ISOLATION_VALUE" != "shared" ]; then
        exit_error "🛑 Error: HISTORY_ISOLATION must be 'workspace' or 'shared' (got: $HISTORY_ISOLATION_VALUE)"
    fi

    # OpenCode v2 gets a per-instance state directory so concurrent containers
    # do not fight over the background service registration (service.json).
    # With history isolation, v1 gets one too, so prompt history stays per
    # workspace. The lock directory stays shared, as before.
    local OC_STATE_INSTANCE_DIR=""
    local STATE_MOUNT_ARGS=(-v "${HOST_OC_STATE}:/home/${USERNAME}/.local/state/opencode")
    if [ "$OPENCODE_CHANNEL" = "v2" ] || [ "$HISTORY_ISOLATION_VALUE" = "workspace" ]; then
        resolve_oc_state_instance_dir "$HOST_OC_STATE" "$WORKSPACE_DIR" "$(basename "$WORKSPACE_DIR")" \
            "$([ "$HISTORY_ISOLATION_VALUE" = "workspace" ] && echo true || echo false)"
        STATE_MOUNT_ARGS=(
            -v "${OC_STATE_INSTANCE_DIR}:/home/${USERNAME}/.local/state/opencode"
            -v "${HOST_OC_STATE}/locks:/home/${USERNAME}/.local/state/opencode/locks"
        )
    fi

    # Check if .env exists
    if [ ! -f "$OPENCODE_DOCKER_DIR/.env" ]; then
        echo "------------------------------------------------------------------------"
        echo "⚠️  Warning: .env file not found at $OPENCODE_DOCKER_DIR/.env"
        echo "    - Creating .env from $OPENCODE_DOCKER_DIR/.env.example..."
        if [ ! -f "$OPENCODE_DOCKER_DIR/.env.example" ]; then
            exit_error "🛑 Error: .env.example not found at $OPENCODE_DOCKER_DIR/.env.example"
        fi
        cp "$OPENCODE_DOCKER_DIR/.env.example" "$OPENCODE_DOCKER_DIR/.env"
        echo ""
        echo "📝  Please edit .env and add your API keys (if needed) before continuing"
        echo "    - Edit: vim $OPENCODE_DOCKER_DIR/.env"
        echo "    - Or: rerun codebox now to use the default settings"
        echo "------------------------------------------------------------------------"
        echo ""
        exit 1
    fi

    # Load CODEBOX_NAME from .env if not already set in environment
    # Priority: 1. CLI argument (-n), 2. Shell environment, 3. .env file, 4. default (BOX)
    local CODEBOX_NAME=""
    if [ -n "$CLI_CODEBOX_NAME" ]; then
        CODEBOX_NAME="$CLI_CODEBOX_NAME"
    elif [ -n "${CODEBOX_NAME_ENV:-}" ]; then
        # Allow persistent setting via CODEBOX_NAME_ENV to avoid pollution
        CODEBOX_NAME="${CODEBOX_NAME_ENV}"
    else
        CODEBOX_NAME=$(read_env_value CODEBOX_NAME)
    fi
    CODEBOX_NAME="${CODEBOX_NAME:-BOX}"
    local CONTAINER_WORKDIR="/${CODEBOX_NAME}/${CONTAINER_HOSTNAME}/${WORKSPACE_NAME}"

    # Workspace paths hidden from the container (--exclude and .codeboxignore)
    local EXCLUDE_ARGS=() EXCLUDED_PATHS=()
    build_exclude_args "$WORKSPACE_DIR" "$CONTAINER_WORKDIR" "${CLI_EXCLUDES[@]}"

    # Claude Code CLI build settings (from .env)
    local ENABLE_CLAUDE_CLI=$(read_env_value ENABLE_CLAUDE_CLI)
    ENABLE_CLAUDE_CLI="${ENABLE_CLAUDE_CLI:-false}"
    local CLAUDE_CODE_VERSION=$(read_env_value CLAUDE_CODE_VERSION)
    CLAUDE_CODE_VERSION="${CLAUDE_CODE_VERSION:-latest}"

    # Determine which launcher to run: opencode, agy, or claude
    # Priority: 1. explicit flags (--opencode/--claude/--agy), 2. DEFAULT_LAUNCHER
    # in .env, 3. opencode (default)
    local DEFAULT_LAUNCHER=$(read_env_value DEFAULT_LAUNCHER)
    DEFAULT_LAUNCHER="${DEFAULT_LAUNCHER:-opencode}"
    case "$DEFAULT_LAUNCHER" in
        opencode|agy|claude) ;;
        *)
            exit_error "🛑 Error: DEFAULT_LAUNCHER must be 'opencode', 'agy', or 'claude' (got: $DEFAULT_LAUNCHER)"
            ;;
    esac
    local LAUNCHER="$DEFAULT_LAUNCHER"
    if [ "$AGY_MODE" = true ]; then
        LAUNCHER="agy"
    fi
    if [ "$CLAUDE_MODE" = true ]; then
        LAUNCHER="claude"
    fi
    if [ "$OPENCODE_MODE" = true ]; then
        LAUNCHER="opencode"
    fi

    if [ "$BASH_MODE" != true ] && [ "$LAUNCHER" = "claude" ] && [ "$ENABLE_CLAUDE_CLI" != "true" ]; then
        exit_error "🛑 Error: Claude Code CLI is not installed in the image.
   Set ENABLE_CLAUDE_CLI=true in .env, then run: codebox --update"
    fi

    # Standalone mode only applies when launching OpenCode on the v2 channel
    local USE_STANDALONE=false
    if [ "$OPENCODE_V2_STANDALONE" = "true" ] && [ "$OPENCODE_CHANNEL" = "v2" ] \
        && [ "$BASH_MODE" != true ] && [ "$LAUNCHER" = "opencode" ]; then
        USE_STANDALONE=true
    elif [ -n "$STANDALONE_OVERRIDE" ] && { [ "$OPENCODE_CHANNEL" != "v2" ] || [ "$BASH_MODE" = true ] || [ "$LAUNCHER" != "opencode" ]; }; then
        echo "⚠️  Warning: --standalone/--no-standalone only applies to OpenCode v2 (OPENCODE_CHANNEL=v2); ignoring"
        echo ""
    fi

    # Docker network to join. Priority: 1. PROJECT_NETWORK in the shell
    # environment, 2. PROJECT_NETWORK in .env, 3. none (default bridge)
    local PROJECT_NETWORK_VALUE="${PROJECT_NETWORK:-}"
    if [ -z "$PROJECT_NETWORK_VALUE" ]; then
        PROJECT_NETWORK_VALUE=$(read_env_value PROJECT_NETWORK)
    fi
    if [ -n "$PROJECT_NETWORK_VALUE" ] && ! docker network inspect "$PROJECT_NETWORK_VALUE" >/dev/null 2>&1; then
        exit_error "🛑 Error: Docker network '$PROJECT_NETWORK_VALUE' (PROJECT_NETWORK) does not exist.
   Create it first, then rerun codebox:
       docker network create $PROJECT_NETWORK_VALUE"
    fi

    # Docker inside the container (ENABLE_DOCKER, build-time). The private
    # daemon needs Sysbox, which isolates it from the host without --privileged.
    # Priority: 1. ENABLE_DOCKER in the shell environment, 2. .env, 3. false
    local ENABLE_DOCKER_VALUE="${ENABLE_DOCKER:-}"
    if [ -z "$ENABLE_DOCKER_VALUE" ]; then
        ENABLE_DOCKER_VALUE=$(read_env_value ENABLE_DOCKER)
    fi
    local ENABLE_DOCKER="${ENABLE_DOCKER_VALUE:-false}"
    if [ "$ENABLE_DOCKER" != "true" ] && [ "$ENABLE_DOCKER" != "false" ]; then
        exit_error "🛑 Error: ENABLE_DOCKER must be 'true' or 'false' (got: $ENABLE_DOCKER)"
    fi
    # Each variant has its own image, so switching ENABLE_DOCKER does not rebuild
    local IMAGE_NAME="opencode-dev:latest"
    if [ "$ENABLE_DOCKER" = "true" ]; then
        IMAGE_NAME="opencode-dev:docker"
    fi

    # Container runtime. Priority: 1. CODEBOX_RUNTIME in the shell environment,
    # 2. CODEBOX_RUNTIME in .env, 3. sysbox-runc when ENABLE_DOCKER=true,
    # otherwise Docker's default runtime (runc)
    local CODEBOX_RUNTIME_VALUE="${CODEBOX_RUNTIME:-}"
    if [ -z "$CODEBOX_RUNTIME_VALUE" ]; then
        CODEBOX_RUNTIME_VALUE=$(read_env_value CODEBOX_RUNTIME)
    fi
    if [ -z "$CODEBOX_RUNTIME_VALUE" ] && [ "$ENABLE_DOCKER" = "true" ]; then
        CODEBOX_RUNTIME_VALUE="sysbox-runc"
    fi
    if [ "$ENABLE_DOCKER" = "true" ]; then
        case "$CODEBOX_RUNTIME_VALUE" in
            sysbox-runc*) ;;
            *)
                exit_error "🛑 Error: ENABLE_DOCKER=true requires the Sysbox runtime to stay isolated from the host (CODEBOX_RUNTIME is '$CODEBOX_RUNTIME_VALUE').
   Unset CODEBOX_RUNTIME or set it to sysbox-runc."
                ;;
        esac
    fi
    if [ -n "$CODEBOX_RUNTIME_VALUE" ]; then
        local DOCKER_RUNTIMES
        DOCKER_RUNTIMES=$(docker info --format '{{range $name, $_ := .Runtimes}}{{println $name}}{{end}}' 2>/dev/null || true)
        if ! grep -qxF "$CODEBOX_RUNTIME_VALUE" <<< "$DOCKER_RUNTIMES"; then
            exit_error "🛑 Error: container runtime '$CODEBOX_RUNTIME_VALUE' is not registered with Docker.
   Available runtimes: $(echo $DOCKER_RUNTIMES)
   For Sysbox, install it from https://github.com/nestybox/sysbox and restart Docker."
        fi
    fi

    # GPU access. GPU_ENABLED priority: 1. shell environment, 2. the project's
    # .codebox.env, 3. .env, 4. false. GPU_TYPE says how this machine provides
    # it (a machine setting, so not a project one): 1. shell, 2. .env, 3. auto
    check_project_settings "$WORKSPACE_DIR"
    local GPU_ENABLED_VALUE="${GPU_ENABLED:-}" GPU_SOURCE="shell"
    if [ -z "$GPU_ENABLED_VALUE" ]; then
        GPU_ENABLED_VALUE=$(read_project_value "$WORKSPACE_DIR" GPU_ENABLED)
        GPU_SOURCE="$PROJECT_SETTINGS_FILE"
    fi
    if [ -z "$GPU_ENABLED_VALUE" ]; then
        GPU_ENABLED_VALUE=$(read_env_value GPU_ENABLED)
        GPU_SOURCE=".env"
    fi
    GPU_ENABLED_VALUE="${GPU_ENABLED_VALUE:-false}"
    if [ "$GPU_ENABLED_VALUE" != "true" ] && [ "$GPU_ENABLED_VALUE" != "false" ]; then
        exit_error "🛑 Error: GPU_ENABLED must be 'true' or 'false' (got: $GPU_ENABLED_VALUE from $GPU_SOURCE)"
    fi
    local GPU_TYPE_VALUE="${GPU_TYPE:-}"
    if [ -z "$GPU_TYPE_VALUE" ]; then
        GPU_TYPE_VALUE=$(read_env_value GPU_TYPE)
    fi
    GPU_TYPE_VALUE="${GPU_TYPE_VALUE:-auto}"
    case "$GPU_TYPE_VALUE" in
        auto|nvidia|dri) ;;
        *) exit_error "🛑 Error: GPU_TYPE must be 'auto', 'nvidia' or 'dri' (got: $GPU_TYPE_VALUE)" ;;
    esac
    local GPU_ARGS=() GPU_KIND=""
    if [ "$GPU_ENABLED_VALUE" = "true" ] && [ "$HELP_REQUESTED" != true ]; then
        if [ "$ENABLE_DOCKER" = "true" ]; then
            echo "⚠️  Warning: GPU_ENABLED=true is not supported with ENABLE_DOCKER=true (Sysbox); starting without a GPU"
        else
            build_gpu_args "$GPU_TYPE_VALUE"
        fi
    fi

    local DOCKER_DATA_VOLUME=$(read_env_value DOCKER_DATA_VOLUME)
    if [ "$ENABLE_DOCKER" = "true" ]; then
        if [ -n "$DOCKER_DATA_VOLUME" ] && [ -n "$(docker ps -q --filter "volume=$DOCKER_DATA_VOLUME")" ]; then
            exit_error "🛑 Error: Docker data volume '$DOCKER_DATA_VOLUME' (DOCKER_DATA_VOLUME) is in use by a running container.
   A Docker daemon's data directory cannot be shared; stop the other codebox or unset DOCKER_DATA_VOLUME."
        fi
    fi

    # Exposed mode: OpenCode serves its API on the network so other codebox
    # instances can send prompts (codebox-send). The agent still only sees
    # this container's mounts.
    local EXPOSE_ALIAS=""
    local EXPOSE_CONTAINER_NAME=""
    local EXPOSE_PORT=""
    local EXPOSE_PASSWORD_FROM_SHELL=false
    if [ "$EXPOSE_MODE" = true ]; then
        if [ "$OPENCODE_CHANNEL" != "v2" ] || [ "$BASH_MODE" = true ] || [ "$LAUNCHER" != "opencode" ]; then
            exit_error "🛑 Error: --expose requires OpenCode v2 (OPENCODE_CHANNEL=v2) launched as OpenCode (not --bash/--claude/--agy)"
        fi
        if [ -z "$PROJECT_NETWORK_VALUE" ]; then
            exit_error "🛑 Error: --expose requires a dedicated Docker network, so only containers on it can reach the server.
   Set PROJECT_NETWORK (shell or .env), for example:
       docker network create agents
       PROJECT_NETWORK=agents codebox --expose"
        fi
        if [ -z "$(read_env_value OPENCODE_SERVER_PASSWORD)" ]; then
            if [ -z "${OPENCODE_SERVER_PASSWORD:-}" ]; then
                exit_error "🛑 Error: --expose requires OPENCODE_SERVER_PASSWORD in $OPENCODE_DOCKER_DIR/.env
   Every codebox container receives it, so peers can authenticate. For example:
       echo \"OPENCODE_SERVER_PASSWORD=\$(openssl rand -hex 24)\" >> $OPENCODE_DOCKER_DIR/.env"
            fi
            EXPOSE_PASSWORD_FROM_SHELL=true
        fi
        EXPOSE_PORT=$(read_env_value CODEBOX_EXPOSE_PORT)
        EXPOSE_PORT="${EXPOSE_PORT:-4096}"
        if ! [[ "$EXPOSE_PORT" =~ ^[0-9]+$ ]] || [ "$EXPOSE_PORT" -lt 1 ] || [ "$EXPOSE_PORT" -gt 65535 ]; then
            exit_error "🛑 Error: CODEBOX_EXPOSE_PORT must be a port number (got: $EXPOSE_PORT)"
        fi
        EXPOSE_ALIAS=$(sanitize_alias "${CLI_ALIAS:-$WORKSPACE_NAME}")
        if [ -z "$EXPOSE_ALIAS" ]; then
            exit_error "🛑 Error: could not derive a network alias; pass one with --alias NAME"
        fi
        EXPOSE_CONTAINER_NAME="codebox-${EXPOSE_ALIAS}"
        if docker container inspect "$EXPOSE_CONTAINER_NAME" >/dev/null 2>&1; then
            exit_error "🛑 Error: a container named '$EXPOSE_CONTAINER_NAME' already exists (alias '$EXPOSE_ALIAS' is taken).
   Pick another one with --alias NAME"
        fi
        if grep -qxF "$EXPOSE_ALIAS" <<< "$(list_agent_aliases "$PROJECT_NETWORK_VALUE")"; then
            exit_error "🛑 Error: another codebox instance on '$PROJECT_NETWORK_VALUE' already uses the alias '$EXPOSE_ALIAS'.
   Pick another one with --alias NAME"
        fi
        # The exposed server replaces both the background service and --standalone
        USE_STANDALONE=false
    fi

    # Every instance on PROJECT_NETWORK has an alias (resolved before launch)
    if [ -n "$CLI_ALIAS" ] && [ -z "$PROJECT_NETWORK_VALUE" ]; then
        exit_error "🛑 Error: --alias names an instance on a Docker network; set PROJECT_NETWORK (shell or .env)"
    fi
    local ALIAS_BASE=""
    if [ -n "$PROJECT_NETWORK_VALUE" ] && [ "$EXPOSE_MODE" != true ]; then
        ALIAS_BASE=$(sanitize_alias "${CLI_ALIAS:-$WORKSPACE_NAME}")
        if [ -z "$ALIAS_BASE" ]; then
            exit_error "🛑 Error: could not derive a network alias; pass one with --alias NAME"
        fi
    fi

    # File exchange between instances on PROJECT_NETWORK. EXCHANGE_ENABLED
    # priority: 1. shell environment, 2. .env, 3. true. Not used when only
    # printing the tool help.
    local USE_EXCHANGE=false
    if [ -n "$PROJECT_NETWORK_VALUE" ]; then
        local EXCHANGE_ENABLED_VALUE="${EXCHANGE_ENABLED:-}"
        if [ -z "$EXCHANGE_ENABLED_VALUE" ]; then
            EXCHANGE_ENABLED_VALUE=$(read_env_value EXCHANGE_ENABLED)
        fi
        EXCHANGE_ENABLED_VALUE="${EXCHANGE_ENABLED_VALUE:-true}"
        if [ "$EXCHANGE_ENABLED_VALUE" != "true" ] && [ "$EXCHANGE_ENABLED_VALUE" != "false" ]; then
            exit_error "🛑 Error: EXCHANGE_ENABLED must be 'true' or 'false' (got: $EXCHANGE_ENABLED_VALUE)"
        fi
        if [ "$EXCHANGE_ENABLED_VALUE" = "true" ] && [ "$HELP_REQUESTED" != true ]; then
            USE_EXCHANGE=true
        fi
    fi
    if [ "$USE_EXCHANGE" = true ]; then
        EXCHANGE_PORT_VALUE=$(read_env_value EXCHANGE_PORT)
        EXCHANGE_PORT_VALUE="${EXCHANGE_PORT_VALUE:-4097}"
        if ! [[ "$EXCHANGE_PORT_VALUE" =~ ^[0-9]+$ ]] || [ "$EXCHANGE_PORT_VALUE" -lt 1 ] || [ "$EXCHANGE_PORT_VALUE" -gt 65535 ]; then
            exit_error "🛑 Error: EXCHANGE_PORT must be a port number (got: $EXCHANGE_PORT_VALUE)"
        fi
        EXCHANGE_RETENTION_VALUE=$(read_env_value EXCHANGE_RETENTION)
        if [ -n "$EXCHANGE_RETENTION_VALUE" ] && ! [[ "$EXCHANGE_RETENTION_VALUE" =~ ^[1-9][0-9]*[smhd]$ ]]; then
            exit_error "🛑 Error: EXCHANGE_RETENTION must be empty or <number><s|m|h|d>, e.g. 30d (got: $EXCHANGE_RETENTION_VALUE)"
        fi
        EXCHANGE_MAX_FILE_SIZE_VALUE=$(read_env_value EXCHANGE_MAX_FILE_SIZE)
        if [ -n "$EXCHANGE_MAX_FILE_SIZE_VALUE" ] && ! [[ "$EXCHANGE_MAX_FILE_SIZE_VALUE" =~ ^[1-9][0-9]*[KMGT]?$ ]]; then
            exit_error "🛑 Error: EXCHANGE_MAX_FILE_SIZE must be empty or <number>[K|M|G|T], e.g. 500M (got: $EXCHANGE_MAX_FILE_SIZE_VALUE)"
        fi
        EXCHANGE_IMAGE="$IMAGE_NAME"
        EXCHANGE_HOST_DIR="$HOME/.local/share/codebox/exchange/$PROJECT_NETWORK_VALUE"
    fi

    # Shared tools store, mounted read-only (resolved once the image exists).
    # TOOLS_ENABLED priority: 1. shell environment, 2. .env, 3. true
    local TOOLS_ENABLED_VALUE="${TOOLS_ENABLED:-}"
    if [ -z "$TOOLS_ENABLED_VALUE" ]; then
        TOOLS_ENABLED_VALUE=$(read_env_value TOOLS_ENABLED)
    fi
    TOOLS_ENABLED_VALUE="${TOOLS_ENABLED_VALUE:-true}"
    if [ "$TOOLS_ENABLED_VALUE" != "true" ] && [ "$TOOLS_ENABLED_VALUE" != "false" ]; then
        exit_error "🛑 Error: TOOLS_ENABLED must be 'true' or 'false' (got: $TOOLS_ENABLED_VALUE)"
    fi
    # Agents install catalog tools through the tools service.
    # TOOLS_AGENT_INSTALL priority: 1. shell environment, 2. .env, 3. true
    local TOOLS_AGENT_INSTALL_VALUE="${TOOLS_AGENT_INSTALL:-}"
    if [ -z "$TOOLS_AGENT_INSTALL_VALUE" ]; then
        TOOLS_AGENT_INSTALL_VALUE=$(read_env_value TOOLS_AGENT_INSTALL)
    fi
    TOOLS_AGENT_INSTALL_VALUE="${TOOLS_AGENT_INSTALL_VALUE:-true}"
    if [ "$TOOLS_AGENT_INSTALL_VALUE" != "true" ] && [ "$TOOLS_AGENT_INSTALL_VALUE" != "false" ]; then
        exit_error "🛑 Error: TOOLS_AGENT_INSTALL must be 'true' or 'false' (got: $TOOLS_AGENT_INSTALL_VALUE)"
    fi
    # Store size above which the service refuses agent installs (empty = unlimited)
    local TOOLS_MAX_SIZE_VALUE TOOLS_MAX_SIZE_BYTES
    resolve_tools_max_size

    # Ensure host directory for Antigravity CLI (agy) data persists across sessions
    if [ "$LAUNCHER" = "agy" ] && [ ! -d "$HOME/.gemini" ]; then
        echo "------------------------------------------------------------------------"
        echo "📁 Creating directory [AGYData]: ${HOME}/.gemini"
        mkdir -p "$HOME/.gemini"
        echo "------------------------------------------------------------------------"
        echo ""
    fi

    # Resolve a custom host Claude Code config directory (CLAUDE_CONFIG_DIR style).
    # Priority: 1. --claude-config, 2. HOST_CLAUDE_CONFIG_DIR in .env,
    # 3. CLAUDE_CONFIG_DIR in the host environment. Empty = default ~/.claude layout.
    local HOST_CLAUDE_CONFIG_DIR="$CLI_CLAUDE_CONFIG_DIR"
    if [ -z "$HOST_CLAUDE_CONFIG_DIR" ]; then
        HOST_CLAUDE_CONFIG_DIR=$(read_env_value HOST_CLAUDE_CONFIG_DIR)
    fi
    if [ -z "$HOST_CLAUDE_CONFIG_DIR" ]; then
        HOST_CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-}"
    fi
    if [ -n "$HOST_CLAUDE_CONFIG_DIR" ]; then
        HOST_CLAUDE_CONFIG_DIR="${HOST_CLAUDE_CONFIG_DIR/#\~/$HOME}"
    fi

    # Create Claude Code host directories/files so config and sessions persist
    # and can be bind-mounted (Docker mounts a missing file path as a directory).
    # A custom config directory holds its own .claude.json, so it must already exist.
    if [ "$ENABLE_CLAUDE_CLI" = "true" ] && [ -n "$HOST_CLAUDE_CONFIG_DIR" ]; then
        if [ ! -d "$HOST_CLAUDE_CONFIG_DIR" ]; then
            exit_error "🛑 Error: Claude config directory does not exist or is not a directory.
   Path: $HOST_CLAUDE_CONFIG_DIR
   Create it first, then rerun codebox:
       mkdir -p $HOST_CLAUDE_CONFIG_DIR"
        fi
        HOST_CLAUDE_CONFIG_DIR=$(cd "$HOST_CLAUDE_CONFIG_DIR" && pwd -P)
    elif [ "$ENABLE_CLAUDE_CLI" = "true" ]; then
        if [ ! -d "$HOME/.claude" ]; then
            echo "------------------------------------------------------------------------"
            echo "📁 Creating directory [ClaudeCfg]: ${HOME}/.claude"
            mkdir -p "$HOME/.claude"
            echo "------------------------------------------------------------------------"
            echo ""
        fi
        if [ -d "$HOME/.claude.json" ]; then
            exit_error "🛑 Error: ${HOME}/.claude.json is a directory; remove or rename it before running codebox."
        elif [ ! -e "$HOME/.claude.json" ]; then
            printf '{}\n' > "$HOME/.claude.json"
        fi
    fi

    if [ "$UPDATE_REQUESTED" = true ]; then
        echo "---------------------------------------------------------------"
        echo "🔄 Updating OpenCode Docker container..."
        echo "---------------------------------------------------------------"
        # Extract build args from .env
        local DOCKER_PACKAGES=$(read_env_value DOCKER_PACKAGES)
        local OPENCODE_VERSION=$(read_env_value OPENCODE_VERSION)
        local ENABLE_SNAKEMAKE_STACK=$(read_env_value ENABLE_SNAKEMAKE_STACK)
        local SNAKEMAKE_VERSION=$(read_env_value SNAKEMAKE_VERSION)
        local ENABLE_AGY=$(read_env_value ENABLE_AGY)
        OPENCODE_VERSION="${OPENCODE_VERSION:-latest}"
        ENABLE_SNAKEMAKE_STACK="${ENABLE_SNAKEMAKE_STACK:-false}"
        SNAKEMAKE_VERSION="${SNAKEMAKE_VERSION:-8.30}"
        ENABLE_AGY="${ENABLE_AGY:-false}"
        docker build \
            --pull \
            --no-cache \
            --build-arg UID="$USER_UID" \
            --build-arg GID="$USER_GID" \
            --build-arg OPENCODE_CHANNEL="$OPENCODE_CHANNEL" \
            --build-arg OPENCODE_VERSION="$OPENCODE_VERSION" \
            --build-arg USERNAME="${USERNAME:-dev}" \
            --build-arg CODEBOX_NAME="$CODEBOX_NAME" \
            --build-arg DOCKER_PACKAGES="$DOCKER_PACKAGES" \
            --build-arg ENABLE_SNAKEMAKE_STACK="$ENABLE_SNAKEMAKE_STACK" \
            --build-arg SNAKEMAKE_VERSION="$SNAKEMAKE_VERSION" \
            --build-arg ENABLE_AGY="$ENABLE_AGY" \
            --build-arg ENABLE_CLAUDE_CLI="$ENABLE_CLAUDE_CLI" \
            --build-arg CLAUDE_CODE_VERSION="$CLAUDE_CODE_VERSION" \
            --build-arg ENABLE_DOCKER="$ENABLE_DOCKER" \
            -t "$IMAGE_NAME" \
            "$OPENCODE_DOCKER_DIR" || exit_error "🛑 Error: Docker build failed during update"
        echo ""
        echo "✅ Update complete!"
        echo ""
    fi

    # Optional Docker cleanup controls
    local AUTO_PRUNE=$(read_env_value AUTO_PRUNE)
    AUTO_PRUNE="${AUTO_PRUNE:-false}"
    local PRUNE_MAX_AGE=$(read_env_value PRUNE_MAX_AGE)
    PRUNE_MAX_AGE="${PRUNE_MAX_AGE:-168h}"

    # Check if image exists or if it was built with different UID/GID/CODEBOX_NAME
    IMAGE_ENV=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$IMAGE_NAME" 2>/dev/null || true)
    IMAGE_UID=$(printf '%s\n' "$IMAGE_ENV" | awk -F= '$1=="UID"{print $2; exit}')
    IMAGE_GID=$(printf '%s\n' "$IMAGE_ENV" | awk -F= '$1=="GID"{print $2; exit}')
    IMAGE_CODEBOX=$(printf '%s\n' "$IMAGE_ENV" | awk -F= '$1=="CODEBOX_NAME"{print $2; exit}')
    IMAGE_ENABLE_SNAKEMAKE_STACK=$(printf '%s\n' "$IMAGE_ENV" | awk -F= '$1=="ENABLE_SNAKEMAKE_STACK"{print $2; exit}')
    IMAGE_SNAKEMAKE_VERSION=$(printf '%s\n' "$IMAGE_ENV" | awk -F= '$1=="SNAKEMAKE_VERSION"{print $2; exit}')
    IMAGE_ENABLE_AGY=$(printf '%s\n' "$IMAGE_ENV" | awk -F= '$1=="ENABLE_AGY"{print $2; exit}')
    IMAGE_OPENCODE_CHANNEL=$(printf '%s\n' "$IMAGE_ENV" | awk -F= '$1=="OPENCODE_CHANNEL"{print $2; exit}')
    IMAGE_ENABLE_CLAUDE_CLI=$(printf '%s\n' "$IMAGE_ENV" | awk -F= '$1=="ENABLE_CLAUDE_CLI"{print $2; exit}')
    IMAGE_CLAUDE_CODE_VERSION=$(printf '%s\n' "$IMAGE_ENV" | awk -F= '$1=="CLAUDE_CODE_VERSION"{print $2; exit}')
    IMAGE_REV=$(printf '%s\n' "$IMAGE_ENV" | awk -F= '$1=="CODEBOX_IMAGE_REV"{print $2; exit}')
    IMAGE_ENABLE_DOCKER=$(printf '%s\n' "$IMAGE_ENV" | awk -F= '$1=="ENABLE_DOCKER"{print $2; exit}')

    ENV_ENABLE_SNAKEMAKE_STACK=$(read_env_value ENABLE_SNAKEMAKE_STACK)
    ENV_SNAKEMAKE_VERSION=$(read_env_value SNAKEMAKE_VERSION)
    ENV_ENABLE_AGY=$(read_env_value ENABLE_AGY)
    ENV_ENABLE_SNAKEMAKE_STACK="${ENV_ENABLE_SNAKEMAKE_STACK:-false}"
    ENV_SNAKEMAKE_VERSION="${ENV_SNAKEMAKE_VERSION:-8.30}"
    ENV_ENABLE_AGY="${ENV_ENABLE_AGY:-false}"
    ENV_OPENCODE_CHANNEL="${OPENCODE_CHANNEL:-v1}"
    ENV_ENABLE_CLAUDE_CLI="${ENABLE_CLAUDE_CLI:-false}"
    ENV_CLAUDE_CODE_VERSION="${CLAUDE_CODE_VERSION:-latest}"

    NEEDS_REBUILD=false
    REBUILD_REASON=""
    IMAGE_REBUILT=false

    if [ -z "$IMAGE_UID" ] || [ "$IMAGE_UID" != "$USER_UID" ] || [ -z "$IMAGE_GID" ] || [ "$IMAGE_GID" != "$USER_GID" ]; then
        NEEDS_REBUILD=true
        REBUILD_REASON="UID/GID mismatch (image: ${IMAGE_UID:-none}/${IMAGE_GID:-none}, current: $USER_UID/$USER_GID)"
    fi

    if [ -n "$IMAGE_CODEBOX" ] && [ "$IMAGE_CODEBOX" != "$CODEBOX_NAME" ]; then
        NEEDS_REBUILD=true
        if [ -n "$REBUILD_REASON" ]; then
            REBUILD_REASON="$REBUILD_REASON; CODEBOX_NAME changed (image: $IMAGE_CODEBOX, current: $CODEBOX_NAME)"
        else
            REBUILD_REASON="CODEBOX_NAME changed (image: $IMAGE_CODEBOX, current: $CODEBOX_NAME)"
        fi
    fi

    if [ -n "$IMAGE_ENABLE_SNAKEMAKE_STACK" ] && [ "$IMAGE_ENABLE_SNAKEMAKE_STACK" != "$ENV_ENABLE_SNAKEMAKE_STACK" ]; then
        NEEDS_REBUILD=true
        if [ -n "$REBUILD_REASON" ]; then
            REBUILD_REASON="$REBUILD_REASON; ENABLE_SNAKEMAKE_STACK changed (image: $IMAGE_ENABLE_SNAKEMAKE_STACK, current: $ENV_ENABLE_SNAKEMAKE_STACK)"
        else
            REBUILD_REASON="ENABLE_SNAKEMAKE_STACK changed (image: $IMAGE_ENABLE_SNAKEMAKE_STACK, current: $ENV_ENABLE_SNAKEMAKE_STACK)"
        fi
    fi

    if [ -n "$IMAGE_SNAKEMAKE_VERSION" ] && [ "$IMAGE_SNAKEMAKE_VERSION" != "$ENV_SNAKEMAKE_VERSION" ]; then
        NEEDS_REBUILD=true
        if [ -n "$REBUILD_REASON" ]; then
            REBUILD_REASON="$REBUILD_REASON; SNAKEMAKE_VERSION changed (image: $IMAGE_SNAKEMAKE_VERSION, current: $ENV_SNAKEMAKE_VERSION)"
        else
            REBUILD_REASON="SNAKEMAKE_VERSION changed (image: $IMAGE_SNAKEMAKE_VERSION, current: $ENV_SNAKEMAKE_VERSION)"
        fi
    fi

    if [ -n "$IMAGE_ENABLE_AGY" ] && [ "$IMAGE_ENABLE_AGY" != "$ENV_ENABLE_AGY" ]; then
        NEEDS_REBUILD=true
        if [ -n "$REBUILD_REASON" ]; then
            REBUILD_REASON="$REBUILD_REASON; ENABLE_AGY changed (image: $IMAGE_ENABLE_AGY, current: $ENV_ENABLE_AGY)"
        else
            REBUILD_REASON="ENABLE_AGY changed (image: $IMAGE_ENABLE_AGY, current: $ENV_ENABLE_AGY)"
        fi
    fi

    if [ -n "$IMAGE_OPENCODE_CHANNEL" ] && [ "$IMAGE_OPENCODE_CHANNEL" != "$ENV_OPENCODE_CHANNEL" ]; then
        NEEDS_REBUILD=true
        if [ -n "$REBUILD_REASON" ]; then
            REBUILD_REASON="$REBUILD_REASON; OPENCODE_CHANNEL changed (image: $IMAGE_OPENCODE_CHANNEL, current: $ENV_OPENCODE_CHANNEL)"
        else
            REBUILD_REASON="OPENCODE_CHANNEL changed (image: $IMAGE_OPENCODE_CHANNEL, current: $ENV_OPENCODE_CHANNEL)"
        fi
    fi

    if [ -n "$IMAGE_ENABLE_CLAUDE_CLI" ] && [ "$IMAGE_ENABLE_CLAUDE_CLI" != "$ENV_ENABLE_CLAUDE_CLI" ]; then
        NEEDS_REBUILD=true
        if [ -n "$REBUILD_REASON" ]; then
            REBUILD_REASON="$REBUILD_REASON; ENABLE_CLAUDE_CLI changed (image: $IMAGE_ENABLE_CLAUDE_CLI, current: $ENV_ENABLE_CLAUDE_CLI)"
        else
            REBUILD_REASON="ENABLE_CLAUDE_CLI changed (image: $IMAGE_ENABLE_CLAUDE_CLI, current: $ENV_ENABLE_CLAUDE_CLI)"
        fi
    fi

    if [ -n "$IMAGE_CLAUDE_CODE_VERSION" ] && [ "$IMAGE_CLAUDE_CODE_VERSION" != "$ENV_CLAUDE_CODE_VERSION" ]; then
        NEEDS_REBUILD=true
        if [ -n "$REBUILD_REASON" ]; then
            REBUILD_REASON="$REBUILD_REASON; CLAUDE_CODE_VERSION changed (image: $IMAGE_CLAUDE_CODE_VERSION, current: $ENV_CLAUDE_CODE_VERSION)"
        else
            REBUILD_REASON="CLAUDE_CODE_VERSION changed (image: $IMAGE_CLAUDE_CODE_VERSION, current: $ENV_CLAUDE_CODE_VERSION)"
        fi
    fi

    if [ -n "$IMAGE_UID" ] && [ "${IMAGE_ENABLE_DOCKER:-false}" != "$ENABLE_DOCKER" ]; then
        NEEDS_REBUILD=true
        if [ -n "$REBUILD_REASON" ]; then
            REBUILD_REASON="$REBUILD_REASON; ENABLE_DOCKER changed (image: ${IMAGE_ENABLE_DOCKER:-false}, current: $ENABLE_DOCKER)"
        else
            REBUILD_REASON="ENABLE_DOCKER changed (image: ${IMAGE_ENABLE_DOCKER:-false}, current: $ENABLE_DOCKER)"
        fi
    fi

    if [ -n "$IMAGE_UID" ] && [ "$IMAGE_REV" != "$CODEBOX_IMAGE_REV" ]; then
        NEEDS_REBUILD=true
        if [ -n "$REBUILD_REASON" ]; then
            REBUILD_REASON="$REBUILD_REASON; codebox scripts changed (image rev: ${IMAGE_REV:-none}, current: $CODEBOX_IMAGE_REV)"
        else
            REBUILD_REASON="codebox scripts changed (image rev: ${IMAGE_REV:-none}, current: $CODEBOX_IMAGE_REV)"
        fi
    fi

    if [ "$NEEDS_REBUILD" = true ]; then
        echo "---------------------------------------------------------------"
        echo "🏗️  Building OpenCode Docker Image"
        echo "    Reason: $REBUILD_REASON"
        echo "    UID=$USER_UID, GID=$USER_GID, CODEBOX_NAME=$CODEBOX_NAME"
        echo "---------------------------------------------------------------"
        # Extract build args from .env
        local DOCKER_PACKAGES=$(read_env_value DOCKER_PACKAGES)
        local OPENCODE_VERSION=$(read_env_value OPENCODE_VERSION)
        local ENABLE_SNAKEMAKE_STACK=$(read_env_value ENABLE_SNAKEMAKE_STACK)
        local SNAKEMAKE_VERSION=$(read_env_value SNAKEMAKE_VERSION)
        local ENABLE_AGY=$(read_env_value ENABLE_AGY)
        OPENCODE_VERSION="${OPENCODE_VERSION:-latest}"
        ENABLE_SNAKEMAKE_STACK="${ENABLE_SNAKEMAKE_STACK:-false}"
        SNAKEMAKE_VERSION="${SNAKEMAKE_VERSION:-8.30}"
        ENABLE_AGY="${ENABLE_AGY:-false}"
        docker build \
            --build-arg UID="$USER_UID" \
            --build-arg GID="$USER_GID" \
            --build-arg OPENCODE_CHANNEL="$OPENCODE_CHANNEL" \
            --build-arg OPENCODE_VERSION="$OPENCODE_VERSION" \
            --build-arg USERNAME="${USERNAME:-dev}" \
            --build-arg CODEBOX_NAME="$CODEBOX_NAME" \
            --build-arg DOCKER_PACKAGES="$DOCKER_PACKAGES" \
            --build-arg ENABLE_SNAKEMAKE_STACK="$ENABLE_SNAKEMAKE_STACK" \
            --build-arg SNAKEMAKE_VERSION="$SNAKEMAKE_VERSION" \
            --build-arg ENABLE_AGY="$ENABLE_AGY" \
            --build-arg ENABLE_CLAUDE_CLI="$ENABLE_CLAUDE_CLI" \
            --build-arg CLAUDE_CODE_VERSION="$CLAUDE_CODE_VERSION" \
            --build-arg ENABLE_DOCKER="$ENABLE_DOCKER" \
            -t "$IMAGE_NAME" \
            "$OPENCODE_DOCKER_DIR"
        IMAGE_REBUILT=true
    fi

    # Manual prune, or optional prune after rebuild/update
    if [ "$PRUNE_REQUESTED" = true ]; then
        run_docker_prune "$PRUNE_MAX_AGE"
    elif [ "$AUTO_PRUNE" = "true" ] && { [ "$UPDATE_REQUESTED" = true ] || [ "$IMAGE_REBUILT" = true ]; }; then
        run_docker_prune "$PRUNE_MAX_AGE"
    fi

    # The store depends on the image's Ubuntu release and architecture. A
    # problem here only costs the tools, not the launch.
    local TOOLS_STORE="" TOOLS_MOUNT_ARGS=()
    if [ "$TOOLS_ENABLED_VALUE" = "true" ]; then
        if resolve_tools_store "$IMAGE_NAME" && mkdir -p "$TOOLS_STORE_DIR" 2>/dev/null; then
            TOOLS_STORE="$TOOLS_STORE_DIR"
            TOOLS_MOUNT_ARGS=(-v "${TOOLS_STORE}:${TOOLS_CONTAINER_DIR}:ro")
        else
            echo "⚠️  Warning: could not prepare the shared tools store under $TOOLS_ROOT; continuing without it"
            echo ""
        fi
    fi

    # The tools service lets agents install catalog tools into that store. A
    # problem here only costs agent installs, not the launch. Not used when
    # only printing the tool help.
    local USE_TOOLS_SERVICE=false
    if [ -n "$TOOLS_STORE" ] && [ "$TOOLS_AGENT_INSTALL_VALUE" = "true" ] && [ "$HELP_REQUESTED" != true ]; then
        if [ -d "$OPENCODE_DOCKER_DIR/tools/recipes" ] \
            && mkdir -p "$TOOLS_ROOT/recipes" "$TOOLS_SERVICE_DIR/run" "$TOOLS_SERVICE_DIR/tokens" "$TOOLS_SERVICE_DIR/audit" "$TOOLS_PROPOSALS_DIR" 2>/dev/null \
            && chmod 700 "$TOOLS_SERVICE_DIR" "$TOOLS_SERVICE_DIR/run" "$TOOLS_SERVICE_DIR/tokens" "$TOOLS_SERVICE_DIR/audit" "$TOOLS_PROPOSALS_DIR" 2>/dev/null; then
            USE_TOOLS_SERVICE=true
            TOOLS_SERVICE_IMAGE="$IMAGE_NAME"
            TOOLS_SERVICE_STORE="$TOOLS_STORE"
            TOOLS_SERVICE_BUILTIN="$OPENCODE_DOCKER_DIR/tools/recipes"
            TOOLS_SERVICE_MAX_SIZE="$TOOLS_MAX_SIZE_BYTES"
        else
            echo "⚠️  Warning: could not prepare the tools service under $TOOLS_SERVICE_DIR; agents cannot install tools"
            echo ""
        fi
    fi

    # Check if HOST_OPENCODE_CONFIG_DIR is set in .env
    local HOST_OPENCODE_CONFIG_DIR=$(read_env_value HOST_OPENCODE_CONFIG_DIR)
    if [ -n "$HOST_OPENCODE_CONFIG_DIR" ]; then
        if [ ! -d "$HOST_OPENCODE_CONFIG_DIR" ]; then
            echo "--------------------------------------------------------------------------------" >&2
            echo "🛑 Error: HOST_OPENCODE_CONFIG_DIR does not exist or is not a directory." >&2
            echo "   Path: $HOST_OPENCODE_CONFIG_DIR" >&2
            echo ""
            echo "   Create it first (2 options), then rerun codebox:" >&2
            echo ""
            echo "   - Option 1: Create an empty directory:" >&2
            echo "       mkdir -p $HOST_OPENCODE_CONFIG_DIR" >&2
            echo ""
            echo "   - Option 2: Copy example config to get started:" >&2
            echo "       cp -R ${OPENCODE_DOCKER_DIR}/config.opencode.example $HOST_OPENCODE_CONFIG_DIR" >&2
            echo "--------------------------------------------------------------------------------" >&2
            exit 1
        fi
    fi

    # Session history: per-workspace copies, or the shared host stores
    local HISTORY_KEY="" HISTORY_DIR="" HISTORY_CHECK_DIRS="" CLAUDE_HISTORY_PRIVATE=""
    local OC_DATA_MOUNT_ARGS=(-v "${HOST_OC_DATA}:/home/${USERNAME}/.local/share/opencode")
    local CLAUDE_HISTORY_MOUNT_ARGS=()
    if [ "$HISTORY_ISOLATION_VALUE" = "workspace" ]; then
        local CLAUDE_HISTORY_SRC=""
        if [ "$ENABLE_CLAUDE_CLI" = "true" ]; then
            CLAUDE_HISTORY_SRC="${HOST_CLAUDE_CONFIG_DIR:-$HOME/.claude}"
        fi
        prepare_history_isolation "$IMAGE_NAME" "$CLAUDE_HISTORY_SRC"
    fi

    # Resolve TZ from env/.env with Edmonton default
    local TZ_VALUE="${TZ:-}"
    if [ -z "$TZ_VALUE" ]; then
        TZ_VALUE=$(read_env_value TZ)
    fi
    TZ_VALUE="${TZ_VALUE:-America/Edmonton}"

    # Resolve this instance's alias on PROJECT_NETWORK and, with the exchange,
    # write its token to tokens/<alias>, which the exchange reads to identify
    # callers. The token reaches the container only through the environment.
    local INSTANCE_ALIAS="" EXCHANGE_TOKEN="" TOKENS_DIR=""
    if [ "$USE_EXCHANGE" = true ]; then
        TOKENS_DIR="$EXCHANGE_HOST_DIR/tokens"
        mkdir -p "$EXCHANGE_HOST_DIR/data" "$EXCHANGE_HOST_DIR/audit" "$TOKENS_DIR"
        chmod 700 "$HOME/.local/share/codebox/exchange" "$EXCHANGE_HOST_DIR" \
            "$EXCHANGE_HOST_DIR/data" "$EXCHANGE_HOST_DIR/audit" "$TOKENS_DIR"
        cleanup_stale_tokens "$PROJECT_NETWORK_VALUE" "$TOKENS_DIR"
        EXCHANGE_TOKEN=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
        if ! [[ "$EXCHANGE_TOKEN" =~ ^[0-9a-f]{64}$ ]]; then
            exit_error "🛑 Error: could not generate an exchange token from /dev/urandom"
        fi
    fi
    if [ -n "$PROJECT_NETWORK_VALUE" ]; then
        while :; do
            if [ "$EXPOSE_MODE" = true ]; then
                INSTANCE_ALIAS="$EXPOSE_ALIAS"
            else
                INSTANCE_ALIAS=$(resolve_free_alias "$PROJECT_NETWORK_VALUE" "$ALIAS_BASE" "$TOKENS_DIR") || exit 1
            fi
            [ "$USE_EXCHANGE" = true ] || break
            if write_exchange_token "$TOKENS_DIR/$INSTANCE_ALIAS" "$EXCHANGE_TOKEN"; then
                CLEANUP_NETWORK="$PROJECT_NETWORK_VALUE"
                CLEANUP_TOKEN_FILE="$TOKENS_DIR/$INSTANCE_ALIAS"
                trap launch_exit_cleanup EXIT
                trap 'exit 129' HUP
                trap 'exit 130' INT
                trap 'exit 143' TERM
                break
            fi
            if [ ! -e "$TOKENS_DIR/$INSTANCE_ALIAS" ]; then
                exit_error "🛑 Error: could not write the exchange token to $TOKENS_DIR/$INSTANCE_ALIAS"
            fi
            # A concurrent launch claimed the alias; an exposed alias is fixed
            if [ "$EXPOSE_MODE" = true ]; then
                exit_error "🛑 Error: another codebox launch is using the alias '$INSTANCE_ALIAS' on '$PROJECT_NETWORK_VALUE'.
   Wait a minute and retry, or pick another one with --alias NAME"
            fi
        done
    fi
    local INSTANCE_NAME="${INSTANCE_ALIAS:-$WORKSPACE_NAME}"

    # With the tools service: write this launch's token to tokens/<key>.json,
    # which the service reads to identify callers; the container carries the
    # key as a label. The token reaches the container only through the
    # environment.
    local TOOLS_TOKEN="" TOOLS_KEY=""
    if [ "$USE_TOOLS_SERVICE" = true ]; then
        cleanup_stale_tools_tokens "$TOOLS_SERVICE_DIR/tokens"
        TOOLS_TOKEN=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
        TOOLS_KEY=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
        if [[ "$TOOLS_TOKEN" =~ ^[0-9a-f]{64}$ ]] && [[ "$TOOLS_KEY" =~ ^[0-9a-f]{32}$ ]] \
            && write_tools_token "$TOOLS_SERVICE_DIR/tokens/$TOOLS_KEY.json" "$TOOLS_TOKEN" "$INSTANCE_NAME" "$CONTAINER_WORKDIR"; then
            CLEANUP_TOOLS_TOKEN_FILE="$TOOLS_SERVICE_DIR/tokens/$TOOLS_KEY.json"
            CLEANUP_TOOLS_SERVICE=true
            trap launch_exit_cleanup EXIT
            trap 'exit 129' HUP
            trap 'exit 130' INT
            trap 'exit 143' TERM
        else
            echo "⚠️  Warning: could not write a tools service token under $TOOLS_SERVICE_DIR/tokens; agents cannot install tools"
            echo ""
            USE_TOOLS_SERVICE=false
            TOOLS_TOKEN=""
            TOOLS_KEY=""
        fi
    fi

    # Run the selected launcher with current directory as workspace
    echo "---------------------------------------------------------------"
    if [ "$BASH_MODE" = true ]; then
        echo "📦 Starting bash session in: $WORKSPACE_DIR"
    elif [ "$LAUNCHER" = "agy" ]; then
        echo "📦 Starting Antigravity CLI (agy) in: $WORKSPACE_DIR"
    elif [ "$LAUNCHER" = "claude" ]; then
        echo "📦 Starting Claude Code in: $WORKSPACE_DIR"
    else
        echo "📦 Starting OpenCode in: $WORKSPACE_DIR"
    fi
    if [ "$USE_STANDALONE" = true ]; then
        echo "   OpenCode v2 mode: standalone"
    fi
    if [ "$EXPOSE_MODE" = true ]; then
        echo "   OpenCode v2 mode: exposed as '${EXPOSE_ALIAS}' on network '${PROJECT_NETWORK_VALUE}' (port ${EXPOSE_PORT})"
        echo "   From a peer:      codebox-send ${EXPOSE_ALIAS} \"<prompt>\""
    fi
    if [ "$USE_EXCHANGE" = true ]; then
        echo "   Exchange: codebox-exchange (alias '${INSTANCE_ALIAS}' on '${PROJECT_NETWORK_VALUE}')"
    fi
    if [ "$USE_TOOLS_SERVICE" = true ]; then
        echo "   Tools service: $TOOLS_SERVICE_NAME (agents can install catalog tools with codebox-tools)"
    fi
    echo "   Container path: $CONTAINER_WORKDIR"
    echo "   (UID=$USER_UID, GID=$USER_GID, CODEBOX_NAME=$CODEBOX_NAME, TZ=$TZ_VALUE)"
    echo "   Image: $IMAGE_NAME"
    echo "   Environment: $OPENCODE_DOCKER_DIR/.env"

    # Read SHOW_MOUNTS setting (default to true if not set)
    local SHOW_MOUNTS=$(read_env_value SHOW_MOUNTS)
    SHOW_MOUNTS="${SHOW_MOUNTS:-true}"

    # Display volume mounts if enabled
    if [ "$SHOW_MOUNTS" = "true" ]; then
        echo "   Volume mounts:"
        echo "   - [Working]  $WORKSPACE_DIR → $CONTAINER_WORKDIR"
        for rel in "${EXCLUDED_PATHS[@]}"; do
            echo "   - [Hidden]   $CONTAINER_WORKDIR/$rel (empty, read-only)"
        done
        if [ -n "$HOST_OPENCODE_CONFIG_DIR" ]; then
            echo "   - [OCConfig] ${HOST_OPENCODE_CONFIG_DIR} → /home/${USERNAME}/.config/opencode"
        fi
        if [ -n "$HISTORY_DIR" ]; then
            echo "   - [OCData]   ${HISTORY_DIR}/opencode${OC_DIR_SUFFIX} → /home/${USERNAME}/.local/share/opencode (this workspace's history)"
            echo "   - [OCAuth]   ${HOST_OC_DATA}/auth.json → /home/${USERNAME}/.local/share/opencode/auth.json (shared logins)"
        else
            echo "   - [OCData]   ${HOST_OC_DATA} → /home/${USERNAME}/.local/share/opencode (history of all projects)"
        fi
        if [ -n "$OC_STATE_INSTANCE_DIR" ]; then
            echo "   - [OCState]  ${OC_STATE_INSTANCE_DIR} → /home/${USERNAME}/.local/state/opencode"
            echo "   - [OCLocks]  ${HOST_OC_STATE}/locks → /home/${USERNAME}/.local/state/opencode/locks"
        else
            echo "   - [OCState]  ${HOST_OC_STATE} → /home/${USERNAME}/.local/state/opencode"
        fi
        echo "   - [OCCache]  ${HOST_OC_CACHE} → /home/${USERNAME}/.cache/opencode"
        if [ "$LAUNCHER" = "agy" ]; then
            echo "   - [AGYData]  ${HOME}/.gemini → /home/${USERNAME}/.gemini"
        fi
        if [ "$ENABLE_CLAUDE_CLI" = "true" ] && [ -n "$HOST_CLAUDE_CONFIG_DIR" ]; then
            echo "   - [ClaudeCfg]  ${HOST_CLAUDE_CONFIG_DIR} → /home/${USERNAME}/.claude (CLAUDE_CONFIG_DIR)"
        elif [ "$ENABLE_CLAUDE_CLI" = "true" ]; then
            echo "   - [ClaudeCfg]  ${HOME}/.claude → /home/${USERNAME}/.claude"
            echo "   - [ClaudeJSON] ${HOME}/.claude.json → /home/${USERNAME}/.claude.json"
        fi
        if [ -n "$CLAUDE_HISTORY_PRIVATE" ]; then
            echo "   - [ClaudeHist] this workspace's Claude Code history:"
            local hist_mount
            for hist_mount in "${CLAUDE_HISTORY_MOUNT_ARGS[@]}"; do
                [ "$hist_mount" = "-v" ] && continue
                echo "       ${hist_mount%%:*} → ${hist_mount#*:}"
            done
        fi
        if [ "$ENABLE_DOCKER" = "true" ] && [ -n "$DOCKER_DATA_VOLUME" ]; then
            echo "   - [DockerData] volume ${DOCKER_DATA_VOLUME} → /var/lib/docker"
        fi
        if [ -n "$TOOLS_STORE" ]; then
            echo "   - [Tools]    ${TOOLS_STORE} → ${TOOLS_CONTAINER_DIR} (read-only)"
        fi
        if [ "$USE_TOOLS_SERVICE" = true ]; then
            echo "   - [ToolsSvc] ${TOOLS_SERVICE_DIR}/run → ${TOOLS_SOCKET_CONTAINER_DIR} (read-only, service socket)"
        fi
        if [ "$OAUTH_ENABLED" = true ]; then
            echo "   OAuth callback: http://127.0.0.1:1455"
        fi
    fi
    if [ -n "$CODEBOX_RUNTIME_VALUE" ]; then
        echo "   Runtime: $CODEBOX_RUNTIME_VALUE"
    fi
    if [ "$ENABLE_DOCKER" = "true" ]; then
        echo "   Docker: private daemon inside the container (isolated from the host)"
    fi
    if [ -n "$GPU_KIND" ]; then
        case "$GPU_KIND" in
            nvidia) echo "   GPU: NVIDIA, through the NVIDIA Container Toolkit (GPU_ENABLED from $GPU_SOURCE)" ;;
            intel|amd) echo "   GPU: ${GPU_KIND^} (/dev/dri) (GPU_ENABLED from $GPU_SOURCE)" ;;
            *) echo "   GPU: /dev/dri (GPU_ENABLED from $GPU_SOURCE)" ;;
        esac
    fi
    
    # Labels let codebox find the instances on a network (aliases, exchange use)
    local NETWORK_ARGS=()
    if [ -n "$PROJECT_NETWORK_VALUE" ]; then
        NETWORK_ARGS=(
            --network "$PROJECT_NETWORK_VALUE"
            --label codebox.role=agent
            --label "codebox.network=$PROJECT_NETWORK_VALUE"
            --label "codebox.alias=$INSTANCE_ALIAS"
        )
        echo "   Attaching CodeBox to network: $PROJECT_NETWORK_VALUE"
    fi

    # Exposed mode: stable container name and network alias so peers can
    # address this instance; the server port stays internal to the network.
    # CODEBOX_SERVE_PORT switches entrypoint.sh to server mode. It is always
    # set explicitly (empty when not exposed) so a value in .env, which every
    # container receives, cannot expose an instance by accident.
    # CODEBOX_INSTANCE names this instance in sessions it creates on peers
    # (its alias on a network, otherwise the workspace folder name).
    local EXPOSE_ARGS=(
        -e CODEBOX_SERVE_PORT=
        -e CODEBOX_INSTANCE="$INSTANCE_NAME"
    )
    if [ "$EXPOSE_MODE" = true ]; then
        EXPOSE_ARGS=(
            --name "$EXPOSE_CONTAINER_NAME"
            --network-alias "$EXPOSE_ALIAS"
            -e CODEBOX_SERVE_PORT="$EXPOSE_PORT"
            -e CODEBOX_INSTANCE="$EXPOSE_ALIAS"
        )
        if [ "$EXPOSE_PASSWORD_FROM_SHELL" = true ]; then
            EXPOSE_ARGS+=(-e OPENCODE_SERVER_PASSWORD)
        fi
    fi

    # Facts about this instance for codebox-context, which entrypoint.sh runs
    # to tell the agent about its environment. Each is set explicitly (empty
    # when not applicable) so values in .env cannot override them.
    local EXCLUDES_VALUE
    EXCLUDES_VALUE=$(IFS=$'\n'; printf '%s' "${EXCLUDED_PATHS[*]}")
    local CONTEXT_ARGS=(
        -e CODEBOX_WORKSPACE="$CONTAINER_WORKDIR"
        -e CODEBOX_NETWORK="$PROJECT_NETWORK_VALUE"
        -e CODEBOX_EXCHANGE="$([ "$USE_EXCHANGE" = true ] && echo 1 || true)"
        -e CODEBOX_EXCLUDES="$EXCLUDES_VALUE"
        -e CODEBOX_TOOLS="$([ -n "$TOOLS_STORE" ] && echo 1 || true)"
        -e CODEBOX_DOCKER="$([ "$ENABLE_DOCKER" = true ] && echo 1 || true)"
        -e CODEBOX_DOCKER_PERSISTENT="$([ "$ENABLE_DOCKER" = true ] && [ -n "$DOCKER_DATA_VOLUME" ] && echo 1 || true)"
        -e CODEBOX_OPENCODE_CONFIG="$([ -n "$HOST_OPENCODE_CONFIG_DIR" ] && echo host || echo ephemeral)"
        -e CODEBOX_GPU="$GPU_KIND"
        -e CODEBOX_HISTORY="$HISTORY_ISOLATION_VALUE"
        -e CODEBOX_HISTORY_KEY="$HISTORY_KEY"
        -e CODEBOX_HISTORY_DIRS="$HISTORY_CHECK_DIRS"
    )

    echo "---------------------------------------------------------------"
    echo ""
    local CONFIG_MOUNT_ARGS=()
    if [ -n "$HOST_OPENCODE_CONFIG_DIR" ]; then
        CONFIG_MOUNT_ARGS=(-v "${HOST_OPENCODE_CONFIG_DIR}:/home/${USERNAME}/.config/opencode")
    fi

    # Mount Claude Code config/state so global config and sessions persist on the host
    # A custom config dir is exposed via CLAUDE_CONFIG_DIR, so Claude reads
    # .claude.json from inside it (same layout as on the host). The -e flag
    # also overrides any CLAUDE_CONFIG_DIR passed through --env-file.
    local CLAUDE_MOUNT_ARGS=()
    if [ "$ENABLE_CLAUDE_CLI" = "true" ] && [ -n "$HOST_CLAUDE_CONFIG_DIR" ]; then
        CLAUDE_MOUNT_ARGS=(
            -v "${HOST_CLAUDE_CONFIG_DIR}:/home/${USERNAME}/.claude"
            -e CLAUDE_CONFIG_DIR="/home/${USERNAME}/.claude"
        )
    elif [ "$ENABLE_CLAUDE_CLI" = "true" ]; then
        CLAUDE_MOUNT_ARGS=(
            -v "${HOME}/.claude:/home/${USERNAME}/.claude"
            -v "${HOME}/.claude.json:/home/${USERNAME}/.claude.json"
        )
    fi

    # Forward the host display session so clipboard tools (wl-paste, xclip) work
    local DISPLAY_ARGS=()
    build_display_args "$(read_env_value DISPLAY_FORWARDING)"

    # Runtime and privilege settings. With Docker-in-Docker the container starts
    # as root so entrypoint.sh can run dockerd before dropping to the user;
    # Sysbox maps that root to an unprivileged host user, and dockerd needs the
    # capabilities that --cap-drop ALL / no-new-privileges would remove.
    local RUNTIME_ARGS=()
    if [ -n "$CODEBOX_RUNTIME_VALUE" ]; then
        RUNTIME_ARGS+=(--runtime "$CODEBOX_RUNTIME_VALUE")
    fi
    if [ "$ENABLE_DOCKER" = "true" ]; then
        RUNTIME_ARGS+=(
            --init
            --user 0:0
            -e CODEBOX_DOCKERD=1
        )
        if [ -n "$DOCKER_DATA_VOLUME" ]; then
            RUNTIME_ARGS+=(-v "${DOCKER_DATA_VOLUME}:/var/lib/docker")
        fi
    else
        RUNTIME_ARGS+=(
            --cap-drop ALL
            --security-opt no-new-privileges
        )
    fi

    # Tools service: socket directory and token (passed by name, so it never
    # appears on a command line). Both variables are always set explicitly so
    # values in .env cannot leak in.
    local TOOLS_SERVICE_ARGS=(-e CODEBOX_TOOLS_SOCKET= -e CODEBOX_TOOLS_TOKEN=)
    if [ "$USE_TOOLS_SERVICE" = true ]; then
        TOOLS_SERVICE_ARGS=(
            --label "codebox.tools_key=$TOOLS_KEY"
            -e CODEBOX_TOOLS_TOKEN
            -e CODEBOX_TOOLS_SOCKET="$TOOLS_SOCKET_CONTAINER_PATH"
            -v "${TOOLS_SERVICE_DIR}/run:${TOOLS_SOCKET_CONTAINER_DIR}:ro"
        )
    fi

    # Build docker run command with common arguments
    local DOCKER_ARGS=(
        --rm -it
        "${RUNTIME_ARGS[@]}"
        "${GPU_ARGS[@]}"
        "${NETWORK_ARGS[@]}"
        --env-file "$OPENCODE_DOCKER_DIR/.env"
        "${EXPOSE_ARGS[@]}"
        "${CONTEXT_ARGS[@]}"
        -e CODEBOX_NAME="${CODEBOX_NAME}"
        -e TZ="$TZ_VALUE"
        -e BASH_ENV="/home/${USERNAME}/.bashrc"
        -w "$CONTAINER_WORKDIR"
        -v "$WORKSPACE_DIR:$CONTAINER_WORKDIR"
        "${EXCLUDE_ARGS[@]}"
        "${CONFIG_MOUNT_ARGS[@]}"
        "${OC_DATA_MOUNT_ARGS[@]}"
        "${STATE_MOUNT_ARGS[@]}"
        -v "${HOST_OC_CACHE}:/home/${USERNAME}/.cache/opencode"
        "${CLAUDE_MOUNT_ARGS[@]}"
        "${CLAUDE_HISTORY_MOUNT_ARGS[@]}"
        "${TOOLS_MOUNT_ARGS[@]}"
        "${TOOLS_SERVICE_ARGS[@]}"
        -e TERM="$TERM"
        -e COLORTERM="truecolor"
        "${DISPLAY_ARGS[@]}"
    )

    # Add OAuth port binding if requested
    if [ "$OAUTH_ENABLED" = true ]; then
        DOCKER_ARGS+=(-p 127.0.0.1:1455:1455)
    fi

    # Add agy-specific arguments when launching Antigravity CLI
    if [ "$LAUNCHER" = "agy" ]; then
        DOCKER_ARGS+=(-e CODEBOX_MODE=agy)
        DOCKER_ARGS+=(-v "${HOME}/.gemini:/home/${USERNAME}/.gemini")
        # Enable agy's Remote SSH OAuth flow (browser-based sign-in, no keyring needed).
        # With AGY_REMOTE_AUTH=true in .env we fabricate SSH env vars so agy prints a
        # secure authorization URL even when running locally (copy URL -> sign in in
        # your browser -> paste the code back). Otherwise pass through real SSH vars
        # when the host session itself is over SSH.
        local AGY_REMOTE_AUTH=$(read_env_value AGY_REMOTE_AUTH)
        AGY_REMOTE_AUTH="${AGY_REMOTE_AUTH:-false}"
        if [ "$AGY_REMOTE_AUTH" = "true" ]; then
            DOCKER_ARGS+=(-e SSH_CONNECTION="127.0.0.1 22 127.0.0.1 22")
            DOCKER_ARGS+=(-e SSH_CLIENT="127.0.0.1 22 127.0.0.1")
            DOCKER_ARGS+=(-e SSH_TTY="/dev/pts/0")
        else
            [ -n "${SSH_CONNECTION:-}" ] && DOCKER_ARGS+=(-e SSH_CONNECTION="$SSH_CONNECTION")
            [ -n "${SSH_CLIENT:-}" ] && DOCKER_ARGS+=(-e SSH_CLIENT="$SSH_CLIENT")
            [ -n "${SSH_TTY:-}" ] && DOCKER_ARGS+=(-e SSH_TTY="$SSH_TTY")
        fi
    fi

    # Select what entrypoint.sh runs. Every mode goes through it: it starts the
    # Docker daemon (if enabled) and writes the agent's environment context.
    # Priority: bash mode > Claude Code > default (OpenCode/agy)
    if [ "$BASH_MODE" = true ]; then
        OPENCODE_ARGS=(/bin/bash "${OPENCODE_ARGS[@]}")
    elif [ "$LAUNCHER" = "claude" ]; then
        DOCKER_ARGS+=(-e CODEBOX_MODE=claude)
    fi

    if [ "$USE_STANDALONE" = true ]; then
        OPENCODE_ARGS=(--standalone "${OPENCODE_ARGS[@]}")
    fi

    if [ "$USE_EXCHANGE" != true ] && [ "$USE_TOOLS_SERVICE" != true ]; then
        # Run the container
        docker run "${DOCKER_ARGS[@]}" "$IMAGE_NAME" "${OPENCODE_ARGS[@]}"
        return
    fi

    # With the exchange or the tools service: create the container first so
    # it counts as one of their users, make sure they run, then start and
    # attach. Tokens are passed by name so they never appear on a command line.
    if [ "$USE_EXCHANGE" = true ]; then
        DOCKER_ARGS+=(
            -e CODEBOX_EXCHANGE_TOKEN
            -e EXCHANGE_PORT="$EXCHANGE_PORT_VALUE"
        )
    fi
    local CONTAINER_ID
    CONTAINER_ID=$(CODEBOX_EXCHANGE_TOKEN="$EXCHANGE_TOKEN" CODEBOX_TOOLS_TOKEN="$TOOLS_TOKEN" \
        docker create "${DOCKER_ARGS[@]}" "$IMAGE_NAME" "${OPENCODE_ARGS[@]}") \
        || exit_error "🛑 Error: could not create the codebox container"
    CLEANUP_CONTAINER_ID="$CONTAINER_ID"
    if [ "$USE_EXCHANGE" = true ]; then
        ensure_exchange "$PROJECT_NETWORK_VALUE" "$CONTAINER_ID" || true
    fi
    # Without the service, this instance's token is withdrawn so a service
    # started later (or one writing to another store) rejects it
    if [ "$USE_TOOLS_SERVICE" = true ] && ! ensure_tools_service "$CONTAINER_ID"; then
        rm -f "$CLEANUP_TOOLS_TOKEN_FILE"
    fi

    local CONTAINER_STATUS=0
    docker start -ai "$CONTAINER_ID" || CONTAINER_STATUS=$?
    exit "$CONTAINER_STATUS"
}

main "$@"
