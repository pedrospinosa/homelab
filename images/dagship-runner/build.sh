#!/usr/bin/env bash
#
# build.sh — build and push localhost:5001/dagship-runner:$DAGSHIP_VERSION
# (spec C9, C10).
#
# The wheel comes from PyPI and must match DAGSHIP_WHEEL_SHA256 before it
# reaches the build. The build is linux/amd64 on the box itself, never
# emulated. The image carries a label with a hash of every input (this
# directory, the wheel, the pins), and the build is skipped when the tag in
# the registry already carries the same hash, so `hl up` can call this every
# time. Needs no profile and touches no cluster.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require docker curl jq

here="$HL_ROOT/images/dagship-runner"
image="localhost:${REGISTRY_PORT}/dagship-runner:${DAGSHIP_VERSION}"
wheel="dagship-${DAGSHIP_VERSION}-py3-none-any.whl"
label="org.dagship.homelab.source-hash"

# C9: built on the box itself, never emulated.
[[ "$(uname -m)" == x86_64 ]] || die "dagship-runner: builds only on an amd64 host (this is $(uname -m)); C9 forbids emulation."

source_hash="$(
  { cat "$here/Dockerfile"
    printf '%s\n' "$DAGSHIP_WHEEL_SHA256" "$PYTHON_BASE_IMAGE" "$UV_VERSION"; } | sha256sum | cut -d' ' -f1
)"
# verify.sh compares the pushed image's label with this; registry-gc keeps
# the image this would push.
[[ "${1:-}" == --print-hash ]] && { printf '%s\n' "$source_hash"; exit 0; }
[[ "${1:-}" == --print-image ]] && { printf '%s\n' "$image"; exit 0; }

current="$(docker buildx imagetools inspect "$image" --format "{{ index .Image.Config.Labels \"$label\" }}" 2>/dev/null || true)"
if [[ "$current" == "$source_hash" ]]; then
  ok "dagship-runner: $image is current (source hash ${source_hash:0:12}), not rebuilt"
  exit 0
fi

ctx="$(mktemp -d)"
trap 'rm -rf "$ctx"' EXIT
cp "$here/Dockerfile" "$ctx/"
url="$(curl -fsSL --retry 3 "https://pypi.org/pypi/dagship/${DAGSHIP_VERSION}/json" \
  | jq -r --arg f "$wheel" '.urls[] | select(.filename == $f) | .url')"
[[ -n "$url" ]] || die "dagship-runner: no $wheel on PyPI"
curl -fsSL --retry 3 -o "$ctx/$wheel" "$url"
echo "$DAGSHIP_WHEEL_SHA256  $ctx/$wheel" | sha256sum -c --quiet - >/dev/null 2>&1 \
  || die "dagship-runner: $wheel does not match DAGSHIP_WHEEL_SHA256"

info "dagship-runner: building $image (linux/amd64)"
docker buildx build --platform linux/amd64 \
  --build-arg "PYTHON_BASE_IMAGE=$PYTHON_BASE_IMAGE" \
  --build-arg "UV_VERSION=$UV_VERSION" \
  --build-arg "DAGSHIP_WHEEL=$wheel" \
  --label "$label=$source_hash" \
  --label "org.opencontainers.image.version=$DAGSHIP_VERSION" \
  --tag "$image" --push "$ctx"
ok "dagship-runner: pushed $image (source hash ${source_hash:0:12})"
