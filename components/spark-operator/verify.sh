#!/usr/bin/env bash
#
# verify.sh — is the Spark Operator running, and may a KFP step use it, no
# more and no less? One `ok` or `FAIL` line per assertion; exit 1 if any
# failed.
#
#   verify.sh           read-only
#   verify.sh --smoke   also runs spark-pi's whole lifecycle AS pipeline-runner,
#                       the account a KFP step has: create, wait for COMPLETED,
#                       read the driver's log, delete. The grant, the operator,
#                       the webhook, the driver's account and the image, end to
#                       end. Labelled homelab.dagship.io/smoke=true.
#
# The refusals (C7) are the ones this Role could plausibly have granted and a
# step must not have. pipeline-runner's pod rights come from KFP's own Role,
# not from here; see the README.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
ns="$KFP_NAMESPACE"
# The host's ServiceAccount a step runs as: Kubeflow Pipelines' pipeline-runner,
# or on a profile without kfp Argo's workflow-runner (the grant names both).
if hl_installs kfp; then runner=pipeline-runner; else runner=workflow-runner; fi
SA="system:serviceaccount:${ns}:${runner}"
here="$HL_ROOT/components/spark-operator"

available() { [[ "$(kc -n spark-operator get deploy "$1" -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]; }
established() { [[ "$(kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" == True ]]; }

hl_check "CRD sparkapplications established" established sparkapplications.sparkoperator.k8s.io
hl_check "CRD scheduledsparkapplications established" established scheduledsparkapplications.sparkoperator.k8s.io
hl_check "CRD sparkconnects established" established sparkconnects.sparkoperator.k8s.io
hl_check "controller Available" available spark-operator-controller
hl_check "webhook Available" available spark-operator-webhook
hl_check "ServiceAccount spark-driver in $ns" kc -n "$ns" get sa spark-driver

for v in create get list watch patch delete; do
  hl_check "$runner can $v sparkapplications in $ns" hl_can "$SA" "$v" sparkapplications.sparkoperator.k8s.io -n "$ns"
done
hl_check "$runner can read pod logs in $ns" hl_can "$SA" get pods --subresource=log -n "$ns"
# Least privilege (C7): none of these may be granted.
hl_check "$runner refused: update sparkapplications (replace)" hl_refused hl_can "$SA" update sparkapplications.sparkoperator.k8s.io -n "$ns"
hl_check "$runner refused: write sparkapplications/status (a faked COMPLETED)" hl_refused hl_can "$SA" patch sparkapplications.sparkoperator.k8s.io --subresource=status -n "$ns"
hl_check "$runner refused: create scheduledsparkapplications" hl_refused hl_can "$SA" create scheduledsparkapplications.sparkoperator.k8s.io -n "$ns"
hl_check "$runner refused: create sparkconnects" hl_refused hl_can "$SA" create sparkconnects.sparkoperator.k8s.io -n "$ns"
hl_check "$runner refused: read secrets in spark-operator (webhook certs)" hl_refused hl_can "$SA" get secrets -n spark-operator

if (( smoke )); then
  name=hl-smoke-spark-pi
  as=(--as="$SA")
  # Cleanup as admin: it must work even when the grant under test is broken.
  cleanup() { kc -n "$ns" delete sparkapplication "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
  trap cleanup EXIT
  cleanup
  kc -n "$ns" wait --for=delete "sparkapplication/$name" --timeout=60s >/dev/null 2>&1 || true
  SPARK_VERSION="${SPARK_IMAGE#*:}"; SPARK_VERSION="${SPARK_VERSION%%@*}"
  export SPARK_VERSION
  submit() {
    # shellcheck disable=SC2016   # the literal variable names envsubst replaces
    envsubst '${KFP_NAMESPACE} ${SPARK_IMAGE} ${SPARK_VERSION}' < "$here/smoke/spark-pi.yaml.tmpl" \
      | kc "${as[@]}" create -f -
  }
  completed() {
    kc "${as[@]}" -n "$ns" wait "sparkapplication/$name" --for=jsonpath='{.status.applicationState.state}'=COMPLETED --timeout=600s
  }
  driver_log_has_pi() {
    local pod log
    pod="$(kc "${as[@]}" -n "$ns" get sparkapplication "$name" -o jsonpath='{.status.driverInfo.podName}')"
    [[ -n "$pod" ]] || return 1
    # Read whole, then searched: grep -q stopping early fails the pipe.
    log="$(kc "${as[@]}" -n "$ns" logs "$pod")"
    grep -q 'Pi is roughly' <<<"$log"
  }
  delete_as_step() { kc "${as[@]}" -n "$ns" delete sparkapplication "$name" --wait=true --timeout=120s; }

  hl_check "smoke: $runner submits spark-pi" submit
  if (( HL_LAST_OK )); then
    hl_check "smoke: spark-pi reaches COMPLETED (watched as $runner)" completed
    (( HL_LAST_OK )) || printf '      state: %s\n' "$(kc -n "$ns" get sparkapplication "$name" -o jsonpath='{.status.applicationState}' 2>/dev/null)"
    hl_check "smoke: $runner reads the driver's log (Pi is roughly ...)" driver_log_has_pi
    hl_check "smoke: $runner deletes it" delete_as_step
  fi
fi

hl_verify_done
