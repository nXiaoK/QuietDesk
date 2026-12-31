#!/usr/bin/env bash
set -euo pipefail
set +x

PREFLIGHT=0
DEVELOPER_ID=0
if [[ "${1:-}" == "--developer-id" ]]; then
    DEVELOPER_ID=1
fi
if [[ "${1:-}" == "--preflight" ]]; then
    PREFLIGHT=1
fi

P12_B64="${QUIETDESK_CODESIGN_P12_BASE64:-}"
P12_PASS="${QUIETDESK_CODESIGN_P12_PASSWORD:-}"
PINNED_SHA1="${QUIETDESK_SIGNING_LEAF_SHA1:-}"
REQUESTED_IDENTITY="${QUIETDESK_SIGNING_IDENTITY:-${SIGNING_IDENTITY:-}}"
REQUIRE_SELF_SIGNED="${QUIETDESK_REQUIRE_SELF_SIGNED:-0}"
EXPECTED="$(printf '%s' "$PINNED_SHA1" | tr -d ': ' | tr '[:lower:]' '[:upper:]')"

if [[ "$REQUIRE_SELF_SIGNED" == 1 ]]; then
    if [[ ! "$EXPECTED" =~ ^[A-F0-9]{40}$ || "$DEVELOPER_ID" == 1 || "${QUIETDESK_ADHOC_SIGNING:-0}" == 1 ]]; then
        echo "::error::macOS 候选必须使用固定的自签代码签名证书，请检查 QUIETDESK_SIGNING_LEAF_SHA1。" >&2
        exit 1
    fi
fi

PREINSTALLED=0
if [[ -z "${P12_B64//[[:space:]]/}" ]]; then
    if [[ "$REQUIRE_SELF_SIGNED" == 1 ]]; then
        if [[ "${RUNNER_ENVIRONMENT:-}" != self-hosted || -n "$P12_PASS" ]]; then
            echo "::error::缺少 PKCS#12。只有自托管 Mac 可直接使用预装的固定签名身份。" >&2
            exit 1
        fi
        PREINSTALLED=1
    elif [[ "$PREFLIGHT" == "1" ]]; then
        echo "::warning::未配置 QUIETDESK_CODESIGN_P12_BASE64，本次构建使用临时签名（ad-hoc）；覆盖安装后需重新授予录屏与辅助功能权限。"
    fi
    if [[ "$PREINSTALLED" == 0 ]]; then exit 0; fi
fi

if [[ "$PREINSTALLED" == 0 && -z "$P12_PASS" ]]; then
    echo "::error::已配置 QUIETDESK_CODESIGN_P12_BASE64，但缺少 QUIETDESK_CODESIGN_P12_PASSWORD。" >&2
    exit 1
fi

BASE_TMP="${RUNNER_TEMP:-/tmp}"
STATE_DIR="$(mktemp -d "$BASE_TMP/quietdesk-ci-signing.XXXXXX")"
chmod 700 "$STATE_DIR"

P12_FILE="$STATE_DIR/codesign.p12"
CERT_PEM="$STATE_DIR/codesign-certs.pem"
KEYCHAIN_PATH="$STATE_DIR/quietdesk-signing.keychain-db"
KEYCHAIN_CREATED=0

cleanup_on_failure() {
    local code=$?
    rm -f "$P12_FILE"
    if [[ $code -ne 0 ]]; then
        if [[ "$KEYCHAIN_CREATED" == "1" ]]; then
            if [[ ${#EXISTING_KEYCHAINS[@]} -gt 0 ]]; then
                security list-keychains -d user -s "${EXISTING_KEYCHAINS[@]}" >/dev/null 2>&1 || true
            fi
            security delete-keychain "$KEYCHAIN_PATH" >/dev/null 2>&1 || true
        fi
        rm -rf "$STATE_DIR"
    fi
}
trap cleanup_on_failure EXIT INT TERM

verify_self_signed() {
    # macOS LibreSSL rejects non-CA trust anchors. Use OpenSSL 3 as for the release manifests.
    local openssl_bin=openssl candidate usage
    for candidate in /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl; do
        if [[ -x "$candidate" ]]; then openssl_bin="$candidate"; break; fi
    done
    usage="$("$openssl_bin" x509 -in "$CERT_PEM" -noout -ext keyUsage,extendedKeyUsage,basicConstraints)"
    if [[ "$(grep -c 'BEGIN CERTIFICATE' "$CERT_PEM")" != 1 ||
          "$usage" != *"Digital Signature"* || "$usage" != *"Code Signing"* || "$usage" != *"CA:FALSE"* ]] ||
        ! "$openssl_bin" verify -check_ss_sig -trusted "$CERT_PEM" "$CERT_PEM" >/dev/null 2>&1; then
        echo "::error::必须使用有效的自签代码签名证书，不能使用 CA 签发的证书。" >&2
        exit 1
    fi
}

if [[ "$PREINSTALLED" == 1 ]]; then
    # A preconfigured runner must already trust the pinned identity and hold its private key.
    if ! security find-identity -v -p codesigning | awk -v pin="$EXPECTED" '$2 == pin { found=1 } END { exit !found }'; then
        echo "::error::自托管 Mac 未找到与固定指纹匹配的有效代码签名身份。" >&2
        exit 1
    fi
    security find-certificate -a -p | python3 -c '
import hashlib, re, ssl, sys
for pem in re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", sys.stdin.read(), re.S):
    if hashlib.sha1(ssl.PEM_cert_to_DER_cert(pem)).hexdigest().upper() == sys.argv[1]:
        print(pem)
        break
else:
    sys.exit("Pinned certificate unavailable")
' "$EXPECTED" > "$CERT_PEM"
    verify_self_signed
    rm -rf "$STATE_DIR"
    if [[ "$PREFLIGHT" == 0 ]]; then
        printf 'SIGNING_IDENTITY=%s\nQUIETDESK_SIGNING_LEAF_SHA1=%s\n' "$EXPECTED" "$EXPECTED" >> "$GITHUB_ENV"
    fi
    echo "==> 已验证自托管 Mac 预装的固定自签身份。"
    exit 0
fi

python3 - "$P12_FILE" <<'PY'
import base64
import os
from pathlib import Path
import sys

raw = os.environ.get("QUIETDESK_CODESIGN_P12_BASE64", "").strip()
try:
    decoded = base64.b64decode(raw, validate=False)
except Exception as exc:
    sys.stderr.write("ERROR: QUIETDESK_CODESIGN_P12_BASE64 不是有效的 Base64 编码。\n")
    sys.exit(1)
if len(decoded) < 64:
    sys.stderr.write("ERROR: 解码后的 PKCS#12 数据长度异常，请检查 QUIETDESK_CODESIGN_P12_BASE64。\n")
    sys.exit(1)
out = Path(sys.argv[1])
out.write_bytes(decoded)
os.chmod(out, 0o600)
PY

# 先在导入钥匙串前用本机 LibreSSL 校验密码、证书有效期与私钥存在性
if ! /usr/bin/openssl pkcs12 -in "$P12_FILE" -passin env:QUIETDESK_CODESIGN_P12_PASSWORD -clcerts -nokeys -out "$CERT_PEM" >/dev/null 2>&1; then
    echo "::error::无法使用 QUIETDESK_CODESIGN_P12_PASSWORD 解析 PKCS#12 证书（密码错误或文件损坏）。" >&2
    exit 1
fi
chmod 600 "$CERT_PEM"

if ! grep -q "BEGIN CERTIFICATE" "$CERT_PEM"; then
    echo "::error::PKCS#12 中未找到代码签名证书。" >&2
    exit 1
fi

if ! /usr/bin/openssl x509 -in "$CERT_PEM" -noout -checkend 0 >/dev/null 2>&1; then
    echo "::error::代码签名证书已过期，请更新证书后重试。" >&2
    exit 1
fi

BAGS="$(/usr/bin/openssl pkcs12 -in "$P12_FILE" -passin env:QUIETDESK_CODESIGN_P12_PASSWORD -info -noout 2>&1)"
if ! grep -Eiq "^[[:space:]]*(shrouded keybag|key bag|keybag)(:|[[:space:]]*$)" <<< "$BAGS"; then
    echo "::error::PKCS#12 中未包含私钥，无法用于代码签名。" >&2
    exit 1
fi

SUBJECT="$(/usr/bin/openssl x509 -in "$CERT_PEM" -noout -subject | sed 's/^subject=//')"
ISSUER="$(/usr/bin/openssl x509 -in "$CERT_PEM" -noout -issuer | sed 's/^issuer=//')"
LEAF_SHA1="$(/usr/bin/openssl x509 -in "$CERT_PEM" -noout -fingerprint -sha1 | awk -F= '{gsub(/:/, "", $2); print toupper($2)}')"
END_DATE="$(/usr/bin/openssl x509 -in "$CERT_PEM" -noout -enddate | sed 's/^notAfter=//')"

if [[ -n "$PINNED_SHA1" ]]; then
    if [[ "$LEAF_SHA1" != "$EXPECTED" ]]; then
        echo "::error::导入证书的 SHA-1 ($LEAF_SHA1) 与 QUIETDESK_SIGNING_LEAF_SHA1 ($EXPECTED) 不一致。" >&2
        exit 1
    fi
fi

if [[ "$REQUIRE_SELF_SIGNED" == 1 ]]; then
    verify_self_signed
    # Only the public key reaches the shell. Do not persist an unencrypted private key.
    public_key="$(/usr/bin/openssl pkcs12 -in "$P12_FILE" -passin env:QUIETDESK_CODESIGN_P12_PASSWORD -nocerts -nodes |
                  /usr/bin/openssl pkey -pubout)"
    if [[ "$SUBJECT" != "$ISSUER" || "$public_key" != "$(/usr/bin/openssl x509 -in "$CERT_PEM" -noout -pubkey)" ]]; then
        echo "::error::签名证书必须自签且与 PKCS#12 中的私钥匹配。" >&2
        exit 1
    fi
fi

if [[ "$DEVELOPER_ID" == "1" && ( -z "$PINNED_SHA1" || "$SUBJECT" == "$ISSUER" ) ]]; then
    echo "::error::Developer ID import requires a pinned, CA-issued identity." >&2
    exit 1
fi

if [[ "$PREFLIGHT" == "1" ]]; then
    rm -rf "$STATE_DIR"
    echo "==> 代码签名证书预检通过: $SUBJECT (SHA-1: $LEAF_SHA1, 有效期至: $END_DATE)"
    exit 0
fi

KEYCHAIN_PASS="$(/usr/bin/openssl rand -hex 24)"

# Capture the status before parsing. Process substitution would hide a failed read.
KEYCHAIN_LIST="$(security list-keychains -d user)"
EXISTING_KEYCHAINS=()
while IFS= read -r line; do
    cleaned="$(printf '%s' "$line" | sed -E 's/^[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/')"
    [[ -n "$cleaned" ]] && EXISTING_KEYCHAINS+=("$cleaned")
done <<< "$KEYCHAIN_LIST"
SEARCH_LIST=("$KEYCHAIN_PATH")
if [[ ${#EXISTING_KEYCHAINS[@]} -gt 0 ]]; then
    printf '%s\n' "${EXISTING_KEYCHAINS[@]}" > "$STATE_DIR/previous-keychains.txt"
    SEARCH_LIST+=("${EXISTING_KEYCHAINS[@]}")
fi

security create-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN_PATH"
KEYCHAIN_CREATED=1
security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
security unlock-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN_PATH"
security list-keychains -d user -s "${SEARCH_LIST[@]}"

security import "$P12_FILE" \
    -k "$KEYCHAIN_PATH" \
    -P "$P12_PASS" \
    -T /usr/bin/codesign \
    -T /usr/bin/productsign \
    -f pkcs12 >/dev/null
rm -f "$P12_FILE"

security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASS" "$KEYCHAIN_PATH" >/dev/null

# Native runners use their configured code-signing trust.
if [[ "$SUBJECT" == "$ISSUER" ]] && { [[ "${RUNNER_ENVIRONMENT:-}" == "github-hosted" ]] \
    || [[ "${RUNNER_ENVIRONMENT:-}" != "self-hosted" && "${QUIETDESK_TRUST_CI_CERT:-0}" == "1" ]]; }; then
    LEAF_CERT="$STATE_DIR/leaf-cert.crt"
    /usr/bin/openssl x509 -in "$CERT_PEM" -out "$LEAF_CERT"
    sudo security add-trusted-cert -d -r trustRoot -p codeSign \
        -k /Library/Keychains/System.keychain "$LEAF_CERT"
fi

VALID_IDENTITIES="$(security find-identity -v -p codesigning "$KEYCHAIN_PATH" 2>/dev/null || true)"
SELECTED_IDENTITY=""
if [[ "$DEVELOPER_ID" == "1" ]]; then
    SELECTED_IDENTITY="$(awk -v leaf="$LEAF_SHA1" '$2 == leaf && index($0, "\"Developer ID Application: ") { print $2; exit }' <<< "$VALID_IDENTITIES")"
elif [[ "$REQUIRE_SELF_SIGNED" == 1 ]]; then
    SELECTED_IDENTITY="$(awk -v leaf="$LEAF_SHA1" '$2 == leaf { print $2; exit }' <<< "$VALID_IDENTITIES")"
elif [[ -n "$REQUESTED_IDENTITY" ]]; then
    SELECTED_IDENTITY="$REQUESTED_IDENTITY"
elif printf '%s\n' "$VALID_IDENTITIES" | grep -qi "$LEAF_SHA1"; then
    SELECTED_IDENTITY="$LEAF_SHA1"
else
    SELECTED_IDENTITY="$(printf '%s\n' "$VALID_IDENTITIES" | awk '/^[[:space:]]*[0-9]+\)/ { print $2; exit }')"
fi

if [[ -z "$SELECTED_IDENTITY" ]]; then
    echo "::error::导入钥匙串后未找到有效的代码签名身份，请检查证书是否包含 codeSigning 扩展用途。" >&2
    exit 1
fi

echo "==> 已导入固定代码签名证书: $SUBJECT (SHA-1: $LEAF_SHA1, 有效期至: $END_DATE)"

if [[ -n "${GITHUB_ENV:-}" ]]; then
    {
        echo "SIGNING_IDENTITY=$SELECTED_IDENTITY"
        echo "QUIETDESK_REQUIRE_CERT=1"
        echo "QUIETDESK_SIGNING_LEAF_SHA1=$LEAF_SHA1"
        echo "QUIETDESK_CI_KEYCHAIN=$KEYCHAIN_PATH"
        echo "QUIETDESK_CI_CERT_STATE=$STATE_DIR"
    } >> "$GITHUB_ENV"
fi
