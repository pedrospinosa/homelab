#!/usr/bin/env bash
#
# doctor.sh — is this host ready for `./hl up`? One `ok` or `FAIL` line per
# check; exit 1 if any failed. Read-only: it installs and changes nothing.
#
#   ./hl doctor                 the host: Docker, the tools the scripts call,
#                               the inotify limits kind needs, room on disk
#                               and in memory
#   ./hl -p <profile> doctor    also that profile: every component has what it
#                               needs beside it, and its host ports are free
#                               (or held by its own cluster, if that exists)
#
# What `up` fetches by itself (kind, kubectl, helm, kubeconform, shellcheck,
# pinned and checksummed into HL_BIN_DIR) is not asked for here.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
[[ $# -eq 0 ]] || die "doctor: takes no argument (the profile goes before the verb: ./hl -p <profile> doctor)"
if [[ -n "${HL_PROFILE:-}" ]]; then hl_load_profile; else hl_load_versions; fi

# The least that has worked, measured: the `ci` profile (one host and one
# component) took 13 GB of disk on a hosted runner with 8 GB of memory.
MIN_DISK_GB=20 MIN_MEM_GB=6

has() { command -v "$1" >/dev/null; }
docker_ok() { docker info >/dev/null 2>&1; }
sysctl_at_least() { local v; v="$(cat "/proc/sys/${1//.//}" 2>/dev/null)" && (( v >= $2 )); }
disk_free_gb() {
  local root
  root="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null)" || root=/var/lib/docker
  [[ -d "$root" ]] || root=/
  df -BG --output=avail "$root" 2>/dev/null | tail -n 1 | tr -dc '0-9'
}
mem_available_gb() { awk '/^MemAvailable:/ { printf "%d\n", $2 / 1048576 }' /proc/meminfo; }

hl_check "an amd64 host (images are built for linux/amd64, never emulated)" test "$(uname -m)" = x86_64
hl_check "Docker answers this user without sudo (the docker group; README, 'From a clean clone')" docker_ok
for t in git curl jq tar python3; do
  hl_check "$t is installed" has "$t"
done
hl_check "envsubst is installed (apt: gettext-base)" has envsubst
hl_check "python3 has PyYAML (apt: python3-yaml)" python3 -I -c 'import yaml'
if has uv; then ok "uv is installed (e2e and render need it)"
else info "uv is not installed: \`up\` and \`verify\` do not need it; \`e2e\` and \`render\` do (https://docs.astral.sh/uv/)"; fi
hl_check "fs.inotify.max_user_watches is at least 524288 (kind's nodes; README, 'From a clean clone')" sysctl_at_least fs.inotify.max_user_watches 524288
hl_check "fs.inotify.max_user_instances is at least 512" sysctl_at_least fs.inotify.max_user_instances 512
free="$(disk_free_gb)"; mem="$(mem_available_gb)"
hl_check "at least $MIN_DISK_GB GB free where Docker keeps its data (${free:-?} GB)" test "${free:-0}" -ge "$MIN_DISK_GB"
hl_check "at least $MIN_MEM_GB GB of memory available (${mem:-?} GB)" test "${mem:-0}" -ge "$MIN_MEM_GB"

if [[ -n "${HL_PROFILE:-}" ]]; then
  hl_check "profile $HL_PROFILE: every component has what it needs beside it" hl_requires
  if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "${CLUSTER_NAME}-control-plane"; then
    ok "profile $HL_PROFILE: cluster '$CLUSTER_NAME' exists and holds its host ports"
  else
    port_free() { ! ss -Hltn "sport = :$1" 2>/dev/null | grep -q .; }
    for v in API_PORT KFP_UI_PORT S3_PORT PORT_30888 ARGO_PORT REGISTRY_PORT; do
      p="${!v:-}"; [[ -n "$p" ]] || continue
      # The registry outlives clusters: its port is its own when it runs.
      if [[ "$v" == REGISTRY_PORT ]] && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$REGISTRY_NAME"; then continue; fi
      hl_check "profile $HL_PROFILE: host port $p ($v) is free" port_free "$p"
    done
  fi
fi

hl_verify_done
