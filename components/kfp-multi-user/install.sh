#!/usr/bin/env bash
#
# install.sh — Kubeflow Pipelines in multi-user mode (P4-2). Server-side
# apply, nothing fetched, safe to re-run.
#
# Three Secrets, never in git (D5), made here with random values when absent
# and then kept (5.3), never printed or put on a command line:
#   mlpipeline-minio-artifact  the store's administrator (SeaweedFS's
#                              `kubeflow-admin`): the API server, the UI
#                              server and the Pipelines profile controller,
#                              which makes each Profile namespace a store
#                              user of its own with it
#   mysql-secret               MySQL's root user. MySQL keeps the password
#                              it was first started with, so once its volume
#                              exists a lost Secret cannot be made again:
#                              that is refused, not guessed.
#   ml-pipeline-ui-tensorboard-proxy  the UI server's signing key (KFP 2.18):
#                              32 random bytes, base64url, as upstream's
#                              initializer Job would write them (render.sh
#                              drops that Job). A lost one is simply made
#                              again: it only invalidates open TensorBoard
#                              links.
#
# On a GITOPS=1 profile Argo CD applies the manifests (C13); elsewhere the
# files are applied in order. Then it waits until each listed person's
# namespace has what the Pipelines profile controller gives it (its store
# credentials and configuration).

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/kfp-multi-user/lib.sh
source "$(dirname "$0")/lib.sh"
hl_load_profile
hl_require jq python3 openssl
here="$HL_ROOT/components/kfp-multi-user"
m="$here/manifests"
ns=kubeflow
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

kc get crd profiles.kubeflow.org >/dev/null 2>&1 || die "kfp-multi-user: no Profiles (install the dashboard first, components/ORDER)"

secret_exists() {  # 0 present, 1 absent, else the cluster cannot be asked
  local ef rc=0
  ef="$(mktemp)"
  kc -n "$ns" get secret "$1" >/dev/null 2>"$ef" || rc=$?
  if (( rc )); then grep -q NotFound "$ef" && rc=1 || rc=2; fi
  rm -f "$ef"; return "$rc"
}
rc=0; secret_exists mlpipeline-minio-artifact || rc=$?
if (( rc == 1 )); then
  # Random keys, handed to python through its environment, never argv.
  HL_AK="$(openssl rand -hex 16)" HL_SK="$(openssl rand -hex 32)" python3 -I -c '
import base64, json, os
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                  "metadata": {"name": "mlpipeline-minio-artifact", "namespace": "kubeflow", "labels": {"app.kubernetes.io/part-of": "homelab"}},
                  "data": {"accesskey": base64.b64encode(os.environ["HL_AK"].encode()).decode(),
                           "secretkey": base64.b64encode(os.environ["HL_SK"].encode()).decode()}}))' | hl_apply -f - >/dev/null
  ok "kfp-multi-user: Secret mlpipeline-minio-artifact made (random store administrator)"
elif (( rc != 0 )); then
  die "kfp-multi-user: cannot read Secret $ns/mlpipeline-minio-artifact"
fi
rc=0; secret_exists mysql-secret || rc=$?
if (( rc == 1 )); then
  pvc=0; kc -n "$ns" get pvc mysql-pv-claim >/dev/null 2>"$tmp/err" || pvc=$?
  if (( pvc )) && ! grep -q NotFound "$tmp/err"; then die "kfp-multi-user: cannot tell whether MySQL's volume exists"; fi
  if (( pvc == 0 )); then
    die "kfp-multi-user: Secret $ns/mysql-secret is gone but MySQL's volume (mysql-pv-claim) is not; MySQL keeps the password it was first started with. Restore the Secret, or delete the volume, losing every pipeline and run."
  fi
  HL_PW="$(openssl rand -hex 24)" python3 -I -c '
import base64, json, os
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                  "metadata": {"name": "mysql-secret", "namespace": "kubeflow", "labels": {"app.kubernetes.io/part-of": "homelab"}},
                  "data": {"username": base64.b64encode(b"root").decode(),
                           "password": base64.b64encode(os.environ["HL_PW"].encode()).decode()}}))' | hl_apply -f - >/dev/null
  ok "kfp-multi-user: Secret mysql-secret made (random root password)"
elif (( rc != 0 )); then
  die "kfp-multi-user: cannot read Secret $ns/mysql-secret"
fi
rc=0; secret_exists ml-pipeline-ui-tensorboard-proxy || rc=$?
# One without its key would be kept, and the UI would never start: made again
# (a new key only invalidates open TensorBoard links).
if (( rc == 0 )) && [[ -z "$(kc -n "$ns" get secret ml-pipeline-ui-tensorboard-proxy -o jsonpath='{.data.signing-secret}')" ]]; then
  rc=1
fi
if (( rc == 1 )); then
  python3 -I -c '
import base64, json, secrets
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                  "metadata": {"name": "ml-pipeline-ui-tensorboard-proxy", "namespace": "kubeflow", "labels": {"app.kubernetes.io/part-of": "homelab"}},
                  "data": {"signing-secret": base64.b64encode(secrets.token_urlsafe(32).encode()).decode()}}))' | hl_apply -f - >/dev/null
  ok "kfp-multi-user: Secret ml-pipeline-ui-tensorboard-proxy made (random UI signing key)"
elif (( rc != 0 )); then
  die "kfp-multi-user: cannot read Secret $ns/ml-pipeline-ui-tensorboard-proxy"
fi

# KFP 2.18 runs the UI with the Recreate strategy. A Deployment made before
# keeps the rolling-update parameters Kubernetes stored, which server-side
# apply does not remove, so the apply is refused (spec.strategy.rollingUpdate:
# Forbidden) until they go: the distribution's upgrade note for KUBEFLOW_DIST_VERSION.
# Changes nothing once the Deployment is Recreate, or when there is none yet.
if [[ "$(kc -n "$ns" get deploy ml-pipeline-ui --ignore-not-found -o jsonpath='{.spec.strategy.type}')" == RollingUpdate ]]; then
  kc -n "$ns" patch deployment ml-pipeline-ui --type=merge -p '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null}}}' >/dev/null
  ok "kfp-multi-user: ml-pipeline-ui switched to the Recreate strategy (KFP 2.18's upgrade note)"
fi

if hl_gitops; then
  hl_app_install kfp-multi-user
else
  hl_restore_replicas "$m/03-pipelines.yaml"
  hl_apply -f "$m/01-crds.yaml" >/dev/null
  hl_crds_established -f "$m/01-crds.yaml" || die "kfp-multi-user: its CRDs were not established in 2 min"
  hl_apply -f "$m/02-cluster.yaml" >/dev/null
  hl_apply -f "$m/03-pipelines.yaml" >/dev/null
  hl_apply -f "$m/04-gateway.yaml" >/dev/null
fi
if hl_gitops && [[ "${GITOPS_AUTOSYNC:-0}" != 1 ]] && ! kc -n "$ns" get deploy ml-pipeline >/dev/null 2>&1; then
  info "kfp-multi-user: not synced yet; sync its Application, then run up again"
  exit 0
fi
# What reads the store administrator's Secret takes it at start: any of
# them with a pod older than the Secret restarts. Decided from the cluster,
# not from this run, so a run cut short after making the Secret is finished
# by the next.
made="$(kc -n "$ns" get secret mlpipeline-minio-artifact -o jsonpath='{.metadata.creationTimestamp}')" || die "kfp-multi-user: cannot read its Secret"
for d in seaweedfs ml-pipeline kubeflow-pipelines-profile-controller; do
  sel="$(kc -n "$ns" get deploy "$d" -o json | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')" || continue
  oldest="$(kc -n "$ns" get pods -l "$sel" -o json | jq -r '[.items[].metadata.creationTimestamp] | min // ""')"
  if [[ -n "$oldest" && "$oldest" < "$made" ]]; then
    kc -n "$ns" rollout restart "deploy/$d" >/dev/null
    ok "kfp-multi-user: $d restarted onto the store administrator's Secret"
  fi
done
deps="$(kc -n "$ns" get deploy,statefulset -l application-crd-id=kubeflow-pipelines -o name)" || die "kfp-multi-user: cannot list its workloads"
[[ -n "$deps" ]] || die "kfp-multi-user: no workload of Kubeflow Pipelines in $ns"
while read -r d; do
  kc -n "$ns" rollout status "$d" --timeout=900s >/dev/null || die "kfp-multi-user: $d did not finish rolling out"
done <<<"$deps"

# What the Pipelines profile controller gives each listed person's namespace.
users="$(hl_users)" || die "kfp-multi-user: cannot read the list of who may log in"
names="$(printf '%s\n' "$users" | python3 -I "$HL_ROOT/components/dashboard/profiles.py" | jq -r '.items[].metadata.name')" \
  || die "kfp-multi-user: cannot name the Profiles"
for (( i = 0; i < 90; i++ )); do
  left=()
  while read -r n; do
    kc -n "$n" get secret mlpipeline-minio-artifact >/dev/null 2>&1 && kc -n "$n" get configmap kfp-launcher artifact-repositories >/dev/null 2>&1 \
      || left+=("$n")
  done <<<"$names"
  (( ${#left[@]} )) || break
  sleep 2
done
if (( ${#left[@]} )); then
  err "kfp-multi-user: in 3 min the Pipelines profile controller did not give these namespaces their store credentials and configuration:"
  printf '      %s\n' "${left[@]}" >&2
  exit 1
fi
# One key per store user: the one its Secret holds. SeaweedFS keeps every key
# a user was ever given, so a replaced administrator key would stay an
# administrator's (seen on platform-test), and concurrent syncs give a
# namespace's user keys that no Secret holds. The others are deleted. The
# store's configuration (secrets included) is read into memory here and
# never printed; only access key ids reach weed shell, on its stdin.
weed() { kc -n "$ns" exec -i deploy/seaweedfs -c seaweedfs -- weed shell >/dev/null 2>&1; }
stale_keys() {  # stale_keys USER: the user's access keys but the one in $HL_KEEP
  kc -n "$ns" exec deploy/seaweedfs -c seaweedfs -- sh -c 'echo s3.configure | weed shell' 2>/dev/null | HL_USER="$1" python3 -I -c '
import json, os, sys
t = sys.stdin.read(); c = json.loads(t[t.find("{"):t.rfind("}") + 1])
for i in c.get("identities", []):
    if i.get("name") == os.environ["HL_USER"]:
        for cr in i.get("credentials", []):
            if cr["accessKey"] != os.environ["HL_KEEP"]:
                print(cr["accessKey"])'
}
prune() {  # prune USER NAMESPACE: keep only the key NAMESPACE's mlpipeline-minio-artifact holds
  local keep old o n=0
  keep="$(kc -n "$2" get secret mlpipeline-minio-artifact -o jsonpath='{.data.accesskey}' | base64 -d)" || return 1
  [[ -n "$keep" ]] || return 1
  old="$(HL_KEEP="$keep" stale_keys "$1")" || return 1
  for o in $old; do printf 's3.configure -user %s -access_key %s -delete -apply\n' "$1" "$o" | weed && n=$((n + 1)); done
  (( n == 0 )) || ok "kfp-multi-user: store user $1: $n key(s) no Secret holds deleted"
}
prune kubeflow-admin "$ns" || die "kfp-multi-user: cannot prune the store administrator's keys"
while read -r n; do prune "$n" "$n" || die "kfp-multi-user: cannot prune $n's store keys"; done <<<"$names"
# And no user without a namespace: a deleted Profile's keys stop working
# here, and a namespace made again under its name starts with none of them.
orphans="$(kfp_store_orphans)" || die "kfp-multi-user: cannot list the store's users"
while read -r n; do
  [[ -n "$n" ]] || continue
  kfp_store_user_delete "$n" || die "kfp-multi-user: cannot delete store user $n"
  ok "kfp-multi-user: store user $n deleted with its keys (its namespace is gone)"
done <<<"$orphans"
# SeaweedFS's IAM API (which makes each namespace's store user) keeps the
# keys it read at start, and the administrator's key is added just after
# start (postStart): after a new key, IAM refuses it until SeaweedFS starts
# again (seen on platform-test: no new Profile got a store user). Asked from
# the Pipelines profile controller, IAM's one client, with its own key.
iam_ok() {
  kc -n "$ns" exec deploy/kubeflow-pipelines-profile-controller -- python -c '
try:
    import botocore.session
except ModuleNotFoundError:  # KFP 2.18 bundles it in the AWS CLI; its sync.py imports awscli first
    import awscli  # noqa: F401
    import botocore.session
botocore.session.get_session().create_client("iam", region_name="us-east-1", endpoint_url="http://seaweedfs.kubeflow:8111").list_users()' >/dev/null 2>&1
}
if ! iam_ok; then
  kc -n "$ns" rollout restart deploy/seaweedfs >/dev/null
  kc -n "$ns" rollout status deploy/seaweedfs --timeout=600s >/dev/null || die "kfp-multi-user: SeaweedFS did not finish restarting"
  for (( i = 0; i < 30; i++ )); do iam_ok && break; sleep 4; done
  iam_ok || die "kfp-multi-user: SeaweedFS's IAM API refuses the store administrator's key"
  ok "kfp-multi-user: SeaweedFS restarted, so its IAM API takes the administrator's key"
fi
# Settled: every workload ready on three checks in a row, 10 s apart. A
# restart above (SeaweedFS's, say) can knock over what reads from it for a
# moment after its own rollout finished (seen in T2: verify ran while one
# was restarting).
settled=0
for (( i = 0; i < 60 && settled < 3; i++ )); do
  if kc -n "$ns" get deploy,statefulset -l application-crd-id=kubeflow-pipelines -o json | jq -e '
      (.items | length) > 0 and all(.items[]; (.spec.replicas // 0) > 0 and (.status.readyReplicas // 0) == .spec.replicas
      and (.status.updatedReplicas // 0) == .spec.replicas)' >/dev/null; then
    settled=$((settled + 1))
  else
    settled=0
  fi
  sleep 10
done
(( settled >= 3 )) || die "kfp-multi-user: its workloads did not settle in 10 min"
ok "kfp-multi-user: ready at $PLATFORM_URL/pipeline/, for each of the listed"
