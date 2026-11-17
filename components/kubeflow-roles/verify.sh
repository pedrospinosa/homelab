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
#                       cannot write or read Secrets; and what the roles allow
#                       but the cluster refuses: the editor's privileged pod
#                       (Pod Security baseline, labelled as a Profile's
#                       namespace must be), a Service with externalIPs, and
#                       an Ingress routing the gateway. Labelled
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
# kubeflow-view: filled in; on Kubernetes' own API groups it only reads
# (later applications aggregate verbs of their own into it, as Pipelines'
# readArtifact); and nothing in it reads Secrets, a wildcard included.
read_only() {
  kc get clusterrole kubeflow-view -o json | jq -e '
    ["", "apps", "autoscaling", "batch", "extensions", "policy", "networking.k8s.io",
     "rbac.authorization.k8s.io", "discovery.k8s.io", "*"] as $core
    | (.rules | length) > 0
    and all(.rules[]; (any(.apiGroups[]; IN($core[])) | not) or all(.verbs[]; IN("get", "list", "watch")))
    and all(.rules[]; ((any(.apiGroups[]; IN("", "*"))) and (.resources | index("secrets") or index("*"))) | not)' >/dev/null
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
# Read once: an API error fails the check rather than passing it.
no_istio_writes() {
  kc get clusterrole kubeflow-admin -o json | jq -e '
    (.rules | length) > 0
    and all(.rules[]; (any(.apiGroups[]; endswith("istio.io") or . == "*")
                       and any(.verbs[]; IN("get", "list", "watch") | not)) | not)' >/dev/null
}
hl_check "refused: kubeflow-admin (a Profile's owner) writes anything of Istio's (routes, gateways, policies)" no_istio_writes
hl_check "kubeflow-view is filled in, only reads, and not Secrets" read_only
if hl_gitops; then
  hl_check "Argo CD synced kubeflow-roles at its branch's GitHub commit, and finds it healthy" hl_app_synced kubeflow-roles
fi

if (( smoke )); then
  ns=hl-smoke-kubeflow-roles
  cleanup() {
    # The bindings go now, not with their namespace later: while they exist
    # the roles are in use, and uninstall refuses.
    kc -n "$ns" delete rolebinding editor viewer --ignore-not-found --wait=true >/dev/null 2>&1 || true
    kc delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  }
  trap cleanup EXIT
  cleanup
  kc wait --for=delete "namespace/$ns" --timeout=120s >/dev/null 2>&1 || true
  # Labelled as a Profile's namespace must be: Pod Security at least
  # baseline, without which an editor's privileged pod owns the node
  # (components/kubeflow-roles/README.md).
  bound() {  # bound: an editor and a viewer, bound in the namespace as a Profile binds them
    kc create namespace "$ns" >/dev/null || return 1
    kc label namespace "$ns" homelab.dagship.io/smoke=true pod-security.kubernetes.io/enforce=baseline >/dev/null || return 1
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
      && hl_cannot "$E" create authorizationpolicies.security.istio.io -n "$ns" \
      && hl_cannot "$E" create endpoints -n "$ns" && hl_cannot "$E" update endpoints -n "$ns"
  }
  viewer() { hl_can "$V" list pods -n "$ns" && hl_cannot "$V" create pods -n "$ns" && hl_cannot "$V" get secrets -n "$ns"; }
  hl_check "smoke: a namespace with an editor and a viewer bound as a Profile binds them" bound
  if (( HL_LAST_OK )); then
    hl_check "smoke: the editor creates pods, reads Secrets and VirtualServices in its namespace" editor
    hl_check "smoke: refused: the editor elsewhere, cluster-wide, binding roles (kubeflow-admin's), or writing Istio routes or policies" editor_kept_in
    hl_check "smoke: the viewer lists pods, and is refused creating them or reading Secrets" viewer
    # What the roles allow but the cluster must still refuse, as the editor.
    refused_create() {  # refused_create PATTERN: a server-side dry run as the editor fails with PATTERN
      local out
      out="$(kc --as="$E" -n "$ns" create --dry-run=server -f - 2>&1 >/dev/null)" && { echo "admitted"; return 1; }
      grep -q -- "$1" <<<"$out" || { echo "$out"; return 1; }
    }
    privileged() {
      refused_create 'violates PodSecurity' <<YAML
apiVersion: v1
kind: Pod
metadata: {name: hl-smoke-privileged}
spec:
  containers:
  - {name: main, image: $SMOKE_KUBECTL_IMAGE, securityContext: {privileged: true}}
YAML
    }
    external_ips() {
      refused_create 'externalIPs' <<'YAML'
apiVersion: v1
kind: Service
metadata: {name: hl-smoke-external-ips}
spec:
  ports: [{port: 80}]
  externalIPs: [192.0.2.1]
YAML
    }
    hl_check "smoke: refused: the editor's privileged pod (Pod Security baseline, as a Profile's namespace)" privileged
    hl_check "smoke: refused: the editor's Service with externalIPs (DenyServiceExternalIPs)" external_ips
    # An Ingress of class istio, which the editor may create, does not route
    # the gateway (mesh ingressControllerMode OFF, components/istio). Asked
    # with a token, so the request gets past authentication: the path's
    # answer is the same before and after (404 while nothing routes it, the
    # dashboard's page once it routes `/`), where the Ingress, to a Service
    # without endpoints, would make it a 503.
    ingress_ignored() {
      local hdr before got rc=0
      hdr="$(mktemp)"
      at() { curl -s --noproxy '*' --max-time 10 -H "@$hdr" -o /dev/null -w '%{http_code}' "http://127.0.0.1:${GATEWAY_HTTP_PORT}/$ns/"; }
      printf 'Authorization: Bearer %s\n' "$(kc -n default create token default --duration=10m)" > "$hdr" || rc=1
      before="$(at)"
      kc --as="$E" -n "$ns" create -f - >/dev/null <<YAML || rc=1
apiVersion: v1
kind: Service
metadata: {name: hl-smoke-ingress}
spec:
  ports: [{port: 80}]
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: hl-smoke-ingress
  annotations: {kubernetes.io/ingress.class: istio}
spec:
  rules:
  - http:
      paths:
      - path: /$ns/
        pathType: Prefix
        backend: {service: {name: hl-smoke-ingress, port: {number: 80}}}
YAML
      (( rc == 0 )) && sleep 15   # longer than istiod takes to push a route
      got="$(at)"
      rm -f "$hdr"
      kc --as="$E" -n "$ns" delete ingress,service hl-smoke-ingress --ignore-not-found --wait=true >/dev/null
      (( rc == 0 )) && [[ "$before" =~ ^(200|404)$ && "$got" == "$before" ]] || { echo "before $before, with the Ingress $got"; return 1; }
    }
    hl_check "smoke: refused: an Ingress the editor creates does not route the gateway" ingress_ignored
  fi
fi

hl_verify_done
