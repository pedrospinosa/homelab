#!/usr/bin/env bash
#
# verify.sh — is cert-manager up and issuing? One `ok` or `FAIL` line per
# assertion; exit 1 if any failed.
#
#   verify.sh           read-only: the CRDs, the three Deployments, the
#                       kubeflow-self-signing-issuer Ready, the namespace's
#                       restricted Pod Security; on a GitOps profile, that
#                       Argo CD has synced this commit and finds it healthy
#   verify.sh --smoke   also a Certificate from that issuer becomes Ready and
#                       its Secret holds a certificate, in a namespace
#                       labelled homelab.dagship.io/smoke=true, deleted on exit

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac

established() { [[ "$(kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" == True ]]; }
rolled_out() {
  local bad
  bad="$(kc -n cert-manager get deploy -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.replicas}{" "}{.status.replicas}{" "}{.status.updatedReplicas}{" "}{.status.availableReplicas}{" "}{.metadata.generation}{" "}{.status.observedGeneration}{"\n"}{end}' \
    | awk '$2 != $3 || $2 != $4 || $2 != $5 || $6 != $7 { print $1 }')"
  [[ -z "$bad" && "$(kc -n cert-manager get deploy -o name | wc -l)" == 3 ]]
}
issuer_ready() { [[ "$(kc get clusterissuer kubeflow-self-signing-issuer -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" == True ]]; }
restricted() { [[ "$(kc get ns cert-manager -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" == restricted ]]; }

for crd in certificates.cert-manager.io certificaterequests.cert-manager.io issuers.cert-manager.io \
           clusterissuers.cert-manager.io orders.acme.cert-manager.io challenges.acme.cert-manager.io; do
  hl_check "CRD $crd established" established "$crd"
done
hl_check "cert-manager, cainjector and webhook rolled out" rolled_out
hl_check "ClusterIssuer kubeflow-self-signing-issuer Ready" issuer_ready
hl_check "namespace cert-manager enforces the restricted Pod Security standard" restricted
# C7: an ordinary workload must not mint certificates for the cluster or read
# cert-manager's keys.
DEF="system:serviceaccount:default:default"
hl_check "refused: a pod's default ServiceAccount creates ClusterIssuers" hl_cannot "$DEF" create clusterissuers.cert-manager.io
hl_check "refused: a pod's default ServiceAccount reads secrets in cert-manager" hl_cannot "$DEF" get secrets -n cert-manager
if hl_gitops; then
  hl_check "Argo CD synced $(hl_gitops_revision) at its GitHub commit, and finds it healthy" hl_app_synced cert-manager
fi

if (( smoke )); then
  ns=hl-smoke-cert-manager
  cleanup() { kc delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
  trap cleanup EXIT
  kc delete namespace "$ns" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
  issue() {
    kc create -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $ns
  labels:
    homelab.dagship.io/smoke: "true"
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: hl-smoke
  namespace: $ns
  labels:
    homelab.dagship.io/smoke: "true"
spec:
  secretName: hl-smoke-tls
  dnsNames: [hl-smoke.example.internal]
  issuerRef:
    kind: ClusterIssuer
    name: kubeflow-self-signing-issuer
YAML
  }
  issued() {
    kc -n "$ns" wait certificate/hl-smoke --for=condition=Ready --timeout=120s >/dev/null || return 1
    kc -n "$ns" get secret hl-smoke-tls -o jsonpath='{.data.tls\.crt}' | base64 -d | grep -q 'BEGIN CERTIFICATE'
  }
  hl_check "smoke: create a Certificate from kubeflow-self-signing-issuer" issue
  (( HL_LAST_OK )) && hl_check "smoke: it becomes Ready and its Secret holds a certificate" issued
fi

hl_verify_done
