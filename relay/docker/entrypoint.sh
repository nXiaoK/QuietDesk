#!/bin/sh
set -eu

relay=/usr/local/bin/quietdesk-relay
tls=/etc/quietdesk-relay
state=/var/lib/quietdesk-relay
case "${1:-}" in
    enroll|serve) exec "$relay" "$@" --dir "$state" ;;
esac
authority="$tls/tickets.conf"
mode=legacy
issuer=
node=

if [ "$#" -eq 0 ] || { [ "$#" -eq 1 ] && [ "$1" = --auth-metadata ]; }; then
    if [ -e "$authority" ] || [ -L "$authority" ]; then
        if ! [ -f "$authority" ] || [ -L "$authority" ] ||
            ! IFS=' ' read -r comment layout mode issuer node remainder < "$authority" ||
            [ "$comment" != '#' ] || [ "$layout" != quietdesk-relay-v1 ] ||
            [ -z "$issuer" ] || [ -z "$node" ] || [ -n "$remainder" ] ||
            { [ "$mode" != dual ] && [ "$mode" != ticket-only ]; }; then
            echo 'Invalid relay authorization metadata.' >&2
            exit 1
        fi
    fi
    if [ "$#" -eq 1 ]; then
        printf '%s %s %s\n' "$mode" "$issuer" "$node"
        exit 0
    fi

    set -- --listen :7443 --cert "$tls/fullchain.pem" --key "$tls/privkey.pem"
    if [ "$mode" != legacy ]; then
        set -- "$@" --ticket-key-file "$authority" --ticket-issuer "$issuer" --node-id "$node"
    fi
    if [ -n "${QUIETDESK_RELAY_USAGE_URL:-}" ]; then
        set -- "$@" --usage-url "$QUIETDESK_RELAY_USAGE_URL" --usage-key-file "$tls/usage-key.txt"
    fi
    if [ "$mode" != ticket-only ]; then
        set -- "$@" --access-key-file "$state/access.key" --state "$state/devices.json"
    fi
fi
exec "$relay" --update-dir "$state/updates" "$@"
