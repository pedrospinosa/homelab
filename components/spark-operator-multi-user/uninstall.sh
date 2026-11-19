#!/usr/bin/env bash
#
# uninstall.sh — remove the Kubeflow Spark Operator. Deleting the CRDs
# deletes every person's SparkApplications, in every namespace, so it lists
# them and asks first unless told otherwise. On a GitOps profile it deletes
# the Application (C13), then what Argo CD keeps (the CRDs).
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/spark-operator-multi-user/manifests"

yes=0 live=0 rc=1
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if hl_gitops; then
  apps="$(hl_apps_after spark-operator-multi-user)" || die "spark-operator-multi-user: cannot tell which later components are installed"
  if [[ -n "$apps" ]]; then
    err "spark-operator-multi-user: still in use; remove these first (later in components/ORDER):"
    for c in $apps; do printf '      Application argocd/%s\n' "$c" >&2; done
    exit 1
  fi
  # Nothing is deleted unless Argo CD can finish the job.
  rc=0; hl_app_json spark-operator-multi-user >/dev/null || rc=$?
  (( rc <= 1 )) || die "spark-operator-multi-user: cannot read its Application; nothing was removed"
  if (( rc == 0 )); then
    [[ "$(kc -n argocd get statefulset argocd-application-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" -ge 1 ]] \
      || die "spark-operator-multi-user: Argo CD's application controller is not running; nothing was removed"
  fi
fi
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove the Spark Operator from it."
elif (( ! yes && ! live )); then
  info "SparkApplications that will be deleted:"
  kc get sparkapplications,scheduledsparkapplications -A --ignore-not-found || true   # the CRDs may be gone already
  read -rp "Uninstall the Kubeflow Spark Operator from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

# On GitOps, Argo CD would put back what is deleted below (self-heal):
# its automated sync goes off first.
if hl_gitops && (( rc == 0 )); then
  kc -n argocd patch applications.argoproj.io spark-operator-multi-user --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null \
    || die "spark-operator-multi-user: could not turn off its Application's automated sync; nothing was removed"
fi
# The applications first, while the operator that owns their pods (and
# removes their finalizer) still runs. Deleting one waits for the object;
# its driver and executors go after, so wait for those pods too.
if kc get crd sparkapplications.sparkoperator.k8s.io >/dev/null 2>&1; then
  kc delete scheduledsparkapplications,sparkapplications,sparkconnects --all -A --wait=true --timeout=300s >/dev/null \
    || die "spark-operator-multi-user: could not delete the SparkApplications; nothing else was removed"
  for (( i = 0; i < 100; i++ )); do
    [[ -z "$(kc get pods -A -l sparkoperator.k8s.io/launched-by-spark-operator=true -o name 2>/dev/null)" ]] && break
    sleep 3
  done
  (( i < 100 )) || die "spark-operator-multi-user: a SparkApplication's pods were still terminating after 5 min; nothing else was removed"
fi
# The operator stops before its guard can go: with no controller, nothing
# submits; with no webhook, its own fail-closed webhooks refuse new ones.
kc -n kubeflow scale deploy spark-operator-controller spark-operator-webhook --replicas=0 >/dev/null 2>&1 || true
if hl_gitops; then
  hl_app_uninstall spark-operator-multi-user
else
  # The guard last: nothing accepts a SparkApplication without it.
  for f in 04-operator.yaml 03-cluster.yaml 01-crds.yaml 02-guard.yaml; do
    kc delete --ignore-not-found --timeout=300s -f "$m/$f" >/dev/null
  done
fi
# What the webhook made for itself, which no manifest lists.
kc -n kubeflow delete secret spark-operator-webhook-certs --ignore-not-found >/dev/null
kc -n kubeflow delete lease spark-operator-controller-lock spark-operator-webhook-lock --ignore-not-found >/dev/null
ok "spark-operator-multi-user removed from $CLUSTER_NAME"
