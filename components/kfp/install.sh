#!/usr/bin/env bash
#
# install.sh — apply KFP standalone to the profile's cluster and wait for it.
#
# Applies manifests/ in order with server-side apply, never fetches anything
# (the manifests are committed), and is safe to re-run. The cluster-scoped
# half goes first: the namespaced half has an Application CR whose CRD has to
# be established before it can be applied.
#
# The one Secret this repository adds, `axl-object-store`, is created here
# rather than committed (D5): if absent, from the credentials in KFP's own
# `mlpipeline-minio-artifact`; if present, left as it is.
#
#   HL_FORCE_CONFLICTS=1   take over fields another field manager owns. Needed
#                          once on a cluster created with client-side apply
#                          (spec P1, risk); `hl up --force-conflicts` sets it.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
here="$HL_ROOT/components/kfp"
READY_TIMEOUT="${KFP_READY_TIMEOUT:-1800}"

hl_restore_replicas "$here/manifests/02-kfp.yaml"

info "kfp: cluster-scoped resources"
hl_apply -f "$here/manifests/01-cluster-scoped.yaml" >/dev/null
hl_crds_established crd/applications.app.k8s.io || die "kfp: crd/applications.app.k8s.io was not established in 2 min"

info "kfp: namespaced resources and overlays"
if ! out="$(hl_apply -f "$here/manifests/02-kfp.yaml" 2>&1)"; then
  printf '%s\n' "$out" >&2
  if grep -q 'conflict' <<<"$out"; then
    err "Fields here are owned by another field manager, usually client-side apply."
    err "Read \`hl -p $HL_PROFILE diff\` first; then adopt them once with \`hl -p $HL_PROFILE up --force-conflicts\`."
  fi
  exit 1
fi

# axl-object-store: KFP's store credentials in the env-var shape S3 clients
# read through envFrom. The base64 values are copied as they are, never
# decoded, and reach kubectl on stdin, never as arguments a `ps` could show.
if kc -n "$KFP_NAMESPACE" get secret axl-object-store >/dev/null 2>&1; then
  ok "kfp: Secret axl-object-store present, kept"
else
  ak="$(kc -n "$KFP_NAMESPACE" get secret mlpipeline-minio-artifact -o jsonpath='{.data.accesskey}')"
  sk="$(kc -n "$KFP_NAMESPACE" get secret mlpipeline-minio-artifact -o jsonpath='{.data.secretkey}')"
  [[ -n "$ak" && -n "$sk" ]] || die "kfp: mlpipeline-minio-artifact has no accesskey/secretkey"
  kc -n "$KFP_NAMESPACE" create -f - >/dev/null <<SECRET
apiVersion: v1
kind: Secret
metadata:
  name: axl-object-store
type: Opaque
data:
  AWS_ACCESS_KEY_ID: $ak
  AWS_SECRET_ACCESS_KEY: $sk
stringData:
  AWS_ENDPOINT_URL: http://object-store.${KFP_NAMESPACE}.svc.cluster.local:8333
  AWS_REGION: us-east-1
  S3_BUCKET: mlpipeline
SECRET
  unset ak sk
  ok "kfp: Secret axl-object-store created from mlpipeline-minio-artifact"
fi

# ml-pipeline-ui-tensorboard-proxy: the UI server's signing key (KFP 2.18),
# random, made here and never committed (D5; render.sh takes upstream's empty
# Secret and the Job that would fill it out of the manifests). One without
# its key would be kept and the UI would never start, so it is made again: a
# new key only invalidates open TensorBoard links.
if [[ -n "$(kc -n "$KFP_NAMESPACE" get secret ml-pipeline-ui-tensorboard-proxy -o jsonpath='{.data.signing-secret}' 2>/dev/null || true)" ]]; then
  ok "kfp: Secret ml-pipeline-ui-tensorboard-proxy present, kept"
else
  kc -n "$KFP_NAMESPACE" delete secret ml-pipeline-ui-tensorboard-proxy --ignore-not-found >/dev/null
  python3 -I -c '
import base64, json, secrets, sys
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                  "metadata": {"name": "ml-pipeline-ui-tensorboard-proxy", "namespace": sys.argv[1]},
                  "data": {"signing-secret": base64.b64encode(secrets.token_urlsafe(32).encode()).decode()}}))' "$KFP_NAMESPACE" \
    | kc create -f - >/dev/null
  ok "kfp: Secret ml-pipeline-ui-tensorboard-proxy created (random UI signing key)"
fi

# Each rollout, not just Available: a one-replica RollingUpdate keeps its old
# pod Available until the new one is Ready, so on an upgrade `wait
# --for=Available` returns at once, even while the new image cannot be
# pulled. hl_rolled_out waits for the new pods, and past the Deployment's
# progress deadline, which a first install over Wi-Fi can reach.
info "kfp: waiting up to ${READY_TIMEOUT}s for each deployment to roll out (a first install pulls about ten images)"
# Its own Deployments only: others share the namespace (argo-server).
for d in $(kc get -f "$here/manifests/02-kfp.yaml" -o name 2>/dev/null | grep '^deployment'); do
  why="$(hl_rolled_out "$KFP_NAMESPACE" "${d#*/}" "$READY_TIMEOUT")" \
    || die "kfp: $why; see kubectl -n $KFP_NAMESPACE describe $d"
done
hl_answers "http://localhost:${KFP_UI_PORT}/apis/v2beta1/healthz" 120 >/dev/null \
  || die "kfp: the UI server does not answer on host port $KFP_UI_PORT"
ok "kfp: every deployment rolled out and Available"
