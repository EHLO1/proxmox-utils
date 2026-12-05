#!/bin/bash
set -Eeuo pipefail

# ============================================================
# Proxmox VM Template Builder
# ============================================================
# Creates VM Templates for use with Proxmox VE. Ubuntu Server 22.04+ and Debian 12+ Support.
# ============================================================

# Requires Doppler Secrets Manager CLI
# See: https://docs.doppler.com/docs/install-cli

# --- Configuration -----------------------------------------------------------
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

SNIPPET_DIR="/var/lib/vz/snippets"
DISK_SIZE="20G"

# Logging Flair
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()   { echo -e "  ${CYAN}→${NC} $*" >&2; }
ok()     { echo -e "  ${GREEN}✓${NC} $*" >&2; }
warn()   { echo -e "  ${YELLOW}!${NC} $*" >&2; }
err()    { echo -e "  ${RED}✗${NC} $*" >&2; }
die()    { err "$*"; exit 1; }
header() { echo -e "\n${BOLD}$*${NC}\n"; }

trap 'rc=$?; err "Unexpected failure at line $LINENO (exit code: $rc)"; exit "$rc"' ERR

# Setup New Template Wizard Prompt
prompt_text() {
    local label="$1" default="$2" result
    if [ -n "$default" ]; then
        read -rp "  ${label} [${default}]: " result
        echo "${result:-$default}"
    else
        read -rp "  ${label}: " result
        [ -z "$result" ] && die "${label} cannot be empty"
        echo "$result"
    fi
}

prompt_select() {
    local label="$1"; shift
    local options=("$@")

    # Auto-select if only one option
    if [ ${#options[@]} -eq 1 ]; then
        ok "${label}: ${options[0]}" 
        echo "${options[0]}"
        return
    fi

    echo -e "  ${BOLD}${label}${NC}" >&2
    for i in "${!options[@]}"; do
        echo "    $((i+1))) ${options[$i]}" >&2
    done

    while true; do
        read -rp "  Select [1-${#options[@]}]: " choice
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#options[@]} )); then
            echo "${options[$((choice-1))]}"
            return
        fi
        warn "Enter a number between 1 and ${#options[@]}"
    done
}

prompt_confirm() {
    read -rp "  $1 [Y/n]: " yn
    [[ ! "$yn" =~ ^[Nn] ]]
}

# Deputized
check_deps() {
    local missing=()
    for cmd in wget qm pvesm qemu-img envsubst sha256sum sha512sum jq doppler openssl; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done

    if [ ${#missing[@]} -gt 0 ]; then
        die "Missing: ${missing[*]}. Please install, then re-run this script."
    fi
}

# Help
if [[ "${1:-}" =~ ^(-h|--help)$ ]]; then
    cat <<'USAGE'
Proxmox VM Template Builder

Usage: ./new-template.sh
All values are collected interactively.

USAGE
    exit 0
fi

# ==============================================================================
# Main
# ==============================================================================
check_deps

USER_SSH_PUBKEY=$(doppler secrets get -p homelab -c internal_proxmox USER_SSH_PUBKEY --plain)
N8N_SSH_PUBKEY=$(doppler secrets get -p homelab -c internal_proxmox N8N_SSH_PUBKEY --plain)

header "═══ Proxmox VM Template Builder ═══"

# Choose a Distro and Codename or Version
DISTRO=$(prompt_select "Distribution" "debian" "ubuntu")

case "$DISTRO" in
    ubuntu)
        CODENAME=$(prompt_select "Release" \
            "resolute (26.04 LTS)" \
            "noble (24.04 LTS)" \
            "jammy (22.04 LTS)")
        CODENAME="${CODENAME%% *}"
        ;;
    debian)
        CODENAME=$(prompt_select "Release" "trixie (13)" "bookworm (12)")
        CODENAME="${CODENAME%% *}"
        ;;
esac

# It's 42
while true; do
    PURPOSE=$(prompt_text "Purpose (e.g. docker, standard, k8s)" "docker")
    if [[ ! "$PURPOSE" =~ ^[a-z0-9]+$ ]]; then
        warn "Lowercase letters and numbers only (a-z, 0-9)"
        continue
    elif [ ${#PURPOSE} -gt 15 ]; then
        warn "Must be 15 characters or fewer (got ${#PURPOSE})"
        continue
    fi
    break
done

# VMID, Storage
header "VM Configuration"

DESTROY_EXISTING=false
while true; do
    VMID=$(prompt_text "VM ID" "8001")

    [[ "$VMID" =~ ^[0-9]+$ ]] || { warn "VMID must be numeric"; continue; }

    if qm status "$VMID" &>/dev/null; then
        warn "VMID $VMID is already in use"
        action=$(prompt_select "What should we do?" \
            "Pick a different VMID" \
            "Destroy existing VM and reuse")
        if [ "$action" = "Destroy existing VM and reuse" ]; then
            DESTROY_EXISTING=true
            break
        fi
    else
        break
    fi
done

info "Querying available storage targets..."
mapfile -t STORAGES < <(pvesm status --content images 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}')
[ ${#STORAGES[@]} -eq 0 ] && die "No active storage targets found with 'images' content type"
STORAGE=$(prompt_select "Storage target" "${STORAGES[@]}")

# Cloud-Init is a Bear
header "Cloud-Init"

USERNAME=$(prompt_text "Primary username (uid 1000)" "")

TIMEZONE=$(cat /etc/timezone 2>/dev/null || echo "UTC")
LOCALE="${LANG:-en_US.UTF-8}"
ok "Timezone: $TIMEZONE (from host)"
ok "Locale:   $LOCALE (from host)"

# Pre-Build Confirmation Check
TEMPLATE_NAME="$DISTRO-$CODENAME-$PURPOSE-template"
SNIPPET_NAME="$DISTRO-$CODENAME-$PURPOSE.yml"

header "Summary"
cat <<EOF
  Name:          $TEMPLATE_NAME
  VMID:          $VMID
  Storage:       $STORAGE
  Disk:          $DISK_SIZE
  Timezone:      $TIMEZONE
  Username:      $USERNAME
  Cloud-config:  $SNIPPET_NAME
  Tags:          $DISTRO, $CODENAME, $PURPOSE, cloudinit
EOF
echo ""
prompt_confirm "Proceed?" || die "Aborted"

# If this were AC/DC, there'd be thunder
header "Cloud Image"

CLOUD_IMAGE_CACHE="/var/tmp/cloud-images"
mkdir -p "$CLOUD_IMAGE_CACHE"

case "$CODENAME" in
  bookworm) CODENAME_VERSION="12" ;;
  trixie)   CODENAME_VERSION="13" ;;
esac

case "$DISTRO" in
  ubuntu)
    IMG="${CODENAME}-server-cloudimg-amd64.img"
    BASE_URL="https://cloud-images.ubuntu.com/${CODENAME}/current"
    CHECKSUM_FILE="SHA256SUMS"
    CHECKSUM_CMD="sha256sum"
    ;;
  debian)
    IMG="debian-${CODENAME_VERSION}-generic-amd64.qcow2"
    BASE_URL="https://cloud.debian.org/images/cloud/${CODENAME}/latest"
    CHECKSUM_FILE="SHA512SUMS"
    CHECKSUM_CMD="sha512sum"
    ;;
  *)
    die "Cloud image support for '$DISTRO' is not yet implemented"
    ;;
esac

CACHED_IMG="$CLOUD_IMAGE_CACHE/$IMG"

info "Fetching checksum (${CHECKSUM_FILE})..."

wget -nv "$BASE_URL/$CHECKSUM_FILE" -O "$WORK_DIR/$CHECKSUM_FILE" \
  || die "Failed to download $BASE_URL/$CHECKSUM_FILE"

EXPECTED_SHA=$(awk -v img="$IMG" \
  '$2 == img || $2 == "*"img {print $1; exit}' \
  "$WORK_DIR/$CHECKSUM_FILE")

[ -z "$EXPECTED_SHA" ] && die "Could not find checksum for $IMG"

download_image() {
  info "Downloading $IMG..."
  wget -q --show-progress "$BASE_URL/$IMG" -O "$CACHED_IMG"
}

verify_image() {
  "$CHECKSUM_CMD" "$CACHED_IMG" | awk '{print $1}'
}

# Download or verify existing
if [ -f "$CACHED_IMG" ]; then
  info "Cached image found, verifying..."
  ACTUAL_SHA=$(verify_image)
  if [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]; then
    warn "Stale image, re-downloading..."
    rm -f "$CACHED_IMG"
    download_image
    ACTUAL_SHA=$(verify_image)
    [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ] && die "Checksum failed after re-download"
  fi
else
  download_image
  ACTUAL_SHA=$(verify_image)
  [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ] && die "Checksum verification failed"
fi
ok "Image verified ($IMG)"

# Resize Image
EXT="${IMG##*.}"
BASE="${IMG%.*}"
RESIZED_IMG="${WORK_DIR}/${BASE}-resized.${EXT}"

info "Creating resized copy (${DISK_SIZE})..."
cp "$CACHED_IMG" "$RESIZED_IMG"
qemu-img resize "$RESIZED_IMG" "$DISK_SIZE" &>/dev/null
ok "Image resized"

# Create/Render the Cloud-Init Config
header "Cloud-Config"

mkdir -p "$SNIPPET_DIR"

export N8N_SSH_PUBKEY TIMEZONE LOCALE
ENVSUBST_VARS='${N8N_SSH_PUBKEY} ${TIMEZONE} ${LOCALE}'

cat <<'TMPL' | envsubst "$ENVSUBST_VARS" | tee "$SNIPPET_DIR/$SNIPPET_NAME" >/dev/null
#cloud-config
timezone: ${TIMEZONE}
locale: ${LOCALE}

users:
  - name: n8n
    system: true
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - ${N8N_SSH_PUBKEY}

runcmd:
  - apt-get update
  - apt-get install -y qemu-guest-agent

power_state:
  mode: reboot
  delay: now
  message: "Cloud-init completed. Rebooting VM."
  timeout: 120
  condition: true
TMPL

ok "Cloud-Init written to $SNIPPET_DIR/$SNIPPET_NAME"

# *Popsicle Sticks Not Included
header "Building Template"

if [ "$DESTROY_EXISTING" = true ]; then
    info "Destroying existing VMID $VMID..."
    qm destroy "$VMID" --purge 2>/dev/null || true
    ok "Destroyed"
fi

info "Creating VM..."
qm create "$VMID" --name "$TEMPLATE_NAME" --ostype l26 \
    --memory 1024 \
    --agent 1 \
    --bios ovmf --machine q35 --efidisk0 "$STORAGE":0,pre-enrolled-keys=0 \
    --cpu host --socket 1 --cores 1 \
    --vga serial0 --serial0 socket \
    --net0 virtio,bridge=vmbr0

info "Importing disk..."
qm importdisk "$VMID" "$RESIZED_IMG" "$STORAGE" &>/dev/null

info "Configuring hardware..."
qm set "$VMID" --scsihw virtio-scsi-pci --scsi0 "$STORAGE:vm-$VMID-disk-1,discard=on"
qm set "$VMID" --boot order=scsi0
qm set "$VMID" --scsi1 "$STORAGE:cloudinit"

info "Applying cloud-init config..."
qm set "$VMID" --cicustom "vendor=local:snippets/$SNIPPET_NAME"
qm set "$VMID" --tags "$DISTRO,$CODENAME,$PURPOSE,cloudinit"
qm set "$VMID" --ciuser "$USERNAME"
HASHED_PW=$(doppler secrets get USER_PASSWORD -p homelab -c internal_proxmox --plain | openssl passwd -6 -stdin)
qm set "$VMID" --cipassword "$HASHED_PW"
unset HASHED_PW
qm set "$VMID" --sshkeys <(echo "${USER_SSH_PUBKEY}")
qm set "$VMID" --ipconfig0 ip=dhcp

info "Converting to template..."
qm template "$VMID"

header "Done"
ok "$TEMPLATE_NAME (VMID: $VMID) is ready to clone"