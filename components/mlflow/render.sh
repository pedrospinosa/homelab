#!/usr/bin/env bash
#
# render.sh — regenerate components/mlflow/manifests/ (spec P3-4).
#
#   manifests/01-namespace.yaml   the mlflow namespace
#   manifests/02-mlflow.yaml      extra/mlflow.yaml.tmpl: the PVC, the
#                                 Deployment, the ClusterIP Service and the
#                                 NodePort Service
#
# The image is images/mlflow's, named the way its build.sh names it, so the
# two cannot disagree, and its source hash is stamped on the pod template so
# a rebuild under the same tag rolls the pod. The S3 Secret is not here: install.sh copies it from
# KFP's (D5). Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require envsubst

here="$HL_ROOT/components/mlflow"
MLFLOW_IMAGE="$("$HL_ROOT/images/mlflow/build.sh" --print-image)"
MLFLOW_IMAGE_SOURCE_HASH="$("$HL_ROOT/images/mlflow/build.sh" --print-hash)"
export MLFLOW_IMAGE MLFLOW_IMAGE_SOURCE_HASH
[[ -n "$MLFLOW_IMAGE" && -n "${KFP_NAMESPACE:-}" ]] || die "mlflow: no image reference, or KFP_NAMESPACE unset"
src="extra/mlflow.yaml.tmpl @ ${MLFLOW_IMAGE#*/}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
{ hl_rendered_header components/mlflow/render.sh "$src"
  cat <<'NS'
apiVersion: v1
kind: Namespace
metadata:
  name: mlflow
NS
} > "$tmp/01-namespace.yaml"
# shellcheck disable=SC2016   # the literal variable names envsubst replaces
{ hl_rendered_header components/mlflow/render.sh "$src"
  envsubst '${MLFLOW_IMAGE} ${MLFLOW_IMAGE_SOURCE_HASH} ${KFP_NAMESPACE} ${LAN_HOST_NAME}' < "$here/extra/mlflow.yaml.tmpl"; } > "$tmp/02-mlflow.yaml"

mkdir -p "$here/manifests"
for f in 01-namespace.yaml 02-mlflow.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
