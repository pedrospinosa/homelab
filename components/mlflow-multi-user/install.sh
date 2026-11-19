#!/usr/bin/env bash
#
# install.sh — MLflow with Kubeflow's integration for the platform profiles
# (spec P4-7). First what no manifest may hold (C8): the store credentials
# MLflow proxies artifacts with, as the Secret kubeflow/mlflow-multi-user-s3
# (random, made once and kept) and a SeaweedFS user of its own holding that
# key and nothing else, allowed MLflow's prefix of the bucket (and what the
# bucket's own policy lets every key list: see the README). Then, on a
# GITOPS=1 profile, the component's Argo CD Application (C13), or on a
# profile a person syncs, a word that it is not installed yet; elsewhere the
# files in order. Server-side apply throughout. Fetches nothing; safe to
# re-run. Secrets are never printed and never on a command line.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq openssl python3-yaml
m="$HL_ROOT/components/mlflow-multi-user/manifests"
ns=kubeflow
# A name no namespace can have: the Pipelines profile controller gives every
# namespace a store user of the namespace's name, and would hand a Profile
# called mlflow-multi-user a key to this one (found by the independent review).
user=mlflow_multi_user
secret=mlflow-multi-user-s3
# The prefix MLflow writes under. Not artifacts/ or shared/, which every
# namespace's own store user may read: MLflow's RBAC must be the only way in.
prefix=mlflow-multi-user

kc get namespace "$ns" >/dev/null 2>&1 \
  || die "mlflow-multi-user: no namespace $ns; components/istio makes it (earlier in components/ORDER)"
kc -n "$ns" get deploy seaweedfs >/dev/null 2>&1 \
  || die "mlflow-multi-user: no store (deploy/seaweedfs); components/kfp-multi-user installs it (earlier in components/ORDER)"
kc get clusterrole kubeflow-edit >/dev/null 2>&1 \
  || die "mlflow-multi-user: no ClusterRole kubeflow-edit; components/kubeflow-roles makes it (earlier in components/ORDER)"

secret_exists() {  # 0 present, 1 absent, else the cluster cannot be asked
  local ef rc=0
  ef="$(mktemp)"
  kc -n "$ns" get secret "$1" >/dev/null 2>"$ef" || rc=$?
  if (( rc )); then grep -q NotFound "$ef" && rc=1 || rc=2; fi
  rm -f "$ef"; return "$rc"
}
rc=0; secret_exists "$secret" || rc=$?
if (( rc == 1 )); then
  # Random keys, handed to python through its environment, never argv.
  HL_AK="$(openssl rand -hex 16)" HL_SK="$(openssl rand -hex 32)" python3 -I -c '
import base64, json, os
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                  "metadata": {"name": "mlflow-multi-user-s3", "namespace": "kubeflow", "labels": {"app.kubernetes.io/part-of": "homelab"}},
                  "data": {"accesskey": base64.b64encode(os.environ["HL_AK"].encode()).decode(),
                           "secretkey": base64.b64encode(os.environ["HL_SK"].encode()).decode()}}))' | hl_apply -f - >/dev/null
  ok "mlflow-multi-user: Secret $secret made (random store credentials)"
elif (( rc != 0 )); then
  die "mlflow-multi-user: cannot read Secret $ns/$secret"
fi

# The store user: that key, allowed MLflow's prefix only. The key pair goes
# to weed shell on its stdin, composed by the shell's own printf (a builtin:
# no process gets it as an argument); weed shell's answer, which repeats the
# store's configuration, goes nowhere.
weed() { kc -n "$ns" exec -i deploy/seaweedfs -c seaweedfs -- weed shell >/dev/null 2>&1; }
ak="$(kc -n "$ns" get secret "$secret" -o jsonpath='{.data.accesskey}' | base64 -d)" || die "mlflow-multi-user: cannot read its Secret"
sk="$(kc -n "$ns" get secret "$secret" -o jsonpath='{.data.secretkey}' | base64 -d)" || die "mlflow-multi-user: cannot read its Secret"
[[ -n "$ak" && -n "$sk" ]] || die "mlflow-multi-user: Secret $ns/$secret lacks accesskey or secretkey"
printf 's3.configure -user %s -access_key %s -secret_key %s -actions Read,Write,List -buckets mlpipeline/%s/* -apply\n' \
  "$user" "$ak" "$sk" "$prefix" | weed || die "mlflow-multi-user: cannot give the store user $user its key"
unset sk
# One key: the Secret's. The store keeps every key a user was ever given
# (components/kfp-multi-user says why that matters).
old="$(kc -n "$ns" exec deploy/seaweedfs -c seaweedfs -- sh -c 'echo s3.configure | weed shell' 2>/dev/null | HL_USER="$user" HL_KEEP="$ak" python3 -I -c '
import json, os, sys
t = sys.stdin.read(); c = json.loads(t[t.find("{"):t.rfind("}") + 1])
for i in c.get("identities", []):
    if i.get("name") == os.environ["HL_USER"]:
        for cr in i.get("credentials", []):
            if cr["accessKey"] != os.environ["HL_KEEP"]:
                print(cr["accessKey"])')" || die "mlflow-multi-user: cannot read the store's users"
for o in $old; do
  printf 's3.configure -user %s -access_key %s -delete -apply\n' "$user" "$o" | weed || die "mlflow-multi-user: cannot delete a stale key of $user"
  ok "mlflow-multi-user: a key of store user $user that no Secret holds deleted"
done

if hl_gitops; then
  hl_app_install mlflow-multi-user
  if [[ "${GITOPS_AUTOSYNC:-0}" != 1 ]] && ! kc -n "$ns" get deploy mlflow >/dev/null 2>&1; then
    info "mlflow-multi-user: not installed yet (sync its Application, then run up again)"
    exit 0
  fi
else
  hl_restore_replicas "$m/03-mlflow.yaml"
  hl_apply -f "$m/01-roles.yaml" -f "$m/02-cluster.yaml" -f "$m/03-mlflow.yaml" -f "$m/04-gateway.yaml" >/dev/null
fi
# The server reads its Secret at start: a pod older than the Secret restarts.
made="$(kc -n "$ns" get secret "$secret" -o jsonpath='{.metadata.creationTimestamp}')" || die "mlflow-multi-user: cannot read its Secret"
oldest="$(kc -n "$ns" get pods -l app.kubernetes.io/name=mlflow,app.kubernetes.io/component=server -o json | jq -r '[.items[].metadata.creationTimestamp] | min // ""')"
if [[ -n "$oldest" && "$oldest" < "$made" ]]; then
  kc -n "$ns" rollout restart deploy/mlflow >/dev/null
  ok "mlflow-multi-user: the server restarted onto its Secret"
fi
kc -n "$ns" rollout status deploy/mlflow --timeout=600s >/dev/null || die "mlflow-multi-user: the server did not finish rolling out"
ok "mlflow-multi-user: ready at $PLATFORM_URL/mlflow/; each Profile's namespace is a workspace"
