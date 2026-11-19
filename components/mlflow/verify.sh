#!/usr/bin/env bash
#
# verify.sh — is MLflow up as the platform's tracking server and registry,
# storing in SQLite and proxying artifacts to s3://mlpipeline/mlflow, and does
# it answer to the names clients use and to no other? One `ok` or `FAIL` line
# per assertion; exit 1 if any failed.
#
#   verify.sh           read-only: the Deployment, its image, the PVC, the
#                       Secret, the Services, the server from the host (health,
#                       version, the Host allow-list both ways), boto3 and S3
#                       from inside the server (spec P3-4 check c), and what
#                       pipeline-runner must not do here (C7).
#   verify.sh --smoke   also spec P3-4's checks a, b and d, then removes what
#                       they made (smoke/client.py):
#                         a  from the host, a run, an artifact and a registered
#                            model, written, the server restarted, read back
#                         b  an input dataset with an s3:// source reads back
#                         d  a pod in the KFP namespace does the same through
#                            the Service name
#                       It RESTARTS the server, so MLflow is down for the
#                       length of a rollout (Recreate). Its objects are named
#                       hl-smoke-*, and the pod and ConfigMap carry
#                       homelab.dagship.io/smoke=true.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/mlflow"
image="$("$HL_ROOT/images/mlflow/build.sh" --print-image)"
port="$PORT_30888"
SA="system:serviceaccount:${KFP_NAMESPACE}:pipeline-runner"

available() { [[ "$(kc -n mlflow get deploy mlflow -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]; }
runs_image() { [[ "$(kc -n mlflow get deploy mlflow -o jsonpath='{.spec.template.spec.containers[0].image}')" == "$image" ]]; }
recreate() { [[ "$(kc -n mlflow get deploy mlflow -o jsonpath='{.spec.strategy.type}')" == Recreate ]]; }
pvc_bound() { [[ "$(kc -n mlflow get pvc mlflow-db -o jsonpath='{.status.phase}')" == Bound ]]; }
endpoint_ready() {
  [[ "$(kc -n mlflow get endpointslices -l kubernetes.io/service-name=mlflow \
    -o jsonpath='{.items[*].endpoints[?(@.conditions.ready==true)].addresses[0]}')" =~ [0-9] ]]
}
nodeport() { [[ "$(kc -n mlflow get svc mlflow-nodeport -o jsonpath='{.spec.ports[0].nodePort}')" == 30888 ]]; }
# HTTP status of a GET through the host port, with the Host header given.
status() { curl -s -o /dev/null -m 10 -w '%{http_code}' -H "Host: $1" "http://127.0.0.1:${port}$2"; }
api='/api/2.0/mlflow/experiments/search?max_results=1'
host_ok() { [[ "$(status "$1" "$api")" == 200 ]]; }
host_refused() { [[ "$(status "$1" "$api")" == 403 ]]; }
# A state-changing request as the browser UI sends it: same-origin, with an
# Origin header. MLflow 3 refuses it unless the Origin is listed.
post_status() {
  curl -s -o /dev/null -m 10 -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
    -H "Origin: $1" -d '{"max_results":1}' "http://127.0.0.1:${port}/ajax-api/2.0/mlflow/experiments/search"
}
origin_ok() { [[ "$(post_status "$1")" == 200 ]]; }
origin_refused() { [[ "$(post_status "$1")" == 403 ]]; }
healthy() { [[ "$(curl -s -m 10 "http://127.0.0.1:${port}/health")" == OK ]]; }
version() { [[ "$(curl -s -m 10 "http://127.0.0.1:${port}/version")" == "$MLFLOW_SKINNY_VERSION" ]]; }
sql_store() {
  local info
  info="$(curl -s -m 10 "http://127.0.0.1:${port}/api/3.0/mlflow/server-info")" || return 1
  [[ "$(jq -r .store_type <<<"$info")" == SqlStore ]]
}
in_server() { kc -n mlflow exec deploy/mlflow -c mlflow -- "$@"; }
boto3_imports() { in_server python -c 'import boto3'; }
# MLflow's job runner is off: its huey consumers took 1.4 GB at idle and got
# the server OOM-killed (README). Asked of the processes, not of the setting,
# so a renamed variable in a later MLflow shows here.
no_job_runner() {
  in_server python -c '
import glob, os, sys
me = f"/proc/{os.getpid()}/cmdline"
cmds = [open(f, "rb").read() for f in glob.glob("/proc/[0-9]*/cmdline") if f != me]
sys.exit(1 if any(b"huey" in c or b"_job_runner" in c for c in cmds) else 0)'
}
# The server's own credentials and endpoint reach the bucket (read-only).
reaches_s3() {
  in_server python -c '
import boto3, os
from botocore.config import Config
boto3.client("s3", endpoint_url=os.environ["MLFLOW_S3_ENDPOINT_URL"],
             config=Config(s3={"addressing_style": "path"})).head_bucket(Bucket="mlpipeline")'
}

hl_check "Deployment mlflow Available" available
hl_check "it runs $image" runs_image
hl_check "strategy Recreate (one SQLite file, one writer)" recreate
hl_check "PVC mlflow-db Bound" pvc_bound
hl_check "Secret mlflow-s3 holds KFP's S3 credentials (drift.sh)" "$here/drift.sh"
hl_check "Service mlflow has a ready endpoint" endpoint_ready
hl_check "NodePort mlflow-nodeport is 30888 (host port $port)" nodeport
hl_check "from the host: /health answers OK" healthy
hl_check "from the host: /version is $MLFLOW_SKINNY_VERSION" version
hl_check "the backend is the SQL store (SQLite on the PVC)" sql_store
for h in "$LAN_HOST_NAME:$port" "$LAN_HOST_NAME.local:$port" "127.0.0.1:$port" mlflow.mlflow.svc.cluster.local:5000; do
  hl_check "the API accepts Host $h" host_ok "$h"
done
hl_check "the API refuses any other Host (evil.example:$port gets 403)" host_refused "evil.example:$port"
hl_check "the UI's own POSTs pass (Origin http://$LAN_HOST_NAME:$port)" origin_ok "http://$LAN_HOST_NAME:$port"
hl_check "a POST from any other Origin is refused (http://evil.example gets 403)" origin_refused http://evil.example
hl_check "MLflow's job runner is not running (no huey processes)" no_job_runner
hl_check "boto3 imports in the running server (P3-4 check c)" boto3_imports
hl_check "the server reaches s3://mlpipeline with its credentials" reaches_s3
# C7: the S3 write credentials stay in the server's namespace.
# hl_cannot, not `hl_refused hl_can`: an API error is not a refusal.
hl_check "pipeline-runner refused: read secrets in mlflow" hl_cannot "$SA" get secrets -n mlflow
hl_check "pipeline-runner refused: exec into pods in mlflow" hl_cannot "$SA" create pods --subresource=exec -n mlflow
hl_check "pipeline-runner refused: create pods in mlflow" hl_cannot "$SA" create pods -n mlflow

if (( smoke )); then
  TAG="$(date -u +%Y%m%d%H%M%S)-$RANDOM"
  export TAG MLFLOW_IMAGE="$image"
  # A client on the host, as the lineage check would be: the documented
  # address, and presigned transfers off, since MLflow's presigned URLs name
  # seaweedfs's in-cluster address (see the README).
  host_client() {
    docker run --rm -i --pull always --network host \
      -e MLFLOW_TRACKING_URI="http://${LAN_HOST_NAME}:${port}" \
      -e MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD=false -e MLFLOW_ENABLE_PROXY_MULTIPART_UPLOAD=false \
      -e GIT_PYTHON_REFRESH=quiet -e HOME=/tmp \
      "$image" python - "$@" < "$here/smoke/client.py"
  }
  # Soft-delete every hl-smoke-* experiment and model (client.py sweep), then
  # purge exactly those, their runs and their artifacts in S3, inside the
  # server (smoke/purge.py: never `mlflow gc` alone, which would also purge
  # what users soft-deleted).
  sweep() {
    local out
    out="$(host_client sweep 2>&1)" && grep -q '^HL-SMOKE SWEPT' <<<"$out" || return 1
    out="$(kc -n mlflow exec -i deploy/mlflow -c mlflow -- python - < "$here/smoke/purge.py" 2>&1)" || return 1
    grep -q '^HL-SMOKE PURGED' <<<"$out"
  }
  # On exit, whatever happened: the pod and ConfigMap, and once the smoke has
  # begun writing, everything named hl-smoke-* in MLflow (best effort; the
  # next smoke sweeps first anyway).
  swept=0 writing=0
  cleanup() {
    kc -n "$KFP_NAMESPACE" delete pod hl-smoke-mlflow-client --ignore-not-found --wait=false >/dev/null 2>&1 || true
    kc -n "$KFP_NAMESPACE" delete configmap hl-smoke-mlflow-client --ignore-not-found >/dev/null 2>&1 || true
    if (( writing && ! swept )); then sweep >/dev/null 2>&1 || true; fi
  }
  trap cleanup EXIT
  cleanup
  kc -n "$KFP_NAMESPACE" wait --for=delete pod/hl-smoke-mlflow-client --timeout=60s >/dev/null 2>&1 || true

  # hl_check silences a check's output, so the checks below leave what is
  # worth printing in `detail` (they run in this shell, so it survives) and
  # show() prints it after the ok or FAIL line.
  run_id="" detail=""
  # A failed presigned transfer's error carries the URL, and with it the
  # access key id in X-Amz-Credential: never printed.
  show() {
    local line
    [[ -n "$detail" ]] && while IFS= read -r line; do
      printf '      %s\n' "$(sed -E 's/(X-Amz-[A-Za-z]+=)[^&[:space:]]*/\1<redacted>/g' <<<"$line")"
    done <<<"$detail"
    detail=""
  }
  write() {
    local out rc=0
    writing=1
    out="$(host_client write "$TAG" 2>&1)" || rc=$?
    run_id="$(sed -n 's/^HL-SMOKE RUN //p' <<<"$out")"
    (( rc == 0 )) && [[ -n "$run_id" ]] && return 0
    detail="$(grep -E 'Error|Exception|SmokeFailed' <<<"$out" | tail -3)"
    return 1
  }
  restart() {
    kc -n mlflow rollout restart deploy/mlflow >/dev/null && kc -n mlflow rollout status deploy/mlflow --timeout=600s >/dev/null
  }
  read_back() {
    local out
    out="$(host_client read "$TAG" "$run_id" 2>&1)" || true
    detail="$(grep -E '^HL-SMOKE OK|SmokeFailed|Error' <<<"$out" | tail -3)"
    grep -q '^HL-SMOKE OK:' <<<"$out"
  }
  # The artifact's bytes are in the bucket, under the prefix the server was
  # given, not only reachable through it.
  # -i: the script reaches python on stdin; without it python reads nothing
  # and exits 0, a pass with nothing checked.
  artifact_in_s3() {
    kc -n mlflow exec -i deploy/mlflow -c mlflow -- python - "$run_id" <<'PY'
import boto3, os, sys
from botocore.config import Config
s3 = boto3.client("s3", endpoint_url=os.environ["MLFLOW_S3_ENDPOINT_URL"], config=Config(s3={"addressing_style": "path"}))
keys = [o["Key"] for p in s3.get_paginator("list_objects_v2").paginate(Bucket="mlpipeline", Prefix="mlflow/") for o in p.get("Contents", [])]
want = f"/{sys.argv[1]}/artifacts/hl/hello.txt"
# 0 found, 3 not found; anything else (no pod, no S3) is neither.
sys.exit(0 if any(k.startswith("mlflow/") and k.endswith(want) for k in keys) else 3)
PY
  }
  artifact_gone() { local rc=0; artifact_in_s3 || rc=$?; (( rc == 3 )); }
  pod_run() {
    writing=1
    # Labelled as it is created, never without the smoke label.
    kc -n "$KFP_NAMESPACE" create configmap hl-smoke-mlflow-client --from-file=client.py="$here/smoke/client.py" \
      --dry-run=client -o json | jq '.metadata.labels["homelab.dagship.io/smoke"] = "true"' | kc create -f - >/dev/null || return 1
    # shellcheck disable=SC2016   # the literal variable names envsubst replaces
    envsubst '${KFP_NAMESPACE} ${MLFLOW_IMAGE} ${TAG}' < "$here/smoke/pod.yaml.tmpl" | kc create -f - >/dev/null || return 1
    local phase="" i log
    for (( i = 0; i < 100; i++ )); do
      phase="$(kc -n "$KFP_NAMESPACE" get pod hl-smoke-mlflow-client -o jsonpath='{.status.phase}')"
      [[ "$phase" == Succeeded || "$phase" == Failed ]] && break
      sleep 3
    done
    log="$(kc -n "$KFP_NAMESPACE" logs hl-smoke-mlflow-client 2>/dev/null)" || true
    detail="$(grep -E '^HL-SMOKE OK|SmokeFailed|Error' <<<"$log" | tail -3)" || true
    [[ "$phase" == Succeeded ]] && grep -q '^HL-SMOKE OK:' <<<"$log"
  }

  hl_check "smoke: leftovers of earlier smoke runs removed" sweep
  hl_check "smoke: from the host, a run, an artifact, an s3:// dataset and a model version written" write
  show
  if (( HL_LAST_OK )); then
    hl_check "smoke: the artifact is in s3://mlpipeline/mlflow/" artifact_in_s3
    hl_check "smoke: the server restarts (rollout of the Deployment)" restart
    hl_check "smoke: after the restart, the host reads all of it back (P3-4 checks a, b)" read_back
    show
  fi
  hl_check "smoke: a pod in $KFP_NAMESPACE does the same through the Service name (P3-4 check d)" pod_run
  show
  hl_check "smoke: its experiments, runs and models deleted and purged (smoke/purge.py)" sweep
  (( HL_LAST_OK )) && swept=1
  if [[ -n "$run_id" ]]; then
    hl_check "smoke: the host run's artifact is gone from S3" artifact_gone
  fi
fi

hl_verify_done
