#!/usr/bin/env bash
#
# prune.sh — list, and with --apply remove, what this repository left behind
# on the host that nothing uses any more.
#
#   ./hl prune                      list only; changes nothing
#   ./hl prune --apply              remove what the list shows
#   ./hl prune --older-than DAYS    an image younger than this is kept (default 7)
#   ./hl prune --build-cache        also Docker's build cache older than that
#   ./hl prune --keep REPO ...      passed to registry-gc: keep every tag of REPO
#   ./hl prune --no-registry        leave the local registry alone
#
# Three places hold what a cluster leaves, and each has its own cleaner:
#
#   images inside the kind nodes   the kubelet, by itself (cluster/kind.yaml.tmpl,
#                                  IMAGE_GC_MAX_AGE). Not touched here.
#   the host's Docker              here. Only images named for the local
#                                  registry (localhost:PORT/..., <host>:PORT/...):
#                                  the copies a build leaves behind after its
#                                  push. One is kept when it is younger than
#                                  --older-than, when a container on the host
#                                  runs it, or when it is the tag an
#                                  images/<name>/build.sh pushes from today's
#                                  pins. An image under any other name, any
#                                  container and any volume are never touched:
#                                  other projects share this Docker.
#   the local registry             cluster/registry-gc.sh, which this runs with
#                                  the same --apply and --keep. It keeps a tag
#                                  that anything in any kind cluster refers to.
#
# Docker's build cache holds no project's name, so removing it is removing
# every project's: only with --build-cache, and only what is older than
# --older-than. --apply cannot be undone; what it removes can be built or
# pulled again.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_versions
hl_require docker

apply=0 days=7 cache=0 registry=1
gc_args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply)       apply=1; gc_args+=(--apply); shift ;;
    --older-than)  days="${2:-}"; shift 2 || die "prune: --older-than needs a number of days" ;;
    --build-cache) cache=1; shift ;;
    --no-registry) registry=0; shift ;;
    --keep)        gc_args+=(--keep "${2:?prune: --keep needs a repository}"); shift 2 ;;
    *) die "prune: unknown argument: $1" ;;
  esac
done
[[ "$days" =~ ^[0-9]+$ ]] || die "prune: --older-than takes whole days, not '$days'"

host="$(hostname)"
now="$(date +%s)"
kept_refs="$(for b in "$HL_ROOT"/images/*/build.sh; do "$b" --print-image; done)"

# --- the host's Docker ------------------------------------------------------------

info "prune: images in the host's Docker named for the local registry, older than $days days"
removed=0 would=0 kept=0
while IFS=$'\t' read -r ref id created size; do
  case "$ref" in
    "localhost:${REGISTRY_PORT}/"*|"${host}:${REGISTRY_PORT}/"*|"${host}.local:${REGISTRY_PORT}/"*|"${LAN_HOST_NAME}:${REGISTRY_PORT}/"*) ;;
    *) continue ;;
  esac
  [[ "$ref" == *":<none>" ]] && continue
  ts="$(date -d "${created% [A-Z]*}" +%s 2>/dev/null)" || continue
  age=$(( (now - ts) / 86400 ))
  if (( age < days )); then kept=$(( kept + 1 )); continue; fi
  if grep -qxF "$ref" <<<"$kept_refs"; then
    printf '      kept     %s (today'"'"'s pin)\n' "$ref"; kept=$(( kept + 1 )); continue
  fi
  if (( apply )); then
    # Without --force: Docker refuses an image a container uses, and that is
    # the answer wanted.
    if docker rmi "$ref" >/dev/null 2>&1; then
      printf '      removed  %s (%s, %s days)\n' "$ref" "$size" "$age"; removed=$(( removed + 1 ))
    else
      printf '      kept     %s (a container uses it)\n' "$ref"; kept=$(( kept + 1 ))
    fi
  else
    printf '      unused   %s (%s, %s days, %s)\n' "$ref" "$size" "$age" "$id"; would=$(( would + 1 ))
  fi
done < <(docker images --format '{{.Repository}}:{{.Tag}}\t{{.ID}}\t{{.CreatedAt}}\t{{.Size}}')
if (( apply )); then ok "prune: $removed image(s) removed from the host's Docker, $kept kept"
else ok "prune: $would image(s) would be removed from the host's Docker, $kept kept (a container's image is only found out with --apply)"; fi

# --- the build cache ----------------------------------------------------------------

if (( cache )); then
  if (( apply )); then
    out="$(docker builder prune --force --filter "until=$(( days * 24 ))h" 2>&1 | tail -n 1)"
    ok "prune: build cache older than $days days removed (${out:-nothing})"
  else
    info "prune: build cache (every project's; --apply removes what is older than $days days)"
    docker system df --format '{{.Type}}\t{{.Size}}\t{{.Reclaimable}}' | awk -F'\t' '$1 == "Build Cache" { printf "      %s in all, %s reclaimable\n", $2, $3 }'
  fi
fi

# --- the local registry -----------------------------------------------------------

if (( ! registry )); then
  info "prune: the local registry is left alone (--no-registry)"
elif curl -fsS --max-time 5 "http://localhost:${REGISTRY_PORT}/v2/" >/dev/null 2>&1; then
  "$HL_ROOT/cluster/registry-gc.sh" "${gc_args[@]}"
else
  info "prune: no registry at localhost:${REGISTRY_PORT}; nothing to list there"
fi
