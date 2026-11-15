#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: the Secret
# install.sh creates instead of committing it (D5). Exit 0 when it is as
# install.sh would leave it, 1 when it is missing or no longer holds KFP's
# credentials, with a line saying which. Read-only; never prints a value.
#
#   mlflow-s3   AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY, equal to
#               mlpipeline-minio-artifact's accesskey and secretkey

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile

get() { kc -n "$1" get secret "$2" -o jsonpath="{.data.$3}" 2>/dev/null || true; }
ak="$(get mlflow mlflow-s3 AWS_ACCESS_KEY_ID)" sk="$(get mlflow mlflow-s3 AWS_SECRET_ACCESS_KEY)"
if [[ -z "$ak" || -z "$sk" ]]; then
  printf '      Secret mlflow/mlflow-s3: missing, or without its two keys (install.sh creates it)\n'
  exit 1
fi
if [[ "$ak" != "$(get "$KFP_NAMESPACE" mlpipeline-minio-artifact accesskey)" \
   || "$sk" != "$(get "$KFP_NAMESPACE" mlpipeline-minio-artifact secretkey)" ]]; then
  printf '      Secret mlflow/mlflow-s3: differs from %s/mlpipeline-minio-artifact (delete it and run up to copy it again)\n' "$KFP_NAMESPACE"
  exit 1
fi
