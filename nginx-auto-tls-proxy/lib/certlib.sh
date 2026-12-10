# Shared helpers for the certificate scripts (natp-certbot, natp-cert-export).
# Sourced, not executed.

CERTBOT_BASE_DIR="/ssl/letsencrypt"
CERTBOT_CONFIG_DIR="$CERTBOT_BASE_DIR/config"
CERTBOT_WORK_DIR="$CERTBOT_BASE_DIR/work"
CERTBOT_LOGS_DIR="$CERTBOT_BASE_DIR/logs"

# Runtime settings for the certificate scripts, all under one directory that
# the entrypoint rewrites at every start (never part of the nginx config):
#   sites/<name>   per certificate (the primary site): plain key=value lines,
#                  read with read_setting and never sourced; source=env for
#                  sites from the environment, source=managed (and owner=)
#                  for the management API's managed sites, which it writes
#                  itself after the entrypoint has rewritten the directory
#   certbot.conf   the ACME account settings (email, server, staging)
#   export.conf    the export directory and group, when CERT_EXPORT_DIR is set
CERT_RUN_DIR="/etc/nginx-auto-tls-proxy/certs"
CERT_SETTINGS_DIR="$CERT_RUN_DIR/sites"
CERTBOT_CONF="$CERT_RUN_DIR/certbot.conf"
CERT_EXPORT_CONF="$CERT_RUN_DIR/export.conf"

# The key types Let's Encrypt accepts, in the names the settings use.
is_cert_key_type() {
    case "$1" in
        ecdsa-p256|ecdsa-p384|rsa-2048|rsa-3072|rsa-4096) return 0 ;;
    esac
    return 1
}

# certbot options for a key type name.
certbot_key_type_args() {
    case "$1" in
        ecdsa-p256) printf '%s\n' --key-type ecdsa --elliptic-curve secp256r1 ;;
        ecdsa-p384) printf '%s\n' --key-type ecdsa --elliptic-curve secp384r1 ;;
        rsa-2048)   printf '%s\n' --key-type rsa --rsa-key-size 2048 ;;
        rsa-3072)   printf '%s\n' --key-type rsa --rsa-key-size 3072 ;;
        rsa-4096)   printf '%s\n' --key-type rsa --rsa-key-size 4096 ;;
    esac
}

# Key type name of a PEM private key or certificate, or nothing when it is
# none of the supported types.
key_type_of() {
    local file="$1" text
    if grep -q 'BEGIN CERTIFICATE' "$file" 2>/dev/null; then
        text="$(openssl x509 -in "$file" -noout -pubkey 2>/dev/null | openssl pkey -pubin -noout -text 2>/dev/null)"
    else
        text="$(openssl pkey -in "$file" -noout -text 2>/dev/null)"
    fi
    case "$text" in
        *prime256v1*|*P-256*) printf 'ecdsa-p256' ;;
        *secp384r1*|*P-384*)  printf 'ecdsa-p384' ;;
        *)
            if [[ "$text" =~ \(([0-9]+)\ bit ]]; then
                case "${BASH_REMATCH[1]}" in
                    2048|3072|4096) printf 'rsa-%s' "${BASH_REMATCH[1]}" ;;
                esac
            fi
            ;;
    esac
}

# SHA-256 (hex) of the DER SubjectPublicKeyInfo of the first certificate in a
# PEM file: the data of a TLSA "3 1 1" record for a leaf, "2 1 1" for an issuer.
spki_sha256_of_cert() {
    openssl x509 -in "$1" -noout -pubkey 2>/dev/null \
        | openssl pkey -pubin -outform DER 2>/dev/null \
        | sha256sum | cut -d' ' -f1
}

# read_setting <file> <key>: the value of key=value in a settings file.
read_setting() {
    local file="$1" key="$2" line
    [[ -f "$file" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == "$key="* ]]; then
            printf '%s' "${line#*=}"
            return 0
        fi
    done < "$file"
    return 1
}

# JSON string literal for an arbitrary value.
json_str() {
    local s="$1" out="" c i
    for (( i = 0; i < ${#s}; i++ )); do
        c="${s:i:1}"
        case "$c" in
            '"')  out+='\"' ;;
            '\')  out+='\\' ;;
            $'\n') out+='\n' ;;
            $'\r') out+='\r' ;;
            $'\t') out+='\t' ;;
            *)
                if [[ "$c" < ' ' ]]; then
                    printf -v c '\\u%04x' "'$c"
                fi
                out+="$c"
                ;;
        esac
    done
    printf '"%s"' "$out"
}
