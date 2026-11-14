#!/usr/bin/env bash
#
# uninstall.sh — remove everything install.sh added, newest first. Deleting
# the CRDs deletes every TrainJob and JobSet on the cluster, so it asks first
# unless told otherwise. KFP and its CRDs are not touched.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/trainer/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove Trainer from it."
elif (( ! yes && ! live )); then
  info "TrainJobs that will be deleted:"
  kc get trainjobs -A --ignore-not-found || true   # the CRD may be gone already
  read -rp "Uninstall Kubeflow Trainer and JobSet from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

# TrainJobs first, while the controllers that own their children still run.
kc delete trainjobs --all -A --wait=true --ignore-not-found >/dev/null 2>&1 || true
for f in 04-dagship.yaml 03-runtimes.yaml 02-trainer.yaml 01-jobset.yaml; do
  kc delete --ignore-not-found -f "$m/$f" >/dev/null
done
ok "trainer removed from $CLUSTER_NAME"
