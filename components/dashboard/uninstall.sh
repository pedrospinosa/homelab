#!/usr/bin/env bash
#
# uninstall.sh — remove the dashboard, the Profile controller and the
# PodDefaults webhook. Refused while any Profile exists: deleting the CRD
# would delete every Profile, and with it every namespace and all that is in
# it. Also refused while a later component's Application exists. On a GitOps
# profile it deletes the Application (C13). Then removes what the cluster
# made for it in the kubeflow namespace (components/istio's, which stays):
# the webhook's certificate Secret and the controller's leader Lease. Asks
# first unless told otherwise.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/dashboard/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done

# What still uses it. A kubectl error stops the script rather than reading as
# "nothing there".
later=()
if hl_gitops; then
  apps="$(hl_apps_after dashboard)" || die "dashboard: cannot tell which later components are installed"
  for c in $apps; do later+=("Application argocd/$c"); done
fi
if profiles="$(kc get profiles.kubeflow.org -o name 2>&1)"; then
  while read -r p; do [[ -n "$p" ]] && later+=("$p"); done <<<"$profiles"
elif ! grep -q "the server doesn't have a resource type" <<<"$profiles"; then
  die "dashboard: cannot list Profiles: $profiles"
fi
if (( ${#later[@]} )); then
  err "dashboard: still in use; remove these first (a Profile on purpose: deleting it deletes its namespace and everything in it):"
  printf '      %s\n' "${later[@]}" >&2
  exit 1
fi

if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove the dashboard from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall the dashboard and the Profile controller from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

if hl_gitops; then
  hl_app_uninstall dashboard
else
  for f in 02-dashboard.yaml 01-crds.yaml; do
    kc delete --ignore-not-found --timeout=300s -f "$m/$f" >/dev/null
  done
fi
kc -n kubeflow delete secret poddefaults-webhook-certs --ignore-not-found >/dev/null
kc -n kubeflow delete lease kubeflow-profile-controller --ignore-not-found >/dev/null
ok "dashboard removed from $CLUSTER_NAME"
