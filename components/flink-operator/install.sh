#!/usr/bin/env bash
#
# install.sh — the Flink Kubernetes Operator, watching KFP_NAMESPACE, and what
# a step may do with it.
#
# The namespace; the webhook keystore's password Secret, made with a random
# password if absent and kept if present (D5; lib.sh), which must exist
# before cert-manager can write the keystore; the CRDs, established; the
# operator, with its Issuer and Certificate, applied until cert-manager's
# webhook admits them, and rolled out (its pod starts once the certificate
# is issued, since it mounts it); then its own webhook, offered a
# FlinkDeployment as a server-side dry run until it admits one, which goes
# through it and creates nothing; then the steps' Role.
#
# Needs, from earlier in components/ORDER: cert-manager, and a host, which
# brings KFP_NAMESPACE. Server-side apply, nothing fetched. Safe to re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
# shellcheck source=components/flink-operator/lib.sh
source "$(dirname "$0")/lib.sh"
hl_require openssl
m="$HL_ROOT/components/flink-operator/manifests"

kc get crd certificates.cert-manager.io >/dev/null 2>&1 \
  || die "flink-operator: no cert-manager; components/cert-manager installs it (earlier in components/ORDER)"
kc get namespace "$KFP_NAMESPACE" >/dev/null 2>&1 \
  || die "flink-operator: no namespace $KFP_NAMESPACE; a host (kfp or argo-workflows) brings it and is installed first"

hl_restore_replicas "$m/03-operator.yaml"
hl_apply -f "$m/01-namespace.yaml" >/dev/null

# A new password needs a new keystore, and a webhook started with it: the
# keystore cert-manager wrote under the old one (webhook-server-cert) is
# deleted so that it writes it again, and the pod, which reads the password
# into its environment when it starts, is restarted below.
restart=0
pw="$(flink_webhook_password)"
if kc -n flink-operator get secret "$FLINK_WEBHOOK_SECRET" >/dev/null 2>&1 && ! flink_webhook_password_shape "$pw"; then
  # Upstream's default, or anything else this did not make.
  kc -n flink-operator delete secret "$FLINK_WEBHOOK_SECRET" --ignore-not-found >/dev/null
  err "flink-operator: $FLINK_WEBHOOK_SECRET held a password this did not make; replaced by a new one"
fi
unset pw
if kc -n flink-operator get secret "$FLINK_WEBHOOK_SECRET" >/dev/null 2>&1; then
  ok "flink-operator: Secret $FLINK_WEBHOOK_SECRET present, kept"
else
  kc -n flink-operator create secret generic "$FLINK_WEBHOOK_SECRET" --from-file=password=<(openssl rand -hex 16 | tr -d '\n') >/dev/null \
    || die "flink-operator: cannot create Secret $FLINK_WEBHOOK_SECRET"
  ok "flink-operator: Secret $FLINK_WEBHOOK_SECRET created (a random keystore password)"
  if kc -n flink-operator get secret webhook-server-cert >/dev/null 2>&1; then
    kc -n flink-operator delete secret webhook-server-cert >/dev/null
    restart=1
  fi
fi

hl_apply -f "$m/02-crds.yaml" >/dev/null
hl_crds_established -f "$m/02-crds.yaml" || die "flink-operator: its CRDs were not established in 2 min"

# retry WHAT FILE: apply FILE until a webhook that was just started admits it.
retry() {
  local i out=""
  for (( i = 0; i < 60; i++ )); do
    if out="$(hl_apply -f "$2" 2>&1)"; then return 0; fi
    sleep 2
  done
  printf '%s\n' "$out" | tail -n 5 >&2
  die "flink-operator: $1 not admitted in 2 min"
}
retry "the operator, with its Issuer and Certificate (cert-manager's webhook)" "$m/03-operator.yaml"
if (( restart )); then
  kc -n flink-operator rollout restart deploy/flink-kubernetes-operator >/dev/null
  info "flink-operator: restarted, so its webhook opens the keystore with the new password"
fi
hl_rolled_out flink-operator flink-kubernetes-operator 600 >&2 \
  || die "flink-operator: it did not finish rolling out; see kubectl --context $KCTX -n flink-operator describe deploy/flink-kubernetes-operator"
ok "flink-operator: operator and webhook ready"

admits() {
  kc apply --server-side --field-manager="$HL_FIELD_MANAGER" --dry-run=server -f - >/dev/null 2>&1 <<YAML
apiVersion: flink.apache.org/v1beta1
kind: FlinkDeployment
metadata:
  name: hl-webhook-probe
  namespace: ${KFP_NAMESPACE}
spec:
  image: ${FLINK_IMAGE}
  flinkVersion: $(flink_api_version)
  serviceAccount: flink
  jobManager:
    resource: {memory: 1024m, cpu: 0.5}
  taskManager:
    resource: {memory: 1024m, cpu: 0.5}
YAML
}
for (( i = 0; i < 60; i++ )); do
  if admits; then break; fi
  (( i < 59 )) || die "flink-operator: its webhook admitted no FlinkDeployment in 2 min; see kubectl --context $KCTX -n flink-operator logs deploy/flink-kubernetes-operator -c flink-webhook"
  sleep 2
done
ok "flink-operator: its webhook admits a FlinkDeployment in $KFP_NAMESPACE"

hl_apply -f "$m/04-submitter.yaml" >/dev/null
ok "flink-operator: ready; pipeline-runner and workflow-runner may run FlinkDeployments in $KFP_NAMESPACE as ServiceAccount flink"
