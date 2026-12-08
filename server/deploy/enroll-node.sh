#!/bin/sh
set +x
set -eu
umask 077

fail() { printf '%s\n' "$*" >&2; exit 1; }
https() { curl -q -fsS --proto '=https' --tlsv1.2 --connect-timeout 10 --max-time 60 "$@"; }

[ "$#" -ge 3 ] || fail 'Invalid installer arguments.'
kind=$1 origin=$2 address=$3
migrate=false
case "$origin" in https://?*) ;; *) fail 'An HTTPS admin origin is required.' ;; esac
case "$kind" in
    headscale)
        [ "$#" -eq 3 ] || fail 'Invalid Headscale arguments.'
        case "$address" in https://?*) ;; *) fail 'An HTTPS Headscale origin is required.' ;; esac
        project=quietdesk-enrolled-headscale
        ;;
    relay)
        if [ "$#" -eq 8 ] && [ "$8" = --migrate ]; then migrate=true
        elif [ "$#" -ne 7 ]; then fail 'Invalid relay arguments.'
        fi
        node=$4 issuer=$5 host=$6 port=$7
        case "$node" in r[0-9a-z]*) ;; *) fail 'Invalid relay node ID.' ;; esac
        case "$node" in *[!0-9a-z]*) fail 'Invalid relay node ID.' ;; esac
        case "$host" in ''|-*|.*|*[!0-9a-zA-F:.-]*) fail 'Invalid relay host.' ;; esac
        # IPv6 literals contain a colon and IPv4 literals only digits and dots; anything else is a DNS name.
        case "$host" in *:*) named= ;; *[!0-9.]*) named=1 ;; *) named= ;; esac
        case "$port" in ''|*[!0-9]*) fail 'Invalid relay port.' ;; esac
        project="quietdesk-enrolled-relay-$node"
        ;;
    *) fail 'Unknown node kind.' ;;
esac

[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || fail 'Run as root on a Linux Docker host.'
for tool in curl docker flock; do
    command -v "$tool" >/dev/null || fail "Required command not found: $tool"
done
docker info >/dev/null 2>&1 || fail 'Docker Engine is unavailable.'
root="/var/lib/quietdesk-node-enrollment/$project"
mkdir -p "$root"
exec 9>"$root/lock"
flock -n 9 || fail 'Another installer is running for this node.'
identity="$(printf '%s\n' "$origin" "$address")"
if [ -f "$root/identity" ]; then
    [ "$(cat "$root/identity")" = "$identity" ] || fail 'An installation already uses a different address. Uninstall it first.'
else
    printf '%s\n' "$identity" >"$root/identity"
fi

start_existing() {
    [ "$(docker inspect -f '{{index .Config.Labels "local.quietdesk.enrollment"}}' "$project" 2>/dev/null)" = "$project" ] ||
        fail 'A container with this name is not owned by this installer.'
    docker start "$project" >/dev/null
}

# With a stored usage key the relay reports traffic to the account server, which enables rate and quota policies.
run_relay() {
    set -- --name "$project" --label "local.quietdesk.enrollment=$project" --restart unless-stopped \
        --read-only --cap-drop ALL --security-opt no-new-privileges \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,mode=1777 \
        -p "$port:7443/tcp" -p "$port:7443/udp" \
        -v "$project-state:/var/lib/quietdesk-relay" -v "$project-tls:/etc/quietdesk-relay:ro" "$image"
    if [ -f "$root/usage" ]; then
        set -- "$@" --listen :7443 --cert /etc/quietdesk-relay/fullchain.pem --key /etc/quietdesk-relay/privkey.pem \
            --ticket-key-file /etc/quietdesk-relay/tickets.conf --ticket-issuer "$issuer" --node-id "$node" \
            --usage-url "$origin/api/v1/relay/usage" --usage-key-file /var/lib/quietdesk-relay/usage.key
    fi
    docker run -d --pull never "$@" >/dev/null
}

wait_healthy() {
    attempt=0
    while :; do
        if [ "$kind" = headscale ]; then
            docker exec "$project" /ko-app/headscale health >/dev/null 2>&1 && return 0
        else
            [ "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$project")" = healthy ] && return 0
        fi
        if [ "$attempt" -ge 90 ]; then
            docker inspect -f 'Container status: {{.State.Status}} (exit code {{.State.ExitCode}})' "$project" >&2 || true
            fail "Docker health check did not pass. Check container logs locally: docker logs --tail 50 $project"
        fi
        sleep 2
        attempt=$((attempt + 1))
    done
}

wait_headscale_https() {
    version_url="${address%/}/version"
    printf 'Checking Headscale HTTPS at %s before redeeming the ticket.\n' "$version_url"
    for attempt in 1 2 3 4 5 6; do
        if status="$(https --no-fail --max-time 5 -o /dev/null -w '%{http_code}' "$version_url")"; then
            [ "$status" = 200 ] && return 0
        else
            status='transport error'
        fi
        case "$status" in
            000|429|5??|'transport error') [ "$attempt" -lt 6 ] || break; sleep 2 ;;
            *) break ;;
        esac
    done
    case "$status" in
        'transport error') ;;
        *) status="HTTP $status" ;;
    esac
    printf 'Headscale HTTPS check failed: GET %s (%s).\n' "$version_url" "$status" >&2
    printf '%s\n' 'UDP 3478 is needed for STUN but is separate from this HTTPS check.' >&2
    fail 'The container passed its local health check. Check DNS, HTTPS certificate, and reverse proxy routing to 127.0.0.1:8080. The installer did not redeem the ticket; retry the same command before the ticket expires.'
}

load_managed_image() {
    case "$(uname -m)" in
        x86_64|amd64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) fail 'Unsupported Linux relay architecture.' ;;
    esac
    command -v sha256sum >/dev/null || fail 'Required command not found: sha256sum'
    https --max-time 600 --max-filesize 134217728 --data-urlencode "ticket@$work/ticket" \
        -D "$work/image-headers" -o "$work/image.tar.gz" "$origin/node-enrollment/relay-image/$arch" ||
        fail 'Cannot download the relay image from the management server. Sync relay software there, then retry before the ticket expires.'
    digest="$(awk 'tolower($1)=="x-quietdesk-sha256:" {gsub(/\r/,"",$2); print $2}' "$work/image-headers")"
    [ "${#digest}" -eq 64 ] && printf '%s\n' "$digest" | grep -Eqx '[0-9a-f]{64}' || fail 'Missing verified relay image digest.'
    (cd "$work" && printf '%s  image.tar.gz\n' "$digest" | sha256sum -c - >/dev/null) || fail 'Relay image checksum mismatch.'
    docker load --input "$work/image.tar.gz" >"$work/load-result" || fail 'Cannot import the relay image.'
    image_tag="$(sed -n 's/^Loaded image: //p' "$work/load-result")"
    printf '%s\n' "$image_tag" | grep -Eqx "quietdesk-relay-bootstrap:[0-9]+\.[0-9]+\.[0-9]+-$arch" ||
        fail 'Unexpected relay image tag.'
    [ "$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$image_tag")" = "linux/$arch" ] || fail 'Unexpected relay image architecture.'
    image="$(docker image inspect --format '{{.Id}}' "$image_tag")"
}

finish_usage_setup() {
    # The server returns this key once. Keep a private pending copy until the supervised container is healthy.
    grep -Eqx '[0-9a-f]{64}' "$root/usage.pending" || fail 'Invalid stored usage credential.'
    docker run --rm -i --pull never --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        -v "$project-state:/var/lib/quietdesk-relay" --entrypoint sh "$image" \
        -c 'umask 077; f=$(mktemp /var/lib/quietdesk-relay/.usage.XXXXXX) && cat >"$f" && mv "$f" /var/lib/quietdesk-relay/usage.key' <"$root/usage.pending"
    touch "$root/usage"
    if docker container inspect "$project" >/dev/null 2>&1; then
        [ "$(docker inspect -f '{{index .Config.Labels "local.quietdesk.enrollment"}}' "$project")" = "$project" ] ||
            fail 'The current container is not owned by this enrollment.'
        docker rm -f "$project" >/dev/null
    fi
    run_relay
    wait_healthy
    touch "$root/enrolled"
    rm -f "$root/usage.pending"
}

backup="$project-before-update"
restore_migration() {
    if docker container inspect "$backup" >/dev/null 2>&1; then
        [ "$(docker inspect -f '{{index .Config.Labels "local.quietdesk.enrollment"}}' "$backup")" = "$project" ] ||
            fail 'Cannot recover: unexpected container at rollback name.'
        if docker container inspect "$project" >/dev/null 2>&1; then
            [ "$(docker inspect -f '{{index .Config.Labels "local.quietdesk.enrollment"}}' "$project")" = "$project" ] ||
                fail 'Cannot recover: current container is not owned by this installation.'
            docker rm -f "$project" >/dev/null
        fi
        docker rename "$backup" "$project"
        docker start "$project" >/dev/null
        cp "$root/migrating" "$root/image.next" && mv "$root/image.next" "$root/image"
    fi
    rm -f "$root/migrating"
}

if [ "$kind" = relay ] && [ -f "$root/migrating" ]; then restore_migration; fi
image=''
if [ "$kind" = relay ] && [ -s "$root/image" ]; then image="$(cat "$root/image")"; fi
if [ "$kind" = relay ] && [ -s "$root/usage.pending" ]; then
    [ -n "$image" ] || fail 'Missing local image for interrupted relay enrollment.'
    finish_usage_setup
    printf '%s\n' 'Resumed relay enrollment and management heartbeat.'
    exit 0
fi
if [ -f "$root/enrolled" ] && [ "$migrate" = false ]; then
    # An interrupted switch to usage reporting leaves no container behind.
    if [ "$kind" = relay ] && ! docker container inspect "$project" >/dev/null 2>&1; then
        [ -n "$image" ] || fail 'The saved relay image is missing; import the verified relay image from the management console before recovery.'
        run_relay
    else
        start_existing
    fi
    wait_healthy
    printf '%s\n' 'Node already enrolled and healthy.'
    exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
IFS= read -r ticket || fail 'Missing enrollment ticket.'
printf '%s' "$ticket" >"$work/ticket"
unset ticket

if [ "$migrate" = true ]; then
    [ -f "$root/enrolled" ] && [ -f "$root/usage" ] ||
        fail 'Migration requires a previously enrolled relay with a configured usage key.'
    [ "$(docker inspect -f '{{index .Config.Labels "local.quietdesk.enrollment"}}' "$project")" = "$project" ] ||
        fail 'Existing container does not belong to this enrollment.'
    load_managed_image
    old="$(docker inspect -f '{{.Image}}' "$project")"
    if [ "$old" = "$image" ]; then
        wait_healthy
        printf '%s\n' 'The selected management image is already running.'
        exit 0
    fi
    if docker container inspect "$backup" >/dev/null 2>&1; then fail 'Rollback container name already in use.'; fi
    health="$(docker exec "$project" wget -q -T 3 -O - http://127.0.0.1:9091/healthz)" || fail 'Existing relay is unavailable.'
    for field in activeTunnels pendingTunnels datagramSessions; do
        printf '%s\n' "$health" | grep -Eq '"'"$field"'"[[:space:]]*:[[:space:]]*0[[:space:]]*[,}]' ||
            fail 'The relay has active sessions or unrecognized health data; retry during a maintenance window.'
    done
    printf '%s\n' "$old" >"$root/migrating"
    docker rename "$project" "$backup"
    if docker stop "$backup" >/dev/null && (run_relay && wait_healthy); then
        printf '%s\n' "$image" >"$root/image.next" && mv "$root/image.next" "$root/image"
        docker rm "$backup" >/dev/null
        rm -f "$root/migrating"
        printf '%s\n' 'Existing relay migrated; certificates, registration and usage key retained.'
        exit 0
    fi
    restore_migration
    fail 'The new relay failed its health check; restored the previous container.'
fi

if docker container inspect "$project" >/dev/null 2>&1; then
    start_existing
    if [ "$kind" = relay ]; then image="$(docker inspect -f '{{.Image}}' "$project")"; fi
elif [ "$kind" = headscale ]; then
    image='docker.io/headscale/headscale:0.29.8@sha256:f549a444481d7ab0ad8b506a7ee43cadb00001a20fbaec34b56f8ccb136735e0'
    https "$origin/node-enrollment/headscale-config" -o "$work/config"
    install -m 644 "$work/config" "$root/headscale.yaml"
    docker run -d --name "$project" --label "local.quietdesk.enrollment=$project" --restart unless-stopped \
        --read-only --cap-drop ALL --security-opt no-new-privileges \
        --tmpfs /var/run/headscale:rw,noexec,nosuid,nodev,mode=0700 \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,mode=1777 \
        -p 127.0.0.1:8080:8080 -p 3478:3478/udp \
        -e "HEADSCALE_SERVER_URL=$address" \
        -v "$root/headscale.yaml:/etc/headscale/config.yaml:ro" -v "$project-data:/var/lib/headscale" \
        "$image" serve >/dev/null
else
    load_managed_image
    printf '%s\n' "$image" >"$root/image"
    https "$origin/node-enrollment/relay-keys" -o "$work/ticket.keys"
    if [ -n "$named" ]; then
        # The image only self-signs for an IP, so a named node gets its pinned certificate here.
        docker run --rm --pull never --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
            --tmpfs /tmp:rw,noexec,nosuid,nodev,mode=1777 -e "RELAY_HOST=$host" --entrypoint sh "$image" -c '
            umask 077; cd /tmp && openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 365 \
                -subj "/CN=QuietDesk Relay" -addext "subjectAltName=DNS:$RELAY_HOST" \
                -addext "basicConstraints=critical,CA:FALSE" \
                -addext "keyUsage=critical,digitalSignature,keyEncipherment" \
                -addext "extendedKeyUsage=serverAuth" \
                -keyout privkey.pem -out fullchain.pem 2>/dev/null && tar -cf - fullchain.pem privkey.pem' >"$work/tls.tar" ||
            fail 'Could not generate the relay certificate.'
        tar -xf "$work/tls.tar" -C "$work" fullchain.pem privkey.pem
        tar -cf "$work/keys.tar" -C "$work" fullchain.pem privkey.pem ticket.keys
        set --
    else
        tar -cf "$work/keys.tar" -C "$work" ticket.keys
        set -- --ip "$host"
    fi
    docker run --rm -i --pull never --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,mode=1777 \
        -v "$project-state:/var/lib/quietdesk-relay" -v "$project-tls:/etc/quietdesk-relay" \
        --entrypoint /usr/local/bin/provision-relay "$image" \
        --ticket-issuer "$issuer" --node-id "$node" --no-access-key "$@" <"$work/keys.tar" >/dev/null
    run_relay
fi

wait_healthy
if [ "$kind" = headscale ]; then
    wait_headscale_https
    if [ ! -s "$root/headscale.key" ]; then
        docker exec "$project" /ko-app/headscale apikeys create --expiration 90d >"$work/api-key" 2>/dev/null ||
            fail 'Could not create a Headscale management key.'
        mv "$work/api-key" "$root/headscale.key"
    fi
    credential="$root/headscale.key"
else
    docker exec "$project" openssl x509 -in /etc/quietdesk-relay/fullchain.pem -noout -fingerprint -sha256 >"$work/fingerprint"
    sed 's/^[^=]*=//; s/://g' "$work/fingerprint" >"$work/pin"
    credential="$work/pin"
fi

redeem_url="$origin/node-enrollment/redeem"
if status="$(https --no-fail --data-urlencode "ticket@$work/ticket" --data-urlencode "kind=$kind" \
    --data-urlencode "credential@$credential" -D "$work/redeem-headers" -o "$work/redeem-body" -w '%{http_code}' "$redeem_url")"; then
    if [ "$status" != 204 ] && { [ "$kind" != relay ] || [ "$status" != 200 ]; }; then
        printf 'Enrollment confirmation failed: POST %s (HTTP %s).\n' "$redeem_url" "$status" >&2
        if [ "$status" = 502 ]; then
            reason="$(awk '
                /^HTTP\// { reason = "" }
                tolower($1) == "x-quietdesk-enrollment-reason:" && NF == 2 {
                    sub(/\r$/, "", $2)
                    if ($2 ~ /^(headscale|relay)_[a-z0-9_]+$/ && length($2) <= 80) reason = $2
                }
                END { print reason }
            ' "$work/redeem-headers")"
            if [ -n "$reason" ]; then
                printf 'QuietDesk enrollment reason: %s\n' "$reason" >&2
            fi
        fi
        if [ "$kind" = headscale ] && [ "$status" = 502 ]; then
            printf '%s\n' 'Check the admin reverse proxy and the account server access to the Headscale HTTPS management API, database policy mode, and existing registrations.' >&2
        fi
        fail 'Check the admin node list and audit log before generating a new ticket. The ticket may already have been consumed.'
    fi
else
    fail "Enrollment confirmation failed: POST $redeem_url (transport error). Check the admin node list and audit log before generating a new ticket; the request may already have been processed."
fi
if [ "$kind" = relay ] && [ "$status" = 200 ]; then
    grep -Eqx '[0-9a-f]{64}' "$work/redeem-body" || fail 'The management server returned an invalid relay usage credential.'
    install -m 600 "$work/redeem-body" "$root/usage.next"
    mv "$root/usage.next" "$root/usage.pending"
    finish_usage_setup
else
    touch "$root/enrolled"
fi
rm -f "$root/headscale.key"
printf '%s\n' 'Node is healthy and enrolled.'
