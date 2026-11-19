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
#                       workspace is refused; A lists its artifacts and B
#                       cannot; B cannot register a model version reading A's
#                       artifacts; 200 MiB goes through and back without the
#                       server being evicted; pods in A that call the server
#                       directly, with a forged identity, are refused, in the
#                       mesh and out of it; A's own store key cannot read
#                       MLflow's prefix; and from a pod in A, as its
#                       default-editor, the MLflow client works through the
#                       gateway's in-cluster address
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
u = [i for i in c.get("identities", []) if i.get("name") == "mlflow_multi_user"]
if len(u) != 1: sys.exit("no store user mlflow_multi_user")
keys = [cr["accessKey"] for cr in u[0].get("credentials", [])]
if keys != [os.environ["HL_KEEP"]]: sys.exit("its keys are not the Secret'"'"'s one (%d keys)" % len(keys))
acts = sorted(u[0].get("actions", []))
want = sorted(a + ":mlpipeline/mlflow-multi-user/*" for a in ("Read", "Write", "List"))
if acts != want: sys.exit("its actions: %s" % acts)'
}
# The server's own service account, both ways (C7): what the integration
# needs, and none of what would let a compromised server reach further.
SERVER=system:serviceaccount:kubeflow:mlflow
server_rights() {
  local bad=() n
  hl_can "$SERVER" list namespaces || bad+=("cannot list namespaces")
  hl_can "$SERVER" create subjectaccessreviews.authorization.k8s.io || bad+=("cannot create subjectaccessreviews")
  hl_cannot "$SERVER" get secrets --all-namespaces || bad+=("reads Secrets in every namespace")
  for n in kubeflow default; do hl_cannot "$SERVER" get secrets -n "$n" || bad+=("reads Secrets in $n"); done
  hl_cannot "$SERVER" impersonate users || bad+=("impersonates users")
  hl_cannot "$SERVER" impersonate groups || bad+=("impersonates groups")
  hl_cannot "$SERVER" impersonate serviceaccounts || bad+=("impersonates service accounts")
  hl_cannot "$SERVER" create pods -n kubeflow || bad+=("creates pods")
  (( ${#bad[@]} == 0 )) || { printf '%s\n' "${bad[@]}"; return 1; }
}
# Its policy only walls it while its sidecar runs.
sidecar() {
  kc -n "$ns" get pods -l app.kubernetes.io/name=mlflow,app.kubernetes.io/component=server -o json | jq -e '
    (.items | length) == 1 and all(.items[]; ([(.spec.initContainers // [])[], .spec.containers[] | .name] | index("istio-proxy")) != null)' >/dev/null
}
network_wall() {
  kc -n "$ns" get networkpolicy mlflow -o json | jq -e '.spec.ingress[] | select(.ports == [{"protocol": "TCP", "port": 5000}])
    | .from == [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "istio-system"}}, "podSelector": {"matchLabels": {"app": "istio-ingressgateway"}}}]' >/dev/null
}
gateway_only() {
  kc -n "$ns" get authorizationpolicy.security.istio.io mlflow -o json | jq -e --arg p "$GATEWAY_SA" '
    .spec.action == "ALLOW" and .spec.rules == [{"from": [{"source": {"principals": [$p]}}]}]' >/dev/null
}
no_config_crd() { [[ -z "$(kc get crd mlflowconfigs.mlflow.kubeflow.org --ignore-not-found -o name)" ]]; }
# mlflow_may USER VERB RESOURCE NAMESPACE: Kubernetes' answer to the
# question MLflow asks (a SubjectAccessReview naming the user alone, with no
# groups, on a mlflow.kubeflow.org pseudo-resource). Prints true or false.
# Not `kubectl auth can-i`: it answers no for a resource no API serves, and
# adds a service account's groups, which MLflow does not send.
mlflow_may() {
  printf '{"apiVersion":"authorization.k8s.io/v1","kind":"SubjectAccessReview","spec":{"user":"%s","resourceAttributes":{"group":"mlflow.kubeflow.org","resource":"%s","verb":"%s","namespace":"%s"}}}' \
    "$1" "$3" "$2" "$4" | kc create -f - -o jsonpath='{.status.allowed}'
}
mlflow_can() { [[ "$(mlflow_may "$@")" == true ]]; }
mlflow_cannot() { [[ "$(mlflow_may "$@")" == false ]]; }
# allowed SUBJECT NAMESPACE / refused SUBJECT NAMESPACE (C7).
allowed() {
  local s="$1" n="$2" r v bad=()
  for r in experiments registeredmodels datasets; do
    for v in get list create update delete; do mlflow_can "$s" "$v" "$r" "$n" || bad+=("$v $r"); done
  done
  (( ${#bad[@]} == 0 )) || { printf 'not allowed: %s\n' "${bad[*]}"; return 1; }
}
refused() {
  local s="$1" n="$2" r o bad=()
  # MLflow's AI gateway keeps provider API keys; assistants, skills and MCP
  # servers are not offered either.
  for r in gatewaysecrets gatewayendpoints assistants skills mcpservers; do
    mlflow_cannot "$s" create "$r" "$n" || bad+=("create $r")
    mlflow_cannot "$s" get "$r" "$n" || bad+=("get $r")
  done
  for o in default kubeflow kube-system; do
    mlflow_cannot "$s" get experiments "$o" || bad+=("get experiments in $o")
    mlflow_cannot "$s" create experiments "$o" || bad+=("create experiments in $o")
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
hl_check "store user mlflow_multi_user holds the Secret's key alone, and is given mlpipeline/mlflow-multi-user/ alone" store_user
hl_check "the server's service account lists namespaces and asks access reviews, and is refused Secrets, impersonation and pods" server_rights
hl_check "only the ingress gateway reaches the server: AuthorizationPolicy mlflow admits its mesh identity alone" gateway_only
hl_check "... and the server runs its sidecar, which enforces that policy" sidecar
hl_check "... and NetworkPolicy mlflow admits the gateway's pods alone to port 5000" network_wall
steps_to_gateway() {
  kc -n istio-system get networkpolicy allow-profile-pods-to-gateway -o json | jq -e '.spec.ingress == [{"from": [{"namespaceSelector":
    {"matchLabels": {"app.kubernetes.io/part-of": "kubeflow-profile"}}}], "ports": [{"protocol": "TCP", "port": 8080}]}]' >/dev/null
}
hl_check "pods of Profile namespaces (only) may reach the gateway's listener, as a pipeline step needs (NetworkPolicy istio-system/allow-profile-pods-to-gateway)" steps_to_gateway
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
      if ! mlflow_cannot "system:serviceaccount:$n:default-editor" get experiments "$o" || ! mlflow_cannot "system:serviceaccount:$n:default-editor" create experiments "$o"; then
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
    hl_check "smoke: A lists its run's artifacts through MLflow; B is refused them, in either workspace" step list
    hl_check "smoke: refused: B registering a model version that would read A's artifacts (an s3:// source, A's run's artifact root, a runs: URI of A's run); A registers its own and reads it back" step model
    # The server stages a proxied artifact whole in /tmp: a big one must not
    # evict it.
    big() {
      local before after
      before="$(kc -n "$ns" get pods -l app.kubernetes.io/name=mlflow,app.kubernetes.io/component=server -o jsonpath='{.items[0].metadata.uid} {.items[0].status.containerStatuses[?(@.name=="mlflow")].restartCount}')"
      step big || return 1
      after="$(kc -n "$ns" get pods -l app.kubernetes.io/name=mlflow,app.kubernetes.io/component=server -o jsonpath='{.items[0].metadata.uid} {.items[0].status.containerStatuses[?(@.name=="mlflow")].restartCount}')"
      [[ "$before" == "$after" ]] || { echo "the server was replaced or restarted: $before -> $after"; return 1; }
    }
    hl_check "smoke: A uploads 200 MiB through MLflow and reads it back; the server is neither restarted nor evicted" big

    # run_pod NAME SCRIPT [MESH] [SA] [IMAGE]: a pod in A that runs SCRIPT
    # once; its log in $tmp/NAME.log. MESH false takes it out of the mesh.
    run_pod() {
      local name="$1" script="$2" mesh="${3:-true}" sa="${4:-}" image="${5:-$SMOKE_KUBECTL_IMAGE}" i ph
      kc -n "$A" delete pod "$name" --ignore-not-found --wait=true >/dev/null 2>&1 || true
      HL_NAME="$name" HL_SCRIPT="$script" HL_MESH="$mesh" HL_SA="$sa" HL_IMAGE="$image" HL_LABEL="$HL_SMOKE_LABEL" python3 -I -c '
import json, os
spec = {"restartPolicy": "Never", "activeDeadlineSeconds": 300,
        "securityContext": {"runAsNonRoot": True, "runAsUser": 1000, "seccompProfile": {"type": "RuntimeDefault"}},
        "containers": [{"name": "main", "image": os.environ["HL_IMAGE"], "command": ["sh", "-c", os.environ["HL_SCRIPT"]],
                        "env": [{"name": "HOME", "value": "/tmp"}],
                        "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}}]}
if os.environ["HL_SA"]:
    spec["serviceAccountName"] = os.environ["HL_SA"]
else:
    spec["automountServiceAccountToken"] = False
labels = {os.environ["HL_LABEL"]: "true"}
if os.environ["HL_MESH"] == "false":
    labels["sidecar.istio.io/inject"] = "false"
print(json.dumps({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": os.environ["HL_NAME"], "labels": labels}, "spec": spec}))' \
        | kc -n "$A" create -f - >/dev/null || return 1
      for (( i = 0; i < 150; i++ )); do
        ph="$(kc -n "$A" get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
        [[ "$ph" == Succeeded || "$ph" == Failed ]] && break
        sleep 2
      done
      kc -n "$A" logs "$name" -c main > "$tmp/$name.log" 2>/dev/null || true
      [[ "$ph" == Succeeded ]] || { echo "pod $name: phase ${ph:-none}: $(tail -3 "$tmp/$name.log")"; return 1; }
    }

    # Around the gateway: pods in A call the server directly, claiming to be
    # A's default-editor. The NetworkPolicy drops it (no answer, 000), or
    # past it Istio refuses it (403); a 2xx would mean the forged identity
    # was believed. The control, from the same pod: the gateway answers.
    # shellcheck disable=SC2016   # expanded in the pod, not here
    forge='code=$(curl -s -o /tmp/body -w "%{http_code}" --max-time 10 -H "kubeflow-userid: system:serviceaccount:'"$A"':default-editor" -H "X-MLFLOW-WORKSPACE: '"$A"'" -H "Content-Type: application/json" -d "{}" http://mlflow.kubeflow:5000/mlflow/api/2.0/mlflow/experiments/search); echo "GOT=$code"; echo "CTRL=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 http://istio-ingressgateway.istio-system/mlflow/health)"'
    direct() {
      local name mesh got ctrl
      for name in hl-smoke-direct hl-smoke-direct-plain; do
        mesh=true; [[ "$name" == *-plain ]] && mesh=false
        run_pod "$name" "sleep 5; $forge" "$mesh" || return 1
        got="$(sed -n 's/^GOT=//p' "$tmp/$name.log")"; ctrl="$(sed -n 's/^CTRL=//p' "$tmp/$name.log")"
        [[ "$ctrl" =~ ^(200|302|401|403)$ ]] || { echo "$name: the gateway did not answer this pod ($ctrl), so its refusal proves nothing"; return 1; }
        [[ "$got" == 403 || "$got" == 000 ]] || { echo "$name (mesh $mesh): the server answered $got"; return 1; }
      done
    }
    hl_check "smoke: refused: pods in A calling the server directly with a forged kubeflow-userid, in the mesh and out of it (each reaching the gateway, the control)" direct

    # Around MLflow: A's own store key and MLflow's prefix. The object is
    # first found where MLflow put it (the control), then asked for with A's key.
    s3_walled() {
      local key got
      key="$(python3 -I -c 'import json, sys; print("mlflow-multi-user/" + json.load(open(sys.argv[1]))["art_a"] + "/hello.txt")' "$tmp/state.json")" || return 1
      printf 'fs.ls -l /buckets/mlpipeline/%s\n' "$key" | kc -n "$ns" exec -i deploy/seaweedfs -c seaweedfs -- weed shell 2>/dev/null | grep -q 'hello.txt' \
        || { echo "MLflow's artifact is not at $key, so a refusal there would prove nothing"; return 1; }
      cat > "$tmp/s3.sh" <<SH
s3() { aws --endpoint-url http://seaweedfs.kubeflow:8333 s3api "\$@" >/dev/null 2>&1 && echo yes || echo no; }
echo "OWN=\$(s3 list-objects-v2 --bucket mlpipeline --prefix private-artifacts/$A/)"
echo "GET=\$(s3 get-object --bucket mlpipeline --key '$key' /tmp/x)"
echo "LIST=\$(s3 list-objects-v2 --bucket mlpipeline --prefix mlflow-multi-user/)"
SH
      HL_S3="$(cat "$tmp/s3.sh")" run_pod_s3 || return 1
      got="$(cat "$tmp/hl-smoke-s3.log")"
      grep -qx 'OWN=yes' <<<"$got" || { echo "A's store key does not even list A's own prefix, so its refusals prove nothing: $got"; return 1; }
      grep -qx 'GET=no' <<<"$got" || { echo "A's store key read MLflow's object: $got"; return 1; }
      grep -qx 'LIST=no' <<<"$got" || { echo "A's store key lists MLflow's prefix: $got"; return 1; }
    }
    # The same pod, with A's store credentials in its environment.
    run_pod_s3() {
      local i ph
      kc -n "$A" delete pod hl-smoke-s3 --ignore-not-found --wait=true >/dev/null 2>&1 || true
      HL_SCRIPT="$HL_S3" HL_IMAGE="$SMOKE_KUBECTL_IMAGE" HL_LABEL="$HL_SMOKE_LABEL" python3 -I -c '
import json, os
ref = lambda k: {"valueFrom": {"secretKeyRef": {"name": "mlpipeline-minio-artifact", "key": k}}}
print(json.dumps({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "hl-smoke-s3", "labels": {os.environ["HL_LABEL"]: "true", "sidecar.istio.io/inject": "false"}},
  "spec": {"restartPolicy": "Never", "activeDeadlineSeconds": 300, "automountServiceAccountToken": False,
    "securityContext": {"runAsNonRoot": True, "runAsUser": 1000, "seccompProfile": {"type": "RuntimeDefault"}},
    "containers": [{"name": "main", "image": os.environ["HL_IMAGE"], "command": ["sh", "-c", os.environ["HL_SCRIPT"]],
      "env": [{"name": "AWS_ACCESS_KEY_ID", **ref("accesskey")}, {"name": "AWS_SECRET_ACCESS_KEY", **ref("secretkey")},
              {"name": "AWS_DEFAULT_REGION", "value": "us-east-1"}, {"name": "HOME", "value": "/tmp"}],
      "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}}]}}))' \
        | kc -n "$A" create -f - >/dev/null || return 1
      for (( i = 0; i < 150; i++ )); do
        ph="$(kc -n "$A" get pod hl-smoke-s3 -o jsonpath='{.status.phase}' 2>/dev/null || true)"
        [[ "$ph" == Succeeded || "$ph" == Failed ]] && break
        sleep 2
      done
      kc -n "$A" logs hl-smoke-s3 > "$tmp/hl-smoke-s3.log" 2>/dev/null || true
      [[ "$ph" == Succeeded ]]
    }
    hl_check "smoke: refused: A's own store key reading or listing MLflow's prefix, where MLflow's artifact is (MLflow's RBAC is the only way to its artifacts)" s3_walled

    # From a user's namespace, as a pipeline step would: the MLflow client in
    # a pod in A, as A's default-editor, through the gateway's in-cluster
    # address with the pod's own token. A new experiment name each run: the
    # one deleted last time is only soft-deleted, MLflow keeps a workspace's
    # data after its namespace goes, and a deleted name cannot be set again.
    client_py='import mlflow, os, tempfile
os.environ["MLFLOW_TRACKING_TOKEN"] = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
mlflow.set_tracking_uri("http://istio-ingressgateway.istio-system/mlflow")
mlflow.set_workspace("'"$A"'")
mlflow.set_experiment("hl-smoke-client-'"$(date +%s)"'")
with mlflow.start_run() as run:
    mlflow.log_param("from", "pod")
    p = os.path.join(tempfile.mkdtemp(), "c.txt"); open(p, "w").write("from a pod\n")
    mlflow.log_artifact(p)
got = mlflow.get_run(run.info.run_id).data.params["from"]
back = open(mlflow.artifacts.download_artifacts(run_id=run.info.run_id, artifact_path="c.txt")).read()
assert (got, back) == ("pod", "from a pod\n"), (got, back)
mlflow.delete_experiment(run.info.experiment_id)
print("CLIENT-OK")'
    client() {
      run_pod hl-smoke-client "python -c '$client_py'" true default-editor "$("$HL_ROOT/images/mlflow-kubeflow/build.sh" --print-image)" \
        || { tail -5 "$tmp/hl-smoke-client.log"; return 1; }
      grep -qx CLIENT-OK "$tmp/hl-smoke-client.log" || { tail -5 "$tmp/hl-smoke-client.log"; return 1; }
    }
    hl_check "smoke: from a pod in A, as its default-editor: the MLflow client through the gateway's in-cluster address logs a run with a parameter and an artifact, and reads them back" client
  fi
fi

hl_verify_done
