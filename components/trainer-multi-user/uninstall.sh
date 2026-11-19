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

# Order matters: a TrainJob's children are deleted by the controllers, and a
# runtime carries Trainer's finalizer (resource-in-use), which only the
# running controller removes. So: TrainJobs, then the runtimes, then the
# rest. On a GitOps profile Argo CD would put a deleted runtime back
# (self-heal) and would delete the controller together with the runtimes, so
# its automated sync is turned off first, and nothing is deleted unless
# Argo CD can finish the job.
if hl_gitops; then
  rc=0; hl_app_json trainer-multi-user >/dev/null || rc=$?
  (( rc <= 1 )) || die "trainer-multi-user: cannot read its Application; nothing was removed"
  if (( rc == 0 )); then
    [[ "$(kc -n argocd get statefulset argocd-application-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" -ge 1 ]] \
      || die "trainer-multi-user: Argo CD's application controller is not running; nothing was removed"
    kc -n argocd patch applications.argoproj.io trainer-multi-user --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null \
      || die "trainer-multi-user: could not turn off its Application's automated sync; nothing was removed"
  fi
fi
if kc get crd trainjobs.trainer.kubeflow.org >/dev/null 2>&1; then
  kc delete trainjobs --all -A --wait=true --timeout=300s >/dev/null \
    || die "trainer-multi-user: could not delete the TrainJobs; nothing else was removed"
  # Deleting a TrainJob waits for the TrainJob itself; its JobSet, Jobs and
  # pods are removed by the controllers after that, so wait for the pods to
  # be gone before the controllers are torn down (and before we report done:
  # a pod outliving the uninstall is what it set out to remove).
  for (( i = 0; i < 100; i++ )); do
    [[ -z "$(kc get pods -A -l jobset.sigs.k8s.io/jobset-name -o name 2>/dev/null)" ]] && break
    sleep 3
  done
  (( i < 100 )) || die "trainer-multi-user: a TrainJob's pods were still terminating after 5 min; nothing else was removed"
  kc delete --ignore-not-found --wait=true --timeout=300s -f "$m/05-dagship.yaml" -f "$m/04-runtimes.yaml" >/dev/null \
    || die "trainer-multi-user: could not delete the runtimes (is Trainer's controller running? it removes their finalizer); the rest was left in place"
fi
if hl_gitops; then
  hl_app_uninstall trainer-multi-user
else
  for f in 03-trainer.yaml 02-cluster.yaml 01-crds.yaml; do
    kc delete --ignore-not-found --timeout=300s -f "$m/$f" >/dev/null
  done
fi
ok "trainer-multi-user removed from $CLUSTER_NAME"
