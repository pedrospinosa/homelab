#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: the Secrets
# install.sh creates instead of committing them (D5). Exit 0 when they are as
# install.sh would leave them, 1 when one is missing or different, with a
# line saying which. Read-only.
#
#   argo/mlpipeline-minio-artifact          the store's key: accesskey, secretkey
#   <runs>/mlpipeline-minio-artifact        the same values

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile

rc=0
data() { kc -n "$1" get secret mlpipeline-minio-artifact -o jsonpath='{.data}' 2>/dev/null; }
if ! src="$(data argo)" || [[ "$(jq -r 'keys | sort | join(" ")' <<<"${src:-{\}}")" != "accesskey secretkey" ]]; then
  printf '      Secret argo/mlpipeline-minio-artifact: missing, or not exactly accesskey and secretkey (install.sh creates it)\n'
  rc=1
fi
if ! copy="$(data "$ARGO_RUNS_NAMESPACE")" || [[ -z "$copy" ]]; then
  printf '      Secret %s/mlpipeline-minio-artifact: missing (install.sh copies it)\n' "$ARGO_RUNS_NAMESPACE"
  rc=1
elif [[ "$(jq -cS . <<<"$copy")" != "$(jq -cS . <<<"${src:-{\}}")" ]]; then
  printf '      Secret %s/mlpipeline-minio-artifact: differs from argo'"'"'s (install.sh copies it)\n' "$ARGO_RUNS_NAMESPACE"
  rc=1
fi
exit "$rc"
