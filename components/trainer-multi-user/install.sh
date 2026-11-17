#!/usr/bin/env bash
#
# install.sh — Kubeflow Trainer and JobSet for the platform profiles (spec
# P4-7). On a GITOPS=1 profile it applies the component's Argo CD
# Application and waits for Argo CD (C13); there is no Secret to create.
# Elsewhere it applies the files in order, waiting for each controller: the
# runtimes go through Trainer's admission webhook. Server-side apply
# throughout (the CRDs are too large for client-side). Fetches nothing; safe
# to re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/trainer-multi-user/manifests"

kc get namespace kubeflow-system >/dev/null 2>&1 \
  || die "trainer-multi-user: no namespace kubeflow-system; components/istio makes it (earlier in components/ORDER)"
kc get clusterrole kubeflow-edit >/dev/null 2>&1 \
  || die "trainer-multi-user: no ClusterRole kubeflow-edit; components/kubeflow-roles makes it (earlier in components/ORDER)"

if hl_gitops; then
  hl_app_install trainer-multi-user
else
  hl_restore_replicas "$m/03-trainer.yaml"
  hl_apply -f "$m/01-crds.yaml" >/dev/null
  kc wait --for=condition=Established --timeout=120s -f "$m/01-crds.yaml" >/dev/null
  hl_apply -f "$m/02-cluster.yaml" -f "$m/03-trainer.yaml" >/dev/null
fi
kc -n kubeflow-system rollout status deploy/jobset-controller-manager --timeout=300s >/dev/null
kc -n kubeflow-system rollout status deploy/kubeflow-trainer-controller-manager --timeout=300s >/dev/null
if ! hl_gitops; then
  # Trainer's webhook validates each runtime, and refuses until the
  # controller has put its certificate in place.
  for (( i = 0; i < 30; i++ )); do
    hl_apply -f "$m/04-runtimes.yaml" -f "$m/05-dagship.yaml" >/dev/null 2>&1 && break
    sleep 4
  done
  hl_apply -f "$m/04-runtimes.yaml" -f "$m/05-dagship.yaml" >/dev/null
fi
ok "trainer-multi-user: Trainer and JobSet ready in kubeflow-system; a Profile's people have TrainJobs in their namespace"
