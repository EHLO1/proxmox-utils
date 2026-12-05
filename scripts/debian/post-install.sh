#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export HOME=/root
export USER=root

apt_opts=(
  -o DPkg::Lock::Timeout=120
  -o Dpkg::Options::="--force-confdef"
  -o Dpkg::Options::="--force-confold"
)

# shellcheck source=/dev/null
source /tmp/deploy/secrets.env

# Install curl
apt-get "${apt_opts[@]}" update -qq
apt-get "${apt_opts[@]}" install -y -qq --no-install-recommends curl

# Add Docker CE and Doppler Secrets Manager CLI repos
install -m 0755 -d /etc/apt/keyrings

# Docker CE
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
cat <<'EOF' > /etc/apt/sources.list.d/docker.sources
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: trixie
Components: stable
Signed-By: /etc/apt/keyrings/docker.asc
EOF

# Doppler CLI
curl -fsSL --retry 3 --tlsv1.2 --proto "=https" \
  https://packages.doppler.com/public/cli/gpg.DE2A7741A397C129.key \
  -o /etc/apt/keyrings/doppler.asc
chmod a+r /etc/apt/keyrings/doppler.asc
cat <<'EOF' > /etc/apt/sources.list.d/doppler.sources
Types: deb
URIs: https://packages.doppler.com/public/cli/deb/debian
Suites: any-version
Components: main
Signed-By: /etc/apt/keyrings/doppler.asc
EOF

# Install base packages
packages=(
  gnupg
  git
  jq
  rsync
  unzip
  bash-completion
  htop
  lsof
  bind9-dnsutils
  mtr-tiny
  tcpdump
  netcat-openbsd
  gettext-base
  docker-ce
  docker-ce-cli
  containerd.io
  docker-buildx-plugin
  docker-compose-plugin
  doppler
)

if [[ "${ZEROBYTE:-}" == "1" ]]; then
  packages+=(webhook)
fi

apt-get "${apt_opts[@]}" update -qq
apt-get "${apt_opts[@]}" install -y -qq --no-install-recommends "${packages[@]}"
systemctl enable --now docker


# Conditionally install Komodo Periphery
if [[ "${KOMODO:-}" == "1" ]]; then
  curl -fsSL https://raw.githubusercontent.com/moghtech/komodo/main/scripts/setup-periphery.py \
    | python3 - \
      --core-address "$KOMODO_CORE_ADDRESS" \
      --connect-as "$(hostname)" \
      --onboarding-key "$KOMODO_ONBOARDING_KEY"
fi

# Conditionally install Beszel Monitoring Agent
if [[ "${BESZEL:-}" == "1" ]]; then
  curl -fsSL https://get.beszel.dev -o /tmp/deploy/install-beszel.sh
  chmod +x /tmp/deploy/install-beszel.sh
  /tmp/deploy/install-beszel.sh \
    -k "$BESZEL_SSH_PUBKEY" \
    -t "$BESZEL_ONBOARDING_TOKEN" \
    -url "$BESZEL_URL" \
    --auto-update
fi

# Conditionally stage Zerobyte webhook configuration
if [[ "${ZEROBYTE:-}" == "1" ]]; then
  install -d -m 0755 /etc/webhook
  (
    umask 027
    export ZEROBYTE_HOOK_SECRET
    envsubst '${ZEROBYTE_HOOK_SECRET}' \
      < /tmp/deploy/zerobyte-hooks.json.tmpl \
      > /etc/webhook/zerobyte.json
  )
fi

# Create users and add to groups
if ! id n8n &>/dev/null; then
  useradd --system --create-home --home-dir /home/n8n --shell /bin/bash n8n
fi

install -d -m 0700 -o n8n -g n8n /home/n8n/.ssh
printf '%s\n' "$N8N_SSH_PUBKEY" > /home/n8n/.ssh/authorized_keys
chown n8n:n8n /home/n8n/.ssh/authorized_keys
chmod 0600 /home/n8n/.ssh/authorized_keys

printf 'n8n ALL=(ALL) NOPASSWD:ALL\n' > /etc/sudoers.d/n8n
chmod 0440 /etc/sudoers.d/n8n
visudo -cf /etc/sudoers.d/n8n

groupadd -f sshusers
usermod -aG docker,sshusers "$(id -un 1000)"
usermod -aG sshusers n8n

# Stage the Docker Compose application stack directory
install -d -m 2775 -o 1000 -g 1000 /srv/docker

# Reload services
systemctl daemon-reload
if [[ "${ZEROBYTE:-}" == "1" ]]; then
  systemctl enable --now zerobyte-webhook.service
fi
systemctl restart ssh.service

# Update system
apt-get "${apt_opts[@]}" upgrade -y -qq

echo "Post-Install Complete!"