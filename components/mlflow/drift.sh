#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: the Secret
# install.sh creates instead of committing it (D5). Exit 0 when it is as
# install.sh would leave it, 1 when it is missing or no longer holds KFP's
# credentials, with a line saying which, 2 when the cluster cannot be asked.
# Read-only; never prints a value.
#
#   mlflow-s3   AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY, equal to
#               mlpipeline-minio-artifact's accesskey and secretkey

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile

# A key's base64 value, empty when the Secret or key is absent; exit 2 on any
# other error, so an unreachable API server is not reported as drift.
get() {
  local out
  if out="$(kc -n "$1" get secret "$2" -o jsonpath="{.data.$3}" 2>&1)"; then
    printf '%s' "$out"
  elif grep -q NotFound <<<"$out"; then
    :
  else
    err "mlflow drift: cannot read Secret $1/$2"
    exit 2
  fi
}
ak="$(get mlflow mlflow-s3 AWS_ACCESS_KEY_ID)" sk="$(get mlflow mlflow-s3 AWS_SECRET_ACCESS_KEY)"
if [[ -z "$ak" || -z "$sk" ]]; then
  printf '      Secret mlflow/mlflow-s3: missing, or without its two keys (install.sh creates it)\n'
  exit 1
fi
kak="$(get "$KFP_NAMESPACE" mlpipeline-minio-artifact accesskey)"
ksk="$(get "$KFP_NAMESPACE" mlpipeline-minio-artifact secretkey)"
if [[ -z "$kak" || -z "$ksk" ]]; then
  printf '      Secret %s/mlpipeline-minio-artifact: missing, so mlflow-s3 cannot be checked\n' "$KFP_NAMESPACE"
  exit 1
fi
if [[ "$ak" != "$kak" || "$sk" != "$ksk" ]]; then
  printf '      Secret mlflow/mlflow-s3: differs from %s/mlpipeline-minio-artifact (delete it and run up to copy it again)\n' "$KFP_NAMESPACE"
  exit 1
fi
