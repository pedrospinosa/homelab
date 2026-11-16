#!/usr/bin/env bash
#
# uninstall.sh — remove cert-manager. Deleting its CRDs deletes every
# Certificate and Issuer on the cluster, so it asks first unless told
# otherwise. On a GitOps profile it deletes the Application, which deletes
# what Argo CD applied (C13).
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/cert-manager/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove cert-manager from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall cert-manager (and every Certificate and Issuer) from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

if hl_gitops; then
  hl_app_uninstall cert-manager
else
  kc delete --ignore-not-found -f "$m/02-kubeflow.yaml" >/dev/null
  kc delete --ignore-not-found -f "$m/01-cert-manager.yaml" >/dev/null
fi
ok "cert-manager removed from $CLUSTER_NAME"
