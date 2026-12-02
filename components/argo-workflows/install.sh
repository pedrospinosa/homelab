#!/usr/bin/env bash
#
# install.sh — Argo Workflows with argo-server, its store, and the runs
# namespace, applied in manifests/' order and waited for. Server-side apply,
# nothing fetched. Safe to re-run.
#
# One Secret, made here and never committed (D5): `mlpipeline-minio-artifact`
# in `argo`, the store's admin key (accesskey, secretkey), random, created if
# absent and kept if present. SeaweedFS reads it at start. A copy of the same
# name in the runs namespace follows it on every run: the controller's
# artifact repository and dagship's Run Config read it there.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/argo-workflows/manifests"
runs="$ARGO_RUNS_NAMESPACE"

hl_restore_replicas "$m/03-argo-workflows.yaml" "$m/04-seaweedfs.yaml"
hl_apply -f "$m/01-namespaces.yaml" >/dev/null
hl_apply -f "$m/02-crds.yaml" >/dev/null
hl_crds_established -f "$m/02-crds.yaml" || die "argo-workflows: its CRDs were not established in 2 min"

# The store's key, before SeaweedFS, which cannot start without it. Values
# reach kubectl on stdin, never as arguments a `ps` could show.
if kc -n argo get secret mlpipeline-minio-artifact >/dev/null 2>&1; then
  ok "argo-workflows: Secret argo/mlpipeline-minio-artifact present, kept"
else
  ak="$(head -c 15 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)"
  sk="$(head -c 30 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 40)"
  (( ${#ak} >= 16 && ${#sk} >= 32 )) || die "argo-workflows: could not make a random key"
  kc -n argo create -f - >/dev/null <<SECRET
apiVersion: v1
kind: Secret
metadata:
  name: mlpipeline-minio-artifact
type: Opaque
stringData:
  accesskey: $ak
  secretkey: $sk
SECRET
  unset ak sk
  ok "argo-workflows: Secret argo/mlpipeline-minio-artifact created, random"
fi

hl_apply -f "$m/03-argo-workflows.yaml" >/dev/null
hl_apply -f "$m/04-seaweedfs.yaml" >/dev/null
hl_apply -f "$m/05-runs.yaml" >/dev/null

# The runs namespace's copy: the base64 values as they are, never decoded.
ak="$(kc -n argo get secret mlpipeline-minio-artifact -o jsonpath='{.data.accesskey}')"
sk="$(kc -n argo get secret mlpipeline-minio-artifact -o jsonpath='{.data.secretkey}')"
[[ -n "$ak" && -n "$sk" ]] || die "argo-workflows: argo/mlpipeline-minio-artifact has no accesskey/secretkey"
hl_apply -f - >/dev/null <<SECRET
apiVersion: v1
kind: Secret
metadata:
  name: mlpipeline-minio-artifact
  namespace: $runs
type: Opaque
data:
  accesskey: $ak
  secretkey: $sk
SECRET
unset ak sk
ok "argo-workflows: Secret $runs/mlpipeline-minio-artifact follows argo's"

# Each rollout, not just Available (see components/kfp/install.sh).
for d in workflow-controller argo-server seaweedfs; do
  kc -n argo rollout status "deploy/$d" --timeout=600s >/dev/null \
    || die "argo-workflows: $d did not roll out; see kubectl --context $KCTX -n argo describe deploy/$d"
done
ok "argo-workflows: argo-server at http://$LAN_HOST_NAME:$ARGO_PORT (client auth), S3 at http://$LAN_HOST_NAME:$S3_PORT, runs in $runs"
