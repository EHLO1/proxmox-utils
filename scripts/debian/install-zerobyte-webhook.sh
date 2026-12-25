#!/usr/bin/env bash
# Debian/Ubuntu Docker hosts. Run outside a backup window.
# Export ZEROBYTE_HOOK_SECRET or use bash -s -- -s 'value' with piped input.
# The flag overrides the environment and may expose the secret in process listings.
# Re-running replaces all three managed files and restarts the webhook.
set +x
set -Eeuo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Run as root." >&2
  exit 1
fi

umask 077

fail() { printf 'Install failed: %s\n' "$*" >&2; exit 1; }

main() {
  local hook_secret=${ZEROBYTE_HOOK_SECRET-} LC_ALL=C
  unset ZEROBYTE_HOOK_SECRET
  if (( $# )); then
    [[ $# == 2 && $1 == -s ]] || fail 'Usage: export ZEROBYTE_HOOK_SECRET or pass -s VALUE.'
    hook_secret=$2
  fi
  [[ -n $hook_secret ]] || fail 'Set ZEROBYTE_HOOK_SECRET or pass -s VALUE.'
  [[ $hook_secret =~ ^[!-~]+$ && $hook_secret != *'${ZEROBYTE_HOOK_SECRET}'* ]] ||
    fail 'Use printable ASCII without whitespace or the template placeholder.'

  local base="https://raw.githubusercontent.com/EHLO1/proxmox-utils/refs/heads/main"
  local unit=zerobyte-webhook.service path
  work=$(mktemp -d /tmp/zerobyte-install.XXXXXXXX)
  trap 'rm -rf -- "$work"' EXIT
  for path in config/zerobyte-hooks.json.tmpl scripts/debian/docker-compose-hook.sh "config/$unit"; do
    curl -q -fsSL --proto '=https' --retry 3 --max-time 60 "$base/$path" -o "$work/${path##*/}"
  done

  # Pass the secret to jq over stdin so JSON special characters are escaped.
  printf '%s' "$hook_secret" |
    jq -eRs --slurpfile template "$work/zerobyte-hooks.json.tmpl" '
      . as $secret | $template[0] | map(
        if .["trigger-rule"].match.value == "${ZEROBYTE_HOOK_SECRET}"
        then .["trigger-rule"].match.value = $secret
        else error("Unexpected secret placeholder") end)
    ' > "$work/zerobyte.json" || fail 'Cannot render webhook configuration.'
  unset hook_secret

  umask 022
  apt-get install -y --no-install-recommends webhook </dev/null
  mkdir -p /etc/webhook /usr/local/libexec/webhook
  install -o root -g root -m 0600 "$work/zerobyte.json" /etc/webhook/zerobyte.json
  install -o root -g root -m 0750 "$work/docker-compose-hook.sh" /usr/local/libexec/webhook/docker-compose-hook.sh
  install -o root -g root -m 0644 "$work/$unit" "/etc/systemd/system/$unit"
  systemctl daemon-reload
  systemctl enable "$unit"
  systemctl restart "$unit"

  echo "Zerobyte webhook installed."
}

main "$@"
