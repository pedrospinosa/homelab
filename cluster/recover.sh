#!/usr/bin/env bash
#
# recover.sh — bring the profile's cluster back after a reboot (spec P2-1).
# Unprivileged; the host's homelab-kind.service runs it at boot as the
# normal user, and `hl -p <profile> recover` runs it by hand.
#
#   1. wait for Docker
#   2. start each stopped node, control plane first, on the address it was
#      created with (pinned as a static IP before it starts; see "node
#      addresses" in lib/common.sh for why)
#   3. wait for each node's kubelet
#   4. wait for the API server; only if it is still not ready after
#      HL_RECOVER_API_WAIT seconds, remove the dead sandboxes of the four
#      static control-plane pods, and wait again
#   5. wait for every node to be Ready and every deployment Available
#
# On a healthy cluster every step finds its result already there and changes
# nothing. It never touches a running node, never removes a sandbox of any
# pod but etcd, kube-apiserver, kube-controller-manager and kube-scheduler,
# and needs no network beyond the box: no tool is downloaded at boot.
#
# Exit: 0 the cluster is up, 1 it is not (the output says where it stopped).

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_profile

API_WAIT="${HL_RECOVER_API_WAIT:-120}"
READY_TIMEOUT="${HL_RECOVER_READY_TIMEOUT:-600}"
STATIC_PODS="etcd kube-apiserver kube-controller-manager kube-scheduler"
start=$SECONDS
changed=0

# The tools were fetched by `up`; at boot the network may not be up yet, so
# recover uses what is installed rather than fetching anything.
for t in docker kubectl; do command -v "$t" >/dev/null || die "recover: $t not found (run ./hl -p $HL_PROFILE up once)"; done

# --- 1. Docker ---------------------------------------------------------------

for _ in $(seq 1 60); do docker info >/dev/null 2>&1 && break; sleep 5; done
docker info >/dev/null 2>&1 || die "recover: Docker is not running after 300s"

mapfile -t nodes < <(hl_nodes)
(( ${#nodes[@]} > 0 )) || die "recover: no kind cluster '$CLUSTER_NAME'. Create it with ./hl -p $HL_PROFILE up."

# --- 2. nodes, each on its own address ----------------------------------------

running() { [[ "$(docker inspect -f '{{.State.Running}}' "$1")" == true ]]; }
static_ip() { docker inspect -f '{{with .NetworkSettings.Networks.kind}}{{with .IPAMConfig}}{{.IPv4Address}}{{end}}{{end}}' "$1"; }
holder_of() {  # the container on the kind network holding address $1, if any
  docker network inspect kind -f '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{"\n"}}{{end}}' \
    | awk -v ip="$1" '{ split($2, a, "/"); if (a[1] == ip) print $1 }'
}

registry_moved=0
started=()
t0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
for node in "${nodes[@]}"; do
  if running "$node"; then
    continue
  fi
  want="$(hl_node_recorded_ip "$node")"
  if [[ -z "$want" ]]; then
    err "recover: $node has no recorded address ($HL_NODE_IP_FILE); starting it on whatever Docker gives."
    err "          If the cluster then fails, it was moved: recreate it, and \`up\` records the new one."
  else
    # Checked even when the node is already pinned: a static address does not
    # stop a container that started first from holding it, and then the node
    # cannot start at all.
    holder="$(holder_of "$want")"
    if [[ "$holder" == "$REGISTRY_NAME" ]]; then
      # Nodes reach the registry by name, so its address can change freely.
      info "recover: moving $REGISTRY_NAME off $want, which $node needs"
      docker network disconnect kind "$REGISTRY_NAME"
      registry_moved=1
    elif [[ -n "$holder" && "$holder" != "$node" ]]; then
      die "recover: $node needs $want, but $holder holds it. Stop $holder and run recover again."
    fi
    if [[ "$(static_ip "$node")" != "$want" ]]; then
      info "recover: pinning $node to $want"
      docker network disconnect kind "$node" >/dev/null 2>&1 || true
      docker network connect --ip "$want" kind "$node"
    fi
  fi
  info "recover: starting $node"
  if ! out="$(docker start "$node" 2>&1)"; then
    die "recover: docker start $node failed: $out"
  fi
  started+=("$node")
  changed=1
done
if (( registry_moved )); then
  docker network connect kind "$REGISTRY_NAME"
  ok "recover: $REGISTRY_NAME back on the kind network at $(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' "$REGISTRY_NAME")"
fi

# --- 3. kubelets --------------------------------------------------------------

for node in "${nodes[@]}"; do
  for _ in $(seq 1 60); do
    docker exec "$node" systemctl is-active --quiet kubelet 2>/dev/null && break
    sleep 2
  done
  docker exec "$node" systemctl is-active --quiet kubelet || die "recover: kubelet on $node is not active after 120s"
done
ok "recover: every kubelet active"

# --- 4. API server, and the one repair -----------------------------------------

api_ready() {  # wait up to $1 seconds for /readyz
  local deadline=$((SECONDS + $1))
  while (( SECONDS < deadline )); do
    kc get --raw /readyz >/dev/null 2>&1 && return 0
    sleep 3
  done
  kc get --raw /readyz >/dev/null 2>&1
}

if ! api_ready "$API_WAIT"; then
  cp_node="${nodes[0]}"
  [[ "$cp_node" == *control-plane* ]] || die "recover: no control-plane node in $CLUSTER_NAME"
  info "recover: API server not ready after ${API_WAIT}s; removing dead sandboxes of the static control-plane pods"
  for pod in $STATIC_PODS; do
    # crictl matches --name as a regular expression, so anchor it to the
    # static pod's full name, <pod>-<node>.
    # containerd is busy right after a start, and crictl's default timeout is
    # 2s: on the test cluster a removal timed out and, under set -e, ended
    # recover. So a longer timeout, and a removal that still fails is
    # reported and skipped: this repair is best effort, the wait below decides.
    for id in $(docker exec "$cp_node" crictl --timeout 60s pods --namespace kube-system --state NotReady --name "^${pod}-${cp_node}\$" -q || true); do
      info "recover:   crictl rmp $id ($pod)"
      if docker exec "$cp_node" crictl --timeout 60s rmp "$id" >/dev/null 2>&1; then
        changed=1
      else
        err "recover:   could not remove $id ($pod); continuing"
      fi
    done
  done
  api_ready 180 || die "recover: API server still not ready 180s after the cleanup"
fi
ok "recover: API server ready"

# --- 5. nodes and workloads -----------------------------------------------------
#
# Right after a node restarts, its pods and their Deployments still report
# the state from before it stopped, so "Available" can be stale: on the test
# cluster, recover once declared success while the JobSet controller was
# still down. So after starting nodes, wait until every pod on them is Ready
# with a Ready transition later than the start, which only the kubelet's
# fresh report can give. Pods of finished Jobs are left out.

not_fresh() {  # pods on the started nodes not yet freshly Ready; prints them
  kc get pods -A -o json | jq -r --arg t0 "$t0" --argjson nodes "$(printf '%s\n' "${started[@]}" | jq -R . | jq -s .)" '
    .items[]
    | select(.status.phase != "Succeeded" and .status.phase != "Failed")
    | select(.spec.nodeName as $n | $nodes | index($n))
    | select(([.status.conditions[]? | select(.type == "Ready" and .status == "True" and .lastTransitionTime >= $t0)] | length) == 0)
    | "\(.metadata.namespace)/\(.metadata.name)"'
}

kc wait --for=condition=Ready node --all --timeout="${READY_TIMEOUT}s" >/dev/null \
  || die "recover: not every node is Ready"
if (( ${#started[@]} > 0 )); then
  deadline=$((SECONDS + READY_TIMEOUT))
  while (( SECONDS < deadline )); do
    pending="$(not_fresh)"
    [[ -z "$pending" ]] && break
    sleep 5
  done
  [[ -z "$pending" ]] || die "recover: still not Ready after ${READY_TIMEOUT}s: $(echo "$pending" | tr '\n' ' ')"
fi
kc wait --for=condition=Available deploy --all -A --timeout="${READY_TIMEOUT}s" >/dev/null \
  || die "recover: not every deployment is Available after ${READY_TIMEOUT}s"
if (( changed )); then
  ok "recover: $CLUSTER_NAME is back, every deployment Available ($((SECONDS - start))s)"
else
  ok "recover: $CLUSTER_NAME was healthy; nothing changed ($((SECONDS - start))s)"
fi
