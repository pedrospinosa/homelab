#!/usr/bin/env bash
#
# uninstall.sh — remove MLflow from a platform profile, its database volume
# included: every experiment, run and registered model is lost, and with
# them their artifacts under mlflow-multi-user/ in the store (a new database
# numbers experiments from 1 again, so old artifacts would land in the next
# install's experiments). Also removes what
# install.sh made outside the manifests: the Secret mlflow-multi-user-s3 and
# the store user that holds its key, so that key stops working. Asks first
# unless told otherwise. On a GitOps profile it deletes the Application (C13).
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/kfp-multi-user/lib.sh
source "$HL_ROOT/components/kfp-multi-user/lib.sh"
hl_load_profile
m="$HL_ROOT/components/mlflow-multi-user/manifests"
ns=kubeflow

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if hl_gitops; then
  apps="$(hl_apps_after mlflow-multi-user)" || die "mlflow-multi-user: cannot tell which later components are installed"
  if [[ -n "$apps" ]]; then
    err "mlflow-multi-user: still in use; remove these first (later in components/ORDER):"
    for c in $apps; do printf '      Application argocd/%s\n' "$c" >&2; done
    exit 1
  fi
  rc=0; hl_app_json mlflow-multi-user >/dev/null || rc=$?
  (( rc <= 1 )) || die "mlflow-multi-user: cannot read its Application; nothing was removed"
  if (( rc == 0 )); then
    [[ "$(kc -n argocd get statefulset argocd-application-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" -ge 1 ]] \
      || die "mlflow-multi-user: Argo CD's application controller is not running; nothing was removed"
  fi
fi
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove MLflow (and its database) from it."
elif (( ! yes && ! live )); then
  read -rp "Remove MLflow from '$CLUSTER_NAME', its database with every experiment, run and model included? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

if hl_gitops; then
  hl_app_uninstall mlflow-multi-user
else
  for f in 04-gateway.yaml 03-mlflow.yaml 02-cluster.yaml 01-roles.yaml; do
    kc delete --ignore-not-found --timeout=300s -f "$m/$f" >/dev/null
  done
fi
# Argo CD deletes the PVC with the Application, but wait for it: a volume
# left behind would hand the next install the old database.
kc -n "$ns" wait --for=delete pvc/mlflow --timeout=300s >/dev/null 2>&1 || true
[[ -z "$(kc -n "$ns" get pvc mlflow --ignore-not-found -o name)" ]] || die "mlflow-multi-user: its database volume is still there"
if kc -n "$ns" get deploy seaweedfs >/dev/null 2>&1; then
  kfp_store_user_delete mlflow_multi_user || die "mlflow-multi-user: cannot delete its store user"
  printf 'fs.rm -r /buckets/mlpipeline/mlflow-multi-user\n' | kc -n "$ns" exec -i deploy/seaweedfs -c seaweedfs -- weed shell >/dev/null 2>&1 || true
  [[ -z "$(printf 'fs.ls /buckets/mlpipeline/mlflow-multi-user\n' | kc -n "$ns" exec -i deploy/seaweedfs -c seaweedfs -- weed shell 2>/dev/null | grep -v '^>' | tr -d '[:space:]')" ]] \
    || die "mlflow-multi-user: its artifacts are still in the store under mlflow-multi-user/"
fi
kc -n "$ns" delete secret mlflow-multi-user-s3 --ignore-not-found >/dev/null
ok "mlflow-multi-user removed from $CLUSTER_NAME, its database and artifacts included"
