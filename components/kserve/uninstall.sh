#!/usr/bin/env bash
#
# uninstall.sh — remove KServe: every InferenceService first (their Knative
# services and pods go with them), then the component, then every model
# reader (D18) and its Secret and ServiceAccount. Refused on a long-lived
# cluster without --yes-destroy-live.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/kserve/lib.sh
source "$(dirname "$0")/lib.sh"
hl_load_profile
m="$HL_ROOT/components/kserve/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove KServe from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall KServe (and every InferenceService) from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

if kc get crd inferenceservices.serving.kserve.io >/dev/null 2>&1; then
  kc delete inferenceservices.serving.kserve.io --all -A --wait=true --timeout=600s >/dev/null
  kc delete inferencegraphs.serving.kserve.io --all -A --wait=true --timeout=300s >/dev/null 2>&1 || true
fi
if hl_gitops; then
  hl_app_uninstall kserve
else
  for f in 05-ui.yaml 03-cluster.yaml 04-kserve.yaml 02-crds.yaml 01-namespace.yaml; do
    kc delete --ignore-not-found --timeout=300s -f "$m/$f" >/dev/null
  done
fi
if kc -n kubeflow get deploy seaweedfs >/dev/null 2>&1; then
  ids="$(kserve_models_identities)" || die "kserve: cannot read the store's users"
  while read -r u _; do
    [[ -n "$u" ]] || continue
    n="${u#models_}"
    kserve_models_user_delete "$n" || die "kserve: cannot delete $u"
    kc -n "$n" delete secret "$KSERVE_MODELS_SECRET" --ignore-not-found >/dev/null 2>&1 || true
    kc -n "$n" delete serviceaccount "$KSERVE_MODELS_SA" --ignore-not-found >/dev/null 2>&1 || true
  done <<<"$ids"
fi
ok "kserve removed from $CLUSTER_NAME"
