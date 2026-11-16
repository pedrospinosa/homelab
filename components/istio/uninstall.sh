#!/usr/bin/env bash
#
# uninstall.sh — remove Istio and the kubeflow namespaces it ships. Every
# workload in the mesh loses its gateway and sidecars, and the kubeflow
# namespace goes with everything in it, so it asks first unless told
# otherwise. On a GitOps profile it deletes the Application (C13).
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/istio/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove Istio from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall Istio and the kubeflow namespaces from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

if hl_gitops; then
  hl_app_uninstall istio
else
  for f in 04-kubeflow.yaml 03-istio.yaml 02-istio-system.yaml 01-crds.yaml; do
    kc delete --ignore-not-found --timeout=300s -f "$m/$f" >/dev/null
  done
fi
ok "istio removed from $CLUSTER_NAME"
