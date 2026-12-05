#!/usr/bin/env bash
set +x
set -Eeuo pipefail

umask 077

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

SCRIPTS_DIR="./"
CONFIG_DIR="../config"

# Logging Flair
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()   { echo -e "  ${CYAN}→${NC} $*" >&2; }
ok()     { echo -e "  ${GREEN}✓${NC} $*" >&2; }
warn()   { echo -e "  ${YELLOW}!${NC} $*" >&2; }
err()    { echo -e "  ${RED}✗${NC} $*" >&2; }
die()    { err "$*"; exit 1; }
header() { echo -e "\n${BOLD}$*${NC}\n"; }

# Setup Prompt Wizard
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

# Help Message
if [[ "${1:-}" =~ ^(-h|--help)$ ]]; then
  cat <<'USAGE'
Proxmox VM Deploy From Template

Usage: ./deploy-host.sh
All values are collected interactively.

USAGE
  exit 0
fi

# Verify Dependencies
check_deps() {
  local missing=()
  for cmd in qm pvesm jq doppler timeout awk base64; do
    command -v "$cmd" &>/dev/null || missing+=("$cmd")
  done

  if [ ${#missing[@]} -gt 0 ]; then
    die "Missing: ${missing[*]}. Please install, then re-run this script."
  fi
}
check_deps

# Select From Available Templates
mapfile -t TEMPLATES < <(
  for conf in /etc/pve/nodes/*/qemu-server/*.conf; do
    [[ -e "$conf" ]] || continue
    if grep -q '^template: 1' "$conf"; then
      vmid="${conf##*/}"
      vmid="${vmid%.conf}"
      name=$(awk -F': ' '/^name:/ {print $2; exit}' "$conf")
      echo "${vmid} (${name:-unnamed})"
    fi
  done | sort -n
)

if [[ ${#TEMPLATES[@]} -eq 0 ]]; then
  die "No Proxmox VM templates found."
fi

TEMPLATE_CHOICE=$(prompt_select "Template" "${TEMPLATES[@]}")
# Extract Template VMID and Name
TEMPLATE_VMID="${TEMPLATE_CHOICE%% *}"
TEMPLATE_NAME="${TEMPLATE_CHOICE#*(}"
TEMPLATE_NAME="${TEMPLATE_NAME%)}"

# Prompt for the VMID
while true; do
  VMID=$(prompt_text "New VM VMID" "")
  [[ "$VMID" =~ ^[0-9]+$ ]] && (( VMID >= 100 && VMID != TEMPLATE_VMID )) \
    || { warn "VMID must be a number >= 100 and not equal to Template VMID ($TEMPLATE_VMID)."; continue; }
  if qm status "$VMID" &>/dev/null; then
    warn "VMID $VMID is already in use."
  else
    break
  fi
done

# Prompt for Hostname
while true; do
    VM_HOSTNAME=$(prompt_text "New VM Hostname (short)" "")
    if [[ ! "$VM_HOSTNAME" =~ ^[a-z0-9-]+$ ]]; then
        warn "Lowercase letters, numbers, and '-' only (a-z, 0-9)"
        continue
    elif [ ${#VM_HOSTNAME} -gt 15 ]; then
        warn "Must be 15 characters or fewer (got ${#VM_HOSTNAME})"
        continue
    fi
    break
done

# Prompt for Storage Selection
mapfile -t STORAGES < <(
  pvesm status --content images 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}'
)
[ ${#STORAGES[@]} -eq 0 ] && die "No active storage found with 'images' content type"
STORAGE=$(prompt_select "New VM Storage Location" "${STORAGES[@]}")

# Prompt for CPU Cores
while true; do
    CORES=$(prompt_text "New VM vCPU Cores" "2")
    [[ "$CORES" =~ ^[0-9]+$ ]] && (( CORES >= 1 && CORES <= 24 )) || { warn "CPU cores must be between 1 and 24."; continue; }
    break
done

# Prompt for Memory Capacity
while true; do
    MEMORY=$(prompt_text "New VM Memory (MB)" "4096")
    [[ "$MEMORY" =~ ^[0-9]+$ ]] && (( MEMORY >= 512 && MEMORY <= 131072 )) || { warn "Memory must be between 512 and 131072."; continue; }
    break
done

# Prompt for Increased Disk Size
while true; do
    DISK=$(prompt_text "New VM Disk Size (in GB; added to default 20GB)" "0")
    [[ "$DISK" =~ ^[0-9]+$ ]] && (( DISK >= 0 && DISK <= 500 )) || { warn "Disk size to add must be between 0 and 500."; continue; }
    break
done
DISK_TOTAL_SIZE="$(($DISK + 20)) GB"

# Function for basic y/n prompts
prompt_yn() {
    local prompt="$1"
    local response
    while true; do
        read -r -p "$prompt [Y/n] " response
        case "$response" in
            [yY][eE][sS]|[yY]|"")
                echo "Selected 'yes'..."
                return 0
                ;;
            [nN][oO]|[nN])
                echo "Selected 'no'..."
                return 1
                ;;
            *)
                echo "Invalid input. Please enter y or n."
                ;;
        esac
    done
}

# Format true/false for confirmation
is_true() {
    [[ "${1:-}" == "1" ]] && echo "true" || echo "false"
}

ZEROBYTE=0 KOMODO=0 BESZEL=0
# Prompt to deploy additional configuration and services
prompt_yn "Use Zerobyte for backups?" && ZEROBYTE=1
prompt_yn "Use Komodo to manage docker stacks?" && KOMODO=1
prompt_yn "Use Beszel for system monitoring?" && BESZEL=1

# Pre-Clone Confirmation Check
header "Summary"
cat <<EOF
  Template:      $TEMPLATE_NAME ($TEMPLATE_VMID)
  VMID:          $VMID
  Hostname:      $VM_HOSTNAME
  Storage:       $STORAGE
  CPU Cores:     $CORES
  Memory:        $MEMORY MB
  Disk:          $DISK_TOTAL_SIZE (Input of $DISK + 20 GB)
  Use Zerobyte:  $(is_true "${ZEROBYTE:-}")
  Use Komodo:    $(is_true "${KOMODO:-}")
  Use Beszel:    $(is_true "${BESZEL:-}")
EOF
echo ""
prompt_confirm "Proceed?" || die "Aborted"

info "Confirmed config. Proceeding to clone VM from $TEMPLATE_NAME."

# Clone the VM from Template and Configure
qm clone "$TEMPLATE_VMID" "$VMID" \
  --name "$VM_HOSTNAME" \
  --full 1 \
  --storage "$STORAGE"
qm set "$VMID" \
  --cores "$CORES" \
  --memory "$MEMORY" \
  --ipconfig0 ip=dhcp
if (( DISK > 0 )); then
  qm resize "$VMID" scsi0 "+${DISK}G"
fi

# Start the New VM, Wait for Cloud-Init to Finish
guest_ok(){
  local limit=$1 result; shift; result=$(timeout "$((limit+20))" qm guest exec "$VMID" --timeout "$limit" "$@" 2>/dev/null) \
    || return 1; printf '%s' "$result" | jq -e '.exited == 1 and .exitcode == 0' >/dev/null 2>&1;
}

qm start "$VMID"

info "Waiting for cloud-init completion and qemu-guest-agent..."

deadline=$((SECONDS+1200))
until guest_ok 15 -- /bin/sh -c '
  [ -f /var/lib/cloud/instance/boot-finished ] &&
  [ ! -f /run/systemd/shutdown/scheduled ] &&
  cloud-init status | grep -qE "status: (done|degraded)"
'; do
  (( SECONDS < deadline )) || die 'Guest not ready; inspect cloud-init-output.log'
  sleep 8
done

ok "Cloud-init complete. Pushing configs..."

# Begin Post Cloud-Init Config
guest_push() {
  local src=$1 dst=$2 mode=${3:-0644} result
  result=$(
    base64 -w0 "$src" | timeout 35 qm guest exec "$VMID" --pass-stdin 1 --timeout 15 -- \
      /bin/sh -c 'mkdir -p "$(dirname "$1")" && base64 -d > "$1" && chmod "$2" "$1"' _ "$dst" "$mode" 2>/dev/null
  ) || return 1
  printf '%s' "$result" | jq -e '.exited == 1 and .exitcode == 0' >/dev/null 2>&1
}

# Push custom sshd_config
guest_push "$CONFIG_DIR/sshd_config" "/etc/ssh/sshd_config" 0644 || die "Failed to copy sshd_config"

# Conditional Push of Zerobyte Configs
if [[ "${ZEROBYTE:-}" == "1" ]]; then
  guest_push "$CONFIG_DIR/zerobyte-webhook.service" "/etc/systemd/system/zerobyte-webhook.service" 0644 || die "Failed to copy zerobyte-webhook.service"
  guest_push "$CONFIG_DIR/zerobyte-hooks.json.tmpl" "/tmp/deploy/zerobyte-hooks.json.tmpl" 0640 || die "Failed to copy zerobyte-hooks.json.tmpl"
  guest_push "$SCRIPTS_DIR/${DISTRO:-debian}/docker-compose-hook.sh" "/usr/local/libexec/webhook/docker-compose-hook.sh" 0750 || die "Failed to copy docker-compose-hook.sh"
fi

# User Doppler Secrets Manager CLI to Generate Temporary secrets.env
SECRETS_FILE="$WORK_DIR/secrets.env"
export ZEROBYTE KOMODO BESZEL SECRETS_FILE

doppler run -p homelab -c internal_proxmox -- bash -c '
  umask 077
  : > "$SECRETS_FILE"

  printf "N8N_SSH_PUBKEY=%q\n" "$N8N_SSH_PUBKEY" >> "$SECRETS_FILE"

  if [[ "${ZEROBYTE:-}" == "1" ]]; then
    printf "ZEROBYTE=1\n" >> "$SECRETS_FILE"
    printf "ZEROBYTE_HOOK_SECRET=%q\n" "$ZEROBYTE_HOOK_SECRET" >> "$SECRETS_FILE"
  fi

  if [[ "${KOMODO:-}" == "1" ]]; then
    printf "KOMODO=1\n" >> "$SECRETS_FILE"
    printf "KOMODO_CORE_ADDRESS=%q\n" "$KOMODO_CORE_ADDRESS" >> "$SECRETS_FILE"
    printf "KOMODO_ONBOARDING_KEY=%q\n" "$KOMODO_ONBOARDING_KEY" >> "$SECRETS_FILE"
  fi

  if [[ "${BESZEL:-}" == "1" ]]; then
    printf "BESZEL=1\n" >> "$SECRETS_FILE"
    printf "BESZEL_URL=%q\n" "$BESZEL_URL" >> "$SECRETS_FILE"
    printf "BESZEL_SSH_PUBKEY=%q\n" "$BESZEL_SSH_PUBKEY" >> "$SECRETS_FILE"
    printf "BESZEL_ONBOARDING_TOKEN=%q\n" "$BESZEL_ONBOARDING_TOKEN" >> "$SECRETS_FILE"
  fi
' || die "Failed to generate secrets.env from Doppler"

# Push Temporary secrets.env to Guest
guest_push "$SECRETS_FILE" "/tmp/deploy/secrets.env" 0600 || { rm -f "$SECRETS_FILE"; die "Failed to copy secrets.env"; }
rm -f "$SECRETS_FILE"

# Push post-install.sh
guest_push "$SCRIPTS_DIR/${DISTRO:-debian}/post-install.sh" "/tmp/deploy/post-install.sh" 0700 || die "Failed to copy post-install.sh"

# Run post-install.sh on Guest
info "Running post-install.sh on guest..."
result=$(timeout 1220 qm guest exec "$VMID" --timeout 1200 -- /bin/bash -c '
  /tmp/deploy/post-install.sh > /var/log/post-install.log 2>&1
  rc=$?
  rm -rf /tmp/deploy
  tail -n 40 /var/log/post-install.log
  exit "$rc"
' 2>/dev/null) || die "qm guest exec timed out or failed"

if ! printf '%s' "$result" | jq -e '.exited == 1 and .exitcode == 0' >/dev/null 2>&1; then
  err "post-install.sh failed on guest. Last 40 lines of /var/log/post-install.log:"
  printf '%s' "$result" | jq -r '."out-data" // ."err-data" // "No output captured"' >&2
  exit 1
fi

ok "Deployed new VM $VM_HOSTNAME ($VMID) from template $TEMPLATE_NAME successfully!"