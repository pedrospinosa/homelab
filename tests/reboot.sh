#!/usr/bin/env bash
#
# reboot.sh — T7 stages 1 and 2 (spec P2), on a disposable profile: what a
# reboot can do to the nodes, done on purpose, and recover.sh undoing it.
#
#   HL_PROFILE=test tests/reboot.sh
#
#   healthy   recover on a running cluster: nothing may change
#   stop      docker stop both nodes (a clean reboot)
#   kill      docker kill both nodes (a crash), with the sandbox cleanup
#             forced (HL_RECOVER_API_WAIT=0) so that path runs too
#   squat     the registry holds the control plane's address and the worker
#             starts first: what a reboot does, since the registry restarts
#             by itself and joins the network before anything else
#
# Each stage requires recover to exit 0, every node to be back on its
# recorded address, and verify to pass at once, with no grace period.
# Refuses a long-lived profile: stopping and killing nodes is the point.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_profile
[[ "$LONG_LIVED" == 0 ]] || die "reboot.sh stops and kills nodes; '$HL_PROFILE' is long-lived. Use a disposable profile."
hl_cluster_exists || die "No cluster '$CLUSTER_NAME'. Run ./hl -p $HL_PROFILE up first."
mapfile -t nodes < <(hl_nodes)
for n in "${nodes[@]}"; do
  [[ -n "$(hl_node_recorded_ip "$n")" ]] || die "$n has no recorded address; run ./hl -p $HL_PROFILE up first."
done
cp_node="${nodes[0]}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

on_own_addresses() {
  local n
  for n in "${nodes[@]}"; do
    [[ "$(hl_node_current_ip "$n")" == "$(hl_node_recorded_ip "$n")" ]] || return 1
  done
}
snapshot() {  # what "nothing changed" means: node start times and deployment generations
  docker inspect -f '{{.State.StartedAt}}' "${nodes[@]}"
  kc get deploy -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}={.metadata.generation}{"\n"}{end}' | sort
}

passed=0 failed=0
stage() {  # name, then the recover command line
  local name="$1"; shift
  local s=$SECONDS rc=0 why=""
  "$@" > "$work/recover.out" 2>&1 || rc=$?
  if (( rc != 0 )); then why="recover exit $rc"
  elif ! on_own_addresses; then why="a node is not on its recorded address"
  elif ! "$HL_ROOT/hl" -p "$HL_PROFILE" verify > "$work/verify.out" 2>&1; then why="verify: $(grep '^FAIL' "$work/verify.out" | tr '\n' ' ')"
  fi
  if [[ -z "$why" && "$name" == healthy && "$(snapshot)" != "$(cat "$work/before")" ]]; then why="the healthy cluster changed"; fi
  if [[ -z "$why" ]]; then
    printf 'ok    %-8s recovered and verified (%ss)\n' "$name" "$((SECONDS - s))"
    passed=$((passed + 1))
  else
    printf 'FAIL  %-8s %s\n' "$name" "$why"
    sed 's/^/      /' "$work/recover.out"
    failed=$((failed + 1))
  fi
}

snapshot > "$work/before"
stage healthy "$HL_ROOT/cluster/recover.sh"

docker stop "${nodes[@]}" >/dev/null
stage stop "$HL_ROOT/cluster/recover.sh"

docker kill "${nodes[@]}" >/dev/null
stage kill env HL_RECOVER_API_WAIT=0 "$HL_ROOT/cluster/recover.sh"

docker stop "${nodes[@]}" >/dev/null
docker network disconnect kind "$REGISTRY_NAME"
docker network connect --ip "$(hl_node_recorded_ip "$cp_node")" kind "$REGISTRY_NAME"
for n in "${nodes[@]:1}"; do docker start "$n" >/dev/null; done
stage squat "$HL_ROOT/cluster/recover.sh"
curl -fsS --max-time 5 -o /dev/null "http://localhost:${REGISTRY_PORT}/v2/" || { err "registry not answering after the squat stage"; failed=$((failed + 1)); }

info "reboot: $passed passed, $failed failed"
(( failed == 0 ))
