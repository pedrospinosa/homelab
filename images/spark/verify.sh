#!/usr/bin/env bash
#
# verify.sh — is the Spark image in the registry, built from this source, and
# can it reach S3? One `ok` or `FAIL` line per assertion; exit 1 if any
# failed.
#
#   verify.sh           the image alone: runs it locally with no network and
#                       nothing mounted. Its Python packages, that hadoop-aws
#                       is the version of the Hadoop the image ships, and that
#                       the s3a classes load in a local Spark.
#   verify.sh --smoke   also, on the profile's cluster, the job a KFP step
#                       would run, submitted AS pipeline-runner: CSV written
#                       to and read from s3a://mlpipeline/raw/, parquet
#                       written and read back, path-style, timestamps stored
#                       as microseconds. Needs the spark-operator component.
#                       Labelled homelab.dagship.io/smoke=true.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac

here="$HL_ROOT/images/spark"
image="$("$here/build.sh" --print-image)"
label="org.dagship.homelab.source-hash"

built_from_this_source() {
  local have want
  have="$(docker buildx imagetools inspect "$image" --format "{{ index .Image.Config.Labels \"$label\" }}")"
  want="$("$here/build.sh" --print-hash)"
  [[ -n "$have" && "$have" == "$want" ]]
}
platform_amd64() { [[ "$(docker buildx imagetools inspect "$image" --format '{{ .Image.Architecture }}')" == amd64 ]]; }
in_image() { docker run --rm --network none --entrypoint "$1" "$image" "${@:2}"; }
pulled() { docker pull -q "$image"; }
python_packages() {
  in_image python3 -c "
import importlib.metadata as m, dagship, mlflow, boto3, pyarrow
assert m.version('dagship') == '${DAGSHIP_VERSION}', m.version('dagship')
assert m.version('mlflow-skinny') == '${MLFLOW_SKINNY_VERSION}', m.version('mlflow-skinny')"
}
# The jars are named by version, so this is a check of what was copied in,
# and of the match that matters: hadoop-aws must be the Hadoop Spark ships.
jars_match_hadoop() {
  in_image sh -c "cd /opt/spark/jars && test -f hadoop-client-api-${HADOOP_AWS_VERSION}.jar \
    && test -f hadoop-aws-${HADOOP_AWS_VERSION}.jar && test -f bundle-${AWS_SDK_BUNDLE_VERSION}.jar \
    && [ \$(ls hadoop-aws-*.jar bundle-*.jar | wc -l) -eq 2 ]"
}
# A local Spark, the JVM classpath Spark builds: S3AFileSystem resolves for
# the s3a scheme and the SDK's S3 client loads.
# --hostname: with no network, Spark cannot resolve a random container name.
# The output is kept whole before it is searched; grep -q stopping early
# would fail the run on a broken pipe.
s3a_classes_load() {
  local out
  out="$(docker run --rm -i --network none --hostname localhost \
    --entrypoint sh "$image" -c \
    "cat > /tmp/s3a.py && /opt/spark/bin/spark-submit --master 'local[1]' --conf spark.ui.enabled=false /tmp/s3a.py" \
    2>&1 <<'PY'
from pyspark.sql import SparkSession
s = SparkSession.builder.getOrCreate()
j = s.sparkContext._jvm
fs = j.org.apache.hadoop.fs.FileSystem.getFileSystemClass("s3a", s.sparkContext._jsc.hadoopConfiguration())
assert fs.getName() == "org.apache.hadoop.fs.s3a.S3AFileSystem", fs.getName()
j.java.lang.Class.forName("software.amazon.awssdk.services.s3.S3Client")
print("S3A OK")
s.stop()
PY
)"
  grep -qx 'S3A OK' <<<"$out"
}

hl_check "spark: $image in the registry" docker buildx imagetools inspect "$image"
hl_check "spark: built from this source (label matches build.sh's hash)" built_from_this_source
hl_check "spark: built for linux/amd64" platform_amd64
hl_check "spark: pulled for the checks below" pulled
hl_check "spark: dagship $DAGSHIP_VERSION and mlflow-skinny $MLFLOW_SKINNY_VERSION import, with boto3 and pyarrow" python_packages
hl_check "spark: hadoop-aws $HADOOP_AWS_VERSION matches the image's Hadoop, with AWS SDK bundle $AWS_SDK_BUNDLE_VERSION" jars_match_hadoop
hl_check "spark: s3a and the AWS SDK load in a local Spark" s3a_classes_load

if (( smoke )); then
  hl_load_profile
  ns="$KFP_NAMESPACE"
  SA="system:serviceaccount:${ns}:pipeline-runner"
  name=hl-smoke-spark-s3a
  as=(--as="$SA")
  needs_operator() { [[ " $COMPONENTS " == *" spark-operator "* ]]; }
  hl_check "smoke: the spark-operator component is in profile $HL_PROFILE" needs_operator
  if (( HL_LAST_OK )); then
    # Cleanup as admin: it must work even when the grant under test is broken.
    cleanup() { kc -n "$ns" delete sparkapplication "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
    trap cleanup EXIT
    cleanup
    kc -n "$ns" wait --for=delete "sparkapplication/$name" --timeout=60s >/dev/null 2>&1 || true
    SPARK_VERSION="${SPARK_IMAGE%@*}"; SPARK_VERSION="${SPARK_VERSION##*:}"
    IMAGE="$image" RUN="$(date -u +%Y%m%d%H%M%S)-$RANDOM"
    export IMAGE SPARK_VERSION RUN
    submit() {
      # shellcheck disable=SC2016   # the literal variable names envsubst replaces
      envsubst '${KFP_NAMESPACE} ${IMAGE} ${SPARK_VERSION} ${RUN}' < "$here/smoke/s3a-parquet.yaml.tmpl" \
        | kc "${as[@]}" create -f -
    }
    # Polled rather than `kubectl wait`, so a FAILED job ends the wait at once.
    completed() {
      local state="" i
      for (( i = 0; i < 120; i++ )); do
        state="$(kc "${as[@]}" -n "$ns" get sparkapplication "$name" -o jsonpath='{.status.applicationState.state}')"
        case "$state" in COMPLETED) return 0 ;; FAILED|SUBMISSION_FAILED) return 1 ;; esac
        sleep 5
      done
      return 1
    }
    driver_log() {
      local pod
      pod="$(kc "${as[@]}" -n "$ns" get sparkapplication "$name" -o jsonpath='{.status.driverInfo.podName}')"
      [[ -n "$pod" ]] && kc "${as[@]}" -n "$ns" logs "$pod"
    }
    passed() { local log; log="$(driver_log)"; grep -q '^HL-SMOKE OK:' <<<"$log"; }
    delete_as_step() { kc "${as[@]}" -n "$ns" delete sparkapplication "$name" --wait=true --timeout=120s; }

    hl_check "smoke: pipeline-runner submits the s3a job on $image" submit
    if (( HL_LAST_OK )); then
      hl_check "smoke: it reaches COMPLETED (watched as pipeline-runner)" completed
      (( HL_LAST_OK )) || printf '      state: %s\n' "$(kc -n "$ns" get sparkapplication "$name" -o jsonpath='{.status.applicationState}' 2>/dev/null)"
      hl_check "smoke: CSV via s3a://mlpipeline/raw/, parquet back, microsecond timestamps (driver log)" passed
      if (( HL_LAST_OK )); then
        printf '      %s\n' "$(driver_log 2>/dev/null | grep '^HL-SMOKE OK:')"
      else
        { driver_log 2>/dev/null | grep -E 'Error|Exception|HL-SMOKE' | head -5 | sed 's/^/      /'; } || true
      fi
      hl_check "smoke: pipeline-runner deletes it" delete_as_step
    fi
  fi
fi

hl_verify_done
