#!/usr/bin/env bash
#
# install.sh — JobSet, the Trainer controller, the stock runtimes, then
# dagship's dagship-torch runtime and, on a profile that installs kfp, its
# dispatcher RBAC for pipeline-runner, in that order. On any other profile the
# component whose ServiceAccount dispatches binds it (on `argo`,
# argo-workflows' workflow-runner).
#
# Server-side apply is required, not just preferred: the CRDs exceed the
# client-side annotation limit. Each controller is waited for before the next
# file, because the runtimes go through Trainer's admission webhook. Safe to
# re-run; fetches nothing.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/trainer/manifests"

hl_restore_replicas "$m/01-jobset.yaml" "$m/02-trainer.yaml"

hl_apply -f "$m/01-jobset.yaml" >/dev/null
hl_rolled_out kubeflow-system "jobset-controller-manager" 300 >&2
ok "trainer: JobSet controller ready"

hl_apply -f "$m/02-trainer.yaml" >/dev/null
hl_rolled_out kubeflow-system "kubeflow-trainer-controller-manager" 300 >&2
ok "trainer: Trainer controller ready"

hl_apply -f "$m/03-runtimes.yaml" >/dev/null
hl_apply -f "$m/04-dagship.yaml" >/dev/null
kc get namespace "$KFP_NAMESPACE" >/dev/null 2>&1 \
  || die "trainer: no namespace $KFP_NAMESPACE; a host (kfp or argo-workflows) brings it and is installed first"
hl_apply -f "$m/05-dagship-rbac.yaml" >/dev/null
ok "trainer: runtimes, dagship-torch, and dagship's RBAC for pipeline-runner and workflow-runner in $KFP_NAMESPACE, applied"
