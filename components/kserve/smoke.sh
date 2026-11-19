#!/usr/bin/env bash
#
# smoke.sh — P5-4, run by verify.sh --smoke: a model registered through
# MLflow, served by KServe in the namespace that made it, through the gateway.
#
# Two throwaway Profiles, A and B, each owned by a service account whose
# token stands for a person's login. In A, a pod as A's default-editor
# trains a model and logs and registers it through MLflow (the gateway's
# in-cluster address, the pod's own token), serialized with cloudpickle and
# KSERVE_MLSERVER_SKLEARN_VERSION, as KServe's MLflow runtime needs
# (README). An InferenceService in A, run as kserve-models (A's model
# reader, D18), serves it from s3://; then:
#   - through the gateway, A's owner's token gets the expected prediction,
#     no token is refused, and B's owner is refused (A's namespace policy);
#   - the service scales to zero and back, and the cold start is timed;
#   - B's reader is refused A's model in the store (its own prefix answers);
# Everything made is deleted when it ends, success or not.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/kserve/lib.sh
source "$(dirname "$0")/lib.sh"
# shellcheck source=components/kfp-multi-user/lib.sh
source "$HL_ROOT/components/kfp-multi-user/lib.sh"
hl_load_profile
hl_require jq openssl python3 curl

A=hl-smoke-ks-a B=hl-smoke-ks-b
MODEL="hl-smoke-linear"
REG="hl-smoke-linear-$(date +%s)"
GW="http://127.0.0.1:${GATEWAY_HTTP_PORT}"
HOST="$MODEL.$A.$SERVING_DOMAIN"
IMG="$("$HL_ROOT/images/mlflow-kubeflow/build.sh" --print-image)"
tmp=""
cleanup() {
  # HL_SMOKE_KEEP=1 leaves what the smoke made, to look at (then run it again
  # without, which cleans up first).
  if [[ "${HL_SMOKE_KEEP:-0}" == 1 && -n "$tmp" ]]; then info "kserve smoke: kept $A, $B and their objects"; return 0; fi
  kc -n "$A" delete inferenceservices.serving.kserve.io --all --wait=true --timeout=300s >/dev/null 2>&1 || true
  kc delete profiles.kubeflow.org "$A" "$B" --ignore-not-found --wait=true --timeout=300s >/dev/null 2>&1 || true
  kc -n default delete sa "$A-owner" "$B-owner" --ignore-not-found >/dev/null 2>&1 || true
  kfp_store_forget "$A" "$B"
  kserve_models_user_delete "$A" >/dev/null 2>&1 || true
  kserve_models_user_delete "$B" >/dev/null 2>&1 || true
  if [[ -n "$tmp" ]]; then rm -rf "$tmp"; fi
}
trap cleanup EXIT
cleanup
tmp="$(mktemp -d)"; chmod 700 "$tmp"

profiles() {
  local n i
  for n in "$A" "$B"; do
    kc -n default create sa "$n-owner" >/dev/null || return 1
    printf 'apiVersion: kubeflow.org/v1\nkind: Profile\nmetadata:\n  name: %s\n  labels: {%s: "true"}\nspec:\n  owner: {kind: User, name: "system:serviceaccount:default:%s-owner"}\n' \
      "$n" "$HL_SMOKE_LABEL" "$n" | kc apply -f - >/dev/null || return 1
  done
  for n in "$A" "$B"; do
    for (( i = 0; i < 60; i++ )); do kc -n "$n" get sa default-editor >/dev/null 2>&1 && break; sleep 2; done
    kc -n "$n" get sa default-editor >/dev/null 2>&1 || { echo "no namespace $n with its default-editor"; return 1; }
    ( umask 077; kc -n default create token "$n-owner" --duration=60m > "$tmp/token.$n" ) || return 1
    ( umask 077; printf 'Authorization: Bearer %s\n' "$(cat "$tmp/token.$n")" > "$tmp/h.$n" )
    # The namespace's default-editor, as a pipeline step there calls a model.
    ( umask 077; printf 'Authorization: Bearer %s\n' "$(kc -n "$n" create token default-editor --duration=60m)" > "$tmp/e.$n" )
    # B's token, claiming to be A's owner: the gateway must not believe it.
    ( umask 077; { cat "$tmp/h.$n"; printf 'kubeflow-userid: system:serviceaccount:default:%s-owner\n' "$A"; } > "$tmp/forged.$n" )
  done
  kserve_models_reader "$A" "" && kserve_models_reader "$B" ""
}
hl_check "smoke: two Profiles, A and B, each with its model reader (D18)" profiles
(( HL_LAST_OK )) || exit 1

# run_pod NAMESPACE NAME SCRIPT SA [ENV_SECRET]: a pod of our MLflow image runs
# the python SCRIPT; its log lands in $tmp/NAME.log.
run_pod() {
  local ns="$1" name="$2" script="$3" sa="$4" secret="${5:-}" i ph=""
  kc -n "$ns" delete pod "$name" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  HL_NAME="$name" HL_SCRIPT="$script" HL_SA="$sa" HL_IMAGE="$IMG" HL_SECRET="$secret" HL_LABEL="$HL_SMOKE_LABEL" \
  HL_SKLEARN="$KSERVE_MLSERVER_SKLEARN_VERSION" python3 -I -c '
import json, os
c = {"name": "main", "image": os.environ["HL_IMAGE"], "command": ["python", "-c", os.environ["HL_SCRIPT"]],
     "env": [{"name": "HOME", "value": "/tmp"}, {"name": "HL_SKLEARN", "value": os.environ["HL_SKLEARN"]}],
     "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}}
if os.environ["HL_SECRET"]:
    c["envFrom"] = [{"secretRef": {"name": os.environ["HL_SECRET"]}}]
spec = {"restartPolicy": "Never", "activeDeadlineSeconds": 900, "serviceAccountName": os.environ["HL_SA"],
        "securityContext": {"runAsNonRoot": True, "runAsUser": 1000, "seccompProfile": {"type": "RuntimeDefault"}},
        "containers": [c]}
print(json.dumps({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": os.environ["HL_NAME"], "labels": {os.environ["HL_LABEL"]: "true"}}, "spec": spec}))' \
    | kc -n "$ns" create -f - >/dev/null || return 1
  for (( i = 0; i < 450; i++ )); do
    ph="$(kc -n "$ns" get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [[ "$ph" == Succeeded || "$ph" == Failed ]] && break
    sleep 2
  done
  kc -n "$ns" logs "$name" -c main > "$tmp/$name.log" 2>/dev/null || true
  [[ "$ph" == Succeeded ]] || { echo "pod $name: phase ${ph:-none}: $(tail -3 "$tmp/$name.log")"; return 1; }
}

# 1. Train, log and register through MLflow, as A's default-editor.
train_py='import os, subprocess, sys
subprocess.run([sys.executable, "-m", "pip", "install", "-q", "--target", "/tmp/py", "scikit-learn==" + os.environ["HL_SKLEARN"]], check=True)
sys.path.insert(0, "/tmp/py")
import mlflow, mlflow.sklearn
from sklearn.linear_model import LinearRegression
os.environ["MLFLOW_TRACKING_TOKEN"] = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
mlflow.set_tracking_uri("http://istio-ingressgateway.istio-system/mlflow")
mlflow.set_workspace("'"$A"'")
mlflow.set_experiment("'"$REG"'")
m = LinearRegression().fit([[0.0], [1.0], [2.0]], [1.0, 3.0, 5.0])
with mlflow.start_run():
    info = mlflow.sklearn.log_model(m, name="model", serialization_format="cloudpickle", registered_model_name="'"$REG"'")
print("SOURCE=" + mlflow.get_logged_model(info.model_id).artifact_location)
'
trained() {
  local src uri
  run_pod "$A" hl-smoke-train "$train_py" default-editor || return 1
  src="$(sed -n 's/^SOURCE=//p' "$tmp/hl-smoke-train.log")"
  # MLflow proxies artifacts: mlflow-artifacts:/X is s3://mlpipeline/mlflow-multi-user/X
  # (components/mlflow-multi-user's artifacts destination), which KServe reads.
  case "$src" in
    mlflow-artifacts:/*) uri="s3://mlpipeline/mlflow-multi-user/${src#mlflow-artifacts:/}" ;;
    s3://mlpipeline/mlflow-multi-user/*) uri="$src" ;;
    *) echo "the logged model is at '$src'"; tail -3 "$tmp/hl-smoke-train.log"; return 1 ;;
  esac
  uri="${uri%/}"
  [[ "$uri" == "s3://$(kserve_models_prefix "$A")/"* ]] || { echo "the model is at $uri, not under A's MLflow artifacts"; return 1; }
  echo "$uri" > "$tmp/uri"
}
hl_check "smoke: in A, as its default-editor, a model trained, logged and registered through MLflow, kept under A's MLflow artifacts" trained
(( HL_LAST_OK )) || exit 1
uri="$(cat "$tmp/uri")"

# 2. Serve it in A, as A's default-editor, read as kserve-models.
served() {
  kc -n "$A" --as="system:serviceaccount:$A:default-editor" create -f - >/dev/null <<YAML || return 1
apiVersion: serving.kserve.io/v1beta1
kind: InferenceService
metadata:
  name: $MODEL
  labels: {$HL_SMOKE_LABEL: "true"}
spec:
  predictor:
    # KServe keeps one replica unless asked for none: 0 lets it scale to zero.
    minReplicas: 0
    serviceAccountName: $KSERVE_MODELS_SA
    model:
      modelFormat: {name: mlflow}
      protocolVersion: v2
      storageUri: $uri
      resources:
        requests: {cpu: 100m, memory: 1Gi}
        limits: {cpu: "1", memory: 2Gi}
YAML
  kc -n "$A" wait --for=condition=Ready "inferenceservices.serving.kserve.io/$MODEL" --timeout=1200s >/dev/null 2>&1 \
    || { kc -n "$A" get inferenceservices.serving.kserve.io "$MODEL" -o jsonpath='{.status.conditions}' | head -c 600; return 1; }
  [[ "$(kc -n "$A" get inferenceservices.serving.kserve.io "$MODEL" -o jsonpath='{.status.url}')" == "http://$HOST" ]] \
    || { echo "url $(kc -n "$A" get inferenceservices.serving.kserve.io "$MODEL" -o jsonpath='{.status.url}')"; return 1; }
}
hl_check "smoke: an InferenceService in A serves it from s3:// (MLflow format, read as kserve-models), at $HOST" served
(( HL_LAST_OK )) || exit 1

# The model has no signature, so MLServer is told the input is a NumPy array.
body='{"parameters":{"content_type":"np"},"inputs":[{"name":"x","shape":[1,1],"datatype":"FP64","data":[3.0]}]}'
predict() {  # predict HEADER-FILE-OR-EMPTY: prints "<code> <first output value>"
  local h=() code
  [[ -n "$1" ]] && h=(-H @"$1")
  code="$(curl -s --noproxy '*' -o "$tmp/out" -w '%{http_code}' --max-time 300 "${h[@]}" -H "Host: $HOST" \
    -H 'Content-Type: application/json' -d "$body" "$GW/v2/models/$MODEL/infer")"
  # The value rounded: the model answers 6.999999999999998.
  printf '%s %s\n' "$code" "$(jq -r '.outputs[0].data[0] // empty | . * 1000 | round / 1000' "$tmp/out" 2>/dev/null)"
}
gateway() {
  local got
  got="$(predict "$tmp/h.$A")"; [[ "$got" == "200 7"* ]] || { echo "A's owner: $got $(head -c 200 "$tmp/out")"; return 1; }
  got="$(predict "")"; [[ "$got" =~ ^(302|401|403)\  ]] || { echo "no token: $got"; return 1; }
  got="$(predict "$tmp/h.$B")"; [[ "$got" =~ ^403\  && "$got" != *" 7"* ]] || { echo "B's owner: $got"; return 1; }
  got="$(predict "$tmp/forged.$B")"; [[ "$got" =~ ^403\  && "$got" != *" 7"* ]] || { echo "B's owner claiming to be A's: $got"; return 1; }
}
hl_check "smoke: through the gateway, A's owner gets the prediction (3 -> 7); refused: no token, B's owner, and B's owner claiming to be A's owner" gateway
steps() {  # a pipeline step's identity: A's default-editor, through the gateway
  local got
  got="$(predict "$tmp/e.$A")"; [[ "$got" == "200 7"* ]] || { echo "A's default-editor: $got"; return 1; }
  got="$(predict "$tmp/e.$B")"; [[ "$got" =~ ^403\  ]] || { echo "B's default-editor: $got"; return 1; }
}
hl_check "smoke: A's default-editor (a pipeline step there) gets the prediction; refused: B's default-editor" steps

# 3. To zero and back: A's first request from zero is timed (the cold
# start); then, at zero again, B's goes through Knative's activator and is
# refused there.
to_zero() {
  local i
  for (( i = 0; i < 120; i++ )); do
    [[ -z "$(kc -n "$A" get pods -l "serving.kserve.io/inferenceservice=$MODEL" -o name 2>/dev/null)" ]] && return 0
    sleep 5
  done
  echo "not scaled to zero after 10 min"; return 1
}
cold() {
  local s got
  to_zero || return 1
  s=$SECONDS
  got="$(predict "$tmp/h.$A")"; [[ "$got" == "200 7"* ]] || { echo "A's owner, from zero: $got"; return 1; }
  echo "$(( SECONDS - s ))" > "$tmp/cold"
  to_zero || return 1
  got="$(predict "$tmp/h.$B")"; [[ "$got" =~ ^403\  && "$got" != *" 7"* ]] || { echo "B's owner, from zero: $got"; return 1; }
}
hl_check "smoke: the service scales to zero when idle; from zero B's owner is refused (through the activator), and A's owner wakes it" cold
[[ -s "$tmp/cold" ]] && info "kserve smoke: cold start (zero to first answer) $(cat "$tmp/cold")s"

# 4. Around the gateway: a pod in B calls Knative's activator directly (the
# hop the namespace's policy trusts). Refused by its NetworkPolicy: no
# answer. The control, from the same pod: the gateway answers.
around_py='import urllib.request
def code(u):
    try:
        return urllib.request.urlopen(u, timeout=10).status
    except urllib.error.HTTPError as e:
        return e.code
    except Exception:
        return 0
print("ACT=%s" % code("http://activator-service.knative-serving:80/"))
print("CTRL=%s" % code("http://istio-ingressgateway.istio-system/"))
'
around() {
  run_pod "$B" hl-smoke-around "$around_py" default || return 1
  grep -qE '^CTRL=(200|302|401|403)$' "$tmp/hl-smoke-around.log" || { echo "the gateway did not answer this pod, so the refusal proves nothing: $(cat "$tmp/hl-smoke-around.log")"; return 1; }
  grep -qx 'ACT=0' "$tmp/hl-smoke-around.log" || { echo "a pod in B reached the activator: $(cat "$tmp/hl-smoke-around.log")"; return 1; }
}
hl_check "smoke: refused: a pod in B calling Knative's activator directly (the gateway answers it)" around

# 5. B's reader and A's model.
read_py='import boto3
s3 = boto3.client("s3", endpoint_url="http://seaweedfs.kubeflow:8333", region_name="us-east-1")
def can(f):
    try:
        f(); return "yes"
    except Exception:
        return "no"
print("OWN=" + can(lambda: s3.list_objects_v2(Bucket="mlpipeline", Prefix="mlflow-multi-user/workspaces/'"$B"'/")))
print("GET=" + can(lambda: s3.get_object(Bucket="mlpipeline", Key="'"${uri#s3://mlpipeline/}"'/MLmodel")))
print("LIST=" + can(lambda: s3.list_objects_v2(Bucket="mlpipeline", Prefix="mlflow-multi-user/workspaces/'"$A"'/")["Contents"]))
'
walled() {
  run_pod "$B" hl-smoke-read "$read_py" default "$KSERVE_MODELS_SECRET" || return 1
  grep -qx 'OWN=yes' "$tmp/hl-smoke-read.log" || { echo "B's reader cannot list its own prefix, so its refusals prove nothing"; return 1; }
  if ! grep -qx 'GET=no' "$tmp/hl-smoke-read.log" || ! grep -qx 'LIST=no' "$tmp/hl-smoke-read.log"; then
    cat "$tmp/hl-smoke-read.log"; return 1
  fi
}
hl_check "smoke: refused: B's model reader reading or listing A's model (its own prefix answers)" walled
hl_verify_done
