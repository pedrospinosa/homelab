# shellcheck shell=bash
# smoke-heavy.sh — the two large runtimes, sourced by verify.sh --smoke=heavy
# after the light smoke, whose helpers it uses (run_pod, pod_done, ready,
# predict, deleted, as, show). Both models are y = 2x + 1 and must answer 7
# for 3 over the Open Inference Protocol (v2).
#
#   (a) MLServer, KServe's MLflow runtime: a model trained, logged and
#       registered through MLflow by a pod in the namespace steps run in,
#       then served from where MLflow put it. Only on a profile that
#       installs mlflow. The image is about 16 GB.
#   (b) Triton: an ONNX model, written by hand (smoke/onnx_seed.py), served
#       from a model repository under MLflow's prefix. Several gigabytes more.
#
# KSERVE_SMOKE_HEAVY_TIMEOUT (seconds, default 3600) is how long each may
# take to become Ready: the first run on a node pulls the image.
#
# shellcheck disable=SC2154,SC2034   # ns, here, RUN, started and the rest are verify.sh's

heavy_timeout="${KSERVE_SMOKE_HEAVY_TIMEOUT:-3600}"

# serve NAME FORMAT RUNTIME STORAGE-URI: created as the host's ServiceAccount.
serve() {
  # shellcheck disable=SC2016   # the literal variable names envsubst replaces
  NAME="$1" FORMAT="$2" RUNTIME="$3" STORAGE_URI="$4" envsubst '${NAME} ${FORMAT} ${RUNTIME} ${STORAGE_URI} ${KFP_NAMESPACE}' \
    < "$here/smoke/heavy.yaml.tmpl" | as "$deployer" create -f - >/dev/null
}

# --- (a) MLServer, for a model registered through MLflow ------------------------------

if hl_installs mlflow; then
  mname=hl-smoke-mlflow
  registered="hl-smoke-kserve-$RUN"
  model_uri=""
  # What the smoke made in MLflow, permanently deleted from inside the
  # server's pod (smoke/mlflow_purge.py): its registered model, experiment,
  # run and LoggedModel, with the model's artifacts in the store.
  mlflow_sweep() {
    local out
    out="$(kc -n mlflow exec -i deploy/mlflow -c mlflow -- python - < "$here/smoke/mlflow_purge.py" 2>&1)" || { detail="$(tail -3 <<<"$out")"; return 1; }
    grep -q '^HL-SMOKE PURGED' <<<"$out" || { detail="$(tail -3 <<<"$out")"; return 1; }
    detail="$(grep '^HL-SMOKE PURGED' <<<"$out")"
  }
  heavy_trained=0 heavy_swept=0
  heavy_cleanup() { if (( heavy_trained && ! heavy_swept )); then mlflow_sweep >/dev/null 2>&1 || true; fi; }
  train() {
    local src
    heavy_trained=1
    MLFLOW_IMAGE="$("$HL_ROOT/images/mlflow/build.sh" --print-image)"
    ARGS="$(jq -cn '$ARGS.positional' --args /smoke/mlflow_train.py "$registered" "$KSERVE_MLSERVER_SKLEARN_VERSION")"
    export MLFLOW_IMAGE ARGS
    # shellcheck disable=SC2016
    envsubst '${KFP_NAMESPACE} ${MLFLOW_IMAGE} ${ARGS}' < "$here/smoke/train-pod.yaml.tmpl" | kc create -f - >/dev/null || return 1
    pod_done hl-smoke-kserve-train || return 1
    src="$(sed -n 's/^HL-SMOKE SOURCE //p' <<<"$detail")"
    # MLflow proxies artifacts: mlflow-artifacts:/X is X under its
    # destination in the store, which is where KServe reads it.
    case "$src" in
      mlflow-artifacts:/*) model_uri="s3://$KSERVE_MODELS_BUCKET/$KSERVE_MODELS_PREFIX/${src#mlflow-artifacts:/}" ;;
      "s3://$KSERVE_MODELS_BUCKET/$KSERVE_MODELS_PREFIX/"*) model_uri="$src" ;;
      *) detail="the logged model is at '$src'"; return 1 ;;
    esac
    model_uri="${model_uri%/}"
  }
  # The model has no signature, so MLServer is told the input is a NumPy array.
  mlflow_body='{"parameters":{"content_type":"np"},"inputs":[{"name":"x","shape":[1,1],"datatype":"FP64","data":[3.0]}]}'

  hl_check "heavy (a): a pod in $ns trains a model and logs and registers it through MLflow (scikit-learn $KSERVE_MLSERVER_SKLEARN_VERSION, cloudpickle)" train
  show
  if (( HL_LAST_OK )); then
    printf '      %s\n' "$model_uri"
    started="$(cut -d. -f1 /proc/uptime)"
    hl_check "heavy (a): $deployer creates InferenceService $mname from it (format mlflow, runtime kserve-mlserver)" \
      serve "$mname" mlflow kserve-mlserver "$model_uri"
    if (( HL_LAST_OK )); then
      hl_check "heavy (a): it becomes Ready within ${heavy_timeout}s" ready "$mname" "$heavy_timeout"
      show
      if (( HL_LAST_OK )); then
        printf '      Ready %ss after it was created\n' "$took"
        hl_check "heavy (a): a pod in $ns gets the prediction from MLServer (3 -> 7)" predict "$mname" "/v2/models/$mname/infer" "$mlflow_body"
        show
      fi
      hl_check "heavy (a): $other deletes it" deleted "$other" "$mname"
      show
    fi
  fi
  hl_check "heavy (a): its registered model, experiment, run and logged model purged from MLflow" mlflow_sweep
  show
  if (( HL_LAST_OK )); then heavy_swept=1; fi
  # The model's artifacts went with it: the smoke's experiment directory
  # holds no byte. MLflow deletes files and leaves their folders, which this
  # store keeps, so once it is empty the directory itself is removed, by its
  # experiment's number taken from where the model was.
  model_files_gone() {
    [[ -n "$model_uri" ]] || return 0
    local key="${model_uri#s3://"$KSERVE_MODELS_BUCKET"/"$KSERVE_MODELS_PREFIX"/}" dir du
    [[ "${key%%/*}" =~ ^[0-9]+$ ]] || { detail="no experiment number in $model_uri"; return 1; }
    dir="/buckets/$KSERVE_MODELS_BUCKET/$KSERVE_MODELS_PREFIX/${key%%/*}"
    du="$(echo "fs.du $dir" | kserve_store weed shell 2>/dev/null)" || return 1
    if [[ -n "$du" ]]; then
      [[ "$du" =~ logical\ size:[[:space:]]+0[[:space:]] ]] || { detail="$du"; return 1; }
      echo "fs.rm -r $dir" | kserve_weed || return 1
    fi
    [[ -z "$(echo "fs.ls $dir" | kserve_store weed shell 2>/dev/null)" ]]
  }
  hl_check "heavy (a): its files are gone from the store" model_files_gone
  show
else
  info "kserve: heavy (a) skipped: this profile does not install mlflow"
fi

# --- (b) Triton, for an ONNX model -------------------------------------------------------

oname=hl-smoke-onnx
onnx_prefix="$KSERVE_MODELS_PREFIX/hl-smoke-kserve/$RUN/onnx"
seed_onnx() {
  run_pod hl-smoke-kserve-seed mlpipeline-minio-artifact accesskey secretkey \
    /smoke/onnx_seed.py "$KSERVE_MODELS_BUCKET" "$onnx_prefix" "$oname" && grep -q '^HL-SMOKE SEEDED' <<<"$detail"
}
onnx_body='{"inputs":[{"name":"x","shape":[1,1],"datatype":"FP32","data":[3.0]}]}'

hl_check "heavy (b): an ONNX model (y = 2x + 1) written as a Triton model repository under s3://$KSERVE_MODELS_BUCKET/$KSERVE_MODELS_PREFIX/" seed_onnx
show
if (( HL_LAST_OK )); then
  started="$(cut -d. -f1 /proc/uptime)"
  hl_check "heavy (b): $deployer creates InferenceService $oname from it (format onnx, runtime kserve-tritonserver)" \
    serve "$oname" onnx kserve-tritonserver "s3://$KSERVE_MODELS_BUCKET/$onnx_prefix"
  if (( HL_LAST_OK )); then
    hl_check "heavy (b): it becomes Ready within ${heavy_timeout}s" ready "$oname" "$heavy_timeout"
    show
    if (( HL_LAST_OK )); then
      printf '      Ready %ss after it was created\n' "$took"
      hl_check "heavy (b): a pod in $ns gets the prediction from Triton (3 -> 7)" predict "$oname" "/v2/models/$oname/infer" "$onnx_body"
      show
    fi
    hl_check "heavy (b): $other deletes it" deleted "$other" "$oname"
    show
  fi
fi
