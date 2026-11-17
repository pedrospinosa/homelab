#!/usr/bin/env bash
#
# verify.sh — MLflow with Kubeflow's integration on a platform profile: the
# server running behind the gateway, a Profile's namespace as its workspace,
# and Kubernetes RBAC deciding who reads and writes in it. One `ok` or `FAIL`
# line per assertion; exit 1 if any failed.
#
#   verify.sh           read-only: the server Available, on our image; its
#                       Secret, and a store user holding that key alone,
#                       allowed MLflow's prefix alone; the server's
#                       cluster-wide rights without other namespaces'
#                       Secrets; only the gateway admitted; no MLflowConfig
#                       CRD; for each listed person's namespace, what its
#                       default-editor (the service account a pipeline step
#                       runs as) may and may not do in MLflow (C7); the
#                       server answers through the gateway; on a GitOps
#                       profile, that Argo CD has synced this commit and
#                       finds it healthy
#   verify.sh --smoke   also, with two throwaway Profiles A and B, through
#                       the gateway with their service accounts' tokens: A
#                       logs a run with a parameter and an artifact and reads
#                       them back; B is refused A's experiment, run and
#                       artifact (in A's workspace and in its own, also
#                       after making an experiment of the same name), and
#                       cannot write into A's run; A's view-only contributor
#                       reads and cannot write; a request without a
#                       workspace is refused; a pod in A that calls the
#                       server directly, with a forged identity, is refused;
#                       A's own store key cannot read MLflow's prefix
#
# Tokens live in a private temporary directory and are sent only as headers.
# Smoke objects carry homelab.dagship.io/smoke=true and are deleted on exit.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/dashboard/lib.sh
source "$HL_ROOT/components/dashboard/lib.sh"
# shellcheck source=components/kfp-multi-user/lib.sh
source "$HL_ROOT/components/kfp-multi-user/lib.sh"
hl_load_profile
hl_require jq curl python3-yaml
smoke=0
case "${1:-}" in --smoke) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/mlflow-multi-user"
ns=kubeflow
GW="http://127.0.0.1:${GATEWAY_HTTP_PORT}"
GATEWAY_SA="cluster.local/ns/istio-system/sa/istio-ingressgateway-service-account"
X=experiments.mlflow.kubeflow.org

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
chmod 700 "$tmp"

available() { [[ "$(kc -n "$ns" get deploy mlflow -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]; }
our_image() {
  local want have
  want="$("$HL_ROOT/images/mlflow-kubeflow/build.sh" --print-image)"
  have="$(kc -n "$ns" get deploy mlflow -o jsonpath='{.spec.template.spec.containers[0].image}')"
  [[ "$have" == "$want" ]] || { echo "runs $have, not $want"; return 1; }
}
secret_keys() {
  kc -n "$ns" get secret mlflow-multi-user-s3 -o json | jq -e '(.data.accesskey | length) > 0 and (.data.secretkey | length) > 0' >/dev/null
}
# The store user holds the Secret's key and no other, and is allowed
# MLflow's prefix of the bucket and nothing else. Read into memory only.
store_user() {
  local ak
  ak="$(kc -n "$ns" get secret mlflow-multi-user-s3 -o jsonpath='{.data.accesskey}' | base64 -d)" || return 1
  kc -n "$ns" exec deploy/seaweedfs -c seaweedfs -- sh -c 'echo s3.configure | weed shell' 2>/dev/null | HL_KEEP="$ak" python3 -I -c '
import json, os, sys
t = sys.stdin.read(); c = json.loads(t[t.find("{"):t.rfind("}") + 1])
u = [i for i in c.get("identities", []) if i.get("name") == "mlflow-multi-user"]
if len(u) != 1: sys.exit("no store user mlflow-multi-user")
keys = [cr["accessKey"] for cr in u[0].get("credentials", [])]
if keys != [os.environ["HL_KEEP"]]: sys.exit("its keys are not the Secret'"'"'s one (%d keys)" % len(keys))
acts = sorted(u[0].get("actions", []))
want = sorted(a + ":mlpipeline/mlflow-multi-user/*" for a in ("Read", "Write", "List", "Tagging"))
if acts != want: sys.exit("its actions: %s" % acts)'
}
no_secret_reads() {
  kc get clusterrole mlflow -o json | jq -e '[.rules[] | select(.resources | index("secrets"))] | length == 0' >/dev/null
}
gateway_only() {
  kc -n "$ns" get authorizationpolicy.security.istio.io mlflow -o json | jq -e --arg p "$GATEWAY_SA" '
    .spec.action == "ALLOW" and .spec.rules == [{"from": [{"source": {"principals": [$p]}}]}]' >/dev/null
}
no_config_crd() { [[ -z "$(kc get crd mlflowconfigs.mlflow.kubeflow.org --ignore-not-found -o name)" ]]; }
# allowed SUBJECT NAMESPACE / refused SUBJECT NAMESPACE (C7).
allowed() {
  local s="$1" n="$2" r v bad=()
  for r in experiments registeredmodels datasets; do
    for v in get list create update delete; do hl_can "$s" "$v" "$r.mlflow.kubeflow.org" -n "$n" || bad+=("$v $r"); done
  done
  (( ${#bad[@]} == 0 )) || { printf 'not allowed: %s\n' "${bad[*]}"; return 1; }
}
refused() {
  local s="$1" n="$2" r o bad=()
  # MLflow's AI gateway keeps provider API keys; assistants, skills and MCP
  # servers are not offered either.
  for r in gatewaysecrets gatewayendpoints assistants skills mcpservers; do
    hl_cannot "$s" create "$r.mlflow.kubeflow.org" -n "$n" || bad+=("create $r")
    hl_cannot "$s" get "$r.mlflow.kubeflow.org" -n "$n" || bad+=("get $r")
  done
  for o in default kubeflow kube-system; do
    hl_cannot "$s" get "$X" -n "$o" || bad+=("get experiments in $o")
    hl_cannot "$s" create "$X" -n "$o" || bad+=("create experiments in $o")
  done
  (( ${#bad[@]} == 0 )) || { printf 'not refused: %s\n' "${bad[*]}"; return 1; }
}
# The server answers through the gateway, for anyone the gateway knows.
health() {
  local t
  t="$(kc -n default create token default --duration=10m)" || return 1
  printf 'Authorization: Bearer %s\n' "$t" > "$tmp/h"
  [[ "$(curl -s --noproxy '*' --max-time 10 -H "@$tmp/h" "$GW/mlflow/health")" == OK ]]
}

hl_check "MLflow server Available" available
hl_check "it runs images/mlflow-kubeflow at this commit's pins" our_image
hl_check "Secret mlflow-multi-user-s3 has both keys" secret_keys
hl_check "store user mlflow-multi-user holds the Secret's key alone, and is allowed mlpipeline/mlflow-multi-user/ alone" store_user
hl_check "the server's ClusterRole reads no Secrets (no per-namespace artifact credentials)" no_secret_reads
hl_check "only the ingress gateway reaches the server (AuthorizationPolicy mlflow, by mesh identity)" gateway_only
hl_check "no MLflowConfig CRD (a namespace cannot point MLflow at storage of its own)" no_config_crd

names=""
if users="$(hl_users)" && desired="$(printf '%s\n' "$users" | python3 -I "$HL_ROOT/components/dashboard/profiles.py")"; then
  names="$(jq -r '.items[].metadata.name' <<<"$desired")"
fi
listed() {
  [[ -n "$names" ]] || { echo "no list of who may log in, so no namespace to check"; return 1; }
  local n out rc=0 others o
  while read -r n; do
    out="$(allowed "system:serviceaccount:$n:default-editor" "$n")" || { echo "$n: $out"; rc=1; }
    out="$(refused "system:serviceaccount:$n:default-editor" "$n")" || { echo "$n: $out"; rc=1; }
    others="$(grep -vxF "$n" <<<"$names" || true)"
    while read -r o; do
      [[ -n "$o" ]] || continue
      if ! hl_cannot "system:serviceaccount:$n:default-editor" get "$X" -n "$o" || ! hl_cannot "system:serviceaccount:$n:default-editor" create "$X" -n "$o"; then
        echo "$n: its default-editor is not refused experiments in $o"; rc=1
      fi
    done <<<"$others"
  done <<<"$names"
  return "$rc"
}
hl_check "each listed person's namespace: its default-editor reads and writes experiments, registered models and datasets there, and is refused MLflow's AI gateway, assistants, skills and MCP servers, and experiments anywhere else" listed
hl_check "the server answers through the gateway (/mlflow/health)" health
if hl_gitops; then
  hl_check "Argo CD synced mlflow-multi-user at its branch's GitHub commit, and finds it healthy" hl_app_synced mlflow-multi-user
fi

if (( smoke )); then
  A=hl-smoke-ml-a B=hl-smoke-ml-b
  cleanup() {
    local p
    [[ -f "$tmp/state.json" ]] && HL_A="$A" HL_B="$B" python3 -I "$here/smoke/mlflow_smoke.py" "$tmp/state.json" "$GW" cleanup >/dev/null 2>&1 || true
    for p in "$A" "$B"; do
      kc delete profiles.kubeflow.org "$p" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    done
    for p in "$A" "$B"; do
      kc delete profiles.kubeflow.org "$p" --ignore-not-found --wait=true --timeout=180s >/dev/null 2>&1 || true
      kc -n default delete serviceaccount "$p-owner" "$p-viewer" --ignore-not-found >/dev/null 2>&1 || true
    done
    if kc -n kubeflow get deploy kubeflow-pipelines-profile-controller >/dev/null 2>&1; then
      kfp_store_forget "$A" "$B"
    fi
    rm -rf "$tmp"
  }
  trap cleanup EXIT
  cleanup; mkdir -m 700 "$tmp"
  kc wait --for=delete "namespace/$A" "namespace/$B" --timeout=180s >/dev/null 2>&1 || true

  profiles() {
    local p i
    for p in "$A" "$B"; do
      kc -n default create serviceaccount "$p-owner" >/dev/null && kc -n default label serviceaccount "$p-owner" "${HL_SMOKE_LABEL}=true" >/dev/null || return 1
      kc create -f - >/dev/null <<YAML || return 1
apiVersion: kubeflow.org/v1
kind: Profile
metadata: {name: $p, labels: {${HL_SMOKE_LABEL}: "true"}}
spec: {owner: {kind: User, name: "system:serviceaccount:default:$p-owner"}}
YAML
    done
    for (( i = 0; i < 90; i++ )); do
      dashboard_made "$A" "system:serviceaccount:default:$A-owner" && dashboard_made "$B" "system:serviceaccount:default:$B-owner" \
        && kc -n "$A" get serviceaccount default-editor >/dev/null 2>&1 && kc -n "$B" get serviceaccount default-editor >/dev/null 2>&1 \
        && kc -n "$A" get secret mlpipeline-minio-artifact >/dev/null 2>&1 && break
      sleep 2
    done
    (( i < 90 )) || { echo "the Profile controllers did not finish the two namespaces in 3 min"; return 1; }
    kc -n default create serviceaccount "$A-viewer" >/dev/null && kc -n default label serviceaccount "$A-viewer" "${HL_SMOKE_LABEL}=true" >/dev/null || return 1
    kc -n "$A" create rolebinding hl-smoke-viewer --clusterrole=kubeflow-view --serviceaccount="default:$A-viewer" >/dev/null || return 1
    # Tokens, straight into files no one else can read; curl takes its
    # header from a file, never from its command line.
    ( umask 077
      kc -n "$A" create token default-editor --duration=20m > "$tmp/token.a" \
        && kc -n "$B" create token default-editor --duration=20m > "$tmp/token.b" \
        && kc -n default create token "$A-viewer" --duration=20m > "$tmp/token.v" \
        && printf 'Authorization: Bearer %s\n' "$(cat "$tmp/token.a")" > "$tmp/hdr.a" ) || return 1
    # The server sees a new namespace through a watch: wait until it answers
    # in A as a workspace.
    for (( i = 0; i < 30; i++ )); do
      [[ "$(curl -s --noproxy '*' --max-time 10 -o /dev/null -w '%{http_code}' -H "@$tmp/hdr.a" \
            -H "X-MLFLOW-WORKSPACE: $A" -H 'Content-Type: application/json' -d '{"max_results": 1}' \
            "$GW/mlflow/api/2.0/mlflow/experiments/search")" == 200 ]] && return 0
      sleep 2
    done
    echo "MLflow did not take $A as a workspace in 1 min"; return 1
  }
  step() { HL_A="$A" HL_B="$B" python3 -I "$here/smoke/mlflow_smoke.py" "$tmp/state.json" "$GW" "$1"; }

  hl_check "smoke: two Profiles, a view-only contributor of A, and their service accounts' tokens" profiles
  if (( HL_LAST_OK )); then
    hl_check "smoke: A's default-editor, through the gateway, logs a run with a parameter and an artifact in workspace A and reads them back" step own
    hl_check "smoke: refused: B's default-editor reading A's experiment, run or artifact, or writing into A's run, asking in A or in B (also once B has an experiment of the same name); B's own works" step others
    hl_check "smoke: A's view-only contributor reads A's run and artifact, and is refused making an experiment or an artifact" step viewer
    hl_check "smoke: refused: a request without a workspace" step unscoped

    # Around the gateway: a pod in A (in the mesh, so it has an identity)
    # calls the server directly, claiming to be A's default-editor.
    direct() {
      local i ph got
      kc -n "$A" create -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata: {name: hl-smoke-direct, labels: {${HL_SMOKE_LABEL}: "true"}}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  activeDeadlineSeconds: 180
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: main
    image: $SMOKE_KUBECTL_IMAGE
    command: [sh, -c, 'sleep 5; echo "GOT=\$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 -H "kubeflow-userid: system:serviceaccount:$A:default-editor" -H "X-MLFLOW-WORKSPACE: $A" -H "Content-Type: application/json" -d "{}" http://mlflow.kubeflow:5000/mlflow/api/2.0/mlflow/experiments/search)"']
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
YAML
      for (( i = 0; i < 90; i++ )); do
        ph="$(kc -n "$A" get pod hl-smoke-direct -o jsonpath='{.status.phase}' 2>/dev/null || true)"
        [[ "$ph" == Succeeded || "$ph" == Failed ]] && break
        sleep 2
      done
      got="$(kc -n "$A" logs hl-smoke-direct -c main 2>/dev/null | sed -n 's/^GOT=//p')"
      # 403 from the server's sidecar (Istio's RBAC); an answer in the 2xx
      # range would mean the forged identity was believed.
      [[ "$got" == 403 ]] || { echo "the server's answer to a direct call: '${got:-none}' (phase $ph)"; return 1; }
    }
    hl_check "smoke: refused: a pod in A calling the server directly (not through the gateway) with a forged kubeflow-userid" direct

    # Around MLflow: A's own store credentials and MLflow's prefix.
    s3_walled() {
      local key i ph got
      key="$(python3 -I -c 'import json, sys; print("mlflow-multi-user/" + json.load(open(sys.argv[1]))["art_a"] + "/hello.txt")' "$tmp/state.json")" || return 1
      kc -n "$A" create -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata: {name: hl-smoke-s3, labels: {${HL_SMOKE_LABEL}: "true", sidecar.istio.io/inject: "false"}}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  activeDeadlineSeconds: 180
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: main
    image: $SMOKE_KUBECTL_IMAGE
    env:
    - {name: AWS_ACCESS_KEY_ID, valueFrom: {secretKeyRef: {name: mlpipeline-minio-artifact, key: accesskey}}}
    - {name: AWS_SECRET_ACCESS_KEY, valueFrom: {secretKeyRef: {name: mlpipeline-minio-artifact, key: secretkey}}}
    - {name: AWS_DEFAULT_REGION, value: us-east-1}
    - {name: HOME, value: /tmp}
    command: [sh, -c]
    args:
    - |
      s3() { aws --endpoint-url http://seaweedfs.kubeflow:8333 s3api "\$@" >/dev/null 2>&1 && echo yes || echo no; }
      echo "OWN=\$(s3 list-objects-v2 --bucket mlpipeline --prefix private-artifacts/$A/)"
      echo "GET=\$(s3 get-object --bucket mlpipeline --key '$key' /tmp/x)"
      echo "LIST=\$(aws --endpoint-url http://seaweedfs.kubeflow:8333 s3api list-objects-v2 --bucket mlpipeline --prefix mlflow-multi-user/ --query KeyCount --output text 2>/dev/null || echo denied)"
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
YAML
      for (( i = 0; i < 90; i++ )); do
        ph="$(kc -n "$A" get pod hl-smoke-s3 -o jsonpath='{.status.phase}' 2>/dev/null || true)"
        [[ "$ph" == Succeeded || "$ph" == Failed ]] && break
        sleep 2
      done
      got="$(kc -n "$A" logs hl-smoke-s3 2>/dev/null)"
      # The control: the key does work, on A's own prefix.
      grep -qx 'OWN=yes' <<<"$got" || { echo "A's store key does not even list A's own prefix, so its refusals prove nothing: $got"; return 1; }
      grep -qx 'GET=no' <<<"$got" || { echo "A's store key read MLflow's object: $got"; return 1; }
      grep -qE '^LIST=(denied|0|None)$' <<<"$got" || { echo "A's store key lists MLflow's prefix: $got"; return 1; }
    }
    hl_check "smoke: refused: A's own store key reading or listing MLflow's prefix (MLflow's RBAC is the only way to its artifacts)" s3_walled
  fi
fi

hl_verify_done
