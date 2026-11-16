#!/usr/bin/env bash
#
# install.sh — cert-manager, as the Kubeflow distribution ships it (P4-2).
# On a GITOPS=1 profile it applies the component's Argo CD Application and
# waits until Argo CD has synced this commit and it is healthy (C13); there
# is no Secret to create. Elsewhere it applies the manifests itself:
# cert-manager, waited for, then the ClusterIssuer its webhook must admit.
# Server-side apply, nothing fetched, safe to re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/cert-manager/manifests"

if hl_gitops; then
  hl_app_install cert-manager
  exit
fi
hl_apply -f "$m/01-cert-manager.yaml" >/dev/null
for d in cert-manager cert-manager-cainjector cert-manager-webhook; do
  kc -n cert-manager rollout status "deploy/$d" --timeout=300s >/dev/null || die "cert-manager: $d did not finish rolling out"
done
hl_apply -f "$m/02-kubeflow.yaml" >/dev/null
ok "cert-manager: ready, with ClusterIssuer kubeflow-self-signing-issuer"
