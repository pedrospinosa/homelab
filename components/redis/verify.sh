#!/usr/bin/env bash
#
# verify.sh — is Redis up as Feast's online store, and may only KFP's pods
# reach it? One `ok` or `FAIL` line per assertion; exit 1 if any failed.
#
#   verify.sh           read-only: the Deployment, the pinned image, a ready
#                       endpoint, PING and the no-persistence settings (asked
#                       inside the Redis pod), and the NetworkPolicy's shape.
#   verify.sh --smoke   also two pods (smoke/pods.yaml.tmpl), labelled
#                       homelab.dagship.io/smoke=true and deleted on exit: one
#                       in the KFP namespace SETs, GETs and DELs a key through
#                       the Service, and then one in `default` must time out
#                       (C7: the NetworkPolicy is the only access control).

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/redis"

available() { [[ "$(kc -n redis get deploy redis -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]; }
pinned_image() { [[ "$(kc -n redis get deploy redis -o jsonpath='{.spec.template.spec.containers[0].image}')" == "$REDIS_IMAGE" ]]; }
endpoint_ready() {
  [[ "$(kc -n redis get endpointslices -l kubernetes.io/service-name=redis \
    -o jsonpath='{.items[*].endpoints[?(@.conditions.ready==true)].addresses[0]}')" =~ [0-9] ]]
}
cli() { kc -n redis exec deploy/redis -c redis -- redis-cli "$@"; }
pong() { [[ "$(cli PING)" == PONG ]]; }
# CONFIG GET answers the name, then the value, one per line. A failed exec
# fails the check: an empty answer must not pass for `save ""`.
config_is() {
  local out
  out="$(cli CONFIG GET "$1")" || return 1
  [[ "$(sed -n 1p <<<"$out")" == "$1" && "$(sed -n 2p <<<"$out")" == "$2" ]]
}
policy_admits_only_kfp() {
  local from
  from="$(kc -n redis get networkpolicy redis -o json | python3 -I -c '
import json, sys
p = json.load(sys.stdin)["spec"]
assert p["podSelector"] == {"matchLabels": {"app.kubernetes.io/name": "redis"}}
assert p["policyTypes"] == ["Ingress"]
print(json.dumps(p["ingress"], sort_keys=True))')"
  [[ "$from" == "[{\"from\": [{\"namespaceSelector\": {\"matchLabels\": {\"kubernetes.io/metadata.name\": \"$KFP_NAMESPACE\"}}}], \"ports\": [{\"port\": 6379, \"protocol\": \"TCP\"}]}]" ]]
}

# Policies add up, so the one above proves nothing if another admits more.
only_policy() { [[ "$(kc -n redis get networkpolicy -o name)" == networkpolicy.networking.k8s.io/redis ]]; }

hl_check "Deployment redis Available" available
hl_check "it runs REDIS_IMAGE ($REDIS_IMAGE)" pinned_image
hl_check "Service redis has a ready endpoint" endpoint_ready
hl_check "Redis answers PING" pong
hl_check "no RDB snapshots (save is empty)" config_is save ""
hl_check "no append-only file (appendonly no)" config_is appendonly no
hl_check "maxmemory 256mb, under the container's limit" config_is maxmemory 268435456
hl_check "a full store refuses writes (maxmemory-policy noeviction)" config_is maxmemory-policy noeviction
hl_check "protected-mode off, so the NetworkPolicy decides who connects" config_is protected-mode no
hl_check "NetworkPolicy redis admits only namespace $KFP_NAMESPACE, on 6379" policy_admits_only_kfp
hl_check "it is the only NetworkPolicy in namespace redis" only_policy

if (( smoke )); then
  pods=(hl-smoke-redis-client:"$KFP_NAMESPACE" hl-smoke-redis-outsider:default)
  cleanup() {
    local p
    for p in "${pods[@]}"; do kc -n "${p#*:}" delete pod "${p%%:*}" --ignore-not-found --wait=false >/dev/null 2>&1 || true; done
  }
  trap cleanup EXIT
  cleanup
  for p in "${pods[@]}"; do kc -n "${p#*:}" wait --for=delete "pod/${p%%:*}" --timeout=60s >/dev/null 2>&1 || true; done
  RUN="$(date -u +%Y%m%d%H%M%S)-$RANDOM"
  export RUN
  create() {
    # shellcheck disable=SC2016   # the literal variable names envsubst replaces
    envsubst '${KFP_NAMESPACE} ${REDIS_IMAGE} ${RUN}' < "$here/smoke/pods.yaml.tmpl" | kc create -f -
  }
  # Polled rather than `kubectl wait`, so a Failed pod ends the wait at once.
  succeeded() {
    local ns="$1" name="$2" phase="" i
    for (( i = 0; i < 60; i++ )); do
      phase="$(kc -n "$ns" get pod "$name" -o jsonpath='{.status.phase}')"
      case "$phase" in Succeeded) return 0 ;; Failed) return 1 ;; esac
      sleep 3
    done
    return 1
  }
  # The log is read whole before it is searched; see images/spark/verify.sh.
  says() { local log; log="$(kc -n "$1" logs "$2")"; grep -q "^$3" <<<"$log"; }
  client() { succeeded "$KFP_NAMESPACE" hl-smoke-redis-client && says "$KFP_NAMESPACE" hl-smoke-redis-client 'HL-SMOKE OK:'; }
  outsider() { succeeded default hl-smoke-redis-outsider && says default hl-smoke-redis-outsider 'HL-SMOKE REFUSED:'; }
  report() { { kc -n "$1" logs "$2" 2>/dev/null | grep 'HL-SMOKE' | sed 's/^/      /'; } || true; }

  hl_check "smoke: create the two smoke pods" create
  if (( HL_LAST_OK )); then
    hl_check "smoke: a pod in $KFP_NAMESPACE SETs, GETs and DELs a key through redis.redis:6379" client
    report "$KFP_NAMESPACE" hl-smoke-redis-client
    # Only once the client got through: a refusal means nothing while Redis
    # is not answering anyone.
    if (( HL_LAST_OK )); then
      hl_check "smoke: a pod in default is refused by the NetworkPolicy (C7)" outsider
      report default hl-smoke-redis-outsider
    fi
  fi
fi

hl_verify_done
