#!/usr/bin/env bash
# Manages docker containers with docker compose labels.
set -Eeuo pipefail
umask 077

fail() {
  printf 'Zerobyte hook: %s\n' "$*" >&2
  exit 1
}

# --- Argument & Environment Validation ---
[[ $(id -u) == 0 ]] || fail 'root required'
[[ $# == 3 || ( $# == 2 && ${1:-} == recover ) ]] \
  || fail 'Usage: hook pre|post PROJECT JOB_ID; hook recover PROJECT'

phase=$1
project=$2
job=${3:-}

[[ $phase == pre || $phase == post || $phase == recover ]] || fail 'Invalid phase'
[[ $project =~ ^[a-z0-9][a-z0-9_-]{0,127}$ ]] || fail 'Invalid project name'
if [[ $phase != recover ]]; then
  [[ $job =~ ^[A-Za-z0-9_-]{1,200}$ ]] || fail 'Missing or invalid backup job ID'
fi

# --- Multi-Root Directory Allowlist ---
allowed_roots=(/srv/docker /etc/komodo/stacks /etc/komodo/repos/app-stacks/docker /etc/komodo/repos/netbird)
allowed_dirs=()

for root in "${allowed_roots[@]}"; do
  candidate="$root/$project"
  if [[ -d $candidate && $(realpath -e -- "$candidate") == "$candidate" ]]; then
    allowed_dirs+=("$candidate")
  fi
done

(( ${#allowed_dirs[@]} > 0 )) || fail 'Project directory missing or not canonical'

is_allowed_dir() {
  local target=$1 d
  for d in "${allowed_dirs[@]}"; do
    [[ $d == "$target" ]] && return 0
  done
  return 1
}

# --- State Directory & Per-Project Lock ---
state_dir=/var/lib/zerobyte-compose
install -d -m 0700 -o root -g root "$state_dir"

exec 9>"$state_dir/$project.lock"
flock -w 10 9 || fail 'Project hook already executing'

state=$state_dir/$project.json

# --- Docker Helpers ---
# Use explicit local Docker socket, even if a caller has a nonlocal Docker context.
docker_local() {
  env -u DOCKER_CONTEXT -u DOCKER_HOST docker --host unix:///var/run/docker.sock "$@"
}

# Select only the fields needed; never return container environment or configuration.
inspect_ids() {
  if (( $# == 0 )); then
    printf '[]\n'
    return
  fi
  docker_local inspect --type container \
    --format '{"id":{{json .Id}},"labels":{{json .Config.Labels}},"state":{{json .State}}}' \
    "$@" | jq -s .
}

# Match the exact directory as well as project label; reject the whole set on collisions.
validate() {
  jq -e --arg project "$project" --arg dir "$dir" '
    type == "array" and all(.[];
      (.id | test("^[a-f0-9]{64}$")) and
      .labels["com.docker.compose.project"] == $project and
      .labels["com.docker.compose.project.working_dir"] == $dir
    )
  ' >/dev/null
}

project_snapshot() {
  local listed
  local -a ids=()

  listed=$(docker_local ps -aq --no-trunc --filter "label=com.docker.compose.project=$project") || return 1
  if [[ -n $listed ]]; then
    mapfile -t ids <<<"$listed"
  fi
  inspect_ids "${ids[@]}"
}

# --- Post / Recover Phase ---
restore() {
  local snapshot listed after
  local -a ids=() stopped=()

  dir=$(jq -r '.directory // empty' "$state")
  is_allowed_dir "$dir" || fail 'Recorded directory not in allowlist or missing'

  # Validate state before using any recorded ID as a command argument.
  jq -e --arg p "$project" --arg d "$dir" '
    type == "object" and .project == $p and .directory == $d and
    (.job_id | type == "string" and test("^[A-Za-z0-9_-]{1,200}$")) and
    (.ids | type == "array" and all(.[]; type == "string" and test("^[a-f0-9]{64}$")))
  ' "$state" >/dev/null || fail 'Invalid recovery state'

  if [[ $phase == post ]]; then
    jq -e --arg j "$job" '.job_id == $j' "$state" >/dev/null \
      || fail 'Backup job ID does not match recorded state'
  fi

  listed=$(jq -r '.ids[]' "$state")
  if [[ -n $listed ]]; then
    mapfile -t ids <<<"$listed"
  fi

  snapshot=$(inspect_ids "${ids[@]}") \
    || fail 'A recorded container is missing; inspect recovery state'
  validate <<<"$snapshot" || fail 'Recorded container labels changed'
  jq -e 'all(.[]; (.state.Paused or .state.Restarting or .state.Dead) | not)' <<<"$snapshot" >/dev/null \
    || fail 'Recorded container is paused, restarting or dead'

  listed=$(jq -r '.[] | select(.state.Running | not) | .id' <<<"$snapshot")
  if [[ -n $listed ]]; then
    mapfile -t stopped <<<"$listed"
  fi

  if (( ${#stopped[@]} )); then
    docker_local start "${stopped[@]}" >/dev/null \
      || fail 'Container start failed; recovery state retained'
  fi

  after=$(inspect_ids "${ids[@]}") || fail 'Cannot verify restored containers'
  validate <<<"$after" || fail 'Restored container labels changed'
  jq -e 'all(.[]; .state.Running and (.state.Paused | not) and (.state.Restarting | not))' <<<"$after" >/dev/null \
    || fail 'A restored container is not running; recovery state retained'

  rm -f -- "$state"
  printf 'Restored %s previously running container(s) for %s\n' "${#ids[@]}" "$project"
}

if [[ $phase != pre ]]; then
  [[ -f $state ]] || fail 'No recorded backup state; refusing blind start'
  restore
  exit 0
fi

# --- Pre Phase ---
[[ ! -e $state ]] || fail 'Unfinished backup cycle; recover before another pre-hook'

snapshot=$(project_snapshot) || fail 'Cannot list project containers'

dir=$(jq -r '[.[].labels["com.docker.compose.project.working_dir"]] | unique | if length == 1 then .[0] else empty end' <<<"$snapshot")
[[ -n $dir ]] || fail 'Project containers have missing or mixed working directories'
is_allowed_dir "$dir" || fail 'Project working directory not in allowlist'

validate <<<"$snapshot" || fail 'Project label collision or working directory mismatch'
jq -e 'length > 0 and all(.[]; (.state.Paused or .state.Restarting or .state.Dead) | not)' <<<"$snapshot" >/dev/null \
  || fail 'No project containers, or container paused, restarting or dead'

listed=$(jq -r '.[] | select(.state.Running) | .id' <<<"$snapshot")
running=()
if [[ -n $listed ]]; then
  mapfile -t running <<<"$listed"
fi

# Persist exact IDs BEFORE touching Docker. Retain state on any failure.
tmp=$(mktemp "$state_dir/$project.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT

jq --arg p "$project" --arg d "$dir" --arg j "$job" \
  '{project: $p, directory: $d, job_id: $j, ids: [.[] | select(.state.Running) | .id]}' \
  <<<"$snapshot" > "$tmp"
mv -T -- "$tmp" "$state"

# If pre fails after saving state, the operator can recover the original IDs.
if (( ${#running[@]} )); then
  docker_local stop "${running[@]}" >/dev/null \
    || fail 'Container stop failed; recovery state retained'
fi

after=$(project_snapshot) || fail 'Cannot verify stopped project; recovery state retained'
validate <<<"$after" || fail 'Project labels changed during stop; recovery state retained'

# Detect a concurrent recreation/new container as well as running containers.
[[ $(jq -c '[.[].id] | sort' <<<"$after") == "$(jq -c '[.[].id] | sort' <<<"$snapshot")" ]] \
  || fail 'Project containers changed during stop; recovery state retained'
jq -e 'all(.[]; (.state.Running or .state.Paused or .state.Restarting) | not)' <<<"$after" >/dev/null \
  || fail 'Project not fully stopped; recovery state retained'

printf 'Stopped %s running container(s) for %s\n' "${#running[@]}" "$project"