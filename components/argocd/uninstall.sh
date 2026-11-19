#!/usr/bin/env bash
#
# uninstall.sh — remove Argo CD. Refused while any Application exists:
# deleting one deletes what it applied (its finalizer), so the components
# come out first, each with its own uninstall.sh, or the cluster with
# `hl down`.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/argocd/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove Argo CD from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall Argo CD from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi
# An Application left behind would never lose its finalizer once the
# controller is gone, and the CRD's deletion would wait on it forever; so a
# failed list is a stop, not an empty one.
if kc get crd applications.argoproj.io >/dev/null 2>&1; then
  left="$(kc -n argocd get applications.argoproj.io -o name)" || die "argocd: cannot list Applications; not removing anything"
  [[ -z "$left" ]] || die "argocd: Applications still exist (${left//$'\n'/ }); uninstall those components first."
fi

kc -n argocd delete secret repo-homelab --ignore-not-found --timeout=120s >/dev/null
for f in 03-argocd.yaml 02-crds.yaml 01-namespace.yaml; do
  kc delete --ignore-not-found --timeout=300s -f "$m/$f" >/dev/null
done
ok "argocd removed from $CLUSTER_NAME"
