#!/usr/bin/env bash
#
# run.sh — T3, end to end (spec section 6): a real dagship workflow on what
# `hl up` built, compared with the same workflow run locally.
#
#   ./hl -p test e2e
#
#   1. bake tests/e2e/iris/ into an image and push it: a public Python with
#      uv (WORKFLOW_BASE_IMAGE) plus the project's lock, dagship included
#   2. compile it for KFP with a Run Config generated from the profile
#   3. submit to the profile's KFP endpoint and wait for it to finish
#   4. fetch its outputs through the artifact store
#   5. run it locally, with the same lock
#   6. compare every output: same SHA-256 on both sides, and the same accuracy
#
# dship is the pinned release (DAGSHIP_VERSION), the one the project locks,
# run through uv, so no global install is needed and the client, the local
# run and the steps on the cluster are one dagship. Output goes to a temporary
# directory kept on failure and removed on success.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require uv jq python3
hl_cluster_exists || die "No cluster '$CLUSTER_NAME'. Run ./hl -p $HL_PROFILE up first."
# The e2e reaches KFP and S3 on host ports; a platform profile publishes
# neither (it goes through the gateway, P4-9).
[[ -n "${KFP_UI_PORT:-}" && -n "${S3_PORT:-}" ]] \
  || die "e2e: profile '$HL_PROFILE' publishes no KFP or S3 port; its e2e goes through the gateway (spec P4-9), not here."

project="$HL_ROOT/tests/e2e/iris"
wf="$project/iris_example.py:IrisKNN"
endpoint="http://localhost:${KFP_UI_PORT}"
image="localhost:${REGISTRY_PORT}/iris-e2e:${DAGSHIP_VERSION}"
timeout_s="${HL_E2E_TIMEOUT:-900}"
start=$SECONDS

work="$(mktemp -d)"
keep=1
trap '(( keep )) && err "e2e: work directory kept for inspection: $work" || rm -rf "$work"' EXIT

# The KFP client at the versions dagship's nightly locks, not what dagship's
# ranges resolve to today (2.18 when this was written): the client and the
# API server speak the same v2beta1 only in lockstep.
dship() {
  uv run --quiet --project "$project" --with "dagship[kfp]==${DAGSHIP_VERSION}" \
    --with "kfp==${KFP_CLIENT_VERSION}" --with "kfp-kubernetes==${KFP_CLIENT_VERSION}" \
    --with "kfp-server-api==${KFP_SERVER_API_VERSION}" --with "kfp-pipeline-spec==${KFP_PIPELINE_SPEC_VERSION}" \
    dship "$@"
}

# --- 1. image -----------------------------------------------------------------

info "e2e: baking $image on ${WORKFLOW_BASE_IMAGE%@*}"
dship build-image "$wf" --tag "$image" --from "$WORKFLOW_BASE_IMAGE" --push > "$work/build.log" 2>&1 \
  || { tail -20 "$work/build.log" >&2; die "e2e: build-image failed"; }
ok "e2e: image pushed"

# --- 2. compile -----------------------------------------------------------------
#
# The Run Config is this profile's: where the store is from this machine
# (the S3 host port) and from the pods (seaweedfs's service), and the Secret
# the pods read its credentials from. Each run writes under its own run id.

cat > "$work/run-config.yaml" <<RC
config_version: "1.0"
artifact_store:
  type: minio
  bucket: mlpipeline
  prefix: hl-e2e
  endpoint: http://localhost:${S3_PORT}
  in_cluster_endpoint: http://seaweedfs.${KFP_NAMESPACE}:8333
  credentials_secret: mlpipeline-minio-artifact
RC
dship compile "$wf" --target kfp --config "$work/run-config.yaml" \
  --image-mode baked --image-tag "$image" --out "$work/pipeline.yaml" > "$work/compile.log" 2>&1 \
  || { cat "$work/compile.log" >&2; die "e2e: compile failed"; }
ok "e2e: compiled for KFP"

# --- 3. submit and wait ---------------------------------------------------------

run_id="$(dship submit "$work/pipeline.yaml" --target kfp --endpoint "$endpoint" --tag hl-e2e --json | jq -r '.data.run_id')"
[[ -n "$run_id" && "$run_id" != null ]] || die "e2e: submit returned no run id"
ok "e2e: submitted run $run_id to $endpoint"

state=""
while (( SECONDS - start < timeout_s )); do
  dship status "$run_id" --target kfp --endpoint "$endpoint" --json > "$work/status.json" 2>/dev/null || true
  state="$(jq -r '.data.state // .data.status // empty' "$work/status.json" 2>/dev/null || true)"
  case "${state,,}" in
    succeeded|completed|success) break ;;
    failed|error|canceled|cancelled|skipped) dship logs "$run_id" --target kfp --endpoint "$endpoint" >&2 || true
                                             die "e2e: run $run_id ended $state" ;;
  esac
  sleep 10
done
[[ "${state,,}" =~ ^(succeeded|completed|success)$ ]] || die "e2e: run $run_id not finished after ${timeout_s}s (state: ${state:-unknown})"
ok "e2e: run $run_id $state after $(( SECONDS - start ))s"

# --- 4. outputs, through the store ---------------------------------------------
#
# The client reads the store with the same credentials the pods use, passed
# in the environment of this one command and never on a command line.

AWS_ACCESS_KEY_ID="$(kc -n "$KFP_NAMESPACE" get secret mlpipeline-minio-artifact -o jsonpath='{.data.accesskey}' | base64 -d)" \
AWS_SECRET_ACCESS_KEY="$(kc -n "$KFP_NAMESPACE" get secret mlpipeline-minio-artifact -o jsonpath='{.data.secretkey}' | base64 -d)" \
  dship outputs "$run_id" --target kfp --endpoint "$endpoint" --config "$work/run-config.yaml" --dest "$work/cluster" > "$work/outputs.log" 2>&1 \
  || { cat "$work/outputs.log" >&2; die "e2e: outputs failed"; }
ok "e2e: fetched outputs"

# --- 5. the same workflow, locally ------------------------------------------------

dship run local -m "$wf" --workspace "$work/local" --json > "$work/local.json" 2>"$work/local.log" \
  || { cat "$work/local.log" >&2; die "e2e: local run failed"; }
ok "e2e: local run $(jq -r .data.run_id "$work/local.json")"

# --- 6. compare -------------------------------------------------------------------
#
# Every step output, by the SHA-256 its sidecar records: the cluster ran the
# same lock and the same Python minor version, so the bytes must match. And
# the accuracy itself, from both sides, read back with the project's Python.

python3 -I - "$work/cluster" "$work/local" <<'PY'
import hashlib, os, sys
cluster, local = sys.argv[1], sys.argv[2]
# Each output file, keyed by <step>/<output>: `dship outputs` writes
# <dest>/<step>/<output>, and a local run keeps <workflow>/<run>/<step>/<output>
# beside its sidecars and run records, which are skipped.
def outputs(root):
    found = {}
    for d, _, files in os.walk(root):
        if "_dagship" in d.split(os.sep):
            continue
        for f in files:
            if f.endswith(".meta.json") or f.startswith("_"):
                continue
            path = os.path.join(d, f)
            key = (os.path.basename(d), f)
            found[key] = hashlib.sha256(open(path, "rb").read()).hexdigest()
    return found
c, l = outputs(cluster), outputs(local)
if not c:
    sys.exit("no outputs fetched from the cluster")
if set(c) != set(l):
    sys.exit(f"different outputs: cluster {sorted(c)} local {sorted(l)}")
diff = [k for k in c if c[k] != l[k]]
for k in sorted(c):
    print(f"   {'same' if k not in diff else 'DIFF'}  {k[0]}/{k[1]}  {c[k][:12]}")
sys.exit(f"{len(diff)} output(s) differ" if diff else 0)
PY
acc() { uv run --quiet --project "$project" python -c 'import pickle,sys; print(pickle.load(open(sys.argv[1],"rb")))' "$1"; }
cluster_acc="$(acc "$(find "$work/cluster" -path '*evaluate*' -name evaluate -type f | head -1)")"
local_acc="$(acc "$(find "$work/local" -path '*evaluate*' -name evaluate -type f | head -1)")"
[[ "$cluster_acc" == "$local_acc" ]] || die "e2e: accuracy differs: cluster $cluster_acc, local $local_acc"
ok "e2e: every output identical; accuracy $cluster_acc on both sides ($(( SECONDS - start ))s in all)"
# shellcheck disable=SC2034   # read by the EXIT trap
keep=0
