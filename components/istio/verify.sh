#!/usr/bin/env bash
#
# verify.sh — is Istio up, and does the platform's gateway answer on the
# host? One `ok` or `FAIL` line per assertion; exit 1 if any failed.
#
#   verify.sh           read-only: the CRDs, istiod and the gateway rolled
#                       out, Istio CNI on every node, Pod Security and
#                       injection, the gateway's Service and placement
#                       against the profile's GATEWAY_NODE_*_PORT and the
#                       kind node's port mappings, kubeflow-gateway, the
#                       gateway answering on the host's GATEWAY_HTTP_PORT,
#                       refusals of what Istio's service accounts hold (C7);
#                       on a GitOps profile, that Argo CD has synced this
#                       commit and finds it healthy
#   verify.sh --smoke   also: a pod in `kubeflow` gets an Istio sidecar and
#                       runs under the restricted Pod Security standard,
#                       which only Istio CNI makes possible (no privileged
#                       init container); and a pod elsewhere reaches the API
#                       server but not the gateway (its NetworkPolicy admits
#                       only traffic from outside the cluster). Labelled
#                       homelab.dagship.io/smoke=true, deleted on exit.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq curl
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac

established() { [[ "$(kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" == True ]]; }
rolled_out() {  # namespace kind name...: replicas set, all updated and available, generation observed
  local ns="$1" kind="$2" n; shift 2
  for n in "$@"; do
    kc -n "$ns" get "$kind" "$n" -o json | jq -e '
      (.spec.replicas // 0) as $want | $want > 0
      and (.status.replicas // 0) == $want and (.status.updatedReplicas // 0) == $want
      and (.status.availableReplicas // 0) == $want
      and .metadata.generation == (.status.observedGeneration // 0)' >/dev/null || return 1
  done
}
cni_everywhere() {
  kc -n kube-system get ds istio-cni-node -o json | jq -e --argjson nodes "$(kc get nodes -o name | wc -l)" '
    (.status.desiredNumberScheduled // 0) as $n | $n > 0 and $n == $nodes
    and (.status.numberReady // 0) == $n and (.status.updatedNumberScheduled // 0) == $n
    and .metadata.generation == (.status.observedGeneration // 0)' >/dev/null
}
restricted() { [[ "$(kc get ns "$1" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" == restricted ]]; }
injecting() { [[ "$(kc get ns "$1" -o jsonpath='{.metadata.labels.istio-injection}')" == enabled ]]; }
service() {
  [[ "$(kc -n istio-system get svc istio-ingressgateway -o jsonpath='{.spec.type} {.spec.externalTrafficPolicy} {.spec.ports[?(@.name=="http2")].nodePort} {.spec.ports[?(@.name=="https")].nodePort}')" \
     == "NodePort Local $GATEWAY_NODE_HTTP_PORT $GATEWAY_NODE_HTTPS_PORT" ]]
}
# externalTrafficPolicy Local answers only on the node the pod runs on, which
# must be the one kind publishes the ports on.
on_control_plane() {
  local nodes
  nodes="$(kc -n istio-system get pods -l app=istio-ingressgateway,istio=ingressgateway --field-selector=status.phase=Running -o jsonpath='{.items[*].spec.nodeName}')"
  [[ "$nodes" == "$CLUSTER_NAME-control-plane" ]]
}
# The host's gateway ports lead to the NodePorts (kind cannot change this
# after creation, so a mismatch means recreating the cluster).
mapped() {
  local cp="$CLUSTER_NAME-control-plane"
  docker port "$cp" "$GATEWAY_NODE_HTTP_PORT/tcp" | grep -q ":$GATEWAY_HTTP_PORT\$" \
    && docker port "$cp" "$GATEWAY_NODE_HTTPS_PORT/tcp" | grep -q ":$GATEWAY_HTTPS_PORT\$"
}
# The gateway's NetworkPolicy tells pods by kind's default pod subnet
# (render.sh); every node's range must sit inside it.
pod_cidrs() {
  local cidrs; cidrs="$(kc get nodes -o jsonpath='{.items[*].spec.podCIDR}')"
  python3 -I -c 'import ipaddress, sys
net = ipaddress.ip_network("10.244.0.0/16")
cidrs = sys.argv[1].split()
sys.exit(0 if cidrs and all(ipaddress.ip_network(c).subnet_of(net) for c in cidrs) else 1)' "$cidrs"
}
# Host port -> kind -> NodePort -> the gateway's Envoy. Any answer from Envoy
# counts: with nothing routed yet it is a 404.
answers() { curl -s --noproxy '*' -o /dev/null -D - --max-time 10 "http://127.0.0.1:${GATEWAY_HTTP_PORT}/" | grep -qi '^server: istio-envoy'; }
GW="system:serviceaccount:istio-system:istio-ingressgateway-service-account"
READER="system:serviceaccount:istio-system:istio-reader-service-account"
CNI="system:serviceaccount:kube-system:istio-cni"
reader_refused() {
  hl_cannot "$READER" create pods -A && hl_cannot "$READER" update secrets -A && hl_cannot "$READER" delete secrets -A
}

for crd in gateways.networking.istio.io virtualservices.networking.istio.io destinationrules.networking.istio.io \
           sidecars.networking.istio.io authorizationpolicies.security.istio.io requestauthentications.security.istio.io \
           peerauthentications.security.istio.io; do
  hl_check "CRD $crd established" established "$crd"
done
hl_check "istiod and istio-ingressgateway rolled out, one replica each" rolled_out istio-system deploy istiod istio-ingressgateway
hl_check "cluster-local-gateway rolled out (P5-1: Knative's in-cluster names)" rolled_out istio-system deploy cluster-local-gateway
local_jwt() {  # every call to the cluster-local gateway needs a service account's token
  [[ "$(kc -n istio-system get authorizationpolicy cluster-local-gateway-require-jwt -o jsonpath='{.spec.action}')" == DENY ]] \
    && kc -n istio-system get requestauthentication cluster-local-gateway-jwt -o json | jq -e '
         (.spec.jwtRules | length) >= 3
         and all(.spec.jwtRules[]; ([.outputClaimToHeaders[].header] | index("kubeflow-userid")) != null)
         and any(.spec.jwtRules[]; .issuer | endswith("/dex"))' >/dev/null
}
hl_check "the cluster-local gateway refuses a call without a token, and names the caller in kubeflow-userid (a service account's or a Dex login's)" local_jwt
hl_check "Istio CNI ready on every node" cni_everywhere
for ns in istio-system kubeflow kubeflow-system; do
  hl_check "$ns enforces the restricted Pod Security standard" restricted "$ns"
done
for ns in kubeflow kubeflow-system; do
  hl_check "$ns has sidecar injection on" injecting "$ns"
done
hl_check "the gateway's Service is NodePort $GATEWAY_NODE_HTTP_PORT (HTTP) and $GATEWAY_NODE_HTTPS_PORT (HTTPS), externalTrafficPolicy Local" service
hl_check "the gateway runs on the control plane" on_control_plane
hl_check "kind maps host ports $GATEWAY_HTTP_PORT and $GATEWAY_HTTPS_PORT to those NodePorts" mapped
hl_check "every node's pod range is inside the one the gateway's NetworkPolicy excepts" pod_cidrs
hl_check "Gateway kubeflow/kubeflow-gateway exists" kc -n kubeflow get gateway.networking.istio.io kubeflow-gateway
hl_check "the gateway answers on host port $GATEWAY_HTTP_PORT (server: istio-envoy)" answers
# C7: what each service account holds, and what it does not.
hl_check "the gateway's ServiceAccount reads Secrets in istio-system (its certificates)" hl_can "$GW" get secrets -n istio-system
hl_check "refused: the gateway's ServiceAccount reads Secrets in kubeflow" hl_cannot "$GW" get secrets -n kubeflow
hl_check "refused: the gateway's ServiceAccount reads Secrets in cert-manager" hl_cannot "$GW" get secrets -n cert-manager
hl_check "refused: Istio CNI's ServiceAccount reads Secrets" hl_cannot "$CNI" get secrets -n kube-system
hl_check "istio-reader's ServiceAccount reads Secrets cluster-wide (upstream; unused here)" hl_can "$READER" list secrets -A
hl_check "refused: istio-reader's ServiceAccount creates pods, or changes or deletes Secrets" reader_refused
if hl_gitops; then
  hl_check "Argo CD synced istio at its branch's GitHub commit, and finds it healthy" hl_app_synced istio
fi

if (( smoke )); then
  pod=hl-smoke-istio ns=hl-smoke-istio
  cleanup() {
    kc -n kubeflow delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    kc delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  }
  trap cleanup EXIT
  cleanup
  kc -n kubeflow wait --for=delete "pod/$pod" --timeout=60s >/dev/null 2>&1 || true
  kc wait --for=delete "namespace/$ns" --timeout=120s >/dev/null 2>&1 || true
  run() {  # run NAMESPACE COMMAND
    local cmd; cmd="$(jq -Rn --arg c "$2" '$c')"  # a JSON string is a YAML one
    kc create -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $1
  labels:
    homelab.dagship.io/smoke: "true"
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    seccompProfile: {type: RuntimeDefault}
  containers:
  - name: main
    image: $SMOKE_KUBECTL_IMAGE
    command: [sh, -c, $cmd]
    securityContext:
      allowPrivilegeEscalation: false
      capabilities: {drop: [ALL]}
YAML
  }
  finished() {  # finished NAMESPACE: the pod ran to Succeeded
    local i phase
    for (( i = 0; i < 60; i++ )); do
      phase="$(kc -n "$1" get pod "$pod" -o jsonpath='{.status.phase}')"
      [[ "$phase" == Succeeded || "$phase" == Failed ]] && break; sleep 3
    done
    [[ "$phase" == Succeeded ]]
  }
  injected() {
    finished kubeflow || return 1
    # The sidecar is there (a native sidecar: an init container that stays),
    # and nothing privileged set up its traffic: no istio-init.
    kc -n kubeflow get pod "$pod" -o json | jq -e '
      ([.spec.initContainers[]?, .spec.containers[]] | map(.name) | index("istio-proxy") != null)
      and ([.spec.initContainers[]?.name] | index("istio-init") == null)' >/dev/null
  }
  # Each curl prints its HTTP code, 000 when no answer came. Expanded in the pod.
  # shellcheck disable=SC2016
  probe='printf "api=%s " "$(curl -sk -o /dev/null -w "%{http_code}" --max-time 5 https://kubernetes.default.svc/healthz)"; printf "gateway=%s\n" "$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 http://istio-ingressgateway.istio-system/)"; true'
  kept_out() {
    finished "$ns" || return 1
    local out; out="$(kc -n "$ns" logs "$pod")"
    [[ "$out" =~ api=[1-5][0-9][0-9]\ gateway=000 ]] || { echo "$out"; return 1; }
  }
  hl_check "smoke: a restricted pod in kubeflow is admitted" run kubeflow "sleep 5; echo HL-SMOKE OK"
  (( HL_LAST_OK )) && hl_check "smoke: it gets an Istio sidecar, set up by CNI (no istio-init), and completes" injected
  kc create namespace "$ns" >/dev/null && kc label namespace "$ns" homelab.dagship.io/smoke=true >/dev/null
  hl_check "smoke: a pod outside the mesh is admitted" run "$ns" "$probe"
  (( HL_LAST_OK )) && hl_check "smoke: it reaches the API server and not the gateway (refused: pods are not the gateway's clients)" kept_out
fi

hl_verify_done
