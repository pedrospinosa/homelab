#!/usr/bin/env bash
#
# build.sh — build and push localhost:5001/spark:<Spark>-dagship<v>-mlflow<v>
# (spec C9, C10, P3-2), every part a version from versions.env.
#
# Every download (the two s3a jars from Maven Central, the dagship and
# mlflow-skinny wheels from PyPI) must match its SHA-256 in versions.env
# before it reaches the build (C2); they are cached by checksum, since the AWS
# bundle is over 500 MB. The build is linux/amd64 on the box itself, never
# emulated. The image carries a label with a hash of every input, and the
# build is skipped when the tag in the registry already carries the same hash,
# so `hl up` can call this every time. Needs no profile and touches no
# cluster.
#
#   build.sh                  build and push, unless current
#   build.sh --print-hash     the source hash only (verify.sh compares it)
#   build.sh --print-image    the image reference only (registry-gc keeps it)
#
# The tag names the pins a job depends on, so a new dagship or MLflow is a new
# tag: a node never runs a stale image under the same name, and registry-gc
# can delete the old one. The label hash still catches a Dockerfile change.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require docker curl jq

here="$HL_ROOT/images/spark"
spark_version="${SPARK_IMAGE%@*}"; spark_version="${spark_version##*:}"
image="localhost:${REGISTRY_PORT}/spark:${spark_version}-dagship${DAGSHIP_VERSION}-mlflow${MLFLOW_SKINNY_VERSION}"
label="org.dagship.homelab.source-hash"
dagship_wheel="dagship-${DAGSHIP_VERSION}-py3-none-any.whl"
mlflow_wheel="mlflow_skinny-${MLFLOW_SKINNY_VERSION}-py3-none-any.whl"
maven="https://repo1.maven.org/maven2"

source_hash="$(
  { cat "$here/Dockerfile" "$here/smoke/s3a_parquet.py"
    printf '%s\n' "$SPARK_IMAGE" "$HADOOP_AWS_VERSION" "$HADOOP_AWS_JAR_SHA256" \
      "$AWS_SDK_BUNDLE_VERSION" "$AWS_SDK_BUNDLE_JAR_SHA256" "$DAGSHIP_VERSION" "$DAGSHIP_WHEEL_SHA256" \
      "$MLFLOW_SKINNY_VERSION" "$MLFLOW_SKINNY_WHEEL_SHA256"; } | sha256sum | cut -d' ' -f1
)"
case "${1:-}" in
  --print-hash)  printf '%s\n' "$source_hash"; exit 0 ;;
  --print-image) printf '%s\n' "$image"; exit 0 ;;
  "") ;;
  *) die "spark: unknown argument $1" ;;
esac

# C9: built on the box itself, never emulated.
[[ "$(uname -m)" == x86_64 ]] || die "spark: builds only on an amd64 host (this is $(uname -m)); C9 forbids emulation."

current="$(docker buildx imagetools inspect "$image" --format "{{ index .Image.Config.Labels \"$label\" }}" 2>/dev/null || true)"
if [[ "$current" == "$source_hash" ]]; then
  ok "spark: $image is current (source hash ${source_hash:0:12}), not rebuilt"
  exit 0
fi

# The context sits beside the download cache, on disk, so the jars are hard
# links rather than half a gigabyte copied into a tmpfs.
mkdir -p "$HL_CACHE_DIR"
ctx="$(mktemp -d "$HL_CACHE_DIR/build-spark.XXXXXX")"
trap 'rm -rf "$ctx"' EXIT
mkdir -p "$ctx/jars" "$ctx/wheels" "$ctx/smoke"
cp "$here/Dockerfile" "$ctx/"
cp "$here/smoke/s3a_parquet.py" "$ctx/smoke/"

info "spark: fetching the s3a jars and the wheels (checked against versions.env)"
hl_fetch "$maven/org/apache/hadoop/hadoop-aws/${HADOOP_AWS_VERSION}/hadoop-aws-${HADOOP_AWS_VERSION}.jar" \
  "$HADOOP_AWS_JAR_SHA256" "$ctx/jars/hadoop-aws-${HADOOP_AWS_VERSION}.jar"
hl_fetch "$maven/software/amazon/awssdk/bundle/${AWS_SDK_BUNDLE_VERSION}/bundle-${AWS_SDK_BUNDLE_VERSION}.jar" \
  "$AWS_SDK_BUNDLE_JAR_SHA256" "$ctx/jars/bundle-${AWS_SDK_BUNDLE_VERSION}.jar"
pypi_url() {
  curl -fsSL --retry 3 "https://pypi.org/pypi/$1/$2/json" | jq -r --arg f "$3" '.urls[] | select(.filename == $f) | .url'
}
url="$(pypi_url dagship "$DAGSHIP_VERSION" "$dagship_wheel")"
[[ -n "$url" ]] || die "spark: no $dagship_wheel on PyPI"
hl_fetch "$url" "$DAGSHIP_WHEEL_SHA256" "$ctx/wheels/$dagship_wheel"
url="$(pypi_url mlflow-skinny "$MLFLOW_SKINNY_VERSION" "$mlflow_wheel")"
[[ -n "$url" ]] || die "spark: no $mlflow_wheel on PyPI"
hl_fetch "$url" "$MLFLOW_SKINNY_WHEEL_SHA256" "$ctx/wheels/$mlflow_wheel"

# One mtime for everything in the context, so a re-downloaded jar gives the
# same layer instead of another 530 MB one. (Through the hard links this also
# sets the cached copies' mtime, which nothing reads.)
find "$ctx" -exec touch -h -d @0 {} +

info "spark: building $image (linux/amd64)"
docker buildx build --platform linux/amd64 \
  --build-arg "SPARK_IMAGE=$SPARK_IMAGE" \
  --build-arg "DAGSHIP_WHEEL=$dagship_wheel" \
  --build-arg "MLFLOW_SKINNY_WHEEL=$mlflow_wheel" \
  --label "$label=$source_hash" \
  --label "org.opencontainers.image.version=$spark_version" \
  --tag "$image" --push "$ctx"
ok "spark: pushed $image (source hash ${source_hash:0:12})"
