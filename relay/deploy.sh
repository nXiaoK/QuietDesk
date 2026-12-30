#!/bin/sh
set -eu
umask 077

usage() {
    echo "Usage: $0 [--pull] [--ticket-key-file FILE --ticket-issuer ID --node-id ID [--no-access-key|--with-access-key]] --ip SERVER_IP | FULLCHAIN KEY" >&2
    exit 1
}

pull=false
ticket_file=''
issuer=''
node=''
access=''
while [ "$#" -gt 0 ]; do
    case "$1" in
        --pull) pull=true; shift ;;
        --ticket-key-file)
            [ "$#" -gt 1 ] && [ -n "$2" ] && [ -z "$ticket_file" ] || usage
            ticket_file="$2"; shift 2 ;;
        --ticket-issuer)
            [ "$#" -gt 1 ] && [ -n "$2" ] && [ -z "$issuer" ] || usage
            issuer="$2"; shift 2 ;;
        --node-id)
            [ "$#" -gt 1 ] && [ -n "$2" ] && [ -z "$node" ] || usage
            node="$2"; shift 2 ;;
        --no-access-key|--with-access-key)
            [ -z "$access" ] || usage
            access="$1"; shift ;;
        --ip) break ;;
        --) shift; break ;;
        -*) usage ;;
        *) break ;;
    esac
done
[ "$#" -eq 2 ] || usage
if [ -n "$ticket_file$issuer$node$access" ]; then
    [ -n "$ticket_file" ] && [ -n "$issuer" ] && [ -n "$node" ] || usage
    if ! [ -f "$ticket_file" ] || ! [ -r "$ticket_file" ]; then
        echo 'Ticket public keys must be a readable file.' >&2
        exit 1
    fi
fi

ip=''
if [ "$1" = --ip ]; then
    ip="$2"
    case "$ip" in
        ''|*[!0-9a-fA-F:.]*) echo 'Expected an IPv4 or IPv6 address without brackets or port.' >&2; exit 1 ;;
    esac
else
    for source in "$1" "$2"; do
        if ! [ -f "$source" ] || ! [ -r "$source" ]; then
            echo 'Certificate and private key must be readable files.' >&2
            exit 1
        fi
    done
fi

deployment="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
configuration=compose.yaml
provision=provision
if [ ! -f "$deployment/compose.yaml" ]; then pull=true; fi
if [ "$pull" = true ]; then configuration=compose.image.yaml; fi
case "$configuration" in /*) compose_path="$configuration" ;; *) compose_path="$deployment/$configuration" ;; esac
if [ ! -r "$compose_path" ]; then
    echo "Missing $configuration; use the matching deployment configuration." >&2
    exit 1
fi
mkdir -p "$deployment/../work"
staging="$(mktemp -d "$deployment/../work/relay-deploy.XXXXXX")"
trap 'rm -rf "$staging"' EXIT

archive=''
if [ -z "$ip" ]; then
    # Follow certificate-manager symlinks on the host; no host directory is mounted.
    cp -L "$1" "$staging/fullchain.pem"
    cp -L "$2" "$staging/privkey.pem"
    chmod 600 "$staging/fullchain.pem" "$staging/privkey.pem"
    set -- fullchain.pem privkey.pem
else
    set --
fi
if [ -n "$ticket_file" ]; then
    cp -L "$ticket_file" "$staging/ticket.keys"
    chmod 600 "$staging/ticket.keys"
    set -- "$@" ticket.keys
fi
if [ "$#" -gt 0 ]; then
    archive="$staging/provision.tar"
    COPYFILE_DISABLE=1 tar -cf "$archive" -C "$staging" "$@"
fi

cd "$deployment"
compose() {
    if [ -f "$staging/single-port.yaml" ]; then
        docker compose -f "$configuration" -f "$staging/single-port.yaml" "$@"
    else
        docker compose -f "$configuration" "$@"
    fi
}
docker compose version >/dev/null
docker info >/dev/null
# Resolve the same .env interpolation as Compose. Do not source the file or print
# other environment values. External ports must preserve the advertised offset.
port="${QUIETDESK_RELAY_PORT:-}"
if [ -z "$port" ]; then
    port="$(compose config --environment | sed -n 's/^QUIETDESK_RELAY_PORT=//p' | tail -1)"
fi
port="${port:-7443}"
case "$port" in *[!0-9]*) echo 'Invalid primary port.' >&2; exit 1 ;; esac
port="$(printf '%s' "$port" | sed 's/^0*//')"
[ -n "$port" ] && [ "${#port}" -le 5 ] && [ "$port" -le 65535 ] || { echo 'Invalid primary port.' >&2; exit 1; }
export QUIETDESK_RELAY_PORT="$port"
if [ "$port" = 65535 ]; then
    printf '%s\n' 'services:' '  relay:' '    ports: !override ["65535:7443/tcp", "65535:7443/udp"]' > "$staging/single-port.yaml"
else
    export QUIETDESK_RELAY_PROBE_PORT="$((port+1))"
fi

ensure_idle() {
    running="$(compose ps -q --status running relay)"
    [ -n "$running" ] || return 0
    health="$(docker exec "$running" wget -q -T 3 -O - http://127.0.0.1:9091/healthz)"
    for field in activeTunnels pendingTunnels datagramSessions; do
        printf '%s\n' "$health" | grep -Eq '"'"$field"'"[[:space:]]*:[[:space:]]*0[[:space:]]*[,}]' ||
            { echo 'Relay busy or health unknown. Retry when idle.' >&2; exit 1; }
    done
    if [ "$port" -lt 65535 ]; then
        mapped="$(docker inspect -f '{{range index .HostConfig.PortBindings "7444/udp"}}{{.HostIp}}:{{.HostPort}}{{end}}' "$running")"
        if [ -n "$mapped" ] && [ "$mapped" != ":$((port+1))" ]; then
            echo 'Custom auxiliary UDP binding detected. Original deployment retained.' >&2; exit 1
        fi
        if [ -z "$mapped" ] && command -v ss >/dev/null && [ -n "$(ss -H -lun "sport = :$((port+1))" 2>/dev/null)" ]; then
            echo 'Auxiliary UDP port is occupied. Original deployment retained.' >&2; exit 1
        fi
    fi
}
ensure_idle
if [ "$pull" = true ]; then
    compose pull relay
else
    compose build relay
fi

set --
if [ -n "$ticket_file" ]; then
    set -- --ticket-issuer "$issuer" --node-id "$node"
    if [ -n "$access" ]; then set -- "$@" "$access"; fi
fi
if [ -n "$ip" ]; then set -- "$@" --ip "$ip"; fi
compose run --rm --no-deps --pull never -T "$provision" "$@" < "${archive:-/dev/null}"
ensure_idle
compose up -d --no-build --pull never --force-recreate --wait --wait-timeout 60 relay
if compose exec -T relay test -r /var/lib/quietdesk-relay/access.key; then
    echo 'Relay is healthy. Retrieve the access key privately with:'
    echo "  docker compose -f \"$compose_path\" exec -T relay cat /var/lib/quietdesk-relay/access.key"
else
    echo 'Relay is healthy. This node uses account tickets without an access key.'
fi
