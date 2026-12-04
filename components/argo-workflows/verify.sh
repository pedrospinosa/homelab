#!/usr/bin/env bash
#
# verify.sh — is Argo Workflows up, does argo-server answer the host with
# client auth, and may each ServiceAccount do what it is for and no more?
# One `ok` or `FAIL` line per assertion; exit 1 if any failed.
#
#   verify.sh           read-only: argo-server, the workflow controller and
#                       the store at their pins (the last two are Kubeflow
#                       Pipelines' own where the profile installs kfp, and
#                       this component's where it does not: the same objects
#                       either way), argo-server's flags, the artifact
#                       repository, the Secrets, RBAC both ways (C7), and from
#                       the host: argo-server refuses no token and a bad one,
#                       a workflow-submitter token lists the runs namespace
#                       and is refused another, and S3 answers and refuses
#                       anonymous requests. Minting a token (TokenRequest)
#                       stores nothing.
#   verify.sh --smoke   also submits smoke/workflow.yaml.tmpl through the REST
#                       API as workflow-submitter, waits for Succeeded through
#                       the API, and reads both steps' logs through it: an
#                       artifact written to the store and read back; then
#                       smoke/terminate.yaml.tmpl, terminated through the API.
#                       Both are deleted through the API, and again on exit if
#                       that failed. Labelled homelab.dagship.io/smoke=true.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/argo-workflows"
runs="$KFP_NAMESPACE"
bucket=mlpipeline
api="http://localhost:$ARGO_PORT"
s3="http://localhost:$S3_PORT"

available() { [[ "$(kc -n "$runs" get deploy "$1" -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]; }
image_is() { [[ "$(kc -n "$runs" get deploy "$1" -o jsonpath='{.spec.template.spec.containers[0].image}')" == "$2" ]]; }
server_args() { [[ "$(kc -n "$runs" get deploy argo-server -o jsonpath='{.spec.template.spec.containers[0].args}')" == '["server","--namespaced","--auth-mode=client","--secure=false"]' ]]; }
nodeport_is() { [[ "$(kc -n "$runs" get svc "$1" -o jsonpath='{.spec.ports[0].nodePort}')" == "$2" ]]; }
artifact_repo() {
  kc -n "$runs" get configmap workflow-controller-configmap -o jsonpath='{.data.artifactRepository}' | python3 -I -c '
import sys, yaml
s3 = yaml.safe_load(sys.stdin)["s3"]
assert s3["bucket"] == sys.argv[1] and s3["endpoint"].startswith("seaweedfs." + sys.argv[2] + "."), s3
assert s3["accessKeySecret"] == {"name": "mlpipeline-minio-artifact", "key": "accesskey"}
assert s3["secretKeySecret"] == {"name": "mlpipeline-minio-artifact", "key": "secretkey"}' "$bucket" "$runs"
}
secrets_there() { "$here/drift.sh" >/dev/null; }

sa() { printf 'system:serviceaccount:%s:%s' "$runs" "$1"; }
runner="$(sa workflow-runner)" submitter="$(sa workflow-submitter)"

# From the host, as a client would. The token reaches curl in a header file
# on a pipe, never as an argument a `ps` could show.
token() { kc -n "$runs" create token "$1" --duration=10m; }
http_code() {  # token-or-empty method url [curl args...]: print the HTTP status
  local t="$1" m="$2" u="$3"; shift 3
  if [[ -n "$t" ]]; then
    curl -sS -o /dev/null -w '%{http_code}' --max-time 10 -X "$m" -H @<(printf 'Authorization: Bearer %s\n' "$t") "$@" "$u"
  else
    curl -sS -o /dev/null -w '%{http_code}' --max-time 10 -X "$m" "$@" "$u"
  fi
}
code_is() { local want="$1"; shift; [[ "$(http_code "$@")" == "$want" ]]; }

hl_check "Deployment workflow-controller Available" available workflow-controller
hl_check "Deployment argo-server Available" available argo-server
hl_check "Deployment seaweedfs Available" available seaweedfs
hl_check "workflow-controller runs $ARGO_WORKFLOWS_VERSION" image_is workflow-controller "quay.io/argoproj/workflow-controller:$ARGO_WORKFLOWS_VERSION"
hl_check "argo-server runs $ARGO_WORKFLOWS_VERSION" image_is argo-server "quay.io/argoproj/argocli:$ARGO_WORKFLOWS_VERSION"
hl_check "seaweedfs runs SEAWEEDFS_IMAGE" image_is seaweedfs "$SEAWEEDFS_IMAGE"
hl_check "argo-server: --auth-mode=client only, plain HTTP" server_args
hl_check "NodePort argo-server-nodeport is 32746" nodeport_is argo-server-nodeport 32746
hl_check "NodePort seaweedfs-s3-nodeport is 30333" nodeport_is seaweedfs-s3-nodeport 30333
hl_check "default artifact repository: bucket $bucket in the store, with mlpipeline-minio-artifact" artifact_repo
hl_check "Secrets mlpipeline-minio-artifact and axl-object-store in $runs, with their keys" secrets_there

hl_check "workflow-runner can create workflowtaskresults in $runs" hl_can "$runner" create workflowtaskresults.argoproj.io -n "$runs"
hl_check "workflow-runner can patch workflowtaskresults in $runs" hl_can "$runner" patch workflowtaskresults.argoproj.io -n "$runs"
# Beside Kubeflow Pipelines, workflow-runner is bound to its pipeline-runner
# Role, which may do more (components/kfp/verify.sh asserts what); on its own
# it gets what Argo's executor needs and no more.
if ! hl_installs kfp; then
  hl_check "workflow-runner cannot create workflows (C7)" hl_cannot "$runner" create workflows.argoproj.io -n "$runs"
  hl_check "workflow-runner cannot get secrets (C7)" hl_cannot "$runner" get secrets -n "$runs"
fi
for v in create get list watch delete patch; do
  hl_check "workflow-submitter can $v workflows in $runs" hl_can "$submitter" "$v" workflows.argoproj.io -n "$runs"
done
hl_check "workflow-submitter can get pods/log in $runs" hl_can "$submitter" get pods --subresource=log -n "$runs"
hl_check "workflow-submitter cannot update workflows (C7)" hl_cannot "$submitter" update workflows.argoproj.io -n "$runs"
hl_check "workflow-submitter cannot deletecollection workflows (C7)" hl_cannot "$submitter" deletecollection workflows.argoproj.io -n "$runs"
hl_check "workflow-submitter cannot create pods (C7)" hl_cannot "$submitter" create pods -n "$runs"
hl_check "workflow-submitter cannot get secrets (C7)" hl_cannot "$submitter" get secrets -n "$runs"
hl_check "workflow-submitter cannot list workflows in kube-system (C7)" hl_cannot "$submitter" list workflows.argoproj.io -n kube-system
hl_check "workflow-submitter cannot create workflows in default (C7)" hl_cannot "$submitter" create workflows.argoproj.io -n default

tok=""
mint() { tok="$(token workflow-submitter)" && [[ -n "$tok" ]]; }
hl_check "a token for workflow-submitter is minted" mint
hl_check "argo-server ($api) refuses a request without a token (401, C7)" code_is 401 "" GET "$api/api/v1/workflows/$runs"
hl_check "argo-server refuses a forged token (401, C7)" code_is 401 "not-a-token" GET "$api/api/v1/workflows/$runs"
if [[ -n "$tok" ]]; then
  hl_check "argo-server lists $runs's Workflows with workflow-submitter's token (200)" code_is 200 "$tok" GET "$api/api/v1/workflows/$runs"
  hl_check "argo-server refuses that token another namespace (403, C7)" code_is 403 "$tok" GET "$api/api/v1/workflows/default"
fi
hl_check "S3 ($s3) answers" code_is 200 "" GET "$s3/status"
hl_check "S3 refuses an anonymous listing of $bucket (403, C7)" code_is 403 "" GET "$s3/$bucket/"

if (( smoke )) && [[ -n "$tok" ]]; then
  RUN="$(date -u +%Y%m%d%H%M%S)-$RANDOM"
  wf="hl-smoke-argo-$RUN" stop="hl-smoke-argo-stop-$RUN"
  export RUN KFP_NAMESPACE ARGO_SMOKE_IMAGE
  # The Workflows, if the API's DELETE did not get to them, and the artifacts
  # the first left in the store (the key format is Kubeflow Pipelines':
  # private-artifacts/<namespace>/<workflow>/...).
  cleanup() {
    kc -n "$runs" delete workflow "$wf" "$stop" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    printf 'fs.rm -r /buckets/%s/private-artifacts/%s/%s\n' "$bucket" "$runs" "$wf" \
      | kc -n "$runs" exec -i deploy/seaweedfs -c seaweedfs -- weed shell >/dev/null 2>&1 || true
  }
  trap cleanup EXIT
  api_call() {  # method path [curl args...]: the body, failing on an HTTP error
    local m="$1" p="$2"; shift 2
    curl -fsS --max-time 30 -X "$m" -H @<(printf 'Authorization: Bearer %s\n' "$tok") "$@" "$api$p"
  }
  submit() {  # template file
    # shellcheck disable=SC2016   # the literal variable names envsubst replaces
    envsubst '${KFP_NAMESPACE} ${ARGO_SMOKE_IMAGE} ${RUN}' < "$here/smoke/$1" \
      | python3 -I -c 'import json, sys, yaml; print(json.dumps({"workflow": yaml.safe_load(sys.stdin)}))' \
      | api_call POST "/api/v1/workflows/$runs" -H 'Content-Type: application/json' --data-binary @- >/dev/null
  }
  # Polled through the API, so another final phase ends the wait at once.
  phase_is() {  # name phase
    local phase="" i
    for (( i = 0; i < 100; i++ )); do
      phase="$(api_call GET "/api/v1/workflows/$runs/$1" | jq -r '.status.phase // ""')" || return 1
      [[ "$phase" == "$2" ]] && return 0
      case "$phase" in Succeeded|Failed|Error) return 1 ;; esac
      sleep 3
    done
    return 1
  }
  succeeded() { phase_is "$wf" Succeeded; }
  terminate() {
    phase_is "$stop" Running || return 1
    api_call PUT "/api/v1/workflows/$runs/$stop/terminate" -H 'Content-Type: application/json' \
      --data-binary "{\"name\": \"$stop\", \"namespace\": \"$runs\"}" >/dev/null
  }
  terminated() {
    phase_is "$stop" Failed \
      && [[ "$(api_call GET "/api/v1/workflows/$runs/$stop" | jq -r '.status.message // ""')" == "Stopped with strategy 'Terminate'" ]]
  }
  # DELETE answers 200, then a GET is 404 once the object is gone.
  deleted() {  # name
    local i
    api_call DELETE "/api/v1/workflows/$runs/$1" >/dev/null || return 1
    for (( i = 0; i < 20; i++ )); do
      [[ "$(http_code "$tok" GET "$api/api/v1/workflows/$runs/$1")" == 404 ]] && return 0
      sleep 1
    done
    return 1
  }
  # The log is read whole before it is searched; see images/spark/verify.sh.
  logs=""
  read_logs() {
    logs="$(api_call GET "/api/v1/workflows/$runs/$wf/log?logOptions.container=main")" || return 1
    grep -q 'HL-SMOKE OK: produced' <<<"$logs" && grep -q "HL-SMOKE OK: read back hl-smoke $RUN" <<<"$logs"
  }
  report() { { jq -r '.result.content // empty' <<<"$logs" 2>/dev/null | grep 'HL-SMOKE' | sed 's/^/      /'; } || true; }

  hl_check "smoke: POST /api/v1/workflows/$runs as workflow-submitter" submit workflow.yaml.tmpl
  if (( HL_LAST_OK )); then
    hl_check "smoke: $wf Succeeded (GET through argo-server): an artifact written to the store and read back" succeeded
    hl_check "smoke: both steps' logs read through argo-server" read_logs
    report
    hl_check "smoke: DELETE $wf through argo-server" deleted "$wf"
  fi
  hl_check "smoke: POST $stop, a step that sleeps" submit terminate.yaml.tmpl
  if (( HL_LAST_OK )); then
    hl_check "smoke: PUT .../$stop/terminate once it is Running" terminate
    hl_check "smoke: $stop Failed, \"Stopped with strategy 'Terminate'\"" terminated
    hl_check "smoke: DELETE $stop through argo-server" deleted "$stop"
  fi
fi

hl_verify_done
