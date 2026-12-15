#!/usr/bin/env bash
#
# verify.sh — is the Flink image in the registry, built from this source, and
# can a PyFlink job on it read and write Kafka? One `ok` or `FAIL` line per
# assertion; exit 1 if any failed.
#
#   verify.sh           the image alone: runs it locally with no network and
#                       nothing mounted. PyFlink at the image's Flink version
#                       on the expected Python, the Kafka connector and the
#                       Python driver jar where a job names them, and a
#                       Python function run by a local PyFlink.
#   verify.sh --smoke   also, on the profile's cluster, what a streaming step
#                       does: three messages into a topic, the PyFlink job
#                       smoke/kafka_roundtrip.py as a FlinkDeployment created
#                       AS the step's account, run to FINISHED, and the three
#                       read back, marked by its Python function, from the
#                       topic it wrote. Needs the kafka and flink-operator
#                       components. Labelled homelab.dagship.io/smoke=true;
#                       the pods, the FlinkDeployment and both topics are
#                       deleted on exit.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac

here="$HL_ROOT/images/flink"
image="$("$here/build.sh" --print-image)"
label="org.dagship.homelab.source-hash"
FLINK_VERSION="${FLINK_IMAGE%@*}"; FLINK_VERSION="${FLINK_VERSION##*:}"; FLINK_VERSION="${FLINK_VERSION%%-*}"

built_from_this_source() {
  local have want
  have="$(docker buildx imagetools inspect "$image" --format "{{ index .Image.Config.Labels \"$label\" }}")"
  want="$("$here/build.sh" --print-hash)"
  [[ -n "$have" && "$have" == "$want" ]]
}
platform_amd64() { [[ "$(docker buildx imagetools inspect "$image" --format '{{ .Image.Architecture }}')" == amd64 ]]; }
in_image() { docker run --rm --network none --entrypoint "$1" "$image" "${@:2}"; }
pulled() { docker pull -q "$image"; }
pyflink_matches() {
  in_image python -c "
import sys, importlib.metadata as m
assert sys.version_info[:2] == (3, 12), sys.version
assert sys.prefix == '/opt/venv', sys.prefix
assert m.version('apache-flink') == '${FLINK_VERSION}', m.version('apache-flink')
assert m.version('apache-flink-libraries') == '${FLINK_VERSION}', m.version('apache-flink-libraries')"
}
jars_in_place() {
  in_image sh -c "test -f /opt/flink/lib/flink-sql-connector-kafka-${FLINK_KAFKA_CONNECTOR_VERSION}.jar \
    && [ \$(ls /opt/flink/lib/flink-sql-connector-kafka-*.jar | wc -l) -eq 1 ] \
    && test -f /opt/flink/opt/flink-python-${FLINK_VERSION}.jar"
}
# A local PyFlink: the JVM, the Python worker it starts, and a Python
# function between them. The output is kept whole before it is searched.
python_udf_runs() {
  local out
  out="$(docker run --rm -i --network none --hostname localhost --entrypoint python "$image" - 2>&1 <<'PY'
from pyflink.table import DataTypes, EnvironmentSettings, TableEnvironment
from pyflink.table.udf import udf
t = TableEnvironment.create(EnvironmentSettings.in_batch_mode())
t.get_config().set("parallelism.default", "1")
t.create_temporary_function("mark", udf(lambda v: "flink:" + v, result_type=DataTypes.STRING()))
t.create_temporary_view("src", t.from_elements([("a",), ("b",)], ["v"]))
got = sorted(r[0] for r in t.execute_sql("SELECT mark(v) FROM src").collect())
assert got == ["flink:a", "flink:b"], got
print("PYFLINK OK")
PY
)"
  grep -qx 'PYFLINK OK' <<<"$out"
}

hl_check "flink: $image in the registry" docker buildx imagetools inspect "$image"
hl_check "flink: built from this source (label matches build.sh's hash)" built_from_this_source
hl_check "flink: built for linux/amd64" platform_amd64
hl_check "flink: pulled for the checks below" pulled
hl_check "flink: PyFlink $FLINK_VERSION on Python 3.12 in /opt/venv, Flink's version" pyflink_matches
hl_check "flink: Kafka connector $FLINK_KAFKA_CONNECTOR_VERSION in lib/, the Python driver in opt/" jars_in_place
hl_check "flink: a Python function runs in a local PyFlink" python_udf_runs

if (( smoke )); then
  hl_load_profile
  ns="$KFP_NAMESPACE"
  if hl_installs kfp; then runner=pipeline-runner; else runner=workflow-runner; fi
  SA="system:serviceaccount:${ns}:${runner}"
  as=(--as="$SA")
  name=hl-smoke-flink-kafka
  needs() { hl_installs kafka && hl_installs flink-operator; }
  hl_check "smoke: the kafka and flink-operator components are in profile $HL_PROFILE" needs
  if (( HL_LAST_OK )); then
    pods=(hl-smoke-flink-feed hl-smoke-flink-check)
    # Topics are deleted in the broker's pod, as admin, so a smoke that
    # stopped halfway leaves none behind; the next run also deletes any an
    # interrupted one left.
    drop_topics() {
      kc -n kafka exec homelab-dual-role-0 -c kafka -- env KAFKA_HEAP_OPTS=-Xmx128m LOG_DIR=/tmp \
        /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --delete --if-exists --topic 'hl-smoke-flink-.*' >/dev/null 2>&1 || true
    }
    # Cleanup as admin: it must work even when the grant under test is broken.
    cleanup() {
      kc -n "$ns" delete flinkdeployment "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true
      kc -n "$ns" delete pod "${pods[@]}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
      drop_topics
    }
    trap cleanup EXIT
    cleanup
    kc -n "$ns" wait --for=delete "flinkdeployment/$name" "${pods[@]/#/pod/}" --timeout=120s >/dev/null 2>&1 || true
    KAFKA_CLIENT_IMAGE="quay.io/strimzi/kafka:${STRIMZI_VERSION}-kafka-${KAFKA_VERSION}"
    FLINK_API_VERSION="v${FLINK_VERSION%.*}"; FLINK_API_VERSION="${FLINK_API_VERSION//./_}"
    IMAGE="$image" RUN="$(date -u +%Y%m%d%H%M%S)-$RANDOM"
    export KAFKA_CLIENT_IMAGE FLINK_VERSION FLINK_API_VERSION IMAGE RUN
    render() {
      # shellcheck disable=SC2016   # the literal variable names envsubst replaces
      envsubst '${KFP_NAMESPACE} ${KAFKA_CLIENT_IMAGE} ${IMAGE} ${FLINK_VERSION} ${FLINK_API_VERSION} ${RUN}' < "$here/smoke/$1"
    }
    # Polled rather than `kubectl wait`, so a Failed pod ends the wait at once.
    pod_succeeded() {
      local phase="" i
      for (( i = 0; i < 100; i++ )); do
        phase="$(kc -n "$ns" get pod "$1" -o jsonpath='{.status.phase}')"
        case "$phase" in Succeeded) return 0 ;; Failed) return 1 ;; esac
        sleep 3
      done
      return 1
    }
    says_ok() { local log; log="$(kc -n "$ns" logs "$1")"; grep -q '^HL-SMOKE OK:' <<<"$log"; }
    report() { { kc -n "$ns" logs "$1" 2>/dev/null | grep 'HL-SMOKE' | sed 's/^/      /'; } || true; }
    feed() { render feed-pod.yaml.tmpl | kc create -f - >/dev/null && pod_succeeded hl-smoke-flink-feed && says_ok hl-smoke-flink-feed; }
    submit() { render kafka-roundtrip.yaml.tmpl | kc "${as[@]}" create -f -; }
    finished() {
      local state="" i
      for (( i = 0; i < 120; i++ )); do
        state="$(kc "${as[@]}" -n "$ns" get flinkdeployment "$name" -o jsonpath='{.status.jobStatus.state}')"
        case "$state" in FINISHED) return 0 ;; FAILED) return 1 ;; esac
        sleep 5
      done
      return 1
    }
    check() { render check-pod.yaml.tmpl | kc create -f - >/dev/null && pod_succeeded hl-smoke-flink-check && says_ok hl-smoke-flink-check; }
    delete_as_step() { kc "${as[@]}" -n "$ns" delete flinkdeployment "$name" --wait=true --timeout=180s; }

    hl_check "smoke: a pod in $ns creates two topics and writes three messages" feed
    report hl-smoke-flink-feed
    if (( HL_LAST_OK )); then
      hl_check "smoke: $runner creates the PyFlink FlinkDeployment on $image" submit
      if (( HL_LAST_OK )); then
        hl_check "smoke: its job reads Kafka and reaches FINISHED (watched as $runner)" finished
        (( HL_LAST_OK )) || printf '      status: %s\n' "$(kc -n "$ns" get flinkdeployment "$name" -o jsonpath='{.status.jobStatus.state} {.status.lifecycleState} {.status.error}' 2>/dev/null | cut -c1-400)"
        hl_check "smoke: a pod in $ns reads the three back from the job's output topic, marked by its Python function" check
        report hl-smoke-flink-check
        hl_check "smoke: $runner deletes the FlinkDeployment" delete_as_step
      fi
    fi
  fi
fi

hl_verify_done
