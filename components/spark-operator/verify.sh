#!/usr/bin/env bash
#
# verify.sh — is the Spark Operator running, and may a KFP step use it, no
# more and no less? One `ok` or `FAIL` line per assertion; exit 1 if any
# failed.
#
#   verify.sh           read-only
#   verify.sh --smoke   also submits spark-pi AS pipeline-runner and waits for
#                       COMPLETED: the grant, the operator, the webhook, the
#                       driver's account and the image, end to end. Labelled
#                       homelab.dagship.io/smoke=true and deleted on exit.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
ns="$KFP_NAMESPACE"
SA="system:serviceaccount:${ns}:pipeline-runner"
here="$HL_ROOT/components/spark-operator"

available() { [[ "$(kc -n spark-operator get deploy "$1" -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]; }
established() { [[ "$(kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" == True ]]; }

hl_check "CRD sparkapplications established" established sparkapplications.sparkoperator.k8s.io
hl_check "CRD scheduledsparkapplications established" established scheduledsparkapplications.sparkoperator.k8s.io
hl_check "controller Available" available spark-operator-controller
hl_check "webhook Available" available spark-operator-webhook
hl_check "ServiceAccount spark-driver in $ns" kc -n "$ns" get sa spark-driver

for v in create get list watch delete; do
  hl_check "pipeline-runner can $v sparkapplications in $ns" hl_can "$SA" "$v" sparkapplications.sparkoperator.k8s.io -n "$ns"
done
hl_check "pipeline-runner can read pod logs in $ns" hl_can "$SA" get pods --subresource=log -n "$ns"
# Least privilege (C7): none of these may be granted.
hl_check "pipeline-runner refused: update sparkapplications" hl_refused hl_can "$SA" update sparkapplications.sparkoperator.k8s.io -n "$ns"
hl_check "pipeline-runner refused: create scheduledsparkapplications" hl_refused hl_can "$SA" create scheduledsparkapplications.sparkoperator.k8s.io -n "$ns"
hl_check "pipeline-runner refused: create sparkapplications in default" hl_refused hl_can "$SA" create sparkapplications.sparkoperator.k8s.io -n default
hl_check "pipeline-runner refused: create sparkapplications in spark-operator" hl_refused hl_can "$SA" create sparkapplications.sparkoperator.k8s.io -n spark-operator
hl_check "pipeline-runner refused: delete the CRD" hl_refused hl_can "$SA" delete customresourcedefinitions.apiextensions.k8s.io

if (( smoke )); then
  name=hl-smoke-spark-pi
  cleanup() { kc -n "$ns" delete sparkapplication "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
  trap cleanup EXIT
  cleanup
  kc -n "$ns" wait --for=delete "sparkapplication/$name" --timeout=60s >/dev/null 2>&1 || true
  SPARK_VERSION="${SPARK_IMAGE#*:}"; SPARK_VERSION="${SPARK_VERSION%%@*}"
  export SPARK_VERSION
  # shellcheck disable=SC2016   # the literal variable names envsubst replaces
  envsubst '${KFP_NAMESPACE} ${SPARK_IMAGE} ${SPARK_VERSION}' < "$here/smoke/spark-pi.yaml.tmpl" \
    | kc create --as="$SA" -f - >/dev/null
  completed() {
    kc -n "$ns" wait "sparkapplication/$name" --for=jsonpath='{.status.applicationState.state}'=COMPLETED --timeout=600s >/dev/null
  }
  hl_check "smoke: spark-pi submitted as pipeline-runner reaches COMPLETED" completed
  if (( ! HL_LAST_OK )); then
    printf '      state: %s\n' "$(kc -n "$ns" get sparkapplication "$name" -o jsonpath='{.status.applicationState}' 2>/dev/null)"
  fi
fi

hl_verify_done
