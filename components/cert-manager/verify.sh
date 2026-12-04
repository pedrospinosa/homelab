#!/usr/bin/env bash
#
# verify.sh — is cert-manager up and issuing, and can only an administrator
# make it issue? One `ok` or `FAIL` line per assertion; exit 1 if any failed.
#
#   verify.sh           read-only: the six CRDs, the three Deployments rolled
#                       out at CERT_MANAGER_VERSION, the namespace's restricted
#                       Pod Security, the caBundle cainjector wrote into both
#                       webhooks, and what a workload must not do (C7)
#   verify.sh --smoke   also a self-signed Issuer and a Certificate from it,
#                       which becomes Ready with a certificate in its Secret,
#                       in a namespace of its own labelled
#                       homelab.dagship.io/smoke=true and deleted on exit

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac

established() { [[ "$(kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" == True ]]; }
# As `kubectl rollout status` judges it (see components/kfp/verify.sh), and
# exactly the three.
rolled_out() {
  local rows bad
  rows="$(kc -n cert-manager get deploy -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.replicas}{" "}{.status.replicas}{" "}{.status.updatedReplicas}{" "}{.status.availableReplicas}{" "}{.metadata.generation}{" "}{.status.observedGeneration}{"\n"}{end}')" || return 1
  bad="$(awk '$2 != $3 || $2 != $4 || $2 != $5 || $6 != $7 { print $1 }' <<<"$rows")"
  [[ -z "$bad" ]] || { printf 'not rolled out: %s\n' "$bad"; return 1; }
  [[ "$(awk '{ print $1 }' <<<"$rows" | sort | tr '\n' ' ')" == "cert-manager cert-manager-cainjector cert-manager-webhook " ]]
}
pinned_images() {
  local images
  images="$(kc -n cert-manager get deploy -o jsonpath='{range .items[*]}{.spec.template.spec.containers[*].image}{"\n"}{end}')" || return 1
  [[ -n "$images" ]] && ! grep -v ":${CERT_MANAGER_VERSION}\$" <<<"$images"
}
restricted() { [[ "$(kc get ns cert-manager -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" == restricted ]]; }
# cainjector's work, which git never holds (C12): a certificate in each
# webhook's clientConfig.
ca_injected() {
  local kind
  for kind in mutatingwebhookconfiguration validatingwebhookconfiguration; do
    kc get "$kind" cert-manager-webhook -o jsonpath='{.webhooks[0].clientConfig.caBundle}' | base64 -d | grep -q 'BEGIN CERTIFICATE' || return 1
  done
}

for crd in certificates.cert-manager.io certificaterequests.cert-manager.io issuers.cert-manager.io \
           clusterissuers.cert-manager.io orders.acme.cert-manager.io challenges.acme.cert-manager.io; do
  hl_check "CRD $crd established" established "$crd"
done
hl_check "cert-manager, cainjector and webhook rolled out" rolled_out
hl_check "they run cert-manager $CERT_MANAGER_VERSION" pinned_images
hl_check "namespace cert-manager enforces the restricted Pod Security standard" restricted
hl_check "cainjector wrote the caBundle of both cert-manager-webhook configurations" ca_injected
# C7: a workload must not mint certificates or read cert-manager's keys. The
# steps' ServiceAccounts are asked whether or not this profile has their host.
DEF="system:serviceaccount:default:default"
hl_check "refused: a pod's default ServiceAccount creates ClusterIssuers" hl_cannot "$DEF" create clusterissuers.cert-manager.io
hl_check "refused: a pod's default ServiceAccount reads secrets in cert-manager" hl_cannot "$DEF" get secrets -n cert-manager
for sa in pipeline-runner workflow-runner; do
  S="system:serviceaccount:${KFP_NAMESPACE}:${sa}"
  hl_check "refused: $sa creates Issuers in $KFP_NAMESPACE" hl_cannot "$S" create issuers.cert-manager.io -n "$KFP_NAMESPACE"
  hl_check "refused: $sa creates Certificates in $KFP_NAMESPACE" hl_cannot "$S" create certificates.cert-manager.io -n "$KFP_NAMESPACE"
  hl_check "refused: $sa reads secrets in cert-manager" hl_cannot "$S" get secrets -n cert-manager
done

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
    ${HL_SMOKE_LABEL}: "true"
---
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: hl-smoke
  namespace: $ns
  labels:
    ${HL_SMOKE_LABEL}: "true"
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: hl-smoke
  namespace: $ns
  labels:
    ${HL_SMOKE_LABEL}: "true"
spec:
  secretName: hl-smoke-tls
  dnsNames: [hl-smoke.example.internal]
  issuerRef:
    kind: Issuer
    name: hl-smoke
YAML
  }
  issued() {
    kc -n "$ns" wait certificate/hl-smoke --for=condition=Ready --timeout=120s >/dev/null || return 1
    kc -n "$ns" get secret hl-smoke-tls -o jsonpath='{.data.tls\.crt}' | base64 -d | grep -q 'BEGIN CERTIFICATE'
  }
  hl_check "smoke: create a self-signed Issuer and a Certificate from it" issue
  if (( HL_LAST_OK )); then hl_check "smoke: the Certificate becomes Ready and its Secret holds a certificate" issued; fi
fi

hl_verify_done
