#!/usr/bin/env bash
#
# uninstall.sh — remove cert-manager. Deleting its CRDs deletes every
# Certificate and Issuer on the cluster, so it asks first unless told
# otherwise, and it refuses while KServe or the Flink operator is installed:
# their webhooks serve a certificate cert-manager issued, and stop being
# renewed without it.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/cert-manager/manifests/01-cert-manager.yaml"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove cert-manager from it."
elif (( ! yes && ! live )); then
  info "Certificates that will be deleted:"
  kc get certificates.cert-manager.io -A --ignore-not-found 2>/dev/null || true
  read -rp "Uninstall cert-manager (and every Certificate and Issuer) from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi
if kc get namespace kserve >/dev/null 2>&1; then
  die "KServe is installed and its webhooks need cert-manager: run components/kserve/uninstall.sh first."
fi
if kc get namespace flink-operator >/dev/null 2>&1; then
  die "The Flink operator is installed and its webhook needs cert-manager: run components/flink-operator/uninstall.sh first."
fi

kc delete --ignore-not-found --timeout=300s -f "$m" >/dev/null
# What its controllers left outside its namespace: their leader-election leases.
kc -n kube-system delete lease cert-manager-controller cert-manager-cainjector-leader-election --ignore-not-found >/dev/null
ok "cert-manager removed from $CLUSTER_NAME"
