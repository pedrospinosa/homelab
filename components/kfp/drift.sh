#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: objects
# install.sh creates instead of committing them (D5). Exit 0 when they are as
# install.sh would leave them, 1 when one is missing or different, with a
# line saying which. Read-only.
#
#   axl-object-store   Secret with the five keys clients read through envFrom

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile

want="AWS_ACCESS_KEY_ID AWS_ENDPOINT_URL AWS_REGION AWS_SECRET_ACCESS_KEY S3_BUCKET"
if ! keys="$(kc -n "$KFP_NAMESPACE" get secret axl-object-store -o jsonpath='{.data}' 2>/dev/null)" || [[ -z "$keys" ]]; then
  printf '      Secret %s/axl-object-store: missing (install.sh creates it)\n' "$KFP_NAMESPACE"
  exit 1
fi
have="$(jq -r 'keys | sort | join(" ")' <<<"$keys")"
if [[ "$have" != "$want" ]]; then
  printf '      Secret %s/axl-object-store: keys %s, want %s\n' "$KFP_NAMESPACE" "$have" "$want"
  exit 1
fi
if [[ -z "$(kc -n "$KFP_NAMESPACE" get secret ml-pipeline-ui-tensorboard-proxy -o jsonpath='{.data.signing-secret}' 2>/dev/null || true)" ]]; then
  printf '      Secret %s/ml-pipeline-ui-tensorboard-proxy: missing or without its key (install.sh creates it)\n' "$KFP_NAMESPACE"
  exit 1
fi
