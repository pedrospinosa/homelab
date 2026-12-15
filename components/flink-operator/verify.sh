#!/usr/bin/env bash
#
# verify.sh — is the Flink Kubernetes Operator running, and may a step run a
# Flink job with it, no more and no less? One `ok` or `FAIL` line per
# assertion; exit 1 if any failed.
#
#   verify.sh           read-only: the four CRDs, the operator rolled out at
#                       FLINK_OPERATOR_IMAGE, the namespace's Pod Security,
#                       the caBundle cainjector wrote into both webhooks, the
#                       keystore password install.sh made, the ServiceAccount
#                       a Flink cluster runs as; the step's grants and refusals
#   verify.sh --smoke   also Flink's WordCount as a FlinkDeployment, created,
#                       watched to FINISHED and deleted AS the step's
#                       account. The grant, the operator, its webhook and the
#                       `flink` account, end to end. Labelled
#                       homelab.dagship.io/smoke=true. images/flink's smoke
#                       adds PyFlink and Kafka.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
# shellcheck source=components/flink-operator/lib.sh
source "$(dirname "$0")/lib.sh"
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
ns="$KFP_NAMESPACE"
# The host's ServiceAccount a step runs as: Kubeflow Pipelines' pipeline-runner,
# or on a profile without kfp Argo's workflow-runner (the grant names both).
if hl_installs kfp; then runner=pipeline-runner; else runner=workflow-runner; fi
SA="system:serviceaccount:${ns}:${runner}"
here="$HL_ROOT/components/flink-operator"

established() { [[ "$(kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" == True ]]; }
# Rolled out, and running: hl_rolled_out counts a Deployment scaled to zero
# as rolled out.
rolled_out() {
  hl_rolled_out flink-operator flink-kubernetes-operator 1 \
    && [[ "$(kc -n flink-operator get deploy flink-kubernetes-operator -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]
}
pinned_images() {
  local images
  images="$(kc -n flink-operator get deploy flink-kubernetes-operator -o jsonpath='{range .spec.template.spec.containers[*]}{.image}{"\n"}{end}')" || return 1
  [[ "$(sort -u <<<"$images")" == "$FLINK_OPERATOR_IMAGE" ]]
}
restricted() { [[ "$(kc get ns flink-operator -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" == restricted ]]; }
ca_injected() {
  local kind
  for kind in mutatingwebhookconfiguration validatingwebhookconfiguration; do
    kc get "$kind" flink-operator-flink-operator-webhook-configuration -o jsonpath='{.webhooks[0].clientConfig.caBundle}' \
      | base64 -d | grep -q 'BEGIN CERTIFICATE' || return 1
  done
}
password_ours() { flink_webhook_password_shape "$(flink_webhook_password)"; }
watches_runs() {
  kc -n flink-operator get configmap flink-operator-config -o jsonpath='{.data.config\.yaml}' \
    | grep -qx "kubernetes.operator.watched.namespaces: $ns"
}

for crd in flinkdeployments flinksessionjobs flinkstatesnapshots flinkbluegreendeployments; do
  hl_check "CRD $crd.flink.apache.org established" established "$crd.flink.apache.org"
done
hl_check "operator and webhook rolled out" rolled_out
hl_check "both run FLINK_OPERATOR_IMAGE (operator $FLINK_OPERATOR_VERSION)" pinned_images
hl_check "namespace flink-operator enforces the restricted Pod Security standard" restricted
hl_check "cainjector wrote the caBundle of both webhook configurations" ca_injected
hl_check "the webhook keystore's password is one install.sh made, not upstream's default" password_ours
hl_check "it watches namespace $ns, and only it" watches_runs
hl_check "ServiceAccount flink in $ns (a Flink cluster runs as it)" kc -n "$ns" get sa flink

for v in create get list watch patch delete; do
  hl_check "$runner can $v flinkdeployments in $ns" hl_can "$SA" "$v" flinkdeployments.flink.apache.org -n "$ns"
done
hl_check "$runner can read pod logs in $ns" hl_can "$SA" get pods --subresource=log -n "$ns"
# Least privilege (C7): none of these may be granted by this component.
hl_check "$runner refused: update flinkdeployments (replace)" hl_cannot "$SA" update flinkdeployments.flink.apache.org -n "$ns"
hl_check "$runner refused: write flinkdeployments/status (a faked RUNNING)" hl_cannot "$SA" patch flinkdeployments.flink.apache.org --subresource=status -n "$ns"
hl_check "$runner refused: create flinksessionjobs" hl_cannot "$SA" create flinksessionjobs.flink.apache.org -n "$ns"
hl_check "$runner refused: create flinkstatesnapshots" hl_cannot "$SA" create flinkstatesnapshots.flink.apache.org -n "$ns"
hl_check "$runner refused: create flinkbluegreendeployments" hl_cannot "$SA" create flinkbluegreendeployments.flink.apache.org -n "$ns"
hl_check "$runner refused: read secrets in flink-operator (the webhook's keys)" hl_cannot "$SA" get secrets -n flink-operator
hl_check "$runner refused: create flinkdeployments in flink-operator" hl_cannot "$SA" create flinkdeployments.flink.apache.org -n flink-operator

if (( smoke )); then
  name=hl-smoke-flink-wordcount
  as=(--as="$SA")
  # Cleanup as admin: it must work even when the grant under test is broken.
  cleanup() { kc -n "$ns" delete flinkdeployment "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
  trap cleanup EXIT
  cleanup
  kc -n "$ns" wait --for=delete "flinkdeployment/$name" --timeout=120s >/dev/null 2>&1 || true
  FLINK_API_VERSION="$(flink_api_version)"
  export FLINK_API_VERSION
  submit() {
    # shellcheck disable=SC2016   # the literal variable names envsubst replaces
    envsubst '${KFP_NAMESPACE} ${FLINK_IMAGE} ${FLINK_API_VERSION}' < "$here/smoke/wordcount.yaml.tmpl" \
      | kc "${as[@]}" create -f -
  }
  # Polled, so a FAILED job ends the wait at once. A first run pulls the
  # Flink image onto the node.
  finished() {
    local state="" i
    for (( i = 0; i < 120; i++ )); do
      state="$(kc "${as[@]}" -n "$ns" get flinkdeployment "$name" -o jsonpath='{.status.jobStatus.state}')"
      case "$state" in FINISHED) return 0 ;; FAILED) return 1 ;; esac
      sleep 5
    done
    return 1
  }
  delete_as_step() { kc "${as[@]}" -n "$ns" delete flinkdeployment "$name" --wait=true --timeout=180s; }

  hl_check "smoke: $runner creates a FlinkDeployment (WordCount)" submit
  if (( HL_LAST_OK )); then
    hl_check "smoke: its job reaches FINISHED (watched as $runner)" finished
    (( HL_LAST_OK )) || printf '      status: %s\n' "$(kc -n "$ns" get flinkdeployment "$name" -o jsonpath='{.status.jobStatus.state} {.status.lifecycleState} {.status.error}' 2>/dev/null | cut -c1-300)"
    hl_check "smoke: $runner deletes it, and the operator removes its pods" delete_as_step
  fi
fi

hl_verify_done
