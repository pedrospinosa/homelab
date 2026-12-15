#!/usr/bin/env bash
#
# uninstall.sh — remove what install.sh added, newest first: the Kafka (and
# every topic and message in it, with its volume), then the operator and
# Strimzi's CRDs. It asks first unless told otherwise.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/kafka/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove Kafka, and every topic in it, from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall Kafka from '$CLUSTER_NAME'? Every topic and message in it is deleted. [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

# The Kafka first, while the operator that removes its pods runs; then its
# volume, which the node pool keeps (deleteClaim: false).
kc delete --ignore-not-found --wait=true --timeout=300s -f "$m/04-cluster.yaml" >/dev/null 2>&1 || true
kc -n kafka wait --for=delete pod -l strimzi.io/cluster=homelab --timeout=300s >/dev/null 2>&1 || true
kc -n kafka delete pvc -l strimzi.io/cluster=homelab --ignore-not-found >/dev/null 2>&1 || true
for f in 03-operator.yaml 02-crds.yaml 01-namespace.yaml; do
  kc delete --ignore-not-found -f "$m/$f" >/dev/null
done
ok "kafka removed from $CLUSTER_NAME"
