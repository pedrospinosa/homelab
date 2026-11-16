#!/usr/bin/env bash
#
# uninstall.sh — remove the Kubeflow ClusterRoles. Refused while anything
# binds one of them (every Profile binds its owner and contributors, and a
# binding to a missing role grants nothing, silently), or while a later
# component's Application exists. On a GitOps profile it deletes the
# Application (C13). Asks first unless told otherwise.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq
m="$HL_ROOT/components/kubeflow-roles/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done

# What still uses them. A kubectl error stops the script rather than reading
# as "nothing there".
later=()
if hl_gitops; then
  apps="$(hl_apps_after kubeflow-roles)" || die "kubeflow-roles: cannot tell which later components are installed"
  for c in $apps; do later+=("Application argocd/$c"); done
fi
bindings="$(kc get rolebindings,clusterrolebindings -A -o json)" || die "kubeflow-roles: cannot list role bindings"
bound="$(jq -r '.items[]
  | select(.roleRef.kind == "ClusterRole" and (.roleRef.name | IN("kubeflow-admin", "kubeflow-edit", "kubeflow-view")))
  | "\(.kind) \(.metadata.namespace // "")/\(.metadata.name) -> \(.roleRef.name)"' <<<"$bindings")" \
  || die "kubeflow-roles: cannot read the role bindings"
while read -r b; do
  [[ -n "$b" ]] && later+=("$b")
done <<<"$bound"
if (( ${#later[@]} )); then
  err "kubeflow-roles: still in use; remove these first (later in components/ORDER):"
  printf '      %s\n' "${later[@]}" >&2
  exit 1
fi

if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove the Kubeflow roles from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall the Kubeflow ClusterRoles from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

if hl_gitops; then
  hl_app_uninstall kubeflow-roles
else
  kc delete --ignore-not-found --timeout=300s -f "$m/01-cluster-roles.yaml" >/dev/null
fi
ok "kubeflow-roles removed from $CLUSTER_NAME"
