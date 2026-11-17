#!/usr/bin/env bash
#
# uninstall.sh — remove Kubeflow Pipelines, **every person's pipelines, runs
# and artifacts included** (its database and store volumes). Refused while a
# later component's Application exists. On a GitOps profile it deletes the
# Application (C13), then what Argo CD keeps (the volumes and CRDs,
# Delete=false). Then what the cluster made for it: the two Secrets
# install.sh made, the cache webhook's certificate (cert-manager's) and the
# workflow controller's Lease, and in each namespace what the Pipelines profile
# controller gave it (its store credentials and configuration). Asks first
# unless told otherwise.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/kfp-multi-user/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done

if hl_gitops; then
  apps="$(hl_apps_after kfp-multi-user)" || die "kfp-multi-user: cannot tell which later components are installed"
  if [[ -n "$apps" ]]; then
    err "kfp-multi-user: still in use; uninstall these first (later in components/ORDER):"
    while read -r c; do printf '      Application argocd/%s\n' "$c" >&2; done <<<"$apps"
    exit 1
  fi
fi

if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove Kubeflow Pipelines, and every run and artifact, from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall Kubeflow Pipelines from '$CLUSTER_NAME', deleting every pipeline, run and artifact? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

if hl_gitops; then
  hl_app_uninstall kfp-multi-user
else
  for f in 04-gateway.yaml 03-pipelines.yaml 02-cluster.yaml 01-crds.yaml; do
    kc delete --ignore-not-found --timeout=300s -f "$m/$f" >/dev/null
  done
fi
kc -n kubeflow delete secret mlpipeline-minio-artifact mysql-secret webhook-server-tls --ignore-not-found >/dev/null
kc -n kubeflow delete lease workflow-controller --ignore-not-found >/dev/null
given="$(kc get namespaces -l pipelines.kubeflow.org/enabled=true -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')" \
  || die "kfp-multi-user: cannot list the Profile namespaces"
while read -r n; do
  [[ -n "$n" ]] || continue
  kc -n "$n" delete secret mlpipeline-minio-artifact --ignore-not-found >/dev/null
  kc -n "$n" delete configmap kfp-launcher metadata-grpc-configmap artifact-repositories --ignore-not-found >/dev/null
done <<<"$given"
ok "kfp-multi-user removed from $CLUSTER_NAME"
