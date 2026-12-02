#!/usr/bin/env bash
#
# verify.sh — is KFP standalone up and reachable the way dagship uses it?
# One `ok` or `FAIL` line per assertion; exit 1 if any failed.
#
#   verify.sh            read-only
#   verify.sh --smoke    also runs an Argo Workflow as workflow-runner that
#                        writes, reads and deletes an object through the
#                        object-store alias with axl-object-store's
#                        credentials. Labelled homelab.dagship.io/smoke=true
#                        and deleted on exit.
#
# Includes refusals (C7): workflow-runner's grants are namespaced, so what it
# must not do outside `kubeflow` is asserted too.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
smoke=0
[[ "${1:-}" == --smoke* ]] && smoke=1
ns="$KFP_NAMESPACE"
SA="system:serviceaccount:${ns}:workflow-runner"

# Every deployment rolled out, as `kubectl rollout status` judges it: as many
# pods as it asks for, all of them updated to its current spec (which the
# controller has seen) and available. On an upgrade an old pod stays
# Available while the new one cannot start; then there are more pods than
# replicas, and Available, or even "updated", alone would pass (seen on test:
# 2 pods, 1 updated and stuck pulling, 1 old and available).
all_available() {
  local bad
  bad="$(kc -n "$ns" get deploy -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.replicas}{" "}{.status.replicas}{" "}{.status.updatedReplicas}{" "}{.status.availableReplicas}{" "}{.metadata.generation}{" "}{.status.observedGeneration}{"\n"}{end}' \
    | awk '$2 != $3 || $2 != $4 || $2 != $5 || $6 != $7 { print $1 }')"
  [[ -z "$bad" ]] || { printf 'not rolled out: %s\n' "$bad" >&2; return 1; }
}
# The UI server reports its own version and the API server's.
runs_pinned_version() {
  local h
  h="$(curl -fsS --max-time 5 "http://localhost:${KFP_UI_PORT}/apis/v2beta1/healthz")" || return 1
  [[ "$(jq -r '[.frontendTagName, .apiServerTagName, (.apiServerReady|tostring)] | join(" ")' <<<"$h")" == "$KFP_VERSION $KFP_VERSION true" ]]
}
http_ok() { curl -fsS --max-time 5 -o /dev/null "$1"; }
nodeport_is() { [[ "$(kc -n "$ns" get svc "$1" -o jsonpath='{.spec.ports[0].nodePort}')" == "$2" ]]; }
secret_has_keys() {
  local keys
  keys="$(kc -n "$ns" get secret axl-object-store -o jsonpath='{.data}' | jq -r 'keys | sort | join(" ")')"
  [[ "$keys" == "AWS_ACCESS_KEY_ID AWS_ENDPOINT_URL AWS_REGION AWS_SECRET_ACCESS_KEY S3_BUCKET" ]]
}

hl_check "every deployment in $ns Available" all_available
hl_check "KFP UI server healthz on host port $KFP_UI_PORT" http_ok "http://localhost:${KFP_UI_PORT}/apis/v2beta1/healthz"
hl_check "the UI and API servers both run KFP $KFP_VERSION" runs_pinned_version
hl_check "seaweedfs S3 on host port $S3_PORT" http_ok "http://localhost:${S3_PORT}/status"
hl_check "NodePort ml-pipeline-ui-nodeport is 30080" nodeport_is ml-pipeline-ui-nodeport 30080
hl_check "NodePort seaweedfs-s3-nodeport is 30333" nodeport_is seaweedfs-s3-nodeport 30333
hl_check "Service object-store aliases seaweedfs" \
  test "$(kc -n "$ns" get svc object-store -o jsonpath='{.spec.externalName}')" = "seaweedfs.${ns}.svc.cluster.local"
hl_check "Secret axl-object-store has its five keys" secret_has_keys
hl_check "Secret ml-pipeline-ui-tensorboard-proxy has the UI's signing key" \
  test -n "$(kc -n "$ns" get secret ml-pipeline-ui-tensorboard-proxy -o jsonpath='{.data.signing-secret}' 2>/dev/null || true)"
# A step's retries are its own: no default retryStrategy for every template
# (kustomize/namespaced, the workflowDefaults patch).
no_template_defaults() {
  local d
  d="$(kc -n "$ns" get configmap workflow-controller-configmap -o jsonpath='{.data.workflowDefaults}')" || return 1
  [[ -n "$d" && "$d" != *templateDefaults* && "$d" != *retryStrategy* ]]
}
hl_check "the workflow controller gives templates no default retryStrategy" no_template_defaults

# What a step pod's executor needs, per KFP's pipeline-runner Role, which
# workflow-runner is bound to. The API server creates workflows; steps don't.
hl_check "workflow-runner can patch workflows in $ns" hl_can "$SA" patch workflows.argoproj.io -n "$ns"
hl_check "workflow-runner can get secrets in $ns" hl_can "$SA" get secrets -n "$ns"
hl_check "workflow-runner can create workflowtaskresults in $ns" hl_can "$SA" create workflowtaskresults.argoproj.io -n "$ns"
# Refused: nothing outside its namespace, nothing cluster-wide.
hl_check "workflow-runner refused: create pods in default" hl_refused hl_can "$SA" create pods -n default
hl_check "workflow-runner refused: get secrets in kube-system" hl_refused hl_can "$SA" get secrets -n kube-system
hl_check "workflow-runner refused: create clusterrolebindings" hl_refused hl_can "$SA" create clusterrolebindings.rbac.authorization.k8s.io
hl_check "workflow-runner refused: delete namespaces" hl_refused hl_can "$SA" delete namespaces

if (( smoke )); then
  name="hl-smoke-kfp-$(date +%s)"
  cleanup() { kc -n "$ns" delete workflow "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
  trap cleanup EXIT
  # Any image with an S3 client will do: this proves the ServiceAccount, the
  # Secret and the store, not a runner. SMOKE_KUBECTL_IMAGE carries the AWS
  # CLI. Every \$ below is the pod's shell's; $name and $SMOKE_KUBECTL_IMAGE
  # are filled in here.
  kc -n "$ns" create -f - >/dev/null <<WF
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata:
  name: $name
  labels:
    ${HL_SMOKE_LABEL}: "true"
spec:
  entrypoint: roundtrip
  serviceAccountName: workflow-runner
  ttlStrategy:
    secondsAfterCompletion: 600
  templates:
  - name: roundtrip
    container:
      image: $SMOKE_KUBECTL_IMAGE
      envFrom:
      - secretRef:
          name: axl-object-store
      command: [sh, -c]
      args:
      - |
        set -eu
        aws configure set default.s3.addressing_style path
        s3() { aws --endpoint-url "\$AWS_ENDPOINT_URL" --region "\$AWS_REGION" s3 "\$@"; }
        key="s3://\$S3_BUCKET/hl-smoke/$name"
        printf ok | s3 cp - "\$key"
        [ "\$(s3 cp "\$key" -)" = ok ]
        s3 rm "\$key"
        echo "roundtrip ok"
WF
  hl_check "smoke: Argo Workflow as workflow-runner round-trips an object" \
    kc -n "$ns" wait "workflow/$name" --for=jsonpath='{.status.phase}'=Succeeded --timeout=300s
  # The wait only says it timed out: say what the Workflow and its pod did.
  if (( ! HL_LAST_OK )); then
    {
      echo "workflow: $(kc -n "$ns" get workflow "$name" -o jsonpath='{.status.phase} {.status.message}' 2>&1)"
      kc -n "$ns" get pods -l "workflows.argoproj.io/workflow=$name" -o wide 2>&1
      kc -n "$ns" get events --sort-by=.lastTimestamp 2>&1 | grep -F "$name" | tail -n 15
      kc -n "$ns" logs -l "workflows.argoproj.io/workflow=$name" --all-containers --tail=30 2>&1
    } | sed 's/^/      /' || true
  fi
fi

hl_verify_done
