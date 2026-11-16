#!/usr/bin/env bash
#
# verify.sh — are the Kubeflow roles there, filled in, and only as wide as
# they say? One `ok` or `FAIL` line per assertion; exit 1 if any failed.
#
#   verify.sh           read-only: the six ClusterRoles exist; the
#                       aggregation controller has filled kubeflow-admin,
#                       -edit and -view from the roles labelled for them
#                       (Kubernetes' resources, and Istio's from
#                       components/istio); kubeflow-view only reads, and not
#                       Secrets; not even kubeflow-admin writes Istio routes,
#                       gateways or policies (C7); on a GitOps profile, that Argo CD has synced
#                       this commit and finds it healthy
#   verify.sh --smoke   also: a service account bound to kubeflow-edit in a
#                       throwaway namespace (as a Profile binds a
#                       contributor) can create pods there, and nothing
#                       outside it (C7); one bound to kubeflow-view reads but
#                       cannot write or read Secrets. Labelled
#                       homelab.dagship.io/smoke=true, deleted on exit.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac

exists() { local r; for r in "$@"; do kc get clusterrole "$r" >/dev/null || return 1; done; }
# grants ROLE GROUP RESOURCE VERB: the role's (aggregated) rules allow it.
grants() {
  kc get clusterrole "$1" -o json | jq -e --arg g "$2" --arg r "$3" --arg v "$4" '
    any(.rules[]?; (.apiGroups | index($g) or index("*")) and (.resources | index($r) or index("*"))
                   and (.verbs | index($v) or index("*")))' >/dev/null
}
read_only() {
  kc get clusterrole kubeflow-view -o json | jq -e '
    (.rules | length) > 0
    and all(.rules[]; all(.verbs[]; IN("get", "list", "watch")))
    and all(.rules[]; (.resources | index("secrets") | not))' >/dev/null
}

hl_check "the six Kubeflow ClusterRoles exist" exists kubeflow-admin kubeflow-edit kubeflow-view \
  kubeflow-kubernetes-admin kubeflow-kubernetes-edit kubeflow-kubernetes-view
hl_check "kubeflow-admin is filled in: it manages role bindings (from kubeflow-kubernetes-admin)" grants kubeflow-admin rbac.authorization.k8s.io rolebindings create
hl_check "kubeflow-admin has everything kubeflow-edit has (it creates pods)" grants kubeflow-admin "" pods create
hl_check "kubeflow-edit is filled in: it creates pods (from kubeflow-kubernetes-edit)" grants kubeflow-edit "" pods create
hl_check "kubeflow-edit reads Istio's resources (from components/istio's kubeflow-istio-edit)" grants kubeflow-edit networking.istio.io virtualservices get
# Nobody in a Profile, its owner included, routes through the gateway or
# changes its policies: /dex/ and /oauth2/ skip authentication only while
# nothing else answers there (components/oauth2-proxy).
no_istio_writes() {
  local r v
  # `! grants` would also pass on an API error: read the role first.
  kc get clusterrole kubeflow-admin -o json | jq -e '(.rules | length) > 0' >/dev/null || return 1
  for r in "networking.istio.io virtualservices" "networking.istio.io gateways" "security.istio.io authorizationpolicies" \
           "security.istio.io requestauthentications"; do
    for v in create update patch delete; do
      # shellcheck disable=SC2086   # r is "GROUP RESOURCE"
      ! grants kubeflow-admin $r "$v" || { echo "kubeflow-admin may $v $r"; return 1; }
    done
  done
}
hl_check "refused: kubeflow-admin (a Profile's owner) writes Istio routes, gateways or policies" no_istio_writes
hl_check "kubeflow-view is filled in, only reads, and not Secrets" read_only
if hl_gitops; then
  hl_check "Argo CD synced kubeflow-roles at its branch's GitHub commit, and finds it healthy" hl_app_synced kubeflow-roles
fi

if (( smoke )); then
  ns=hl-smoke-kubeflow-roles
  cleanup() { kc delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
  trap cleanup EXIT
  cleanup
  kc wait --for=delete "namespace/$ns" --timeout=120s >/dev/null 2>&1 || true
  bound() {  # bound: an editor and a viewer, bound in the namespace as a Profile binds them
    kc create namespace "$ns" >/dev/null && kc label namespace "$ns" homelab.dagship.io/smoke=true >/dev/null || return 1
    kc -n "$ns" create serviceaccount editor >/dev/null && kc -n "$ns" create serviceaccount viewer >/dev/null || return 1
    kc -n "$ns" create rolebinding editor --clusterrole=kubeflow-edit --serviceaccount="$ns:editor" >/dev/null || return 1
    kc -n "$ns" create rolebinding viewer --clusterrole=kubeflow-view --serviceaccount="$ns:viewer" >/dev/null
  }
  E="system:serviceaccount:$ns:editor" V="system:serviceaccount:$ns:viewer"
  editor() { hl_can "$E" create pods -n "$ns" && hl_can "$E" get secrets -n "$ns" && hl_can "$E" get virtualservices.networking.istio.io -n "$ns"; }
  editor_kept_in() {
    hl_cannot "$E" create pods -n default && hl_cannot "$E" get secrets -n kube-system \
      && hl_cannot "$E" create clusterrolebindings && hl_cannot "$E" create rolebindings -n "$ns" \
      && hl_cannot "$E" delete namespaces && hl_cannot "$E" create virtualservices.networking.istio.io -n "$ns" \
      && hl_cannot "$E" create authorizationpolicies.security.istio.io -n "$ns"
  }
  viewer() { hl_can "$V" list pods -n "$ns" && hl_cannot "$V" create pods -n "$ns" && hl_cannot "$V" get secrets -n "$ns"; }
  hl_check "smoke: a namespace with an editor and a viewer bound as a Profile binds them" bound
  if (( HL_LAST_OK )); then
    hl_check "smoke: the editor creates pods, reads Secrets and VirtualServices in its namespace" editor
    hl_check "smoke: refused: the editor elsewhere, cluster-wide, binding roles (kubeflow-admin's), or writing Istio routes or policies" editor_kept_in
    hl_check "smoke: the viewer lists pods, and is refused creating them or reading Secrets" viewer
  fi
fi

hl_verify_done
