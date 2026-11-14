#!/usr/bin/env bash
#
# down.sh — delete the kind cluster. Keeps the registry and its images unless
# told otherwise, because re-pushing gigabyte images is the slow part of a
# rebuild and the registry is why the cluster is cheap to recreate.
#
#   k8s/down.sh              delete the cluster (KFP database and artifacts go with it)
#   k8s/down.sh --registry   also remove the registry container and its volume
#
# See k8s/README.md.

set -euo pipefail

K8S_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=k8s/versions.env
source "$K8S_DIR/versions.env"

info() { printf '\033[36m::\033[0m %s\n' "$*"; }
ok()   { printf '\033[32mok\033[0m %s\n' "$*"; }

with_registry=0
[[ "${1:-}" == "--registry" ]] && with_registry=1

if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  info "deleting kind cluster '$CLUSTER_NAME'"
  kind delete cluster --name "$CLUSTER_NAME"
fi
ok "no kind cluster '$CLUSTER_NAME'"

if (( with_registry )); then
  if docker inspect "$REGISTRY_NAME" >/dev/null 2>&1; then
    info "removing registry $REGISTRY_NAME and volume $REGISTRY_VOLUME"
    docker rm -f "$REGISTRY_NAME" >/dev/null
    docker volume rm "$REGISTRY_VOLUME" >/dev/null
  fi
  ok "no registry"
else
  ok "registry $REGISTRY_NAME kept (pass --registry to remove it)"
fi

# The node images and pulled layers stay in Docker's cache; this is where the
# disk actually goes. Nothing here deletes them: `docker system prune` is a
# decision, not a side effect.
docker system df
