#!/usr/bin/env bash
#
# uninstall.sh — remove what install.sh added, newest first. Deleting the CRDs
# deletes every FlinkDeployment on the cluster, and the Flink jobs with them,
# so it asks first unless told otherwise. KFP and cert-manager are not
# touched; the ServiceAccount `flink` in KFP_NAMESPACE goes with the chart.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/flink-operator/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove the Flink operator from it."
elif (( ! yes && ! live )); then
  info "FlinkDeployments that will be deleted:"
  kc get flinkdeployments -A --ignore-not-found 2>/dev/null || true
  read -rp "Uninstall the Flink operator from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

# Deployments first, while the operator that removes their clusters (and the
# finalizers it put on them) runs.
kc delete flinkdeployments,flinksessionjobs --all -A --wait=true --timeout=300s --ignore-not-found >/dev/null 2>&1 || true
for f in 04-submitter.yaml 03-operator.yaml 02-crds.yaml; do
  kc delete --ignore-not-found -f "$m/$f" >/dev/null
done
# What install.sh made, and what cert-manager made from it.
kc -n flink-operator delete secret flink-operator-webhook-secret webhook-server-cert --ignore-not-found >/dev/null 2>&1 || true
kc delete --ignore-not-found -f "$m/01-namespace.yaml" >/dev/null
ok "flink-operator removed from $CLUSTER_NAME"
