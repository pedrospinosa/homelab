#!/usr/bin/env bash
#
# verify.sh — KServe (P5-1, P5-3): its controller and Models web
# application, hosts under SERVING_DOMAIN, the name guard, who may do what,
# and each listed person's model reader (D18): read-only, on that
# namespace's MLflow artifacts alone. With --smoke, smoke.sh serves a model
# registered through MLflow (P5-4).

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/kserve/lib.sh
source "$(dirname "$0")/lib.sh"
hl_load_profile
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac

available() {
  local d
  for d in kserve-controller-manager kserve-models-web-application; do
    [[ "$(kc -n kserve get deploy "$d" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')" == True ]] || { echo "$d"; return 1; }
  done
}
hl_check "KServe's controller and Models web application Available" available
domain() { [[ "$(kc -n kserve get cm inferenceservice-config -o jsonpath='{.data.ingress}' | jq -r .ingressDomain)" == "$SERVING_DOMAIN" ]]; }
hl_check "a model's host is <name>-<namespace>.$SERVING_DOMAIN" domain
guard() {  # a dry run of an InferenceService named with "kubeflow" is refused by the guard
  local out
  out="$(kc -n default create --dry-run=server -f - 2>&1 <<'YAML'
apiVersion: serving.kserve.io/v1beta1
kind: InferenceService
metadata: {name: x-kubeflow-y}
spec: {predictor: {model: {modelFormat: {name: sklearn}, storageUri: "s3://mlpipeline/none"}}}
YAML
)" && { echo "admitted"; return 1; }
  grep -q 'may not contain "kubeflow"' <<<"$out" || { echo "$out"; return 1; }
}
hl_check "refused: an InferenceService named with \"kubeflow\" (its host could be another namespace's)" guard

names=""
if users="$(hl_users)" && desired="$(printf '%s\n' "$users" | python3 -I "$HL_ROOT/components/dashboard/profiles.py")"; then
  names="$(jq -r '.items[].metadata.name' <<<"$desired")"
fi
IS=inferenceservices.serving.kserve.io
rights() {
  [[ -n "$names" ]] || { echo "no list of who may log in, so no namespace to check"; return 1; }
  local n o e rc=0
  while read -r n; do
    e="system:serviceaccount:$n:default-editor"
    hl_can "$e" create "$IS" -n "$n" || { echo "$n: cannot create InferenceServices"; rc=1; }
    hl_cannot "$e" create llminferenceservices.serving.kserve.io -n "$n" || { echo "$n: can create LLMInferenceServices"; rc=1; }
    hl_cannot "$e" create clusterservingruntimes.serving.kserve.io || { echo "$n: can create ClusterServingRuntimes"; rc=1; }
    while read -r o; do
      [[ -n "$o" && "$o" != "$n" ]] || continue
      hl_cannot "$e" create "$IS" -n "$o" || { echo "$n: can create in $o"; rc=1; }
    done <<<"$names"
  done <<<"$names"
  return "$rc"
}
hl_check "each listed person's namespace: its default-editor creates InferenceServices there, not another's, no LLMInferenceServices or cluster runtimes" rights
readers() {  # one reader per listed namespace: Read,List on its MLflow artifacts only, its one key the Secret's
  [[ -n "$names" ]] || { echo "no list of who may log in"; return 1; }
  local ids n u line ak rc=0
  ids="$(kserve_models_identities)" || { echo "cannot read the store's users"; return 1; }
  while read -r n; do
    u="$(kserve_models_user "$n")"
    line="$(awk -v u="$u" '$1 == u' <<<"$ids")"
    ak="$(kc -n "$n" get secret "$KSERVE_MODELS_SECRET" -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' 2>/dev/null | base64 -d)"
    [[ -n "$ak" && "$line" == "$u $ak | "* ]] || { echo "$n: the reader's key is not exactly its Secret's"; rc=1; continue; }
    [[ "${line#*| }" == "$(printf 'List:%s/* Read:%s/*' "$(kserve_models_prefix "$n")" "$(kserve_models_prefix "$n")")" \
       || "${line#*| }" == "$(printf 'Read:%s/* List:%s/*' "$(kserve_models_prefix "$n")" "$(kserve_models_prefix "$n")")" ]] \
      || { echo "$n: actions ${line#*| }"; rc=1; }
    [[ "$(kc -n "$n" get sa "$KSERVE_MODELS_SA" -o jsonpath='{.secrets[*].name}' 2>/dev/null)" == "$KSERVE_MODELS_SECRET" ]] \
      || { echo "$n: ServiceAccount $KSERVE_MODELS_SA does not carry the Secret"; rc=1; }
  done <<<"$names"
  return "$rc"
}
hl_check "each listed person's namespace: a model reader (D18) that reads and lists that namespace's MLflow artifacts only, its key the Secret's, on ServiceAccount kserve-models" readers
if hl_gitops; then
  hl_check "Argo CD synced kserve at its branch's GitHub commit, and finds it healthy" hl_app_synced kserve
fi

if (( smoke )); then
  "$HL_ROOT/components/kserve/smoke.sh" || HL_FAILED=1
fi
hl_verify_done
