#!/usr/bin/env bash
#
# registry-gc.sh — list, and with --apply delete, the image tags in the local
# registry that nothing uses (spec P2-3).
#
#   ./hl registry-gc            list only; changes nothing
#   ./hl registry-gc --apply    delete what the list shows, then reclaim space
#
# A tag is kept when anything refers to it:
#   - an image in a pod, a workload template or a Trainer runtime in ANY kind
#     cluster on the box (with a profile or not), by any of the names nodes
#     pull it under (localhost:5001/..., homelab:5001/..., homelab.local:5001/...;
#     a reference without a tag means :latest), or
#   - its tag equals a value in versions.env (the runner and e2e images are
#     tagged with DAGSHIP_VERSION).
# Several tags can point at one manifest, and deleting a manifest removes all
# of them, so a manifest is deleted only when none of its tags is kept.
#
# A cluster that exists but cannot be read, or any lookup in it that fails,
# makes the list incomplete, and --apply then refuses: an image only that
# cluster uses would look unused. --apply cannot be undone. It stops the
# registry for the garbage collection (a few seconds, during which nothing
# can pull from it; a trap starts it again if interrupted). Manifests left
# untagged are kept: something may refer to them by digest.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_versions
hl_require docker curl jq
hl_tool kubectl

apply=0
for a in "$@"; do
  case "$a" in --apply) apply=1 ;; *) die "Unknown argument: $a" ;; esac
done

reg="http://localhost:${REGISTRY_PORT}"
curl -fsS --max-time 5 "$reg/v2/" >/dev/null || die "registry-gc: no registry at $reg"
host="$(hostname)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# --- what is in use -------------------------------------------------------------

incomplete=()
: > "$work/used"
hl_tool kind
clusters="$(kind get clusters 2>&1)" || die "registry-gc: kind cannot list clusters ($clusters); nothing can be judged unused."
[[ "$clusters" == "No kind clusters found." ]] && clusters=""
for cluster in $clusters; do
  ctx="kind-$cluster"
  if ! kubectl --context "$ctx" get --raw /readyz >/dev/null 2>&1; then
    incomplete+=("$cluster")
    continue
  fi
  for res in pods deployments statefulsets daemonsets replicasets jobs cronjobs \
             clustertrainingruntimes trainingruntimes trainjobs workflows; do
    if out="$(kubectl --context "$ctx" get "$res" -A -o json 2>"$work/err")"; then
      jq -r '.. | .image? // empty | strings' <<<"$out" >> "$work/used"
    elif ! grep -q "the server doesn't have a resource type" "$work/err"; then
      # Only "this cluster has no such kind" is a clean miss; anything else
      # means images may be in use that were not seen.
      incomplete+=("$cluster/$res")
    fi
  done
  info "registry-gc: read $cluster"
done
# Normalise to <repo>:<tag> or <repo>@<digest>, for the names that resolve to
# this registry; anything else is another registry's image. A reference with
# neither tag nor digest is :latest.
sed -E "s#^(localhost|${host}|${host}\.local|${REGISTRY_NAME}):(${REGISTRY_PORT}|5000)/##; t; d" "$work/used" \
  | awk '/@/ || /:[^\/]*$/ { print; next } { print $0 ":latest" }' | sort -u > "$work/used-local"
grep -oE '"[^"]*[0-9][^"]*"' "$HL_ROOT/versions.env" | tr -d '"' | sort -u > "$work/pins"

# --- what is in the registry ------------------------------------------------------

accept="application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json"
digest_of() {
  curl -fsSI --max-time 10 -H "Accept: $accept" "$reg/v2/$1/manifests/$2" \
    | tr -d '\r' | awk 'tolower($1) == "docker-content-digest:" { print $2 }'
}
# Fetched first, into files, so a failed request ends the run instead of
# reading as an empty registry. The registry serves at most 1000 entries a
# page; a full page means there are more than this script reads.
curl -fsS "$reg/v2/_catalog?n=1000" > "$work/catalog" || die "registry-gc: cannot list repositories"
jq -r '.repositories[]' "$work/catalog" > "$work/repos"
(( $(wc -l < "$work/repos") < 1000 )) || die "registry-gc: 1000 or more repositories; paging is not implemented"
: > "$work/tags"
while read -r repo; do
  curl -fsS "$reg/v2/$repo/tags/list" > "$work/taglist" || die "registry-gc: cannot list tags of $repo"
  while read -r tag; do
    d="$(digest_of "$repo" "$tag")"
    [[ -n "$d" ]] || die "registry-gc: no digest for $repo:$tag"
    printf '%s %s %s\n' "$repo" "$tag" "$d" >> "$work/tags"
  done < <(jq -r '.tags // [] | .[]' "$work/taglist")
done < "$work/repos"

# --- decide -----------------------------------------------------------------------

: > "$work/keep-digests"
while read -r repo tag digest; do
  if grep -qxF "$repo:$tag" "$work/used-local" || grep -qxF "$repo@$digest" "$work/used-local" || grep -qxF "$tag" "$work/pins"; then
    printf '%s %s\n' "$repo" "$digest" >> "$work/keep-digests"
  fi
done < "$work/tags"
: > "$work/delete"
while read -r repo tag digest; do
  grep -qxF "$repo $digest" "$work/keep-digests" || printf '%s %s %s\n' "$repo" "$tag" "$digest" >> "$work/delete"
done < "$work/tags"

total="$(wc -l < "$work/tags")"
n="$(wc -l < "$work/delete")"
if (( n == 0 )); then
  ok "registry-gc: all $total tags are in use or pinned; nothing to delete"
  exit 0
fi
info "registry-gc: $n of $total tags are unused:"
awk '{ printf "    %s:%s\n", $1, $2 }' "$work/delete"
if (( ${#incomplete[@]} )); then
  err "registry-gc: could not read ${incomplete[*]}; an image only it uses may be listed above."
fi
if (( ! apply )); then
  info "registry-gc: nothing deleted. Run with --apply to delete them; that cannot be undone."
  exit 0
fi
(( ${#incomplete[@]} == 0 )) || die "registry-gc: refusing --apply while ${incomplete[*]} cannot be read. Bring it up, or delete it."

# --- delete -------------------------------------------------------------------------

before="$(docker exec "$REGISTRY_NAME" du -sk /var/lib/registry | cut -f1)"
awk '{ print $1, $3 }' "$work/delete" | sort -u | while read -r repo digest; do
  code="$(curl -s -o /dev/null -w '%{http_code}' -X DELETE "$reg/v2/$repo/manifests/$digest")"
  [[ "$code" == 202 ]] || die "registry-gc: DELETE $repo@$digest returned $code"
done
ok "registry-gc: $n tags deleted"

# Garbage collection must not run while something pushes, so the registry is
# stopped and the collector runs in a throwaway container on the same volume.
# Without --delete-untagged: a manifest whose tag moved may still be used by
# digest, and the scan above cannot tell. A stopped registry is started again
# however this exits: restart=always does not restart a container stopped by
# hand.
info "registry-gc: stopping $REGISTRY_NAME to reclaim space"
trap 'docker start "$REGISTRY_NAME" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
docker stop "$REGISTRY_NAME" >/dev/null
docker run --rm -v "${REGISTRY_VOLUME}:/var/lib/registry" "$REGISTRY_IMAGE" \
  garbage-collect /etc/distribution/config.yml > "$work/gc.log" 2>&1 \
  || { tail -20 "$work/gc.log" >&2; die "registry-gc: garbage-collect failed; the registry is started again on exit"; }
docker start "$REGISTRY_NAME" >/dev/null
for _ in $(seq 1 30); do curl -fsS --max-time 2 "$reg/v2/" >/dev/null 2>&1 && break; sleep 1; done
curl -fsS --max-time 5 "$reg/v2/" >/dev/null || die "registry-gc: registry did not come back"
after="$(docker exec "$REGISTRY_NAME" du -sk /var/lib/registry | cut -f1)"
ok "registry-gc: registry back; $(( (before - after) / 1024 )) MiB reclaimed ($(( after / 1024 )) MiB left)"
