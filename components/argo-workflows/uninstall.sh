#!/usr/bin/env bash
#
# uninstall.sh — remove what install.sh added: every Workflow (with the CRDs),
# the store and what is in it, both namespaces, and Argo's cluster roles.
# Asks first unless told otherwise.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/argo-workflows/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove Argo Workflows from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall Argo Workflows (every Workflow, and the store's objects) from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

# Workflows first, while the controller can still remove their finalizers.
# Workflows first, while the controller can still take their finalizers off.
kc -n "$KFP_NAMESPACE" delete workflows --all --ignore-not-found --timeout=120s >/dev/null 2>&1 || true
# In reverse, and only what this profile applied: beside Kubeflow Pipelines
# that is argo-server and the submitter, and the controller, the store and
# the namespace stay, as they are its.
mapfile -t files < <(hl_manifests argo-workflows | tac)
for f in "${files[@]}"; do
  kc delete --ignore-not-found -f "$f" >/dev/null
done
ok "argo-workflows removed from $CLUSTER_NAME"
