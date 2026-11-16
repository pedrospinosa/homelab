#!/usr/bin/env bash
#
# uninstall.sh — remove Istio and the kubeflow namespaces it ships. Refused
# while anything later lives in the mesh: a later component's Application, a
# pod in either kubeflow namespace, or a VirtualService anywhere, since the
# namespaces and Istio's CRDs would take them with them. On a GitOps profile
# it deletes the Application (C13); Argo CD keeps the two namespaces
# (Delete=false) and Istio's CRDs (upstream's helm.sh/resource-policy: keep),
# so deleting the Application by hand cannot take later components' objects,
# and hl_app_uninstall then deletes those itself. Asks first unless told
# otherwise.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/istio/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done

# What would go with the mesh. A kubectl error stops the script rather than
# reading as "nothing there".
later=()
if hl_gitops; then
  after=0
  for c in $(hl_components); do
    if (( after )); then
      rc=0; hl_app_json "$c" >/dev/null || rc=$?
      (( rc == 0 )) && later+=("Application argocd/$c")
      (( rc <= 1 )) || die "istio: cannot read Application $c"
    fi
    [[ "$c" == istio ]] && after=1
  done
fi
for ns in kubeflow kubeflow-system; do
  while read -r p; do [[ -n "$p" ]] && later+=("pod $ns/$p"); done \
    < <(kc -n "$ns" get pods --ignore-not-found -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
done
if kc get crd virtualservices.networking.istio.io >/dev/null 2>&1; then
  while read -r v; do [[ -n "$v" ]] && later+=("VirtualService $v"); done \
    < <(kc get virtualservices.networking.istio.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}')
fi
if (( ${#later[@]} )); then
  err "istio: still in use; uninstall these first (later in components/ORDER):"
  printf '      %s\n' "${later[@]}" >&2
  exit 1
fi

if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove Istio from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall Istio and the kubeflow namespaces from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

if hl_gitops; then
  hl_app_uninstall istio   # and the namespaces and CRDs Argo CD keeps
else
  for f in 04-kubeflow.yaml 03-istio.yaml 02-istio-system.yaml 01-crds.yaml; do
    kc delete --ignore-not-found --timeout=300s -f "$m/$f" >/dev/null
  done
fi
ok "istio removed from $CLUSTER_NAME"
