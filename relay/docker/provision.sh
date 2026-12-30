#!/bin/sh
set -eu
umask 077

staging="$(mktemp -d)"
temporary_key=''
temporary_authority=''
tls=/etc/quietdesk-relay
state=/var/lib/quietdesk-relay
authority="$tls/tickets.conf"
active_key="$state/access.key"
inactive_key="$state/access.key.disabled"
registry="$state/devices.json"
trap 'rm -rf "$staging"; if [ -n "$temporary_key" ]; then rm -f "$temporary_key"; fi; if [ -n "$temporary_authority" ]; then rm -f "$temporary_authority"; fi' EXIT

usage() {
    echo 'Usage: provision-relay [--ticket-issuer ID --node-id ID [--no-access-key|--with-access-key]] [--ip SERVER_IP]' >&2
    exit 1
}

requested_issuer=''
requested_node=''
selection=''
ip=''
while [ "$#" -gt 0 ]; do
    case "$1" in
        --ticket-issuer)
            [ "$#" -gt 1 ] && [ -n "$2" ] && [ -z "$requested_issuer" ] || usage
            requested_issuer="$2"; shift 2 ;;
        --node-id)
            [ "$#" -gt 1 ] && [ -n "$2" ] && [ -z "$requested_node" ] || usage
            requested_node="$2"; shift 2 ;;
        --no-access-key|--with-access-key)
            [ -z "$selection" ] || usage
            selection="$1"; shift ;;
        --ip)
            [ "$#" -gt 1 ] && [ -z "$ip" ] || usage
            case "$2" in
                ''|*[!0-9a-fA-F:.]*) echo 'Expected an IPv4 or IPv6 address.' >&2; exit 1 ;;
            esac
            ip="$2"; shift 2 ;;
        *) usage ;;
    esac
done
if [ -n "$requested_issuer$requested_node$selection" ]; then
    [ -n "$requested_issuer" ] && [ -n "$requested_node" ] || usage
fi

mode=legacy
issuer=''
node=''
if [ -e "$authority" ] || [ -L "$authority" ]; then
    metadata="$(/usr/local/bin/relay-entrypoint --auth-metadata)"
    IFS=' ' read -r mode issuer node <<EOF
$metadata
EOF
fi

set --
if [ -z "$ip" ]; then set -- fullchain.pem privkey.pem; fi
if [ -n "$requested_issuer" ]; then set -- "$@" ticket.keys; fi
if [ "$#" -gt 0 ]; then tar -xf - -C "$staging" "$@"; fi
if [ -n "$ip" ]; then
    if [ -e "$tls/fullchain.pem" ] && [ -e "$tls/privkey.pem" ]; then
        cp "$tls/fullchain.pem" "$tls/privkey.pem" "$staging/"
    elif [ -e "$tls/fullchain.pem" ] || [ -e "$tls/privkey.pem" ]; then
        echo 'Incomplete TLS identity; restore both certificate and private key.' >&2
        exit 1
    else
        for retained in "$active_key" "$inactive_key" "$registry" "$authority"; do
            if [ -e "$retained" ] || [ -L "$retained" ]; then
                echo 'Existing relay state has no TLS identity; restore it or provide a replacement certificate explicitly.' >&2
                exit 1
            fi
        done
        openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 365 \
            -subj '/CN=QuietDesk Relay' -addext "subjectAltName=IP:$ip" \
            -addext 'basicConstraints=critical,CA:FALSE' \
            -addext 'keyUsage=critical,digitalSignature,keyEncipherment' \
            -addext 'extendedKeyUsage=serverAuth' \
            -keyout "$staging/privkey.pem" -out "$staging/fullchain.pem" 2> "$staging/generation.log" || {
                echo 'Cannot generate certificate; verify the IPv4 or IPv6 address.' >&2
                exit 1
            }
    fi
    openssl x509 -in "$staging/fullchain.pem" -noout -checkip "$ip" >/dev/null || {
        echo 'Saved certificate does not match this IP; provide a replacement certificate explicitly.' >&2
        exit 1
    }
fi

for certificate in "$staging/fullchain.pem" "$staging/privkey.pem"; do
    if ! [ -f "$certificate" ] || [ -L "$certificate" ]; then
        echo 'Certificate and private key must be regular files.' >&2
        exit 1
    fi
done
openssl x509 -in "$staging/fullchain.pem" -noout -checkend 0 >/dev/null
openssl x509 -in "$staging/fullchain.pem" -pubkey -noout > "$staging/cert-public.pem"
openssl pkey -in "$staging/privkey.pem" -passin pass: -pubout > "$staging/key-public.pem"
if ! cmp -s "$staging/cert-public.pem" "$staging/key-public.pem"; then
    echo 'Certificate and private key do not match.' >&2
    exit 1
fi

candidate_authority="$authority"
if [ -n "$requested_issuer" ]; then
    case "$selection" in
        --no-access-key) mode=ticket-only ;;
        --with-access-key) mode=dual ;;
        '') if [ "$mode" = legacy ]; then mode=dual; fi ;;
    esac
    issuer="$requested_issuer"
    node="$requested_node"
    if ! [ -f "$staging/ticket.keys" ] || [ -L "$staging/ticket.keys" ]; then
        echo 'Ticket public keys must be a regular file.' >&2
        exit 1
    fi
    candidate_authority="$staging/tickets.conf"
    {
        printf '# quietdesk-relay-v1 %s %s %s\n' "$mode" "$issuer" "$node"
        cat "$staging/ticket.keys"
    } > "$candidate_authority"
fi

for key in "$active_key" "$inactive_key"; do
    if [ -L "$key" ] || { [ -e "$key" ] && ! [ -f "$key" ]; }; then
        echo 'The relay access key must be a regular file.' >&2
        exit 1
    fi
done
if [ -f "$active_key" ] && [ -f "$inactive_key" ]; then
    echo 'Both active and disabled access keys exist; resolve the conflict before redeploying.' >&2
    exit 1
fi

candidate_key=''
if [ "$mode" != ticket-only ]; then
    if [ -f "$active_key" ]; then
        candidate_key="$active_key"
    elif [ -f "$inactive_key" ]; then
        if [ "$selection" != --with-access-key ]; then
            echo 'Access key is disabled; use --with-access-key explicitly to restore it.' >&2
            exit 1
        fi
        candidate_key="$inactive_key"
    else
        if [ -e "$registry" ] || [ -L "$registry" ]; then
            echo 'Device registry exists without an access key; restore the original access key first.' >&2
            exit 1
        fi
        candidate_key="$staging/access.key"
        openssl rand -hex 32 > "$candidate_key"
    fi
fi

if [ "$mode" != legacy ]; then
    set -- --check-config --cert "$staging/fullchain.pem" --key "$staging/privkey.pem" \
        --ticket-key-file "$candidate_authority" --ticket-issuer "$issuer" --node-id "$node"
    if [ -n "$candidate_key" ]; then
        set -- "$@" --access-key-file "$candidate_key" --state "$registry"
    fi
    /usr/local/bin/quietdesk-relay "$@"
fi
if [ -n "$requested_issuer" ]; then
    temporary_authority="$(mktemp "$tls/.tickets.XXXXXX")"
    cp "$candidate_authority" "$temporary_authority"
fi

cp "$staging/fullchain.pem" "$tls/fullchain.pem"
cp "$staging/privkey.pem" "$tls/privkey.pem"
chmod 600 "$tls/fullchain.pem" "$tls/privkey.pem"
if [ "$mode" = ticket-only ] && [ -f "$active_key" ]; then
    # A pre-ticket image must fail closed during rollback instead of accepting this key.
    chmod 600 "$active_key"
    mv "$active_key" "$inactive_key"
fi
if [ -n "$temporary_authority" ]; then
    mv "$temporary_authority" "$authority"
    temporary_authority=''
fi
if [ "$candidate_key" = "$inactive_key" ]; then
    mv "$inactive_key" "$active_key"
elif [ "$candidate_key" = "$staging/access.key" ]; then
    temporary_key="$(mktemp "$state/.access-key.XXXXXX")"
    cp "$candidate_key" "$temporary_key"
    ln "$temporary_key" "$active_key"
    rm "$temporary_key"
    temporary_key=''
fi
echo 'Relay identity and authorization configuration installed.'
openssl x509 -in "$tls/fullchain.pem" -noout -fingerprint -sha256
