#!/usr/bin/env bash
#
# install.sh — Knative Serving with net-istio (P5-1), for KServe. Server-side
# apply, nothing fetched, safe to re-run. On a GITOPS=1 profile Argo CD
# applies the manifests (C13); elsewhere they are applied in order.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/knative-serving/manifests"
ns=knative-serving

if hl_gitops; then
  hl_app_install knative-serving
else
  hl_apply -f "$m/01-namespace.yaml" >/dev/null
  hl_apply -f "$m/02-crds.yaml" >/dev/null
  hl_crds_established -f "$m/02-crds.yaml" || die "knative-serving: its CRDs were not established in 2 min"
  hl_apply -f "$m/03-cluster.yaml" >/dev/null
  hl_apply -f "$m/04-serving.yaml" >/dev/null
fi
if hl_gitops && [[ "${GITOPS_AUTOSYNC:-0}" != 1 ]] && ! kc -n "$ns" get deploy controller >/dev/null 2>&1; then
  info "knative-serving: not synced yet; sync its Application, then run up again"
  exit 0
fi
for d in activator autoscaler controller webhook net-istio-controller net-istio-webhook; do
  kc -n "$ns" rollout status "deploy/$d" --timeout=600s >/dev/null || die "knative-serving: $d did not finish rolling out"
done
ok "knative-serving: ready; services answer at <name>.<namespace>.$SERVING_DOMAIN on the gateway"
