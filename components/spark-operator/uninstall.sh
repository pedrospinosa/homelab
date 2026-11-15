#!/usr/bin/env bash
#
# uninstall.sh — remove what install.sh added, newest first. Deleting the CRDs
# deletes every SparkApplication on the cluster, so it asks first unless told
# otherwise. KFP is not touched.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/spark-operator/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove the Spark Operator from it."
elif (( ! yes && ! live )); then
  info "SparkApplications that will be deleted:"
  kc get sparkapplications -A --ignore-not-found 2>/dev/null || true
  read -rp "Uninstall the Spark Operator from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

# Applications first, while the controller that cleans up their pods runs.
kc delete sparkapplications --all -A --wait=true --ignore-not-found >/dev/null 2>&1 || true
for f in 04-submitter.yaml 03-operator.yaml 02-crds.yaml 01-namespace.yaml; do
  kc delete --ignore-not-found -f "$m/$f" >/dev/null
done
ok "spark-operator removed from $CLUSTER_NAME"
