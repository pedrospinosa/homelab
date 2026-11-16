#!/usr/bin/env bash
#
# uninstall.sh — remove oauth2-proxy and the gateway's authentication. The
# gateway then lets every request through again (istio's ALLOW-all policy),
# so this is refused while the gateway routes anything but oauth2-proxy's own
# path, or while a later component's Application exists: removing it would
# leave them open. On a GitOps profile it deletes the Application (C13),
# which takes the namespace and the Secret install.sh made in it. Asks first
# unless told otherwise.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/oauth2-proxy/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done

# What would be left open. A kubectl error stops the script rather than
# reading as "nothing there".
later=()
if hl_gitops; then
  apps="$(hl_apps_after oauth2-proxy)" || die "oauth2-proxy: cannot tell which later components are installed"
  for c in $apps; do later+=("Application argocd/$c"); done
fi
# No VirtualService CRD (Istio gone) means none; any other error stops here.
if vs="$(kc get virtualservices.networking.istio.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>&1)"; then
  while read -r v; do
    [[ -n "$v" && "$v" != oauth2-proxy/oauth2-proxy ]] && later+=("VirtualService $v")
  done <<<"$vs"
elif ! grep -q "the server doesn't have a resource type" <<<"$vs"; then
  die "oauth2-proxy: cannot list VirtualServices: $vs"
fi
if (( ${#later[@]} )); then
  err "oauth2-proxy: the gateway still routes to these, which would be left open; uninstall them first (later in components/ORDER):"
  printf '      %s\n' "${later[@]}" >&2
  exit 1
fi

if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove oauth2-proxy from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall oauth2-proxy from '$CLUSTER_NAME'? The gateway will authenticate nothing. [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

if hl_gitops; then
  hl_app_uninstall oauth2-proxy
else
  for f in 04-gateway-auth.yaml 03-cluster-jwks-proxy.yaml 02-oauth2-proxy.yaml 01-namespace.yaml; do
    kc delete --ignore-not-found --timeout=300s -f "$m/$f" >/dev/null
  done
fi
ok "oauth2-proxy removed from $CLUSTER_NAME"
