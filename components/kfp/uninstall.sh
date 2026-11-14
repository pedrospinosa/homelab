#!/usr/bin/env bash
#
# uninstall.sh — remove what install.sh added: KFP's namespaced objects, then
# its namespace, CRDs and ClusterRoles. The namespace takes KFP's database,
# artifact store and the axl-object-store Secret with it.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
here="$HL_ROOT/components/kfp"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived: removing KFP discards its database and artifacts. Pass --yes-destroy-live."
elif (( ! yes && ! live )); then
  read -rp "Remove KFP, its database and its artifacts from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

kc delete --ignore-not-found -f "$here/manifests/02-kfp.yaml" >/dev/null
kc delete --ignore-not-found -f "$here/manifests/01-cluster-scoped.yaml" >/dev/null
ok "kfp removed from $CLUSTER_NAME"
