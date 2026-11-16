#!/usr/bin/env bash
#
# verify.sh — is Istio up, and does the platform's gateway answer on the
# host? One `ok` or `FAIL` line per assertion; exit 1 if any failed.
#
#   verify.sh           read-only: the CRDs, istiod and the gateway rolled
#                       out, Istio CNI on every node, Pod Security, the
#                       gateway's NodePorts, kubeflow-gateway, the gateway
#                       answering on the host's GATEWAY_HTTP_PORT, refusals
#                       (C7); on a GitOps profile, that Argo CD has synced
#                       this commit and finds it healthy
#   verify.sh --smoke   also a pod in `kubeflow` gets an Istio sidecar and
#                       runs under the restricted Pod Security standard,
#                       which only Istio CNI makes possible (no privileged
#                       init container). Labelled homelab.dagship.io/smoke=
#                       true, deleted on exit.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq curl
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac

established() { [[ "$(kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" == True ]]; }
rolled_out() {  # namespace kind name...
  local ns="$1" kind="$2" n bad; shift 2
  for n in "$@"; do
    bad="$(kc -n "$ns" get "$kind" "$n" -o jsonpath='{.spec.replicas} {.status.replicas} {.status.updatedReplicas} {.status.availableReplicas} {.metadata.generation} {.status.observedGeneration}' \
      | awk '$1 != $2 || $1 != $3 || $1 != $4 || $5 != $6')"
    [[ -z "$bad" ]] || return 1
  done
}
cni_everywhere() {
  local s; s="$(kc -n kube-system get ds istio-cni-node -o jsonpath='{.status.desiredNumberScheduled} {.status.numberReady} {.status.updatedNumberScheduled} {.metadata.generation} {.status.observedGeneration}')"
  awk '{ exit !($1 > 0 && $1 == $2 && $1 == $3 && $4 == $5) }' <<<"$s" \
    && [[ "${s%% *}" == "$(kc get nodes -o name | wc -l)" ]]
}
restricted() { [[ "$(kc get ns "$1" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" == restricted ]]; }
injecting() { [[ "$(kc get ns kubeflow -o jsonpath='{.metadata.labels.istio-injection}')" == enabled ]]; }
nodeports() {
  [[ "$(kc -n istio-system get svc istio-ingressgateway -o jsonpath='{.spec.type} {.spec.ports[?(@.name=="http2")].nodePort} {.spec.ports[?(@.name=="https")].nodePort}')" == "NodePort 30880 30443" ]]
}
# Host port -> kind -> NodePort -> the gateway's Envoy. Any answer from Envoy
# counts: with nothing routed yet it is a 403 or 404.
answers() { curl -s -o /dev/null -D - --max-time 10 "http://127.0.0.1:${GATEWAY_HTTP_PORT}/" | grep -qi '^server: istio-envoy'; }
DEF="system:serviceaccount:default:default"

for crd in gateways.networking.istio.io virtualservices.networking.istio.io destinationrules.networking.istio.io \
           sidecars.networking.istio.io authorizationpolicies.security.istio.io requestauthentications.security.istio.io \
           peerauthentications.security.istio.io; do
  hl_check "CRD $crd established" established "$crd"
done
hl_check "istiod and istio-ingressgateway rolled out" rolled_out istio-system deploy istiod istio-ingressgateway
hl_check "Istio CNI ready on every node" cni_everywhere
hl_check "istio-system enforces the restricted Pod Security standard" restricted istio-system
hl_check "kubeflow enforces the restricted Pod Security standard" restricted kubeflow
hl_check "kubeflow has sidecar injection on" injecting
hl_check "the gateway's Service is NodePort 30880 (HTTP) and 30443 (HTTPS)" nodeports
hl_check "Gateway kubeflow/kubeflow-gateway exists" kc -n kubeflow get gateway.networking.istio.io kubeflow-gateway
hl_check "the gateway answers on host port $GATEWAY_HTTP_PORT (server: istio-envoy)" answers
hl_check "refused: a pod's default ServiceAccount creates AuthorizationPolicies in istio-system" hl_cannot "$DEF" create authorizationpolicies.security.istio.io -n istio-system
hl_check "refused: a pod's default ServiceAccount edits Gateways in kubeflow" hl_cannot "$DEF" patch gateways.networking.istio.io -n kubeflow
if hl_gitops; then
  hl_check "Argo CD synced istio at its branch's GitHub commit, and finds it healthy" hl_app_synced istio
fi

if (( smoke )); then
  pod=hl-smoke-istio
  cleanup() { kc -n kubeflow delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
  trap cleanup EXIT
  cleanup
  kc -n kubeflow wait --for=delete "pod/$pod" --timeout=60s >/dev/null 2>&1 || true
  run() {
    kc create -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: kubeflow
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
    command: [sh, -c, "sleep 5; echo HL-SMOKE OK"]
    securityContext:
      allowPrivilegeEscalation: false
      capabilities: {drop: [ALL]}
YAML
  }
  injected() {
    local i phase
    for (( i = 0; i < 60; i++ )); do
      phase="$(kc -n kubeflow get pod "$pod" -o jsonpath='{.status.phase}')"
      [[ "$phase" == Succeeded || "$phase" == Failed ]] && break; sleep 3
    done
    [[ "$phase" == Succeeded ]] || return 1
    # The sidecar is there (a native sidecar: an init container that stays),
    # and nothing privileged set up its traffic: no istio-init.
    kc -n kubeflow get pod "$pod" -o json | jq -e '
      ([.spec.initContainers[]?, .spec.containers[]] | map(.name) | index("istio-proxy") != null)
      and ([.spec.initContainers[]?.name] | index("istio-init") == null)' >/dev/null
  }
  hl_check "smoke: a restricted pod in kubeflow is admitted" run
  (( HL_LAST_OK )) && hl_check "smoke: it gets an Istio sidecar, set up by CNI (no istio-init), and completes" injected
fi

hl_verify_done
