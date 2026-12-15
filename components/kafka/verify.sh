#!/usr/bin/env bash
#
# verify.sh — is the Kafka up, may only the KFP namespace reach it, and may a
# step do nothing to it through the Kubernetes API? One `ok` or `FAIL` line
# per assertion; exit 1 if any failed.
#
#   verify.sh           read-only: Strimzi's CRDs, the operator at
#                       STRIMZI_VERSION, the namespace's Pod Security, the
#                       Kafka Ready at KAFKA_VERSION with its one broker, the
#                       bootstrap address it reports, the NetworkPolicy's
#                       rule for 9092, and what a step must not do (C7)
#   verify.sh --smoke   also two pods (smoke/pods.yaml.tmpl), labelled
#                       homelab.dagship.io/smoke=true and deleted on exit: one
#                       in the KFP namespace creates a topic, produces and
#                       consumes a message, does the same on a topic it never
#                       created, and deletes both; and then one in `default`
#                       must time out (the NetworkPolicy is the only access
#                       control: the listener has no authentication)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/kafka"
BOOTSTRAP="homelab-kafka-bootstrap.kafka.svc:9092"

established() { [[ "$(kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" == True ]]; }
operator_available() { [[ "$(kc -n kafka get deploy strimzi-cluster-operator -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]; }
operator_pinned() { [[ "$(kc -n kafka get deploy strimzi-cluster-operator -o jsonpath='{.spec.template.spec.containers[0].image}')" == "quay.io/strimzi/operator:$STRIMZI_VERSION" ]]; }
restricted() { [[ "$(kc get ns kafka -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" == restricted ]]; }
kafka_ready() { [[ "$(kc -n kafka get kafka homelab -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" == True ]]; }
kafka_version() { [[ "$(kc -n kafka get kafka homelab -o jsonpath='{.status.kafkaVersion}')" == "$KAFKA_VERSION" ]]; }
one_broker_ready() {
  local pods
  pods="$(kc -n kafka get pods -l strimzi.io/cluster=homelab,strimzi.io/broker-role=true \
    -o jsonpath='{range .items[*]}{.metadata.name}={.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}')"
  [[ "$pods" == "homelab-dual-role-0=True" ]]
}
bootstrap_reported() {
  [[ "$(kc -n kafka get kafka homelab -o jsonpath='{.status.listeners[?(@.name=="plain")].bootstrapServers}')" == "$BOOTSTRAP" ]]
}
endpoint_ready() {
  [[ "$(kc -n kafka get endpointslices -l kubernetes.io/service-name=homelab-kafka-bootstrap \
    -o jsonpath='{.items[*].endpoints[?(@.conditions.ready==true)].addresses[0]}')" =~ [0-9] ]]
}
# The rule Strimzi makes for the plain listener admits the KFP namespace
# alone, and no other rule of the policy names 9092. The other ports (the
# controller's, replication, the operator's) admit pods of this namespace
# only: a rule with a podSelector and no namespaceSelector.
policy_admits_only_kfp() {
  kc -n kafka get networkpolicy homelab-network-policy-kafka -o json | python3 -I -c '
import json, sys
p = json.load(sys.stdin)["spec"]; ns = sys.argv[1]
assert p["policyTypes"] == ["Ingress"]
plain = [r for r in p["ingress"] if {"port": 9092, "protocol": "TCP"} in r.get("ports", [])]
assert len(plain) == 1 and plain[0] == {"from": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": ns}}}],
                                        "ports": [{"port": 9092, "protocol": "TCP"}]}, plain
for r in p["ingress"]:
    if r is plain[0]:
        continue
    assert r.get("ports") and all(set(f) == {"podSelector"} for f in r["from"]), r' "$KFP_NAMESPACE"
}
only_policy() { [[ "$(kc -n kafka get networkpolicy -o name)" == networkpolicy.networking.k8s.io/homelab-network-policy-kafka ]]; }

for crd in kafkas kafkanodepools kafkatopics kafkausers kafkaconnects kafkaconnectors kafkabridges kafkamirrormaker2s kafkarebalances; do
  hl_check "CRD $crd.kafka.strimzi.io established" established "$crd.kafka.strimzi.io"
done
hl_check "CRD strimzipodsets.core.strimzi.io established" established strimzipodsets.core.strimzi.io
hl_check "Strimzi operator Available" operator_available
hl_check "it runs Strimzi $STRIMZI_VERSION" operator_pinned
hl_check "namespace kafka enforces the restricted Pod Security standard" restricted
hl_check "Kafka homelab Ready" kafka_ready
hl_check "it runs Kafka $KAFKA_VERSION" kafka_version
hl_check "its one node (controller and broker) is Ready" one_broker_ready
hl_check "it reports $BOOTSTRAP for the plain listener" bootstrap_reported
hl_check "Service homelab-kafka-bootstrap has a ready endpoint" endpoint_ready
hl_check "NetworkPolicy admits only namespace $KFP_NAMESPACE to 9092, and only kafka's own pods elsewhere" policy_admits_only_kfp
hl_check "it is the only NetworkPolicy in namespace kafka" only_policy
# C7: a step reaches Kafka over the network and nothing more. The steps'
# ServiceAccounts are asked whether or not this profile has their host.
for sa in pipeline-runner workflow-runner; do
  S="system:serviceaccount:${KFP_NAMESPACE}:${sa}"
  hl_check "refused: $sa changes the Kafka" hl_cannot "$S" patch kafkas.kafka.strimzi.io -n kafka
  hl_check "refused: $sa creates KafkaTopics in kafka" hl_cannot "$S" create kafkatopics.kafka.strimzi.io -n kafka
  hl_check "refused: $sa creates Kafkas in $KFP_NAMESPACE" hl_cannot "$S" create kafkas.kafka.strimzi.io -n "$KFP_NAMESPACE"
  hl_check "refused: $sa reads secrets in kafka (the cluster's CA keys)" hl_cannot "$S" get secrets -n kafka
  hl_check "refused: $sa execs into pods in kafka" hl_cannot "$S" create pods --subresource=exec -n kafka
done

if (( smoke )); then
  pods=(hl-smoke-kafka-client:"$KFP_NAMESPACE" hl-smoke-kafka-outsider:default)
  cleanup() {
    local p
    for p in "${pods[@]}"; do kc -n "${p#*:}" delete pod "${p%%:*}" --ignore-not-found --wait=false >/dev/null 2>&1 || true; done
  }
  trap cleanup EXIT
  cleanup
  for p in "${pods[@]}"; do kc -n "${p#*:}" wait --for=delete "pod/${p%%:*}" --timeout=60s >/dev/null 2>&1 || true; done
  # The broker's own image, which the node already has.
  KAFKA_CLIENT_IMAGE="quay.io/strimzi/kafka:${STRIMZI_VERSION}-kafka-${KAFKA_VERSION}"
  RUN="$(date -u +%Y%m%d%H%M%S)-$RANDOM"
  export KAFKA_CLIENT_IMAGE RUN
  create() {
    # shellcheck disable=SC2016   # the literal variable names envsubst replaces
    envsubst '${KFP_NAMESPACE} ${KAFKA_CLIENT_IMAGE} ${RUN}' < "$here/smoke/pods.yaml.tmpl" | kc create -f -
  }
  # Polled rather than `kubectl wait`, so a Failed pod ends the wait at once.
  succeeded() {
    local ns="$1" name="$2" phase="" i
    for (( i = 0; i < 100; i++ )); do
      phase="$(kc -n "$ns" get pod "$name" -o jsonpath='{.status.phase}')"
      case "$phase" in Succeeded) return 0 ;; Failed) return 1 ;; esac
      sleep 3
    done
    return 1
  }
  # The log is read whole before it is searched; see images/spark/verify.sh.
  says() { local log; log="$(kc -n "$1" logs "$2")"; [[ "$(grep -c "^$3" <<<"$log")" -ge "${4:-1}" ]]; }
  client() { succeeded "$KFP_NAMESPACE" hl-smoke-kafka-client && says "$KFP_NAMESPACE" hl-smoke-kafka-client 'HL-SMOKE OK:' 2; }
  outsider() { succeeded default hl-smoke-kafka-outsider && says default hl-smoke-kafka-outsider 'HL-SMOKE REFUSED:'; }
  report() { { kc -n "$1" logs "$2" 2>/dev/null | grep 'HL-SMOKE' | sed 's/^/      /'; } || true; }

  hl_check "smoke: create the two smoke pods" create
  if (( HL_LAST_OK )); then
    hl_check "smoke: a pod in $KFP_NAMESPACE creates topics, produces and consumes through $BOOTSTRAP" client
    report "$KFP_NAMESPACE" hl-smoke-kafka-client
    # Only once the client got through: a refusal means nothing while Kafka
    # is not answering anyone.
    if (( HL_LAST_OK )); then
      hl_check "smoke: a pod in default is refused by the NetworkPolicy (C7)" outsider
      report default hl-smoke-kafka-outsider
    fi
  fi
fi

hl_verify_done
