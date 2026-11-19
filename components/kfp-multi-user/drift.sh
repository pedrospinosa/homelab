#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: the two
# Secrets install.sh makes (D5) and keeps (5.3), and the store users
# install.sh removes (a deleted Profile's). Exit 0 when both Secrets are
# there with their keys and no store user is without a namespace, 1
# otherwise, 2 when the cluster or the store cannot be asked. Read-only;
# never prints a value.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/kfp-multi-user/lib.sh
source "$(dirname "$0")/lib.sh"
hl_load_profile
hl_require jq
ef="$(mktemp)"; trap 'rm -f "$ef"' EXIT
rc=0
for s in "mlpipeline-minio-artifact accesskey secretkey" "mysql-secret password username" "ml-pipeline-ui-tensorboard-proxy signing-secret signing-secret"; do
  read -r name k1 k2 <<<"$s"
  if ! j="$(kc -n kubeflow get secret "$name" -o json 2>"$ef")"; then
    if grep -q NotFound "$ef"; then printf '      Secret kubeflow/%s: missing (install.sh makes it)\n' "$name"; rc=1; continue; fi
    err "kfp-multi-user drift: cannot read Secret kubeflow/$name"; exit 2
  fi
  jq -e --arg a "$k1" --arg b "$k2" '(.data[$a] // "") != "" and (.data[$b] // "") != ""' >/dev/null <<<"$j" \
    || { printf '      Secret kubeflow/%s: lacks %s or %s\n' "$name" "$k1" "$k2"; rc=1; }
done
# A store that is not there yet has no users to judge: the Secrets above, or
# the Application, already say the component is not installed.
if ! kc -n kubeflow get deploy seaweedfs >/dev/null 2>"$ef"; then
  grep -q NotFound "$ef" && exit "$rc"
  err "kfp-multi-user drift: cannot read Deployment kubeflow/seaweedfs"; exit 2
fi
orphans="$(kfp_store_orphans)" || { err "kfp-multi-user drift: cannot list the store's users"; exit 2; }
while read -r n; do
  [[ -n "$n" ]] || continue
  printf '      store user %s: its namespace is gone (install.sh deletes it, with its keys)\n' "$n"; rc=1
done <<<"$orphans"
exit "$rc"
