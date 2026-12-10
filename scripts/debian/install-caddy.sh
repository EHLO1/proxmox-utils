#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Configuration & Defaults
# ==============================================================================
CADDY_OS="linux"
CADDY_ARCH="amd64"

CADDY_MODULES=(
    "github.com/AndrianBdn/caddycertkeeper"
    "github.com/mholt/caddy-l4"
)

# Default values written to /etc/caddy/caddy.env if --env-file is not provided
DEFAULT_S3_REGION="us-east-005"
DEFAULT_S3_ENDPOINT="s3.${DEFAULT_S3_REGION}.backblazeb2.com"
DEFAULT_S3_BUCKET="example-caddy-certs"
DEFAULT_S3_PREFIX="caddy"
DEFAULT_S3_ACCESS_KEY_ID="${CADDY_S3_ACCESS_KEY:?CADDY_S3_RO_ACCESS_KEY is required.}"
DEFAULT_S3_SECRET_ACCESS_KEY="${CADDY_S3_SECRET_KEY:?CADDY_S3_RO_SECRET_KEY is required.}"
DEFAULT_S3_ENCRYPTION_KEY="${CADDY_S3_ENCRYPTION_KEY:?CADDY_S3_ENCRYPTION_KEY is required.}"

# Paths
CADDY_BIN_CUSTOM="/usr/bin/caddy.custom"
CADDY_ENV_FILE="/etc/caddy/caddy.env"
CADDYFILE="/etc/caddy/Caddyfile"
APT_HOOK_FILE="/etc/apt/apt.conf.d/99-caddy-custom-upgrade"

# ==============================================================================
# Argument Parsing
# ==============================================================================
# Usage:
#   ./install-caddy-lxc.sh \
#     --route s3.example.com=127.0.0.1:3900 \
#     --route web.s3.example.com=127.0.0.1:3902 \
#     [--env-file /tmp/caddy-b2.env]

ROUTES=()
ENV_SRC=""

usage() {
    echo "Usage: $0 --route <fqdn>=<upstream> [--route <fqdn>=<upstream> ...] [--env-file <path>]" >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --route)
            [[ -n "${2:-}" && "$2" == *=* ]] || { echo "Invalid --route format (expected fqdn=upstream): ${2:-}" >&2; usage; }
            ROUTES+=("$2")
            shift 2
            ;;
        --env-file)
            ENV_SRC="${2:-}"
            shift 2
            ;;
        -h|--help)
            usage
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage
            ;;
    esac
done

if [[ $EUID -ne 0 ]]; then
    echo "Run as root." >&2
    exit 1
fi

if [[ ${#ROUTES[@]} -eq 0 ]]; then
    echo "Error: At least one --route is required." >&2
    usage
fi

# ==============================================================================
# 1. Install official Caddy apt repository & package
# ==============================================================================
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
    debian-keyring \
    debian-archive-keyring \
    apt-transport-https \
    ca-certificates \
    curl \
    gnupg

curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
    | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg

curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
    | tee /etc/apt/sources.list.d/caddy-stable.list >/dev/null

chmod o+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg
chmod o+r /etc/apt/sources.list.d/caddy-stable.list

apt-get update -qq
apt-get install -y -qq caddy

# ==============================================================================
# 2. Build dynamic download URL, install custom binary & configure alternatives
# ==============================================================================
DOWNLOAD_URL="https://caddyserver.com/api/download?os=${CADDY_OS}&arch=${CADDY_ARCH}"
for mod in "${CADDY_MODULES[@]}"; do
    DOWNLOAD_URL+="&p=${mod}"
done

TMP_BIN="$(mktemp)"
trap 'rm -f "$TMP_BIN"' EXIT

echo "Downloading custom Caddy binary with ${#CADDY_MODULES[@]} module(s)..."
curl -fsSL "$DOWNLOAD_URL" -o "$TMP_BIN"

install -m 0755 -o root -g root "$TMP_BIN" "$CADDY_BIN_CUSTOM"

if ! dpkg-divert --list /usr/bin/caddy | grep -q '/usr/bin/caddy.default'; then
    dpkg-divert --divert /usr/bin/caddy.default --rename /usr/bin/caddy
fi

update-alternatives --install /usr/bin/caddy caddy /usr/bin/caddy.default 10
update-alternatives --install /usr/bin/caddy caddy "$CADDY_BIN_CUSTOM" 50

# ==============================================================================
# 3. Install apt Post-Invoke hook to keep custom binary updated
# ==============================================================================
cat <<EOF > "$APT_HOOK_FILE"
DPkg::Post-Invoke { "if [ -x ${CADDY_BIN_CUSTOM} ]; then ${CADDY_BIN_CUSTOM} upgrade && systemctl try-reload-or-restart caddy || true; fi"; };
EOF

# ==============================================================================
# 4. Stage Backblaze B2 secrets file & systemd drop-in
# ==============================================================================
if [[ -n "$ENV_SRC" ]]; then
    install -m 0600 -o caddy -g caddy "$ENV_SRC" "$CADDY_ENV_FILE"
elif [[ ! -f "$CADDY_ENV_FILE" ]]; then
    cat <<EOF > "$CADDY_ENV_FILE"
S3_REGION=${DEFAULT_S3_REGION}
S3_ENDPOINT=${DEFAULT_S3_ENDPOINT}
S3_BUCKET=${DEFAULT_S3_BUCKET}
S3_PREFIX=${DEFAULT_S3_PREFIX}
S3_RO_ACCESS_KEY=${DEFAULT_S3_RO_ACCESS_KEY}
S3_RO_SECRET_KEY=${DEFAULT_S3_RO_SECRET_KEY}
S3_ENCRYPTION_KEY=${DEFAULT_S3_ENCRYPTION_KEY}
EOF
    chown caddy:caddy "$CADDY_ENV_FILE"
    chmod 0600 "$CADDY_ENV_FILE"
    echo "Created template ${CADDY_ENV_FILE} — populate it before starting Caddy."
fi

install -d -m 0755 /etc/systemd/system/caddy.service.d
cat <<EOF > /etc/systemd/system/caddy.service.d/env.conf
[Service]
EnvironmentFile=${CADDY_ENV_FILE}
EOF

# ==============================================================================
# 5. Generate Caddyfile with global S3 storage & all requested routes
# ==============================================================================
cat <<'EOF' > "$CADDYFILE"
{
    auto_https disable_certs

    storage s3 {
        region {$S3_REGION}
        endpoint {$S3_ENDPOINT}
        bucket {$S3_BUCKET}
        access_key {$S3_RO_ACCESS_KEY}
        secret_key {$S3_RO_SECRET_KEY}
        prefix {$S3_PREFIX}
        encryption_key {$S3_ENCRYPTION_KEY}
    }
}
EOF

for route in "${ROUTES[@]}"; do
    DOMAIN="${route%%=*}"
    UPSTREAM="${route#*=}"
    cat <<EOF >> "$CADDYFILE"

${DOMAIN} {
    reverse_proxy ${UPSTREAM}
}
EOF
done

chown root:caddy "$CADDYFILE"
chmod 0640 "$CADDYFILE"

# ==============================================================================
# 6. Validate & start/reload
# ==============================================================================
systemctl daemon-reload

if [[ -n "$ENV_SRC" ]] || grep -qE '^S3_RO_SECRET_KEY=.+' "$CADDY_ENV_FILE"; then
    set -a
    # shellcheck disable=SC1090
    source "$CADDY_ENV_FILE"
    set +a
    caddy validate --config "$CADDYFILE"

    systemctl enable caddy
    if systemctl is-active --quiet caddy; then
        systemctl reload caddy
    else
        systemctl start caddy
    fi
    echo "Caddy is running with ${#ROUTES[@]} route(s)."
else
    echo "Skipped starting Caddy: populate ${CADDY_ENV_FILE}, then run 'systemctl enable --now caddy'."
fi