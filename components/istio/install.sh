#!/usr/bin/env bash
#
# install.sh — Istio and the Kubeflow gateway, as the Kubeflow distribution
# ships them (P4-2). On a GITOPS=1 profile it applies the component's Argo CD
# Application and waits for Argo CD (C13); there is no Secret to create.
# Elsewhere it applies the files itself, in order, waiting for istiod before
# the resources its webhook validates. Server-side apply, nothing fetched,
# safe to re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/istio/manifests"

if hl_gitops; then
  hl_app_install istio
  exit
fi
hl_restore_replicas "$m/03-istio.yaml"
hl_apply -f "$m/01-crds.yaml" >/dev/null
kc wait --for=condition=established --timeout=120s crd -l release=istio >/dev/null 2>&1 || kc wait --for=condition=established --timeout=120s crd --all >/dev/null
hl_apply -f "$m/02-istio-system.yaml" >/dev/null
hl_apply -f "$m/03-istio.yaml" >/dev/null 2>&1 || true   # its Istio resources need istiod; applied again below
for d in istiod istio-ingressgateway; do
  kc -n istio-system rollout status "deploy/$d" --timeout=600s >/dev/null || die "istio: $d did not finish rolling out"
done
kc -n kube-system rollout status ds/istio-cni-node --timeout=600s >/dev/null || die "istio: istio-cni-node did not finish rolling out"
hl_apply -f "$m/03-istio.yaml" >/dev/null
hl_apply -f "$m/04-kubeflow.yaml" >/dev/null
ok "istio: istiod, the gateway and Istio CNI ready; kubeflow-gateway applied"
