#!/usr/bin/env bash
#
# install.sh — Kubeflow Pipelines in multi-user mode (P4-2). Server-side
# apply, nothing fetched, safe to re-run.
#
# Two Secrets, never in git (D5), made here with random values when absent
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
#
# On a GITOPS=1 profile Argo CD applies the manifests (C13); elsewhere the
# files are applied in order. Then it waits until each listed person's
# namespace has what the Pipelines profile controller gives it (its store
# credentials and configuration).

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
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
ok "kfp-multi-user: ready at $PLATFORM_URL/pipeline/, for each of the listed"
