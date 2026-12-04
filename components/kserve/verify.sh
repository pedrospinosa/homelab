#!/usr/bin/env bash
#
# verify.sh — is KServe up in Standard mode, may exactly the steps'
# ServiceAccounts deploy a model, and is a model read with a key that cannot
# write? One `ok` or `FAIL` line per assertion; exit 1 if any failed.
#
#   verify.sh                 read-only: the controller and nothing else of
#                             KServe's, its certificate and the caBundles
#                             cainjector wrote, the mode and the ingress
#                             setting, the runtimes, pipeline-runner's and
#                             workflow-runner's grants both ways (C7), and
#                             the model reader: its Secret, its ServiceAccount
#                             and its store user's key and actions
#   verify.sh --smoke         also serves a model: a scikit-learn model put
#                             under MLflow's prefix, an InferenceService
#                             created as a step's ServiceAccount on the
#                             lightest stock runtime, a prediction from a pod
#                             (3 -> 7), and the reader's key refused every
#                             write, and every read outside its prefix
#   verify.sh --smoke=heavy   also the two large runtimes (smoke-heavy.sh):
#                             MLServer for a model registered through MLflow,
#                             and Triton for ONNX. Tens of gigabytes of images
#
# Smoke objects carry homelab.dagship.io/smoke=true and are removed on exit,
# with what the smoke wrote in the store. KSERVE_SMOKE_TIMEOUT (seconds,
# default 900) is how long a model may take to become Ready: a first run
# pulls its image.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
# shellcheck source=components/kserve/lib.sh
source "$(dirname "$0")/lib.sh"
smoke=""; case "${1:-}" in --smoke) smoke=light ;; --smoke=heavy) smoke=heavy ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/kserve"
ns="$KFP_NAMESPACE"
IS=inferenceservices.serving.kserve.io

# --- the controller ----------------------------------------------------------------

established() { [[ "$(kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" == True ]]; }
# As `kubectl rollout status` judges it (see components/kfp/verify.sh).
rolled_out() {
  local row
  row="$(kc -n kserve get deploy kserve-controller-manager -o jsonpath='{.spec.replicas} {.status.replicas} {.status.updatedReplicas} {.status.availableReplicas} {.metadata.generation} {.status.observedGeneration}')" || return 1
  awk '{ exit !($1 == $2 && $1 == $3 && $1 == $4 && $5 == $6) }' <<<"$row"
}
pinned_image() {
  [[ "$(kc -n kserve get deploy kserve-controller-manager -o jsonpath='{.spec.template.spec.containers[?(@.name=="manager")].image}')" == "kserve/kserve-controller:${KSERVE_VERSION}" ]]
}
# The caches and the LLMInferenceService controller are left out (render.sh).
only_the_controller() {
  [[ "$(kc -n kserve get deploy,daemonset,statefulset -o name | sort | tr '\n' ' ')" == "deployment.apps/kserve-controller-manager " ]]
}
restricted() { [[ "$(kc get ns kserve -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" == restricted ]]; }
cert_ready() { [[ "$(kc -n kserve get certificate serving-cert -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" == True ]]; }
# cainjector's work, which git never holds (C12): a certificate in every
# webhook of KServe's six configurations.
ca_injected() {
  local c bundles b
  for c in mutatingwebhookconfiguration/inferenceservice.serving.kserve.io \
           validatingwebhookconfiguration/{clusterservingruntime,inferencegraph,inferenceservice,servingruntime,trainedmodel}.serving.kserve.io; do
    bundles="$(kc get "$c" -o jsonpath='{range .webhooks[*]}{.clientConfig.caBundle}{"\n"}{end}')" || return 1
    [[ -n "$bundles" ]] || { echo "$c has no webhooks"; return 1; }
    while read -r b; do
      base64 -d <<<"$b" 2>/dev/null | grep -q 'BEGIN CERTIFICATE' || { echo "$c: a webhook without a caBundle"; return 1; }
    done <<<"$bundles"
  done
}
config() { kc -n kserve get configmap inferenceservice-config -o jsonpath="{.data.$1}" | jq -r "$2"; }
standard_mode() { [[ "$(config deploy .defaultDeploymentMode)" == Standard ]]; }
no_ingress() { [[ "$(config ingress '[.disableIngressCreation, .enableGatewayApi] | map(tostring) | join(" ")')" == "true false" ]]; }
runtimes() { [[ "$(kc get clusterservingruntimes.serving.kserve.io --no-headers | wc -l)" -eq 15 ]]; }
storage_container() {
  [[ "$(kc get clusterstoragecontainers.serving.kserve.io default -o jsonpath='{.spec.container.image}')" == "kserve/storage-initializer:${KSERVE_VERSION}" ]]
}
# MLServer's pods are Ready only once their model is loaded (render.sh).
mlserver_ready() {
  local live
  live="$(kc get clusterservingruntimes.serving.kserve.io kserve-mlserver -o json | jq -S -c '.spec.containers[0].readinessProbe')" || return 1
  [[ "$live" == '{"failureThreshold":3,"httpGet":{"path":"/v2/health/ready","port":8080},"periodSeconds":2,"timeoutSeconds":2}' ]] || { echo "$live"; return 1; }
}
# KServe's pod webhook skips a namespace labelled control-plane: a model
# there would start without its storage initializer, and so without a model.
namespace_served() {
  local labels
  labels="$(kc get namespace "$ns" -o json | jq -c '.metadata.labels // {}')" || return 1
  [[ "$(jq 'has("control-plane")' <<<"$labels")" == false ]] || { echo "$ns is labelled control-plane"; return 1; }
}

for crd in clusterservingruntimes clusterstoragecontainers inferencegraphs inferenceservices servingruntimes trainedmodels; do
  hl_check "CRD $crd.serving.kserve.io established" established "$crd.serving.kserve.io"
done
hl_check "KServe's controller rolled out" rolled_out
hl_check "it runs KServe $KSERVE_VERSION" pinned_image
hl_check "it is the only workload in namespace kserve (no cache agents, no LLMInferenceService controller)" only_the_controller
hl_check "namespace kserve enforces the restricted Pod Security standard" restricted
hl_check "Certificate serving-cert Ready (cert-manager issued the webhooks' certificate)" cert_ready
hl_check "cainjector wrote the caBundle of every webhook in KServe's six configurations" ca_injected
hl_check "the default deployment mode is Standard" standard_mode
hl_check "no ingress is made for a model (ingress creation off, Gateway API off)" no_ingress
hl_check "15 stock ClusterServingRuntimes" runtimes
hl_check "ClusterServingRuntime kserve-sklearnserver exists" kc get clusterservingruntimes.serving.kserve.io kserve-sklearnserver
hl_check "MLServer's runtime is Ready only once its model is loaded (readiness on /v2/health/ready)" mlserver_ready
hl_check "the storage initializer is KServe $KSERVE_VERSION's" storage_container
hl_check "namespace $ns is not labelled control-plane, so a model's pod there gets its storage initializer" namespace_served

# --- who may deploy (C7) -------------------------------------------------------------

for sa in pipeline-runner workflow-runner; do
  S="system:serviceaccount:${ns}:${sa}"
  for v in create get list watch patch delete; do
    hl_check "$sa can $v inferenceservices in $ns" hl_can "$S" "$v" "$IS" -n "$ns"
  done
  # Least privilege: none of these may be granted.
  hl_check "$sa refused: update inferenceservices" hl_cannot "$S" update "$IS" -n "$ns"
  hl_check "$sa refused: deletecollection inferenceservices" hl_cannot "$S" deletecollection "$IS" -n "$ns"
  hl_check "$sa refused: create servingruntimes in $ns" hl_cannot "$S" create servingruntimes.serving.kserve.io -n "$ns"
  hl_check "$sa refused: create inferencegraphs in $ns" hl_cannot "$S" create inferencegraphs.serving.kserve.io -n "$ns"
  hl_check "$sa refused: create trainedmodels in $ns" hl_cannot "$S" create trainedmodels.serving.kserve.io -n "$ns"
  hl_check "$sa refused: create clusterservingruntimes" hl_cannot "$S" create clusterservingruntimes.serving.kserve.io
  hl_check "$sa refused: create inferenceservices in default" hl_cannot "$S" create "$IS" -n default
done
hl_check "the default ServiceAccount of $ns refused: create inferenceservices" \
  hl_cannot "system:serviceaccount:${ns}:default" create "$IS" -n "$ns"

# --- the model reader ----------------------------------------------------------------

M="system:serviceaccount:${ns}:${KSERVE_MODELS_SA}"
sa_shape() {
  [[ "$(kc -n "$ns" get sa "$KSERVE_MODELS_SA" -o jsonpath='{.secrets[*].name} {.automountServiceAccountToken}')" == "$KSERVE_MODELS_SECRET false" ]]
}
# What the reader may do, asked of the store: no action of its own (so no
# Write and no Admin), and one policy, whose statements are two Allows:
# s3:GetObject under MLflow's prefix, and s3:ListBucket.
reader_readonly() {
  local ids policy
  ids="$(kserve_store_identities)" || { echo "cannot read the store's users"; return 1; }
  [[ "$(awk -F'|' -v u="$KSERVE_MODELS_USER" '$1 == u { print $3 "|" $4 }' <<<"$ids")" == "|$KSERVE_MODELS_POLICY" ]] || { echo "actions and policies: $(awk -F'|' -v u="$KSERVE_MODELS_USER" '$1 == u { print $3 "|" $4 }' <<<"$ids")"; return 1; }
  policy="$(kserve_store_policy)"
  [[ "$(jq -c '[.Statement[] | [.Effect, .Action, .Resource]]' <<<"$policy")" == "[[\"Allow\",\"s3:ListBucket\",\"arn:aws:s3:::$KSERVE_MODELS_BUCKET\"],[\"Allow\",\"s3:GetObject\",\"arn:aws:s3:::$KSERVE_MODELS_BUCKET/$KSERVE_MODELS_PREFIX/*\"]]" ]] || { echo "policy: $policy"; return 1; }
}
hl_check "the model reader is as install.sh leaves it: Secret $KSERVE_MODELS_SECRET, its annotations, and its key alone on store user $KSERVE_MODELS_USER (drift.sh)" "$here/drift.sh"
hl_check "store user $KSERVE_MODELS_USER may get objects under s3://$KSERVE_MODELS_BUCKET/$KSERVE_MODELS_PREFIX/ and list the bucket, and nothing else: it cannot write" reader_readonly
hl_check "ServiceAccount $KSERVE_MODELS_SA in $ns carries that Secret and mounts no token" sa_shape
hl_check "$KSERVE_MODELS_SA refused: get secrets in $ns" hl_cannot "$M" get secrets -n "$ns"
hl_check "$KSERVE_MODELS_SA refused: create inferenceservices in $ns" hl_cannot "$M" create "$IS" -n "$ns"

# --- smoke ---------------------------------------------------------------------------

if [[ -n "$smoke" ]]; then
  hl_require jq envsubst
  RUN="$(date -u +%Y%m%d%H%M%S)-$RANDOM"
  timeout="${KSERVE_SMOKE_TIMEOUT:-900}"
  name=hl-smoke-sklearn
  # Under MLflow's prefix, where MLflow itself never writes (its paths start
  # with an experiment's number), and one object outside it.
  inside="$KSERVE_MODELS_PREFIX/hl-smoke-kserve/$RUN/model.joblib"
  outside="hl-smoke-kserve/$RUN/outside"
  # Who creates a model: the host's own ServiceAccount; the other one patches
  # and deletes it, so both grants are used for real.
  if hl_installs kfp; then deployer=pipeline-runner other=workflow-runner; else deployer=workflow-runner other=pipeline-runner; fi
  as() { local sa="$1"; shift; kc -n "$ns" --as="system:serviceaccount:${ns}:${sa}" "$@"; }
  pods=(hl-smoke-kserve-seed hl-smoke-kserve-client hl-smoke-kserve-train)

  store_clean() {
    printf 'fs.rm -r /buckets/%s/%s/hl-smoke-kserve\nfs.rm -r /buckets/%s/hl-smoke-kserve\n' \
      "$KSERVE_MODELS_BUCKET" "$KSERVE_MODELS_PREFIX" "$KSERVE_MODELS_BUCKET" | kserve_weed
  }
  heavy_cleanup() { :; }   # smoke-heavy.sh replaces it
  cleanup() {
    kc -n "$ns" delete "$IS" -l "${HL_SMOKE_LABEL}=true" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    kc -n "$ns" delete pod "${pods[@]}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    kc -n "$ns" delete configmap hl-smoke-kserve --ignore-not-found >/dev/null 2>&1 || true
    store_clean || true
    heavy_cleanup || true
  }
  trap cleanup EXIT
  cleanup
  kc -n "$ns" wait --for=delete "$IS" -l "${HL_SMOKE_LABEL}=true" --timeout=120s >/dev/null 2>&1 || true
  kc -n "$ns" wait --for=delete "${pods[@]/#/pod/}" --timeout=120s >/dev/null 2>&1 || true

  SMOKE_IMAGE="$(kc get clusterservingruntimes.serving.kserve.io kserve-sklearnserver -o jsonpath='{.spec.containers[0].image}')"
  export SMOKE_IMAGE STORE_ENDPOINT="$KSERVE_STORE_ENDPOINT"
  # hl_check silences a check, so each leaves what is worth printing in
  # `detail` (they run in this shell) and show() prints it afterwards.
  detail=""
  show() {
    local line
    [[ -z "$detail" ]] || while IFS= read -r line; do printf '      %s\n' "$line"; done <<<"$detail"
    detail=""
  }
  # pod_done NAME: wait for the pod to end, leave its HL-SMOKE and error
  # lines in `detail`, and succeed if it did. Polled, so a Failed pod ends
  # the wait at once.
  pod_done() {
    local phase="" i log
    for (( i = 0; i < 300; i++ )); do
      phase="$(kc -n "$ns" get pod "$1" -o jsonpath='{.status.phase}')"
      [[ "$phase" == Succeeded || "$phase" == Failed ]] && break
      sleep 3
    done
    # The log is read whole before it is searched; see images/spark/verify.sh.
    log="$(kc -n "$ns" logs "$1" 2>/dev/null)" || true
    detail="$(grep -E '^HL-SMOKE|SmokeFailed|Error' <<<"$log" | tail -4)" || true
    [[ "$phase" == Succeeded ]]
  }
  # run_pod NAME SECRET ID-KEY SECRET-KEY ARG...: a pod of the scikit-learn
  # runtime's image runs python with ARG..., its S3 key taken from SECRET.
  run_pod() {
    export NAME="$1" KEY_SECRET="$2" KEY_ID_KEY="$3" KEY_SECRET_KEY="$4"; shift 4
    ARGS="$(jq -cn '$ARGS.positional' --args "$@")"
    export ARGS
    kc -n "$ns" delete pod "$NAME" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
    # shellcheck disable=SC2016   # the literal variable names envsubst replaces
    envsubst '${NAME} ${KFP_NAMESPACE} ${SMOKE_IMAGE} ${ARGS} ${STORE_ENDPOINT} ${KEY_SECRET} ${KEY_ID_KEY} ${KEY_SECRET_KEY}' \
      < "$here/smoke/pod.yaml.tmpl" | kc create -f - >/dev/null || return 1
    pod_done "$NAME"
  }
  scripts() {
    # Labelled as it is created, never without the smoke label.
    kc -n "$ns" create configmap hl-smoke-kserve --from-file="$here/smoke/seed.py" --from-file="$here/smoke/client.py" \
      --from-file="$here/smoke/onnx_seed.py" --from-file="$here/smoke/mlflow_train.py" \
      --dry-run=client -o json | jq --arg l "$HL_SMOKE_LABEL" '.metadata.labels[$l] = "true"' | kc create -f - >/dev/null
  }
  seed() {
    scripts || return 1
    run_pod hl-smoke-kserve-seed mlpipeline-minio-artifact accesskey secretkey \
      /smoke/seed.py "$KSERVE_MODELS_BUCKET" "$inside" "$outside" && grep -q '^HL-SMOKE SEEDED' <<<"$detail"
  }
  create() {
    # shellcheck disable=SC2016
    STORAGE_URI="s3://$KSERVE_MODELS_BUCKET/${inside%/*}" envsubst '${KFP_NAMESPACE} ${STORAGE_URI}' < "$here/smoke/sklearn.yaml.tmpl" \
      | as "$deployer" create -f - >/dev/null
  }
  # ready NAME SECONDS: the InferenceService is Ready in time; `took` says
  # how long after `started`.
  started="" took=""
  ready() {
    kc -n "$ns" wait "$IS/$1" --for=condition=Ready --timeout="${2}s" >/dev/null 2>&1 || {
      detail="$(kc -n "$ns" get "$IS/$1" -o json | jq -r '.status.conditions[]? | select(.status != "True") | "\(.type): \(.reason // "") \(.message // "")"' | cut -c1-300
                kc -n "$ns" get pods -l "serving.kserve.io/inferenceservice=$1" --no-headers 2>&1 | head -3)"
      return 1
    }
    took="$(( $(cut -d. -f1 /proc/uptime) - started ))"
  }
  # Standard mode: the model is a Deployment and a ClusterIP Service, with no
  # Ingress, and both addresses in its status are the Service's.
  plain() {
    local want="http://$name-predictor.$ns.svc.cluster.local" got
    kc -n "$ns" get deploy "$name-predictor" >/dev/null || return 1
    [[ "$(kc -n "$ns" get svc "$name-predictor" -o jsonpath='{.spec.type} {.spec.ports[0].port}')" == "ClusterIP 80" ]] || return 1
    [[ -z "$(kc -n "$ns" get ingress -o name 2>/dev/null)" ]] || { detail="$(kc -n "$ns" get ingress -o name)"; return 1; }
    got="$(kc -n "$ns" get "$IS/$name" -o jsonpath='{.status.url} {.status.address.url}')"
    [[ "$got" == "$want $want" ]] || { detail="status.url and status.address.url: $got"; return 1; }
  }
  # The reader's key goes to the storage initializer, which downloads the
  # model and exits, and not to the container that serves it.
  key_placement() {
    local pod
    pod="$(kc -n "$ns" get pods -l "serving.kserve.io/inferenceservice=$name" -o json)" || return 1
    [[ "$(jq -r --arg s "$KSERVE_MODELS_SECRET" '[.items[].spec.initContainers[]? | select(.name == "storage-initializer") | .env[]? | select(.valueFrom.secretKeyRef.name == $s) | .name] | unique | join(" ")' <<<"$pod")" == "AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY" ]] || { detail="the storage initializer does not take its key from $KSERVE_MODELS_SECRET"; return 1; }
    [[ "$(jq -r --arg s "$KSERVE_MODELS_SECRET" '[.items[].spec.containers[] | (.env // [])[] | select(.valueFrom.secretKeyRef.name == $s)] | length' <<<"$pod")" == 0 ]] || { detail="the serving container holds the reader's key"; return 1; }
  }
  # predict NAME PATH BODY: a pod in the namespace asks the model's Service
  # and must get 7 for 3.
  predict() {
    run_pod hl-smoke-kserve-client "$KSERVE_MODELS_SECRET" AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
      /smoke/client.py predict "http://$1-predictor.$ns.svc.cluster.local$2" "$3" 7 "${@:4}" \
      && grep -q '^HL-SMOKE PREDICTED 7\.0000 ' <<<"$detail"
  }
  client() {
    predict "$name" "/v1/models/$name:predict" '{"instances": [[3.0]]}' + reader "$KSERVE_MODELS_BUCKET" "$inside" "$outside" \
      && grep -q '^HL-SMOKE READER ' <<<"$detail"
  }
  patched() {
    as "$other" patch "$IS" "$name" --type=merge -p '{"metadata":{"annotations":{"homelab.dagship.io/smoke-patched":"true"}}}' >/dev/null \
      && [[ "$(as "$other" get "$IS" "$name" -o jsonpath='{.metadata.annotations.homelab\.dagship\.io/smoke-patched}')" == true ]]
  }
  # deleted SERVICEACCOUNT NAME
  deleted() {
    as "$1" delete "$IS" "$2" --wait=true --timeout=120s >/dev/null || return 1
    local i
    for (( i = 0; i < 40; i++ )); do
      [[ -z "$(kc -n "$ns" get deploy,svc,pod -l "serving.kserve.io/inferenceservice=$2" -o name 2>/dev/null)" ]] && return 0
      sleep 3
    done
    detail="$(kc -n "$ns" get deploy,svc,pod -l "serving.kserve.io/inferenceservice=$2" -o name)"
    return 1
  }
  store_cleaned() {
    store_clean || return 1
    local left
    left="$(echo "fs.ls /buckets/$KSERVE_MODELS_BUCKET/$KSERVE_MODELS_PREFIX/" | kserve_store weed shell 2>/dev/null | grep -c 'hl-smoke-kserve' || true)"
    [[ "$left" == 0 ]]
  }

  hl_check "smoke: a scikit-learn model (y = 2x + 1) written under s3://$KSERVE_MODELS_BUCKET/$KSERVE_MODELS_PREFIX/ with the store's administrator key" seed
  show
  if (( HL_LAST_OK )); then
    started="$(cut -d. -f1 /proc/uptime)"
    hl_check "smoke: $deployer creates InferenceService $name in $ns (runtime kserve-sklearnserver, read as $KSERVE_MODELS_SA)" create
    if (( HL_LAST_OK )); then
      hl_check "smoke: it becomes Ready within ${timeout}s" ready "$name" "$timeout"
      show
      if (( HL_LAST_OK )); then
        printf '      Ready %ss after it was created\n' "$took"
        hl_check "smoke: it is a Deployment and a ClusterIP Service with no Ingress, and its status gives http://$name-predictor.$ns.svc.cluster.local" plain
        show
        hl_check "smoke: the reader's key is in the storage initializer alone, not in the serving container" key_placement
        show
        hl_check "smoke: a pod in $ns gets the prediction through that Service (3 -> 7), and with the reader's key reads the model and is refused every write and an object outside its prefix (C7)" client
        show
        hl_check "smoke: $other patches the InferenceService and reads it back" patched
      fi
      hl_check "smoke: $other deletes it, and its Deployment, Service and pods go with it" deleted "$other" "$name"
      show
    fi
  fi

  if [[ "$smoke" == heavy ]]; then
    # shellcheck source=components/kserve/smoke-heavy.sh
    source "$here/smoke-heavy.sh"
  fi
  hl_check "smoke: what the smoke wrote in the store is removed" store_cleaned
fi

hl_verify_done
