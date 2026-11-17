#!/usr/bin/env bash
#
# uninstall.sh — remove Kubeflow Trainer and JobSet. Deleting the CRDs
# deletes every person's TrainJobs, in every namespace, so it lists them and
# asks first unless told otherwise. On a GitOps profile it deletes the
# Application (C13), then what Argo CD keeps (the CRDs).
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/trainer-multi-user/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if hl_gitops; then
  apps="$(hl_apps_after trainer-multi-user)" || die "trainer-multi-user: cannot tell which later components are installed"
  if [[ -n "$apps" ]]; then
    err "trainer-multi-user: still in use; remove these first (later in components/ORDER):"
    for c in $apps; do printf '      Application argocd/%s\n' "$c" >&2; done
    exit 1
  fi
fi
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove Trainer from it."
elif (( ! yes && ! live )); then
  info "TrainJobs that will be deleted:"
  kc get trainjobs -A --ignore-not-found || true   # the CRD may be gone already
  read -rp "Uninstall Kubeflow Trainer and JobSet from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

# TrainJobs first, while the controllers that own their children still run.
if kc get crd trainjobs.trainer.kubeflow.org >/dev/null 2>&1; then
  kc delete trainjobs --all -A --wait=true --timeout=300s >/dev/null \
    || die "trainer-multi-user: could not delete the TrainJobs; nothing else was removed"
fi
if hl_gitops; then
  hl_app_uninstall trainer-multi-user
else
  for f in 05-dagship.yaml 04-runtimes.yaml 03-trainer.yaml 02-cluster.yaml 01-crds.yaml; do
    kc delete --ignore-not-found --timeout=300s -f "$m/$f" >/dev/null
  done
fi
ok "trainer-multi-user removed from $CLUSTER_NAME"
