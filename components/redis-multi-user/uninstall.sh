#!/usr/bin/env bash
#
# uninstall.sh — remove what install.sh added: the DecoratorController and
# its hook first, so nothing makes the stores again, then every Profile
# namespace's feast-redis. Redis keeps nothing on disk, so what is lost is
# what `feast materialize` wrote, which it can write again. Asks first unless
# told otherwise.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/redis-multi-user/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove every Profile's Redis from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall every Profile's Redis (and the online features in them) from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

if hl_gitops; then
  hl_app_uninstall redis-multi-user
else
  kc delete --ignore-not-found -f "$m/01-controller.yaml" >/dev/null
fi
# metacontroller leaves a DecoratorController's attachments behind when the
# controller goes.
kc delete deployments,services,networkpolicies -A -l app.kubernetes.io/component=redis-multi-user --ignore-not-found >/dev/null
ok "redis-multi-user removed from $CLUSTER_NAME"
