#!/usr/bin/env bash
#
# uninstall.sh — remove KServe: every InferenceService first, while the
# controller that removes their Deployments still runs; then the manifests,
# newest first; then the model reader, its Secret and its store user.
# Deleting the CRDs deletes every InferenceService and ServingRuntime on the
# cluster, so it asks first unless told otherwise. cert-manager and the
# hosts are not touched.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
# shellcheck source=components/kserve/lib.sh
source "$(dirname "$0")/lib.sh"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove KServe from it."
elif (( ! yes && ! live )); then
  info "InferenceServices that will be deleted:"
  kc get inferenceservices.serving.kserve.io -A --ignore-not-found 2>/dev/null || true
  read -rp "Uninstall KServe (and every InferenceService) from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

if kc get crd inferenceservices.serving.kserve.io >/dev/null 2>&1; then
  kc delete inferenceservices.serving.kserve.io --all -A --wait=true --timeout=600s >/dev/null
fi
mapfile -t files < <(hl_manifests kserve)
for (( i = ${#files[@]} - 1; i >= 0; i-- )); do
  kc delete --ignore-not-found --timeout=300s -f "${files[i]}" >/dev/null
done
kc -n "$KFP_NAMESPACE" delete secret "$KSERVE_MODELS_SECRET" --ignore-not-found >/dev/null 2>&1 || true
if kc -n "$KFP_NAMESPACE" get deploy seaweedfs >/dev/null 2>&1; then
  kserve_models_user_delete || die "kserve: cannot delete store user $KSERVE_MODELS_USER"
fi
ok "kserve removed from $CLUSTER_NAME"
