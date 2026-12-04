#!/usr/bin/env bash
#
# drift.sh — the objects install.sh creates instead of committing (D5), for
# `hl diff`: on a profile without kfp, the store's key. On a profile with
# kfp it is Kubeflow Pipelines' own.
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
exit "$rc"
