#!/usr/bin/env bash
#
# drift.sh — the objects install.sh creates instead of committing (D5), for
# `hl diff`: on a profile without kfp, the store's key and its env-var copy.
# On a profile with kfp they are components/kfp's, and its drift.sh's.
# Prints what is wrong; exit 1 on drift.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
ns="$KFP_NAMESPACE"
rc=0
keys() { kc -n "$ns" get secret "$1" -o jsonpath='{.data}' 2>/dev/null | jq -r 'keys | sort | join(" ")' 2>/dev/null || true; }
if [[ "$(keys mlpipeline-minio-artifact)" != "accesskey secretkey" ]]; then
  printf '      Secret %s/mlpipeline-minio-artifact: missing, or not exactly accesskey and secretkey\n' "$ns"
  rc=1
fi
if [[ "$(keys axl-object-store)" != "AWS_ACCESS_KEY_ID AWS_ENDPOINT_URL AWS_REGION AWS_SECRET_ACCESS_KEY S3_BUCKET" ]]; then
  printf '      Secret %s/axl-object-store: missing, or without its five keys\n' "$ns"
  rc=1
fi
exit "$rc"
