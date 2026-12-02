#!/usr/bin/env bash
#
# install.sh — cert-manager: the one manifest, its CRDs established, its
# three Deployments rolled out, and then its webhook answering. The last
# wait is what the next component needs: a Deployment is Available some
# seconds before cainjector has written the webhook's caBundle, and an
# Issuer applied in between is refused ("x509: certificate signed by unknown
# authority"). So an Issuer is offered as a server-side dry run, which goes
# through the webhook and creates nothing, until it is admitted.
#
# Server-side apply, nothing fetched, no Secret to make: cert-manager makes
# its own (cert-manager-webhook-ca). Safe to re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/cert-manager/manifests/01-cert-manager.yaml"

hl_restore_replicas "$m"
hl_apply -f "$m" >/dev/null
# By name: the file holds everything else too, and only a CRD is Established.
hl_crds_established crd/certificates.cert-manager.io crd/certificaterequests.cert-manager.io crd/issuers.cert-manager.io \
  crd/clusterissuers.cert-manager.io crd/orders.acme.cert-manager.io crd/challenges.acme.cert-manager.io \
  || die "cert-manager: its CRDs were not established in 2 min"
for d in cert-manager cert-manager-cainjector cert-manager-webhook; do
  kc -n cert-manager rollout status "deploy/$d" --timeout=300s >/dev/null \
    || die "cert-manager: $d did not finish rolling out; see kubectl --context $KCTX -n cert-manager describe deploy/$d"
done

admits() {
  kc apply --server-side --field-manager="$HL_FIELD_MANAGER" --dry-run=server -f - >/dev/null 2>&1 <<'ISSUER'
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: hl-webhook-probe
  namespace: cert-manager
spec:
  selfSigned: {}
ISSUER
}
for (( i = 0; i < 60; i++ )); do
  if admits; then
    ok "cert-manager: ready, and its webhook admits an Issuer"
    exit 0
  fi
  sleep 2
done
die "cert-manager: its webhook admitted nothing in 2 min; see kubectl --context $KCTX -n cert-manager logs deploy/cert-manager-webhook"
