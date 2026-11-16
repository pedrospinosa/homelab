#!/usr/bin/env bash
#
# uninstall.sh — remove Dex, and the storage CRDs it made for itself. Nobody
# can log in afterwards, and /dex/ (which skips the gateway's authentication)
# then reaches whatever else routes it: so this is refused while the gateway
# routes anything but /oauth2/ and /dex/, or while a later component's
# Application exists. On a GitOps profile it deletes the Application (C13),
# which takes the namespace and the Secrets install.sh made in it. Asks first
# unless told otherwise.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/dex/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done

# What would be left open. A kubectl error stops the script rather than
# reading as "nothing there".
later=()
if hl_gitops; then
  apps="$(hl_apps_after dex)" || die "dex: cannot tell which later components are installed"
  for c in $apps; do later+=("Application argocd/$c"); done
fi
if vs="$(kc get virtualservices.networking.istio.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>&1)"; then
  while read -r v; do
    case "$v" in ""|oauth2-proxy/oauth2-proxy|auth/dex) ;; *) later+=("VirtualService $v") ;; esac
  done <<<"$vs"
elif ! grep -q "the server doesn't have a resource type" <<<"$vs"; then
  die "dex: cannot list VirtualServices: $vs"
fi
if (( ${#later[@]} )); then
  err "dex: the gateway still routes to these, and one could answer /dex/ unauthenticated; uninstall them first (later in components/ORDER):"
  printf '      %s\n' "${later[@]}" >&2
  exit 1
fi

if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove Dex from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall Dex from '$CLUSTER_NAME'? Nobody will be able to log in. [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

if hl_gitops; then
  hl_app_uninstall dex
else
  for f in 03-dex.yaml 02-crds.yaml 01-namespace.yaml; do
    kc delete --ignore-not-found --timeout=300s -f "$m/$f" >/dev/null
  done
fi
# The CRDs Dex created at start (its storage), which no manifest names.
crds="$(kc get crd -o name)" || die "dex: cannot list CRDs"
while read -r c; do
  if [[ "$c" == *.dex.coreos.com ]]; then kc delete --timeout=300s "$c" >/dev/null; fi
done <<<"$crds"
ok "dex removed from $CLUSTER_NAME"
