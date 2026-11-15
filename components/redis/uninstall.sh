#!/usr/bin/env bash
#
# uninstall.sh — remove what install.sh added. Redis keeps nothing on disk, so
# what is lost is what `feast materialize` wrote, which it can write again.
# Asks first unless told otherwise.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/redis/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove Redis from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall Redis (and the online features in it) from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

for f in 02-redis.yaml 01-namespace.yaml; do
  kc delete --ignore-not-found -f "$m/$f" >/dev/null
done
ok "redis removed from $CLUSTER_NAME"
