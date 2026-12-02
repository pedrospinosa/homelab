#!/usr/bin/env bash
#
# install.sh — the Spark Operator, and what a KFP step may do with it.
#
# Namespace, then the CRDs (waited for until established, since the webhooks
# and the controller watch them), then the operator, waited for, then
# pipeline-runner's Role. Server-side apply, nothing fetched, safe to re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/spark-operator/manifests"

hl_restore_replicas "$m/03-operator.yaml"

hl_apply -f "$m/01-namespace.yaml" >/dev/null
hl_apply -f "$m/02-crds.yaml" >/dev/null
hl_crds_established crd/sparkapplications.sparkoperator.k8s.io crd/scheduledsparkapplications.sparkoperator.k8s.io \
  crd/sparkconnects.sparkoperator.k8s.io || die "spark-operator: its CRDs were not established in 2 min"

hl_apply -f "$m/03-operator.yaml" >/dev/null
kc -n spark-operator rollout status deploy/spark-operator-controller --timeout=300s >/dev/null
kc -n spark-operator rollout status deploy/spark-operator-webhook --timeout=300s >/dev/null
ok "spark-operator: controller and webhook ready"

hl_apply -f "$m/04-submitter.yaml" >/dev/null
ok "spark-operator: pipeline-runner and workflow-runner may submit SparkApplications in $KFP_NAMESPACE"
