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
#                       A's owner runs a two-step pipeline through the
#                       gateway to success, its artifact under A's prefix,
#                       and B's owner can neither read nor list it. Labelled
#                       homelab.dagship.io/smoke=true, deleted on exit.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/dashboard/lib.sh
source "$HL_ROOT/components/dashboard/lib.sh"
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
  local pairs n o
  [[ -s "$tmp/ak" ]] || secret_to "$ns" mlpipeline-minio-artifact accesskey "$tmp/ak" || return 1
  pairs="$(dashboard_pairs "$desired")" || return 1
  while IFS=$'\t' read -r n o; do given "$n" || return 1; done <<<"$pairs"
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

hl_check "every workload of Kubeflow Pipelines rolled out" rolled_out
hl_check "the store administrator and MySQL's root have install.sh's random credentials, not upstream's published ones" not_published
hl_check "refused: MySQL's root without its password" mysql_locked
hl_check "each listed person's namespace has a store user of its own and its pipeline root under private-artifacts/<namespace>/" listed
hl_check "through the gateway, a token reaches the Pipelines UI and its API" ui
(( HL_LAST_OK )) && hl_check "refused: through the gateway, another identity listing a listed person's runs (403)" others_refused
if hl_gitops; then
  hl_check "Argo CD synced kfp-multi-user at its branch's GitHub commit, and finds it healthy" hl_app_synced kfp-multi-user
fi

if (( smoke )); then
  A=hl-smoke-kfp-a B=hl-smoke-kfp-b
  cleanup() {
    local p
    # The run and its experiment live in Pipelines' database, which keeps
    # them after their namespace goes.
    if [[ -s "${ta:-}" ]]; then
      [[ -n "${run_id:-}" ]] && api "$ta" "/apis/v2beta1/runs/$run_id" -X DELETE >/dev/null 2>&1
      [[ -n "${exp_id:-}" ]] && api "$ta" "/apis/v2beta1/experiments/$exp_id" -X DELETE >/dev/null 2>&1
    fi
    for p in "$A" "$B"; do
      kc delete profiles.kubeflow.org "$p" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    done
    for p in "$A" "$B"; do
      kc delete profiles.kubeflow.org "$p" --ignore-not-found --wait=true --timeout=180s >/dev/null 2>&1 || true
      kc -n default delete serviceaccount "$p-owner" --ignore-not-found >/dev/null 2>&1 || true
    done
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
          && put "$B" "private/$B/hl-smoke" || return 1
        # Listed: the object just written, a moment later at most.
        local i
        for (( i = 0; i < 5; i++ )); do
          s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private/$A/" | jq -e --arg k "private/$A/hl-smoke" 'any(.Contents[]?; .Key == $k)' >/dev/null \
            && s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private-artifacts/$A/" >/dev/null && return 0
          sleep 2
        done
        s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private/$A/"; return 1
      }
      hl_check "smoke: A reads, writes and lists its own prefixes (private/A/, private-artifacts/A/)" own
      walls() {
        denied s3 "$A" get-object --bucket "$BUCKET" --key "private/$B/hl-smoke" /tmp/got \
          && denied s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private/$B/" \
          && denied s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private-artifacts/$B/" \
          && ! put "$A" "private/$B/hl-smoke-a" && ! put "$A" "private-artifacts/$B/hl-smoke-a" \
          && denied s3 "$A" delete-object --bucket "$BUCKET" --key "private/$B/hl-smoke"
      }
      hl_check "smoke: refused (P4-8): A reading, listing, writing or deleting under B's prefixes" walls
      admin_refused() {
        denied s3 "$A" create-bucket --bucket hl-smoke-bucket && denied s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "" --max-items 1
      }
      hl_check "smoke: refused: A creating a bucket, or listing the whole bucket" admin_refused
    fi

    # A run through the gateway, as A's owner; B's owner refused it.
    ta="$tmp/a" tb="$tmp/b"
    sed -e "s|HL_SMOKE_IMAGE|$SMOKE_KUBECTL_IMAGE|g" -e "s|HL_KFP_VERSION|$KFP_VERSION|g" "$here/smoke/pipeline.yaml" \
      | python3 -I -c 'import json, sys, yaml; print(json.dumps(yaml.safe_load(sys.stdin)))' > "$tmp/spec.json"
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
    hl_check "smoke: A's owner runs a two-step pipeline through the gateway to success" ran
    if (( HL_LAST_OK )); then
      stored() {
        local out
        out="$(s3 "$A" list-objects-v2 --bucket "$BUCKET" --prefix "private-artifacts/$A/")" || { echo "$out"; return 1; }
        jq -e '[.Contents[]?.Key | select(test("/out$"))] | length > 0' >/dev/null <<<"$out" || { echo "$out"; return 1; }
      }
      hl_check "smoke: the run's artifact is under A's prefix" stored
      b_refused() {
        local r1 r2
        r1="$(api "$tb" "/apis/v2beta1/runs/$run_id")"
        r2="$(api "$tb" "/apis/v2beta1/runs?namespace=$A")"
        [[ "$(code_of "$r1")" == 403 && "$(code_of "$r2")" == 403 ]] || { echo "read $(code_of "$r1"), list $(code_of "$r2")"; return 1; }
      }
      hl_check "smoke: refused: B's owner reading A's run or listing A's runs (403)" b_refused
    fi
  fi
fi

hl_verify_done
