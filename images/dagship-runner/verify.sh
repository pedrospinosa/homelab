#!/usr/bin/env bash
#
# verify.sh — is the runner image in the registry, built from this source,
# and does it import the dagship release it is tagged with? One `ok` or `FAIL`
# line per assertion; exit 1 if any failed. Runs the image once, locally,
# with no network and nothing mounted.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions

image="localhost:${REGISTRY_PORT}/dagship-runner:${DAGSHIP_VERSION}"
label="org.dagship.homelab.source-hash"
built_from_this_source() {
  local have want
  have="$(docker buildx imagetools inspect "$image" --format "{{ index .Image.Config.Labels \"$label\" }}")"
  want="$("$HL_ROOT/images/dagship-runner/build.sh" --print-hash)"
  [[ -n "$have" && "$have" == "$want" ]]
}
imports() {
  docker run --rm --network none --pull always "$image" python -c \
    "import importlib.metadata as m, dagship, boto3, kubernetes, pyarrow; assert m.version('dagship') == '${DAGSHIP_VERSION}'"
}
platform_amd64() { [[ "$(docker buildx imagetools inspect "$image" --format '{{ .Image.Architecture }}')" == amd64 ]]; }

hl_check "dagship-runner: $image in the registry" docker buildx imagetools inspect "$image"
hl_check "dagship-runner: built from this source (label matches build.sh's hash)" built_from_this_source
hl_check "dagship-runner: built for linux/amd64" platform_amd64
hl_check "dagship-runner: imports dagship $DAGSHIP_VERSION and its extras" imports
hl_verify_done
