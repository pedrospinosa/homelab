#!/usr/bin/env bash
#
# install.sh — Strimzi, then one Kafka.
#
# The namespace, the CRDs (waited for until established), the operator
# (rolled out), then the Kafka and its node pool, waited for until the
# operator calls the cluster Ready: the broker is up, its Services exist and
# the NetworkPolicy from the listener's peers is made. A first install pulls
# the Kafka image and lets the broker format its storage, so the wait is
# long. Server-side apply, nothing fetched, no Secret to make (the plain
# listener has no authentication; Strimzi makes its own CA Secrets). Safe
# to re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/kafka/manifests"

kc get namespace "$KFP_NAMESPACE" >/dev/null 2>&1 \
  || die "kafka: no namespace $KFP_NAMESPACE, which its NetworkPolicy admits; a host (kfp or argo-workflows) brings it and is installed first"

hl_restore_replicas "$m/03-operator.yaml"
hl_apply -f "$m/01-namespace.yaml" >/dev/null
hl_apply -f "$m/02-crds.yaml" >/dev/null
hl_crds_established -f "$m/02-crds.yaml" || die "kafka: Strimzi's CRDs were not established in 2 min"

hl_apply -f "$m/03-operator.yaml" >/dev/null
hl_rolled_out kafka strimzi-cluster-operator 300 >&2 \
  || die "kafka: the Strimzi operator did not finish rolling out; see kubectl --context $KCTX -n kafka describe deploy/strimzi-cluster-operator"
ok "kafka: Strimzi operator ready"

hl_apply -f "$m/04-cluster.yaml" >/dev/null
# Ready, for the generation just applied: a Ready condition left from before
# an edit does not count.
ready() {
  local s
  s="$(kc -n kafka get kafka homelab -o json 2>/dev/null \
    | jq -r '[.metadata.generation, (.status.observedGeneration // 0), ((.status.conditions // [])[] | select(.type == "Ready") | .status)] | map(tostring) | join(" ")' 2>/dev/null || true)"
  # shellcheck disable=SC2086   # three words
  set -- $s
  (( $# == 3 )) && [[ "$1" == "$2" && "$3" == True ]]
}
deadline=$(( $(date +%s) + 900 ))
until ready; do
  if (( $(date +%s) >= deadline )); then
    kc -n kafka get kafka homelab -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' >&2 || true
    die "kafka: the Kafka 'homelab' was not Ready in 15 min; see kubectl --context $KCTX -n kafka logs deploy/strimzi-cluster-operator"
  fi
  sleep 5
done
ok "kafka: ready at homelab-kafka-bootstrap.kafka.svc.cluster.local:9092 (plain, no auth); its NetworkPolicy admits $KFP_NAMESPACE"
