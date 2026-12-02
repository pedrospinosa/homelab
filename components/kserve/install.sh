#!/usr/bin/env bash
#
# install.sh — KServe in Standard mode, then who may deploy a model, then the
# model reader.
#
# The manifests go in order, each wait being what the next file needs: the
# CRDs established; the controller rolled out, with the certificate
# cert-manager issues it; then the stock runtimes, which its webhook must
# admit, tried until cainjector has written that webhook's caBundle.
#
# The model reader is made here and never committed (D5; lib.sh): the Secret
# kserve-models-s3 in KFP_NAMESPACE, a random key created if absent and kept
# if present, and the store user kserve-models holding that key alone, which
# may read and list MLflow's artifacts and nothing else. Both are put back
# to that on every run. The ServiceAccount kserve-models, which carries the
# Secret, is in manifests/05-deployers.yaml.
#
# Needs, from earlier in components/ORDER: cert-manager, and a host, which
# brings KFP_NAMESPACE and the store. Server-side apply, nothing fetched.
# Safe to re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
# shellcheck source=components/kserve/lib.sh
source "$(dirname "$0")/lib.sh"
hl_require jq openssl python3
m="$HL_ROOT/components/kserve/manifests"

kc get crd certificates.cert-manager.io >/dev/null 2>&1 \
  || die "kserve: no cert-manager; components/cert-manager installs it (earlier in components/ORDER)"
kc get namespace "$KFP_NAMESPACE" >/dev/null 2>&1 \
  || die "kserve: no namespace $KFP_NAMESPACE; a host (kfp or argo-workflows) brings it and is installed first"
kc -n "$KFP_NAMESPACE" get deploy seaweedfs >/dev/null 2>&1 \
  || die "kserve: no store (deploy/seaweedfs in $KFP_NAMESPACE); a host brings it and is installed first"

hl_restore_replicas "$m/03-kserve.yaml"
hl_apply -f "$m/01-namespace.yaml" >/dev/null
hl_apply -f "$m/02-crds.yaml" >/dev/null
hl_crds_established -f "$m/02-crds.yaml" || die "kserve: its CRDs were not established in 2 min"

# retry WHAT FILE: apply FILE until a webhook that was just started admits it.
retry() {
  local i out=""
  for (( i = 0; i < 60; i++ )); do
    if out="$(hl_apply -f "$2" 2>&1)"; then return 0; fi
    sleep 2
  done
  printf '%s\n' "$out" | tail -n 5 >&2
  die "kserve: $1 not admitted in 2 min"
}
retry "the controller, with its Issuer and Certificate (cert-manager's webhook)" "$m/03-kserve.yaml"
kc -n kserve rollout status deploy/kserve-controller-manager --timeout=600s >/dev/null \
  || die "kserve: its controller did not finish rolling out; see kubectl --context $KCTX -n kserve describe deploy/kserve-controller-manager"
ok "kserve: controller ready"
retry "the serving runtimes (KServe's webhook)" "$m/04-runtimes.yaml"
hl_apply -f "$m/05-deployers.yaml" >/dev/null
ok "kserve: runtimes applied; pipeline-runner and workflow-runner may deploy InferenceServices in $KFP_NAMESPACE"

kserve_models_reader
ok "kserve: ready. A model at s3://$KSERVE_MODELS_BUCKET/$KSERVE_MODELS_PREFIX/... is served with serviceAccountName $KSERVE_MODELS_SA, and answers at http://<name>-predictor.$KFP_NAMESPACE.svc.cluster.local"
