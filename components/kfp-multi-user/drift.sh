#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: the two
# Secrets install.sh makes (D5) and keeps (5.3). Exit 0 when both are there
# with their keys, 1 when one is missing or lacks one, 2 when the cluster
# cannot be asked. Read-only; never prints a value.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq
ef="$(mktemp)"; trap 'rm -f "$ef"' EXIT
rc=0
for s in "mlpipeline-minio-artifact accesskey secretkey" "mysql-secret password username"; do
  read -r name k1 k2 <<<"$s"
  if ! j="$(kc -n kubeflow get secret "$name" -o json 2>"$ef")"; then
    if grep -q NotFound "$ef"; then printf '      Secret kubeflow/%s: missing (install.sh makes it)\n' "$name"; rc=1; continue; fi
    err "kfp-multi-user drift: cannot read Secret kubeflow/$name"; exit 2
  fi
  jq -e --arg a "$k1" --arg b "$k2" '(.data[$a] // "") != "" and (.data[$b] // "") != ""' >/dev/null <<<"$j" \
    || { printf '      Secret kubeflow/%s: lacks %s or %s\n' "$name" "$k1" "$k2"; rc=1; }
done
exit "$rc"
