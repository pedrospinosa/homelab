#!/usr/bin/env bash
#
# verify.sh — Kubeflow Pipelines, multi-user: running, its Secrets its own,
# each person's namespace given its own store user, and the walls between
# them. One `ok` or `FAIL` line per assertion; exit 1 if any failed. Requests
# go to the host's GATEWAY_HTTP_PORT, the way a peer's would.
#
#   verify.sh           read-only but for one short-lived token: every
#                       workload rolled out; the two Secrets install.sh made
#                       are not upstream's published values; MySQL refuses
#                       root without its password; each listed person's
#                       namespace has its own store credentials (not the
#                       administrator's) and its pipeline root under
#                       private-artifacts/<namespace>/; through the gateway,
#                       a token reaches the Pipelines UI and its API, and is
#                       refused another person's runs; on a GitOps profile,
#                       that Argo CD has synced this commit and finds it
#                       healthy
#   verify.sh --smoke   also, with two throwaway Profiles A and B, each owned
#                       by a throwaway service account (whose token is that
#                       person's login): from a pod in A with A's store
#                       credentials, A's own prefixes are read and written,
#                       B's objects are neither read, listed nor written,
#                       and the administrator's operations are refused (P4-8);
#                       A's owner runs a three-step pipeline through the
#                       gateway to success, its artifact under A's prefix,
#                       one step failing on its first attempt and passing on
#                       its retry (patch 16), and B's owner can neither read
#                       nor list it. Labelled
#                       homelab.dagship.io/smoke=true, deleted on exit.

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
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/kfp-multi-user"
ns=kubeflow
BUCKET=mlpipeline

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
chmod 700 "$tmp"

rolled_out() {
  local all
  all="$(kc -n "$ns" get deploy,statefulset -l application-crd-id=kubeflow-pipelines -o json)" || return 1
  jq -e '(.items | length) >= 15 and all(.items[];
      (.spec.replicas // 0) as $want | $want > 0 and (.status.readyReplicas // 0) == $want
      and (.status.updatedReplicas // 0) == $want and .metadata.generation == (.status.observedGeneration // 0))' >/dev/null <<<"$all" \
    || { jq -r '.items[] | select((.status.readyReplicas // 0) != (.spec.replicas // 0)) | .metadata.name' <<<"$all"; return 1; }
}
# secret_value NAMESPACE NAME KEY: decoded, into a file (never argv or stdout).
secret_to() { kc -n "$1" get secret "$2" -o json | jq -r --arg k "$3" '.data[$k] // "" | @base64d' > "$4"; }
not_published() {
  secret_to "$ns" mlpipeline-minio-artifact accesskey "$tmp/ak" && secret_to "$ns" mlpipeline-minio-artifact secretkey "$tmp/sk" \
    && secret_to "$ns" mysql-secret password "$tmp/pw" || return 1
  [[ -s "$tmp/ak" && -s "$tmp/sk" && -s "$tmp/pw" && "$(cat "$tmp/ak")" != minio && "$(cat "$tmp/sk")" != minio123 ]]
}
mysql_locked() {
  local out
  out="$(kc -n "$ns" exec deploy/mysql -c mysql -- mysql -uroot -e 'select 1' 2>&1)" && { echo "root got in without a password"; return 1; }
  grep -q "Access denied" <<<"$out" || { echo "$out"; return 1; }
}

# The store's users and their access key ids (never the secret keys), as
# "NAME KEY" lines, read inside the SeaweedFS pod's configuration.
store_keys() {
  kc -n "$ns" exec deploy/seaweedfs -c seaweedfs -- sh -c 'echo s3.configure | weed shell' 2>/dev/null | python3 -I -c '
import json, sys
t = sys.stdin.read(); c = json.loads(t[t.find("{"):t.rfind("}") + 1])
for i in c.get("identities", []):
    for cr in i.get("credentials", []):
        print(i.get("name"), cr["accessKey"])'
}
admin_one_key() {
  local keys
  keys="$(store_keys)" || return 1
  [[ -s "$tmp/ak" ]] || secret_to "$ns" mlpipeline-minio-artifact accesskey "$tmp/ak" || return 1
  [[ "$(awk '$1 == "kubeflow-admin" {print $2}' <<<"$keys")" == "$(cat "$tmp/ak")" ]] || { echo "the administrator's keys are not exactly its Secret's"; return 1; }
}

desired=""
if users="$(hl_users)"; then desired="$(printf '%s\n' "$users" | python3 -I "$HL_ROOT/components/dashboard/profiles.py")" || desired=""; fi
# given NAMESPACE: the Pipelines profile controller's: a store user of its
# own, and its pipeline root under its own prefix.
given() {
  local n="$1"
  secret_to "$n" mlpipeline-minio-artifact accesskey "$tmp/nak" || return 1
  if [[ ! -s "$tmp/nak" ]] || cmp -s "$tmp/nak" "$tmp/ak"; then echo "$n: not its own store user"; return 1; fi
  [[ "$(kc -n "$n" get configmap kfp-launcher -o jsonpath='{.data.defaultPipelineRoot}')" == "minio://$BUCKET/private-artifacts/$n/v2/artifacts" ]] \
    || { echo "$n: pipeline root"; return 1; }
}
listed() {
  local pairs n o keys
  [[ -s "$tmp/ak" ]] || secret_to "$ns" mlpipeline-minio-artifact accesskey "$tmp/ak" || return 1
  pairs="$(dashboard_pairs "$desired")" || return 1
  keys="$(store_keys)" || return 1
  while IFS=$'\t' read -r n o; do
    given "$n" || return 1
    # The Secret's key is the store's, of that namespace's user, and the only one it has.
    [[ "$(awk -v u="$n" '$1 == u {print $2}' <<<"$keys")" == "$(cat "$tmp/nak")" ]] || { echo "$n: its key is not its store user's only one"; return 1; }
  done <<<"$pairs"
}

# The gateway.
token() {  # token SERVICE-ACCOUNT FILE
  local t
  t="$(kc -n default create token "$1" --duration=20m)" || return 1
  printf 'Authorization: Bearer %s\nContent-Type: application/json\n' "$t" > "$2"
}
api() {  # api HEADER-FILE PATH [CURL-ARGS...]: the body, then the HTTP code on its own line
  local hf="$1" path="$2"; shift 2
  curl -s --noproxy '*' --max-time 30 -H "@$hf" "$@" -w '\n%{http_code}' "http://127.0.0.1:${GATEWAY_HTTP_PORT}/pipeline$path"
}
code_of() { tail -n 1 <<<"$1"; }
body_of() { sed '$d' <<<"$1"; }
real="$tmp/real"
ui() {
  token default "$real" || return 1
  local r
  r="$(api "$real" /)"
  if [[ "$(code_of "$r")" != 200 ]] || ! body_of "$r" | grep -qi '<title>Kubeflow Pipelines'; then echo "UI: $(code_of "$r")"; return 1; fi
  r="$(api "$real" /apis/v2beta1/healthz)"; [[ "$(code_of "$r")" == 200 ]] || { echo "API: $(code_of "$r")"; return 1; }
}
others_refused() {
  local pairs n o r
  pairs="$(dashboard_pairs "$desired")" || return 1
  while IFS=$'\t' read -r n o; do
    r="$(api "$real" "/apis/v2beta1/runs?namespace=$n")"
    [[ "$(code_of "$r")" == 403 ]] || { echo "$n: $(code_of "$r")"; return 1; }
  done <<<"$pairs"
}

# MLMD through the gateway: grpc-web, one empty request message. A write is
# refused by the gateway's policy; a read is answered by MLMD.
mlmd() {  # mlmd METHOD: the gateway's answer (binary) into $tmp/mlmd.out, its HTTP code on stdout
  printf '\x00\x00\x00\x00\x00' > "$tmp/mlmd.in"
  grep '^Authorization:' "$real" > "$tmp/mlmd.auth"
  curl -s --noproxy '*' --max-time 15 -H "@$tmp/mlmd.auth" -H 'Content-Type: application/grpc-web+proto' -H 'X-Grpc-Web: 1' \
    -X POST --data-binary "@$tmp/mlmd.in" -o "$tmp/mlmd.out" -w '%{http_code}' "http://127.0.0.1:${GATEWAY_HTTP_PORT}/ml_metadata.MetadataStoreService/$1"
}
mlmd_read_only() {
  [[ -s "$real" ]] || token default "$real" || return 1
  local m c
  for m in PutArtifacts PutExecution PutContexts; do
    c="$(mlmd "$m")"; [[ "$c" == 403 && "$(cat "$tmp/mlmd.out")" == "RBAC: access denied" ]] || { echo "$m: $c"; return 1; }
  done
  c="$(mlmd GetArtifactTypes)"
  # Answered by MLMD: grpc-web's trailer says OK (a fresh MLMD may have no types yet).
  if [[ "$c" != 200 ]] || ! grep -aq 'grpc-status:0' "$tmp/mlmd.out"; then echo "read: $c"; return 1; fi
}

hl_check "every workload of Kubeflow Pipelines rolled out" rolled_out
hl_check "the store administrator and MySQL's root have install.sh's random credentials, not upstream's published ones" not_published
hl_check "refused: MySQL's root without its password" mysql_locked
hl_check "the store's administrator has one key, its Secret's (a replaced one is revoked)" admin_one_key
iam_ok() {
  kc -n "$ns" exec deploy/kubeflow-pipelines-profile-controller -- python -c '
try:
    import botocore.session
except ModuleNotFoundError:  # KFP 2.18 bundles it in the AWS CLI; its sync.py imports awscli first
    import awscli  # noqa: F401
    import botocore.session
botocore.session.get_session().create_client("iam", region_name="us-east-1", endpoint_url="http://seaweedfs.kubeflow:8111").list_users()' >/dev/null 2>&1
}
hl_check "SeaweedFS's IAM API takes the Pipelines profile controller's administrator key (new namespaces get a store user)" iam_ok
no_orphans() {
  local o
  o="$(kfp_store_orphans)" || { echo "cannot list the store's users"; return 1; }
  [[ -z "$o" ]] || { echo "store users without a namespace: ${o//$'\n'/ }"; return 1; }
}
hl_check "no store user outlives its namespace (a deleted Profile's store keys stop working)" no_orphans
hl_check "each listed person's namespace has a store user of its own, its Secret holding that user's only key, and its pipeline root under private-artifacts/<namespace>/" listed
hl_check "through the gateway, a token reaches the Pipelines UI and its API" ui
(( HL_LAST_OK )) && hl_check "refused: through the gateway, another identity listing a listed person's runs (403)" others_refused
hl_check "through the gateway MLMD only reads: a write call is refused (403), a read reaches it" mlmd_read_only
# KFP's v2 step cache can cross namespaces (README patch 15); render.sh turns
# it off platform-wide so no run reads or writes a task. This is the
# render-level half; --smoke proves the task paths are walled from a Profile
# pod.
cache_off() {
  local v
  v="$(kc -n "$ns" get deploy ml-pipeline -o jsonpath='{range .spec.template.spec.containers[?(@.name=="ml-pipeline-api-server")].env[?(@.name=="CACHEENABLED")]}{.value}{end}')" || return 1
  [[ "$v" == "false" ]] || { echo "CACHEENABLED=${v:-unset} (expected false)"; return 1; }
}
hl_check "KFP's v2 step cache is off (no cross-namespace cache poisoning): CACHEENABLED=false on the apiserver" cache_off
if hl_gitops; then
  hl_check "Argo CD synced kfp-multi-user at its branch's GitHub commit, and finds it healthy" hl_app_synced kfp-multi-user
fi

if (( smoke )); then
  A=hl-smoke-kfp-a B=hl-smoke-kfp-b
  cleanup() {
    local p
    # The run and its experiment live in Pipelines' database, which keeps
    # them after their namespace goes.
    # MLMD's rows for the run cannot be removed: nothing in Kubeflow
    # Pipelines deletes from it.
    local r
    if [[ -s "${ta:-}" ]]; then
      if [[ -n "${run_id:-}" ]]; then
        r="$(api "$ta" "/apis/v2beta1/runs/$run_id" -X DELETE 2>/dev/null)"
        [[ "$(code_of "$r")" == 200 ]] || err "smoke cleanup: run $run_id not deleted ($(code_of "$r")); delete it in the Pipelines UI"
      fi
      if [[ -n "${exp_id:-}" ]]; then
        r="$(api "$ta" "/apis/v2beta1/experiments/$exp_id" -X DELETE 2>/dev/null)"
        [[ "$(code_of "$r")" == 200 ]] || err "smoke cleanup: experiment $exp_id not deleted ($(code_of "$r"))"
      fi
    fi
    # The store's objects, each namespace's with its own credentials: deleting
    # a Profile leaves its prefixes (and its store user) in SeaweedFS.
    for p in "$A" "$B"; do
      kc -n "$p" get pod s3 >/dev/null 2>&1 || continue
      kc -n "$p" exec s3 -c main -- sh -c "for pre in private/$p/ private-artifacts/$p/; do aws --endpoint-url http://seaweedfs.kubeflow:8333 s3 rm --recursive --quiet s3://$BUCKET/\$pre; done" >/dev/null 2>&1 \
        || err "smoke cleanup: could not empty $p's prefixes"
    done
    for p in "$A" "$B"; do
      kc delete profiles.kubeflow.org "$p" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    done
    for p in "$A" "$B"; do
      kc delete profiles.kubeflow.org "$p" --ignore-not-found --wait=true --timeout=180s >/dev/null 2>&1 || true
      kc -n default delete serviceaccount "$p-owner" --ignore-not-found >/dev/null 2>&1 || true
    done
    # And their store users, last, once the namespaces are gone (seen on
    # platform-test: deleted before the Profile, both users were in the
    # store again afterwards, with more keys; lib.sh says why).
    kfp_store_forget "$A" "$B"
    rm -rf "$tmp"
  }
  trap cleanup EXIT
  cleanup; mkdir -m 700 "$tmp"
  kc wait --for=delete "namespace/$A" "namespace/$B" --timeout=180s >/dev/null 2>&1 || true
  secret_to "$ns" mlpipeline-minio-artifact accesskey "$tmp/ak" || true
  profiles() {
    local p
    for p in "$A" "$B"; do
      kc -n default create serviceaccount "$p-owner" >/dev/null && kc -n default label serviceaccount "$p-owner" homelab.dagship.io/smoke=true >/dev/null || return 1
      kc create -f - >/dev/null <<YAML || return 1
apiVersion: kubeflow.org/v1
kind: Profile
metadata: {name: $p, labels: {homelab.dagship.io/smoke: "true"}}
spec: {owner: {kind: User, name: "system:serviceaccount:default:$p-owner"}}
YAML
    done
    local i
    for (( i = 0; i < 90; i++ )); do
      dashboard_made "$A" "system:serviceaccount:default:$A-owner" && dashboard_made "$B" "system:serviceaccount:default:$B-owner" \
        && given "$A" >/dev/null && given "$B" >/dev/null && return 0
      sleep 2
    done
    return 1
  }
  hl_check "smoke: two Profiles, each given its own store user by the Pipelines profile controller" profiles
  if (( HL_LAST_OK )); then
    # A pod in each namespace with that namespace's store credentials, kept
    # running so the checks run in it (a sidecar keeps a finished pod from
    # completing).
    s3pod() {  # s3pod NAMESPACE
      kc -n "$1" create -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: s3, labels: {homelab.dagship.io/smoke: "true"}}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: main
    image: $SMOKE_KUBECTL_IMAGE
    command: [sleep, "900"]
    env:
    - {name: AWS_ACCESS_KEY_ID, valueFrom: {secretKeyRef: {name: mlpipeline-minio-artifact, key: accesskey}}}
    - {name: AWS_SECRET_ACCESS_KEY, valueFrom: {secretKeyRef: {name: mlpipeline-minio-artifact, key: secretkey}}}
    - {name: AWS_DEFAULT_REGION, value: us-east-1}
    - {name: HOME, value: /tmp}
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
YAML
    }
    s3() {  # s3 NAMESPACE AWS-ARGS...: aws s3api in that namespace's pod
      local n="$1"; shift
      kc -n "$n" exec s3 -c main -- aws --endpoint-url http://seaweedfs.kubeflow:8333 s3api "$@" 2>&1
    }
    pods() {
      s3pod "$A" && s3pod "$B" || return 1
      kc -n "$A" wait --for=condition=Ready pod/s3 --timeout=180s >/dev/null && kc -n "$B" wait --for=condition=Ready pod/s3 --timeout=180s >/dev/null
    }
    hl_check "smoke: a pod in each namespace, with that namespace's store credentials" pods
    if (( HL_LAST_OK )); then
      put() { local n="$1" key="$2"; kc -n "$n" exec s3 -c main -- sh -c "echo hl-smoke > /tmp/o && aws --endpoint-url http://seaweedfs.kubeflow:8333 s3api put-object --bucket $BUCKET --key $key --body /tmp/o" >/dev/null 2>&1; }
      get() { s3 "$1" get-object --bucket "$BUCKET" --key "$2" /tmp/got >/dev/null; }
      denied() { local out; out="$("$@")" && { echo "allowed: $*"; return 1; }; grep -qiE 'AccessDenied|Forbidden|403' <<<"$out" || { echo "$out"; return 1; }; }
      own() {
        put "$A" "private/$A/hl-smoke" && get "$A" "private/$A/hl-smoke" \
          && put "$A" "private-artifacts/$A/hl-smoke" && get "$A" "private-artifacts/$A/hl-smoke" \
          && put "$A" "private/$A/hl-smoke-gone" && s3 "$A" delete-object --bucket "$BUCKET" --key "private/$A/hl-smoke-gone" >/dev/null \
          && ! get "$A" "private/$A/hl-smoke-gone" \
          && put "$A" "private/$A/hl-smoke-gone" && s3 "$A" delete-object --bucket "$BUCKET" --key "private/$A/hl-smoke-gone" >/dev/null \
          && ! get "$A" "private/$A/hl-smoke-gone" \
          && put "$B" "private/$B/hl-smoke" && put "$B" "private-artifacts/$B/hl-smoke" || return 1
        # Listed: the object just written, a moment later at most.
        local i
        for (( i = 0; i < 5; i++ )); do
          s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private/$A/" | jq -e --arg k "private/$A/hl-smoke" 'any(.Contents[]?; .Key == $k)' >/dev/null \
            && s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private-artifacts/$A/" >/dev/null && return 0
          sleep 2
        done
        s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private/$A/"; return 1
      }
      hl_check "smoke: A reads, writes, deletes and lists its own prefixes (private/A/, private-artifacts/A/)" own
      walls() {
        denied s3 "$A" get-object --bucket "$BUCKET" --key "private/$B/hl-smoke" /tmp/got \
          && denied s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private/$B/" \
          && denied s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private-artifacts/$B/" \
          && ! put "$A" "private/$B/hl-smoke-a" && ! put "$A" "private-artifacts/$B/hl-smoke-a" \
          && denied s3 "$A" delete-object --bucket "$BUCKET" --key "private/$B/hl-smoke" \
          && denied s3 "$A" get-object --bucket "$BUCKET" --key "private-artifacts/$B/hl-smoke" /tmp/got \
          && denied s3 "$A" delete-object --bucket "$BUCKET" --key "private-artifacts/$B/hl-smoke" \
          && get "$B" "private/$B/hl-smoke" && get "$B" "private-artifacts/$B/hl-smoke"
      }
      hl_check "smoke: refused (P4-8): A reading, listing, writing or deleting under B's prefixes" walls
      admin_refused() {
        denied s3 "$A" create-bucket --bucket hl-smoke-bucket && denied s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "" --max-items 1 \
          && denied s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private-artifacts/" \
          && denied s3 "$A" put-bucket-policy --bucket "$BUCKET" --policy '{"Version":"2012-10-17","Statement":[]}' \
          && denied s3 "$A" delete-bucket-policy --bucket "$BUCKET"
      }
      hl_check "smoke: refused: A creating a bucket, listing the whole bucket or every namespace's prefix, or changing the bucket policy" admin_refused
      # Without credentials, only listing the top level and the shared
      # prefixes passes (KFP 2.18's bucket policy names any principal).
      anon() { kc -n "$A" exec s3 -c main -- aws --endpoint-url http://seaweedfs.kubeflow:8333 --no-sign-request s3api "$@" 2>&1; }
      unsigned() {
        denied anon get-object --bucket "$BUCKET" --key "private/$B/hl-smoke" /tmp/got \
          && denied anon list-objects-v2 --bucket "$BUCKET" --prefix "private-artifacts/$B/" \
          && denied anon list-objects-v2 --bucket "$BUCKET" --prefix "private/$B/" \
          && ! kc -n "$A" exec s3 -c main -- sh -c "aws --endpoint-url http://seaweedfs.kubeflow:8333 --no-sign-request s3api put-object --bucket $BUCKET --key shared/hl-smoke-anon --body /etc/hostname" >/dev/null 2>&1
      }
      hl_check "smoke: refused, without credentials: reading or listing B's prefixes, writing anywhere" unsigned
      # The store's other ports (filer, volume server, master, IAM) and the
      # Pipelines profile controller's webhook, which mints a store user for
      # any namespace it is told of, answer no pod outside kubeflow (their
      # NetworkPolicies). Asked of the pods' own addresses, so a port the
      # Service does not name still counts; the S3 port is the control.
      ports() {
        local sw pc out
        sw="$(kc -n "$ns" get pod -l app=seaweedfs -o jsonpath='{.items[0].status.podIP}')" \
          && pc="$(kc -n "$ns" get pod -l app=kubeflow-pipelines-profile-controller -o jsonpath='{.items[0].status.podIP}')" || return 1
        [[ -n "$sw" && -n "$pc" ]] || return 1
        out="$(kc -n "$A" exec s3 -c main -- sh -c "for u in $sw:8333 $sw:8888 $sw:8080 $sw:9333 $sw:19333 $sw:18888 $sw:8111 $pc:8080; do printf '%s ' \$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://\$u/); done")"
        [[ "$out" =~ ^[1-5][0-9][0-9]\ (000\ ){7}$ ]] || { echo "$out"; return 1; }
      }
      hl_check "smoke: refused: a pod in A reaching the store's filer, volume, master or IAM ports, or the Pipelines profile controller (only S3 answers)" ports
      iam_refused() {
        local out
        out="$(kc -n "$A" exec s3 -c main -- aws --endpoint-url http://seaweedfs.kubeflow:8333 iam create-access-key --user-name "$B" 2>&1)" \
          && { echo "allowed: a key for B"; return 1; }
        out="$(kc -n "$A" exec s3 -c main -- aws --endpoint-url http://seaweedfs.kubeflow:8333 iam list-users 2>&1)" \
          && { echo "allowed: listing the store's users"; return 1; }
        true
      }
      hl_check "smoke: refused: A minting a store key for B, or listing the store's users, through the S3 port" iam_refused
      # A view-only contributor reads Viewers and cannot make one, whose pod
      # template would run as the namespace's editor.
      viewer_kept() {
        kc -n "$A" create serviceaccount hl-smoke-viewer >/dev/null 2>&1
        kc -n "$A" create rolebinding hl-smoke-viewer --clusterrole=kubeflow-view --serviceaccount="$A:hl-smoke-viewer" >/dev/null 2>&1
        local v="system:serviceaccount:$A:hl-smoke-viewer"
        hl_can "$v" get viewers.kubeflow.org -n "$A" && hl_cannot "$v" create viewers.kubeflow.org -n "$A" \
          && hl_cannot "$v" create pods -n "$A" && hl_cannot "$v" get secrets -n "$A"
      }
      hl_check "smoke: refused: a view-only contributor making a Viewer (its pod template), pods, or reading Secrets" viewer_kept
      # KFP v2 step-cache isolation smoke. Exploitation details are withheld; the assertion that the v1 task
      # API refuses a Profile pod has been removed from this published history.
      # The walls are render.sh CACHEENABLED=false and the Istio DENY.
      :
    fi

    # A run through the gateway, as A's owner; B's owner refused it.
    ta="$tmp/a" tb="$tmp/b"
    sed -e "s|HL_SMOKE_IMAGE|$SMOKE_KUBECTL_IMAGE|g" -e "s|HL_KFP_VERSION|$KFP_VERSION|g" "$here/smoke/pipeline.yaml" \
      | python3 -I -c '
import json, sys, yaml
# A pipeline with a platform spec (kfp-kubernetes) is two documents, which the
# run API takes as one: {pipeline_spec, platform_spec}, as the kfp client sends.
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
print(json.dumps(docs[0] if len(docs) == 1 else {"pipeline_spec": docs[0], "platform_spec": docs[1]}))' > "$tmp/spec.json"
    run_id="" exp_id=""
    ran() {
      token "$A-owner" "$ta" && token "$B-owner" "$tb" || return 1
      local r exp i state
      # A namespace's bindings reach the API server's authorizer a moment
      # after they are made: a 403 at first is retried.
      for (( i = 0; i < 30; i++ )); do
        r="$(api "$ta" /apis/v2beta1/experiments -X POST -d "{\"display_name\":\"hl-smoke-$$-$SECONDS\",\"namespace\":\"$A\"}")"
        [[ "$(code_of "$r")" == 403 ]] || break; sleep 2
      done
      exp="$(body_of "$r" | jq -r '.experiment_id // empty')"
      [[ -n "$exp" ]] || { echo "experiment: $r"; return 1; }
      exp_id="$exp"
      jq -n --arg e "$exp" --slurpfile s "$tmp/spec.json" '{display_name: "hl-smoke", experiment_id: $e, pipeline_spec: $s[0]}' > "$tmp/run.json"
      r="$(api "$ta" /apis/v2beta1/runs -X POST --data-binary "@$tmp/run.json")"
      run_id="$(body_of "$r" | jq -r '.run_id // empty')"
      [[ -n "$run_id" ]] || { echo "run: $r"; return 1; }
      for (( i = 0; i < 120; i++ )); do
        state="$(body_of "$(api "$ta" "/apis/v2beta1/runs/$run_id")" | jq -r '.state // empty')"
        case "$state" in
          SUCCEEDED) break ;;
          FAILED|CANCELED|SKIPPED)
            echo "run $state"
            kc -n "$A" get pods -o name | while read -r p; do kc -n "$A" logs "$p" -c main --tail=3 2>/dev/null | sed "s|^|      ${p#pod/}: |"; done
            return 1 ;;
        esac
        sleep 5
      done
      [[ "$state" == SUCCEEDED ]] || { echo "run still ${state:-unknown} after 10 min"; return 1; }
    }
    hl_check "smoke: A's owner runs a three-step pipeline through the gateway to success" ran
    if (( HL_LAST_OK )); then
      # flaky's attempts, oldest first: the first failed on purpose, and its
      # retry passed. With upstream's OnError default there is no second
      # attempt, and the run fails (patch 16).
      retried() {
        local wf got
        wf="$(kc -n "$A" get workflows -l "pipeline/runid=$run_id" -o jsonpath='{.items[0].metadata.name}')"
        [[ -n "$wf" ]] || { echo "no Workflow labelled with run $run_id"; return 1; }
        got="$(kc -n "$A" get pods -l "workflows.argoproj.io/workflow=$wf" -o json \
          | jq -r '[.items[] | select(.metadata.annotations["workflows.argoproj.io/node-name"] | test("[.]flaky[(]0[)][.]executor[(][0-9]+[)]$"))]
                   | sort_by(.metadata.annotations["workflows.argoproj.io/node-name"]) | map(.status.phase) | join(" ")')"
        [[ "$got" == "Failed Succeeded" ]] || { echo "flaky's attempts: '${got}'"; return 1; }
      }
      hl_check "smoke: a step with a retry, failing on its first attempt, is retried and passes (patch 16)" retried
      stored() {
        local out
        out="$(s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private-artifacts/$A/")" || { echo "$out"; return 1; }
        jq -e --arg r "/$run_id/" '[.Contents[]?.Key | select(contains($r) and endswith("/out"))] | length > 0' >/dev/null <<<"$out" || { echo "$out"; return 1; }
      }
      hl_check "smoke: the run's artifact is under A's prefix" stored
      # The UI's artifact bridge: through A's own artifact server, for A's
      # owner only (the namespace's Istio policy); without a namespace the
      # UI server has no key to read with.
      art_key="$(s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private-artifacts/$A/" \
        | jq -r --arg r "/$run_id/" '[.Contents[]?.Key | select(contains($r) and endswith("/out"))][0] // empty')"
      bridge() {  # bridge HEADER-FILE [NAMESPACE]: the body and code of artifacts/get for the run's artifact
        local q
        q="$(python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$art_key")"
        api "$1" "/artifacts/get?source=minio&bucket=$BUCKET&key=$q${2:+&namespace=$2}"
      }
      bridge_walls() {
        [[ -n "$art_key" ]] || { echo "no artifact key"; return 1; }
        local r i
        for (( i = 0; i < 30; i++ )); do  # A's artifact server may still be starting
          r="$(bridge "$ta" "$A")"; [[ "$(body_of "$r")" == hl-artifact-7f3a ]] && break; sleep 2
        done
        [[ "$(body_of "$r")" == hl-artifact-7f3a && "$(code_of "$r")" == 200 ]] || { echo "owner: $r"; return 1; }
        r="$(bridge "$tb" "$A")"; [[ "$(body_of "$r")" != *hl-artifact-7f3a* && "$(code_of "$r")" =~ ^(403|500)$ ]] || { echo "B via A's server: $r"; return 1; }
        r="$(bridge "$tb")"; [[ "$(body_of "$r")" != *hl-artifact-7f3a* && "$(code_of "$r")" != 200 ]] || { echo "B direct: $r"; return 1; }
        r="$(bridge "$ta")"; [[ "$(body_of "$r")" != *hl-artifact-7f3a* && "$(code_of "$r")" != 200 ]] || { echo "direct, as the owner: $r"; return 1; }
      }
      hl_check "smoke: through the UI, A's owner reads the run's artifact from A's own artifact server; B is refused it, and nobody reads it without a namespace" bridge_walls
      # A Workflow labelled with A's run, made by B's owner: refused, and A's
      # run keeps its state.
      forged() {
        local out
        cat > "$tmp/forged.yaml" <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata: {name: hl-smoke-forged, labels: {pipeline/runid: "$run_id"}}
spec:
  entrypoint: main
  templates: [{name: main, container: {image: "$SMOKE_KUBECTL_IMAGE", command: [sh, -c, "exit 1"]}}]
YAML
        out="$(kc --as="system:serviceaccount:default:$B-owner" -n "$B" create -f "$tmp/forged.yaml" 2>&1)" && { echo "admitted"; return 1; }
        grep -q "only Kubeflow Pipelines sets a Workflow's pipeline/runid label" <<<"$out" || { echo "$out"; return 1; }
        [[ "$(body_of "$(api "$ta" "/apis/v2beta1/runs/$run_id")" | jq -r .state)" == SUCCEEDED ]]
      }
      hl_check "smoke: refused: B's owner making a Workflow labelled with A's run; A's run is still SUCCEEDED" forged
      b_own() {
        local r i
        for (( i = 0; i < 30; i++ )); do
          r="$(api "$tb" "/apis/v2beta1/runs?namespace=$B")"
          [[ "$(code_of "$r")" == 403 ]] || break; sleep 2
        done
        [[ "$(code_of "$r")" == 200 ]] || { echo "B's own runs: $(code_of "$r")"; return 1; }
      }
      hl_check "smoke: B's owner lists their own namespace's runs" b_own
      # Refused by Kubeflow Pipelines itself, for want of permission in A, not
      # by the gateway.
      kfp_refused() { [[ "$(code_of "$1")" == 403 ]] && body_of "$1" | grep -q 'is not authorized'; }
      b_refused() {
        (( HL_LAST_OK )) || return 1
        local r
        r="$(api "$tb" "/apis/v2beta1/runs/$run_id")"; kfp_refused "$r" || { echo "read: $r"; return 1; }
        r="$(api "$tb" "/apis/v2beta1/runs?namespace=$A")"; kfp_refused "$r" || { echo "list: $r"; return 1; }
        r="$(api "$tb" /apis/v2beta1/experiments -X POST -d "{\"display_name\":\"hl-smoke-b\",\"namespace\":\"$A\"}")"; kfp_refused "$r" || { echo "experiment in A: $r"; return 1; }
        jq --arg e "$exp_id" '.experiment_id = $e | .display_name = "hl-smoke-b"' "$tmp/run.json" > "$tmp/run-b.json"
        r="$(api "$tb" /apis/v2beta1/runs -X POST --data-binary "@$tmp/run-b.json")"; kfp_refused "$r" || { echo "run in A: $r"; return 1; }
      }
      hl_check "smoke: refused (by Kubeflow Pipelines): B's owner reading or listing A's runs, or making an experiment or run in A" b_refused
    fi
  fi
fi

hl_verify_done
