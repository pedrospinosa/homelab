#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: objects
# install.sh creates instead of committing them (D5). Exit 0 when they are as
# install.sh would leave them, 1 when one is missing or different, with a
# line saying which. Read-only.
#
#   ml-pipeline-ui-tensorboard-proxy   Secret with the UI server's signing key

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile

if [[ -z "$(kc -n "$KFP_NAMESPACE" get secret ml-pipeline-ui-tensorboard-proxy -o jsonpath='{.data.signing-secret}' 2>/dev/null || true)" ]]; then
  printf '      Secret %s/ml-pipeline-ui-tensorboard-proxy: missing or without its key (install.sh creates it)\n' "$KFP_NAMESPACE"
  exit 1
fi
