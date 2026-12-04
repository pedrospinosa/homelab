#!/usr/bin/env bash
#
# install.sh — the MLflow tracking server (spec P3-4): the namespace, the S3
# Secret, then the PVC, Deployment and Services, waited for. Server-side
# apply, nothing fetched, safe to re-run. Needs the kfp component (its store
# and its credentials) and the images/mlflow image in the registry.
#
# mlflow-s3: the two keys the server's boto3 reads, copied from KFP's
# mlpipeline-minio-artifact Secret. The base64 values are copied as they are,
# never decoded, and reach kubectl on stdin, never as arguments a `ps` could
# show. Kept if present (5.3); drift.sh reports when it no longer matches.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/mlflow/manifests"

hl_restore_replicas "$m/02-mlflow.yaml"
hl_apply -f "$m/01-namespace.yaml" >/dev/null

if kc -n mlflow get secret mlflow-s3 >/dev/null 2>&1; then
  ok "mlflow: Secret mlflow-s3 present, kept"
else
  ak="$(kc -n "$KFP_NAMESPACE" get secret mlpipeline-minio-artifact -o jsonpath='{.data.accesskey}' 2>/dev/null || true)"
  sk="$(kc -n "$KFP_NAMESPACE" get secret mlpipeline-minio-artifact -o jsonpath='{.data.secretkey}' 2>/dev/null || true)"
  [[ -n "$ak" && -n "$sk" ]] || die "mlflow: $KFP_NAMESPACE/mlpipeline-minio-artifact has no accesskey/secretkey (a host, kfp or argo-workflows, brings it and is installed first)"
  kc -n mlflow create -f - >/dev/null <<SECRET
apiVersion: v1
kind: Secret
metadata:
  name: mlflow-s3
type: Opaque
data:
  AWS_ACCESS_KEY_ID: $ak
  AWS_SECRET_ACCESS_KEY: $sk
SECRET
  unset ak sk
  ok "mlflow: Secret mlflow-s3 created from $KFP_NAMESPACE/mlpipeline-minio-artifact"
fi

hl_apply -f "$m/02-mlflow.yaml" >/dev/null
hl_rolled_out mlflow "mlflow" 600 >&2
if [[ -n "${PORT_30888:-}" ]]; then
  hl_answers "http://localhost:${PORT_30888}/health" 120 >/dev/null || die "mlflow: /health does not answer on host port $PORT_30888"
fi
ok "mlflow: ready at http://mlflow.mlflow.svc.cluster.local:5000 and on host port $PORT_30888"
