#!/usr/bin/env bash
#
# build.sh — build and push localhost:5001/flink:<Flink>-kafka<connector>
# (spec C9, C10), every part a version from versions.env.
#
# Every download (the Kafka connector from Maven Central, the PyFlink wheels
# from PyPI) must match its SHA-256 in versions.env before it reaches the
# build (C2); they are cached by checksum, since apache-flink-libraries is
# over 300 MB. The build is linux/amd64 on the box itself, never emulated.
# The image carries a label with a hash of every input, and the build is
# skipped when the tag in the registry already carries the same hash, so
# `hl up` can call this every time. Needs no profile and touches no cluster.
#
#   build.sh                  build and push, unless current
#   build.sh --print-hash     the source hash only (verify.sh compares it)
#   build.sh --print-image    the image reference only (registry-gc keeps it)
#
# The tag names the Flink and the connector, so a new one is a new tag: a node
# never runs a stale image under the same name, and registry-gc can delete
# the old one. The label hash still catches a Dockerfile change.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require docker curl jq

here="$HL_ROOT/images/flink"
# The Flink version, from FLINK_IMAGE's tag (<flink>-scala_<scala>-java<java>).
flink_version="${FLINK_IMAGE%@*}"; flink_version="${flink_version##*:}"; flink_version="${flink_version%%-*}"
image="localhost:${REGISTRY_PORT}/flink:${flink_version}-kafka${FLINK_KAFKA_CONNECTOR_VERSION}"
label="org.dagship.homelab.source-hash"
# The image's Python is Ubuntu 24.04's, 3.12; verify.sh checks it is.
pyflink_wheel="apache_flink-${flink_version}-cp312-cp312-manylinux_2_5_x86_64.manylinux1_x86_64.manylinux_2_17_x86_64.manylinux2014_x86_64.whl"
libraries_wheel="apache_flink_libraries-${flink_version}-py2.py3-none-any.whl"
connector_jar="flink-sql-connector-kafka-${FLINK_KAFKA_CONNECTOR_VERSION}.jar"
maven="https://repo1.maven.org/maven2"

source_hash="$(
  { cat "$here/Dockerfile" "$here/smoke/kafka_roundtrip.py"
    printf '%s\n' "$FLINK_IMAGE" "$FLINK_KAFKA_CONNECTOR_VERSION" "$FLINK_KAFKA_CONNECTOR_JAR_SHA256" \
      "$PYFLINK_WHEEL_SHA256" "$PYFLINK_LIBRARIES_WHEEL_SHA256"; } | sha256sum | cut -d' ' -f1
)"
case "${1:-}" in
  --print-hash)  printf '%s\n' "$source_hash"; exit 0 ;;
  --print-image) printf '%s\n' "$image"; exit 0 ;;
  "") ;;
  *) die "flink: unknown argument $1" ;;
esac

# C9: built on the box itself, never emulated.
[[ "$(uname -m)" == x86_64 ]] || die "flink: builds only on an amd64 host (this is $(uname -m)); C9 forbids emulation."

current="$(docker buildx imagetools inspect "$image" --format "{{ index .Image.Config.Labels \"$label\" }}" 2>/dev/null || true)"
if [[ "$current" == "$source_hash" ]]; then
  ok "flink: $image is current (source hash ${source_hash:0:12}), not rebuilt"
  exit 0
fi

# The context sits beside the download cache, on disk, so the downloads are
# hard links rather than copies into a tmpfs.
mkdir -p "$HL_CACHE_DIR"
ctx="$(mktemp -d "$HL_CACHE_DIR/build-flink.XXXXXX")"
trap 'rm -rf "$ctx"' EXIT
mkdir -p "$ctx/jars" "$ctx/wheels" "$ctx/smoke"
cp "$here/Dockerfile" "$ctx/"
cp "$here/smoke/kafka_roundtrip.py" "$ctx/smoke/"

info "flink: fetching the Kafka connector and the PyFlink wheels (checked against versions.env)"
hl_fetch "$maven/org/apache/flink/flink-sql-connector-kafka/${FLINK_KAFKA_CONNECTOR_VERSION}/${connector_jar}" \
  "$FLINK_KAFKA_CONNECTOR_JAR_SHA256" "$ctx/jars/$connector_jar"
pypi_url() {
  curl -fsSL --retry 3 "https://pypi.org/pypi/$1/$2/json" | jq -r --arg f "$3" '.urls[] | select(.filename == $f) | .url'
}
url="$(pypi_url apache-flink "$flink_version" "$pyflink_wheel")"
[[ -n "$url" ]] || die "flink: no $pyflink_wheel on PyPI"
hl_fetch "$url" "$PYFLINK_WHEEL_SHA256" "$ctx/wheels/$pyflink_wheel"
url="$(pypi_url apache-flink-libraries "$flink_version" "$libraries_wheel")"
[[ -n "$url" ]] || die "flink: no $libraries_wheel on PyPI"
hl_fetch "$url" "$PYFLINK_LIBRARIES_WHEEL_SHA256" "$ctx/wheels/$libraries_wheel"

# One mtime for everything in the context, so a re-downloaded file gives the
# same layer instead of a new one.
find "$ctx" -exec touch -h -d @0 {} +

info "flink: building $image (linux/amd64)"
docker buildx build --platform linux/amd64 \
  --build-arg "FLINK_IMAGE=$FLINK_IMAGE" \
  --label "$label=$source_hash" \
  --label "org.opencontainers.image.version=$flink_version" \
  --tag "$image" --push "$ctx"
ok "flink: pushed $image (source hash ${source_hash:0:12})"
