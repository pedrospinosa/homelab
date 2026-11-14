#!/usr/bin/env bash
#
# down.sh — delete the profile's kind cluster. Keeps the registry and its
# images, which every profile shares and which are the slow part of a
# rebuild.
#
#   HL_PROFILE=test cluster/down.sh --yes
#   HL_PROFILE=homelab cluster/down.sh --yes-destroy-live
#
# Deleting a cluster discards its KFP database and artifact store, so it
# always needs a flag. A long-lived profile (LONG_LIVED=1: today `homelab`)
# needs one no default and no other flag supplies (D11).
#
#   --registry   also remove the registry container and its volume, which is
#                refused while any other kind cluster exists (spec R4)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_profile

yes=0 destroy_live=0 with_registry=0
for a in "$@"; do
  case "$a" in
    --yes)              yes=1 ;;
    --yes-destroy-live) destroy_live=1 ;;
    --registry)         with_registry=1 ;;
    *) die "Unknown argument: $a" ;;
  esac
done

if [[ "$LONG_LIVED" == 1 ]]; then
  (( destroy_live )) || die "'$CLUSTER_NAME' is long-lived: deleting it discards a KFP database and artifact store people use. Pass --yes-destroy-live to mean it."
else
  (( yes || destroy_live )) || die "Deleting '$CLUSTER_NAME' discards its KFP database and artifacts. Pass --yes."
fi

hl_tool kind
hl_tool kubectl

if hl_cluster_exists; then
  info "deleting kind cluster '$CLUSTER_NAME'"
  # Removes only this cluster's entries from the kubeconfig. If the current
  # context was this cluster's, it is unset, since what it named is gone.
  kind delete cluster --name "$CLUSTER_NAME"
fi
ok "no kind cluster '$CLUSTER_NAME'"

if (( with_registry )); then
  # If kind cannot list clusters, nothing proves the registry is unused.
  all="$(kind get clusters 2>/dev/null)" || die "Not removing the registry: kind cannot list clusters."
  others="$(grep -vx "$CLUSTER_NAME" <<<"$all" || true)"
  [[ -z "$others" ]] || die "Not removing the registry: other clusters use it: $(echo "$others" | tr '\n' ' ')"
  if docker inspect "$REGISTRY_NAME" >/dev/null 2>&1; then
    info "removing registry $REGISTRY_NAME and volume $REGISTRY_VOLUME"
    docker rm -f "$REGISTRY_NAME" >/dev/null
    docker volume rm "$REGISTRY_VOLUME" >/dev/null
  fi
  ok "no registry"
else
  ok "registry $REGISTRY_NAME kept"
fi

# Node images and pulled layers stay in Docker's cache; that is where the
# disk goes. `docker system prune` is a decision, not a side effect.
docker system df
