#!/usr/bin/env bash
#
# build.sh — build and push
# localhost:5001/mlflow-kubeflow:<MLflow>-boto3-<boto3>-k8s-<plugins> (spec C9,
# C10, P4-7), every part a version from versions.env.
#
# The mlflow, mlflow-skinny, boto3 and mlflow-kubernetes-plugins wheels come
# from PyPI and must match
# their SHA-256 in versions.env before they reach the build (C2); they are
# cached by checksum. The build is linux/amd64 on the box itself, never
# emulated. The image carries a label with a hash of every input, and the
# build is skipped when the tag in the registry already carries the same hash,
# so `hl up` can call this every time. Needs no profile and touches no cluster.
#
#   build.sh                  build and push, unless current
#   build.sh --print-hash     the source hash only (verify.sh compares it)
#   build.sh --print-image    the image reference only
#                             (components/mlflow-multi-user renders it;
#                             registry-gc keeps it)
#
# The tag names the pins, so a new MLflow, boto3 or integration is a new tag and a new
# Deployment template: the pod is replaced. A change to the Dockerfile alone
# rebuilds under the same tag (the label differs), and the Deployment pulls
# with `Always`, so the next pod start takes it.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions

here="$HL_ROOT/images/mlflow-kubeflow"
image="localhost:${REGISTRY_PORT}/mlflow-kubeflow:${MLFLOW_SKINNY_VERSION}-boto3-${BOTO3_VERSION}-k8s-${MLFLOW_K8S_PLUGINS_VERSION}"
label="org.dagship.homelab.source-hash"
mlflow_wheel="mlflow-${MLFLOW_SKINNY_VERSION}-py3-none-any.whl"
skinny_wheel="mlflow_skinny-${MLFLOW_SKINNY_VERSION}-py3-none-any.whl"
boto3_wheel="boto3-${BOTO3_VERSION}-py3-none-any.whl"
plugins_wheel="mlflow_kubernetes_plugins-${MLFLOW_K8S_PLUGINS_VERSION}-py3-none-any.whl"

source_hash="$(
  { cat "$here/Dockerfile"
    printf '%s\n' "$PYTHON312_BASE_IMAGE" "$MLFLOW_SKINNY_VERSION" "$MLFLOW_WHEEL_SHA256" \
      "$MLFLOW_SKINNY_WHEEL_SHA256" "$BOTO3_VERSION" "$BOTO3_WHEEL_SHA256" \
      "$MLFLOW_K8S_PLUGINS_VERSION" "$MLFLOW_K8S_PLUGINS_WHEEL_SHA256"; } | sha256sum | cut -d' ' -f1
)"
case "${1:-}" in
  --print-hash)  printf '%s\n' "$source_hash"; exit 0 ;;
  --print-image) printf '%s\n' "$image"; exit 0 ;;
  "") ;;
  *) die "mlflow-kubeflow: unknown argument $1" ;;
esac

hl_require docker curl jq
# C9: built on the box itself, never emulated.
[[ "$(uname -m)" == x86_64 ]] || die "mlflow-kubeflow: builds only on an amd64 host (this is $(uname -m)); C9 forbids emulation."

current="$(docker buildx imagetools inspect "$image" --format "{{ index .Image.Config.Labels \"$label\" }}" 2>/dev/null || true)"
if [[ "$current" == "$source_hash" ]]; then
  ok "mlflow-kubeflow: $image is current (source hash ${source_hash:0:12}), not rebuilt"
  exit 0
fi

mkdir -p "$HL_CACHE_DIR"
ctx="$(mktemp -d "$HL_CACHE_DIR/build-mlflow-kubeflow.XXXXXX")"
trap 'rm -rf "$ctx"' EXIT
mkdir -p "$ctx/wheels"
cp "$here/Dockerfile" "$ctx/"

info "mlflow-kubeflow: fetching the wheels (checked against versions.env)"
pypi_url() {
  curl -fsSL --retry 3 "https://pypi.org/pypi/$1/$2/json" | jq -r --arg f "$3" '.urls[] | select(.filename == $f) | .url'
}
fetch_wheel() {  # project version filename sha256
  local url
  url="$(pypi_url "$1" "$2" "$3")"
  [[ -n "$url" ]] || die "mlflow-kubeflow: no $3 on PyPI"
  hl_fetch "$url" "$4" "$ctx/wheels/$3"
}
fetch_wheel mlflow "$MLFLOW_SKINNY_VERSION" "$mlflow_wheel" "$MLFLOW_WHEEL_SHA256"
fetch_wheel mlflow-skinny "$MLFLOW_SKINNY_VERSION" "$skinny_wheel" "$MLFLOW_SKINNY_WHEEL_SHA256"
fetch_wheel boto3 "$BOTO3_VERSION" "$boto3_wheel" "$BOTO3_WHEEL_SHA256"
fetch_wheel mlflow-kubernetes-plugins "$MLFLOW_K8S_PLUGINS_VERSION" "$plugins_wheel" "$MLFLOW_K8S_PLUGINS_WHEEL_SHA256"
find "$ctx" -exec touch -h -d @0 {} +

info "mlflow-kubeflow: building $image (linux/amd64)"
docker buildx build --platform linux/amd64 \
  --build-arg "PYTHON312_BASE_IMAGE=$PYTHON312_BASE_IMAGE" \
  --build-arg "MLFLOW_WHEEL=$mlflow_wheel" \
  --build-arg "MLFLOW_SKINNY_WHEEL=$skinny_wheel" \
  --build-arg "BOTO3_WHEEL=$boto3_wheel" \
  --build-arg "PLUGINS_WHEEL=$plugins_wheel" \
  --label "$label=$source_hash" \
  --label "org.opencontainers.image.version=$MLFLOW_SKINNY_VERSION" \
  --tag "$image" --push "$ctx"
ok "mlflow-kubeflow: pushed $image (source hash ${source_hash:0:12})"
