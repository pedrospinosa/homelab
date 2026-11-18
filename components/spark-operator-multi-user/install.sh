#!/usr/bin/env bash
#
# install.sh — the Kubeflow Spark Operator for the platform profiles (spec
# P4-7). On a GITOPS=1 profile it applies the component's Argo CD Application
# and waits for Argo CD (C13), or on a profile a person syncs says that it
# is not installed yet; there is no Secret to create (the webhook makes its
# own certificate). Elsewhere it applies the files in order: the guard
# (render.sh says what it is for) before anything that accepts a
# SparkApplication. Server-side apply throughout. Fetches nothing; safe to
# re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/spark-operator-multi-user/manifests"

kc get namespace kubeflow >/dev/null 2>&1 \
  || die "spark-operator-multi-user: no namespace kubeflow; components/istio makes it (earlier in components/ORDER)"
kc get clusterrole kubeflow-edit >/dev/null 2>&1 \
  || die "spark-operator-multi-user: no ClusterRole kubeflow-edit; components/kubeflow-roles makes it (earlier in components/ORDER)"

if hl_gitops; then
  hl_app_install spark-operator-multi-user
  if [[ "${GITOPS_AUTOSYNC:-0}" != 1 ]] && ! kc -n kubeflow get deploy spark-operator-controller >/dev/null 2>&1; then
    info "spark-operator-multi-user: not installed yet (sync its Application, then run up again)"
    exit 0
  fi
else
  hl_restore_replicas "$m/04-operator.yaml"
  hl_apply -f "$m/02-guard.yaml" >/dev/null
  hl_apply -f "$m/01-crds.yaml" >/dev/null
  hl_crds_established -f "$m/01-crds.yaml" || die "spark-operator-multi-user: its CRDs were not established in 2 min"
  hl_apply -f "$m/03-cluster.yaml" -f "$m/04-operator.yaml" >/dev/null
fi
for d in spark-operator-controller spark-operator-webhook; do
  kc -n kubeflow rollout status "deploy/$d" --timeout=300s >/dev/null || die "spark-operator-multi-user: $d did not finish rolling out"
done
# The webhook puts its certificate into its own configurations; until it
# has, every SparkApplication is refused (failurePolicy: Fail).
for (( i = 0; i < 60; i++ )); do
  [[ -n "$(kc get mutatingwebhookconfiguration spark-operator-webhook -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null)" ]] && break
  sleep 2
done
(( i < 60 )) || die "spark-operator-multi-user: the webhook did not put its certificate in place in 2 min"
for g in homelab-sparkapplication-guard homelab-scheduledsparkapplication-guard; do
  if ! kc get validatingadmissionpolicy "$g" >/dev/null || ! kc get validatingadmissionpolicybinding "$g" >/dev/null; then
    die "spark-operator-multi-user: the guard $g is not in place; without it a SparkApplication can take the operator's identity"
  fi
done
ok "spark-operator-multi-user: the Spark Operator is ready in kubeflow, behind its guard; a Profile's people have SparkApplications in their namespace"
