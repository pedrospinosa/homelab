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
#   neighbour another cluster's node holds the control plane's address, off
#             its own recorded one, and the worker starts first: what a
#             reboot did on 2026-11-18, when Docker restarted every cluster's
#             nodes before recover ran. recover must stop it, not give up.
#             The neighbour is a stand-in (a container from the registry image,
#             labelled as a kind node), so no other cluster is touched
#   moved     the control plane already running on another address (Docker
#             restarted it after a crash): recover must restart it pinned
#   stale     both nodes started by hand, not by recover: recover sees them
#             running and must still wait until their pods are really back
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
neighbour="hl-reboot-neighbour-$$"
trap 'docker rm -f "$neighbour" >/dev/null 2>&1; rm -rf "$work"' EXIT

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
    printf 'ok    %-9s recovered and verified (%ss)\n' "$name" "$((SECONDS - s))"
    passed=$((passed + 1))
  else
    printf 'FAIL  %-9s %s\n' "$name" "$why"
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

# Another cluster's node on the control plane's address, recording another
# of its own: a stand-in, from the registry's image (already here), with the
# kind label and the address file a node carries.
own="$(hl_node_recorded_ip "$cp_node")"
docker stop "${nodes[@]}" >/dev/null
mkdir -p "$work/kind" && printf '%s\n' "${own%.*}.201" > "$work/kind/homelab-node-ip"
docker create --name "$neighbour" --label io.x-k8s.kind.cluster=hl-reboot-neighbour \
  --network kind --ip "$own" "$REGISTRY_IMAGE" >/dev/null
docker cp "$work/kind" "$neighbour:/" >/dev/null
docker start "$neighbour" >/dev/null
[[ "$(hl_node_current_ip "$neighbour")" == "$own" ]] || die "neighbour: the stand-in is not on $own"
for n in "${nodes[@]:1}"; do docker start "$n" >/dev/null; done
stage neighbour "$HL_ROOT/cluster/recover.sh"
[[ "$(docker inspect -f '{{.State.Running}}' "$neighbour")" == false ]] || { err "neighbour: recover left the stand-in running"; failed=$((failed + 1)); }
docker rm -f "$neighbour" >/dev/null

# Off its pinned address: reconnected on another one while stopped, then
# started. Explicitly another one: left to itself, Docker tends to hand back
# the same lowest free address, and the stage would test nothing.
own="$(hl_node_recorded_ip "$cp_node")"
docker stop "$cp_node" >/dev/null
docker network disconnect kind "$cp_node"
docker network connect --ip "${own%.*}.200" kind "$cp_node"
docker start "$cp_node" >/dev/null
[[ "$(hl_node_current_ip "$cp_node")" != "$own" ]] || die "moved: could not move $cp_node off $own"
stage moved "$HL_ROOT/cluster/recover.sh"

docker stop "${nodes[@]}" >/dev/null
docker start "${nodes[@]}" >/dev/null
stage stale "$HL_ROOT/cluster/recover.sh"

info "reboot: $passed passed, $failed failed"
(( failed == 0 ))
