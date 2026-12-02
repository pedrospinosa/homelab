#!/usr/bin/env bash
#
# recover.sh — bring the profile's cluster back after a reboot (spec P2-1).
# Unprivileged; the host's homelab-kind.service runs it at boot as the
# normal user, `hl -p <profile> recover` runs it by hand, and `hl up` runs it
# with --cluster-only before installing components.
#
#   1. wait for Docker, then for a believable clock
#   2. start each stopped node, control plane first, on the address it was
#      created with (pinned as a static IP; see "node addresses" in
#      lib/common.sh). A node already running on another address is
#      stopped and started again the same way. A disposable profile's node
#      holding one of those addresses, off its own, is stopped (its own
#      recover puts it back); anything else holding one is refused.
#   3. wait for each node's kubelet
#   4. wait for the API server; only if it is still not ready after
#      HL_RECOVER_API_WAIT seconds, remove the dead sandboxes of the four
#      static control-plane pods, and wait again
#   5. wait for every node to be Ready, and for every pod to have become
#      Ready since its node last started (kube-system only with
#      --cluster-only), then for every deployment to be Available
#
# On a healthy cluster every step finds its result already there and changes
# nothing. It never restarts a node that is running on its own address, never
# removes a sandbox of any pod but etcd, kube-apiserver,
# kube-controller-manager and kube-scheduler, and fetches nothing.
#
#   --cluster-only   step 5 waits for kube-system, not for every workload:
#                    `up` installs and waits for its components itself, and
#                    must be able to repair one that is down
#
# Exit: 0 the cluster is up, 1 it is not (the output says where it stopped).

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_profile

cluster_only=0
for a in "$@"; do
  case "$a" in --cluster-only) cluster_only=1 ;; *) die "Unknown argument: $a" ;; esac
done

API_WAIT="${HL_RECOVER_API_WAIT:-120}"
CLOCK_WAIT="${HL_RECOVER_CLOCK_WAIT:-1800}"
READY_TIMEOUT="${HL_RECOVER_READY_TIMEOUT:-600}"
STATIC_PODS="etcd kube-apiserver kube-controller-manager kube-scheduler"
# Every timer here uses the kernel's uptime, not bash's SECONDS: SECONDS
# follows the wall clock, which this box steps by months during boot. The
# first real reboot reported a run of 9512790s, and a deadline set before the
# step would expire at once.
mono() { local up; read -r up _ < /proc/uptime; printf '%s\n' "${up%.*}"; }
start=$(mono)
changed=0

# The tools were fetched by `up`; at boot the network may be down, so recover
# uses what is installed rather than fetching anything. kubectl is a function
# (lib/common.sh), so `command -v` would always find it: hl_need checks the
# profile's binary itself, and can adopt a matching plain one, offline.
for t in docker jq; do command -v "$t" >/dev/null || die "recover: $t not found (run ./hl -p $HL_PROFILE up once)"; done
hl_need kubectl

# --- 1. Docker, and the clock --------------------------------------------------

for _ in $(seq 1 60); do docker info >/dev/null 2>&1 && break; sleep 5; done
docker info >/dev/null 2>&1 || die "recover: Docker is not running after 300s"

mapfile -t nodes < <(hl_nodes)
(( ${#nodes[@]} > 0 )) || die "recover: no kind cluster '$CLUSTER_NAME'. Create it with ./hl -p $HL_PROFILE up."

# This box boots with its clock months behind and is put right only by NTP,
# so after a reboot without network (the watchdog's, when Wi-Fi fails) it
# stays wrong. Every certificate is then "not yet valid" and nothing below
# can work. The clock is believable once it is past the moment the nodes
# last stopped, which Docker recorded while the clock was still right.
running() { [[ "$(docker inspect -f '{{.State.Running}}' "$1")" == true ]]; }
epoch() { date -u -d "$1" +%s 2>/dev/null || echo 0; }
# HL_TEST_NOW (seconds) stands in for the clock in tests: setting the real
# one needs root.
now() { printf '%s\n' "${HL_TEST_NOW:-$(date -u +%s)}"; }
floor=0
for node in "${nodes[@]}"; do
  f="$(epoch "$(docker inspect -f '{{.State.FinishedAt}}' "$node")")"
  (( f > floor )) && floor=$f
done
if (( $(now) < floor )); then
  info "recover: the clock reads $(date -u -d "@$(now)" '+%F %T'), before the nodes last stopped ($(date -u -d "@$floor" '+%F %T')); waiting for it to be set"
  deadline=$(( $(mono) + CLOCK_WAIT))
  while (( $(now) < floor && $(mono) < deadline )); do sleep 10; done
  (( $(now) >= floor )) || die "recover: the clock is still behind after ${CLOCK_WAIT}s; it is set by NTP, so the network is probably down"
  ok "recover: clock set ($(date -u '+%F %T'))"
fi

# --- 2. nodes, each on its own address -------------------------------------------

static_ip() { docker inspect -f '{{with .NetworkSettings.Networks.kind}}{{with .IPAMConfig}}{{.IPv4Address}}{{end}}{{end}}' "$1"; }
holder_of() {  # the container on the kind network holding address $1, if any
  docker network inspect kind -f '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{"\n"}}{{end}}' \
    | awk -v ip="$1" '{ split($2, a, "/"); if (a[1] == ip) print $1 }'
}

# May the holder of address $2 be stopped? Prints "stop <profile>" for a
# node of a disposable profile's cluster on an address other than its own
# recorded one, else "refuse <why>". Each read tolerates the holder going
# away meanwhile.
holder_verdict() {
  local holder="$1" want="$2" cluster theirs f long holder_profile=""
  cluster="$(docker inspect -f '{{with index .Config.Labels "io.x-k8s.kind.cluster"}}{{.}}{{end}}' "$holder" 2>/dev/null || true)"
  [[ -n "$cluster" ]] || { echo "refuse it is not a kind node"; return; }
  for f in "$HL_ROOT"/profiles/*.env; do
    f="$(basename "$f" .env)"
    [[ "$f" == common ]] && continue
    [[ "$(hl_profile_cluster "$f")" == "$cluster" ]] && { holder_profile="$f"; break; }
  done
  [[ -n "$holder_profile" ]] || { echo "refuse a node of cluster $cluster, which no profile here makes"; return; }
  long="$(sed -n 's/^LONG_LIVED=\(.*\)$/\1/p' "$HL_ROOT/profiles/$holder_profile.env")"
  [[ "$long" == 0 ]] || { echo "refuse a node of long-lived profile $holder_profile"; return; }
  theirs="$(hl_node_recorded_ip "$holder")"
  [[ -n "$theirs" ]] || { echo "refuse a node of profile $holder_profile with no recorded address"; return; }
  [[ "$theirs" != "$want" ]] || { echo "refuse as its own recorded address: two clusters recorded $want"; return; }
  echo "stop $holder_profile"
}

# If the registry is taken off the network to free an address, it goes back
# on however this exits: every cluster pulls from it.
registry_moved=0
put_registry_back() {
  if (( registry_moved )); then
    if docker network connect kind "$REGISTRY_NAME" >/dev/null 2>&1; then
      ok "recover: $REGISTRY_NAME back on the kind network at $(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' "$REGISTRY_NAME")"
    else
      err "recover: could not put $REGISTRY_NAME back on the kind network: docker network connect kind $REGISTRY_NAME"
    fi
    registry_moved=0
  fi
}
trap put_registry_back EXIT

# A node running on an address other than its recorded one (Docker restarted
# it after a crash, or someone ran docker start) is as broken as the swap
# this exists to prevent: restart it, pinned.
for node in "${nodes[@]}"; do
  want="$(hl_node_recorded_ip "$node")"
  if [[ -n "$want" ]] && running "$node" && [[ "$(hl_node_current_ip "$node")" != "$want" ]]; then
    info "recover: $node is running on $(hl_node_current_ip "$node"), not its own $want; restarting it"
    docker stop "$node" >/dev/null
  fi
done

for node in "${nodes[@]}"; do
  running "$node" && continue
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
      registry_moved=1
      docker network disconnect kind "$REGISTRY_NAME"
    elif [[ -n "$holder" && "$holder" != "$node" ]]; then
      # Another cluster's node, started by Docker at boot before this ran
      # (kind's restart policy, on-failure, restarts what a shutdown killed)
      # and given whatever address was free: seen on 2026-11-18, when
      # platform-test's worker took the live worker's. A node off its own
      # recorded address is broken anyway (see the restart above), so if it
      # belongs to a disposable profile it is stopped, and its own recover,
      # or `up`, starts it again on its own. Anything else is refused: a
      # long-lived profile's node (a person's cluster, which nothing here
      # would start again), a cluster no profile makes, one on its own
      # recorded address (two clusters recorded the same one), or something
      # that is not a kind node.
      verdict="$(holder_verdict "$holder" "$want")"
      if [[ "$verdict" == stop\ * ]]; then
        holder_profile="${verdict#stop }"
        info "recover: stopping $holder (profile $holder_profile), which holds $want but was made on $(hl_node_recorded_ip "$holder"); \`hl -p $holder_profile recover\` starts it there again"
        docker stop "$holder" >/dev/null 2>&1 || [[ -z "$(holder_of "$want")" ]] \
          || die "recover: could not stop $holder, which holds $want"
      else
        die "recover: $node needs $want, but $holder holds it (${verdict#refuse }). Stop $holder and run recover again."
      fi
    fi
    if [[ "$(static_ip "$node")" != "$want" ]]; then
      info "recover: pinning $node to $want"
      docker network disconnect kind "$node" >/dev/null 2>&1 || true
      if ! out="$(docker network connect --ip "$want" kind "$node" 2>&1)"; then
        # A `kind` network that kind itself made, on a Docker that pins only
        # where the subnet was declared (hl_kind_network): the node still
        # works, it only may move at a reboot. Anything else stops here.
        [[ "$out" == *"user configured subnets"* ]] || die "recover: could not pin $node to $want: $out"
        docker network connect kind "$node" || die "recover: could not put $node back on the kind network"
        err "recover: $node is NOT pinned to $want: this Docker gives a static address only on a network made with a declared subnet, and 'kind' was made without one."
        err "          It runs, but a reboot may move it. To fix: delete every kind cluster, \`docker network rm kind\`, and \`up\` makes the network anew."
      fi
    fi
  fi
  info "recover: starting $node"
  if ! out="$(docker start "$node" 2>&1)"; then
    die "recover: docker start $node failed: $out"
  fi
  changed=1
done
put_registry_back

# --- 3. kubelets --------------------------------------------------------------

# A kubelet that is active at one instant right after its node starts may be
# on its way down again: systemd restarts it until the node has settled. On
# the hosted runner (2026-12-02) the first look found it active and the next,
# half a second later, did not, and recover died "after 120s" within a second
# of starting the node. So it has to be found active three times running,
# 2s apart, inside the 120s.
kubelet_steady() {
  local node="$1" deadline=$(( $(mono) + 120 )) streak=0
  while (( $(mono) < deadline )); do
    if docker exec "$node" systemctl is-active --quiet kubelet 2>/dev/null; then
      streak=$(( streak + 1 ))
      (( streak < 3 )) || return 0
    else
      streak=0
    fi
    sleep 2
  done
  return 1
}
for node in "${nodes[@]}"; do
  kubelet_steady "$node" || die "recover: kubelet on $node did not stay active within 120s"
done
ok "recover: every kubelet active"

# --- 4. API server, and the one repair -----------------------------------------

api_ready() {  # wait up to $1 seconds for /readyz
  local deadline=$(( $(mono) + $1))
  while (( $(mono) < deadline )); do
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
    # containerd is busy right after a start, and crictl's default timeout is
    # 2s: on the test cluster a removal timed out and, under set -e, ended
    # recover. So a longer timeout, and a removal that still fails is
    # reported and skipped: this repair is best effort, the wait below decides.
    # crictl matches --name as a regular expression, so it is anchored to the
    # static pod's full name, <pod>-<node>.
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
# still down. So every pod must have become Ready since its node last
# started, which only the kubelet's fresh report can give. Measured per node
# against Docker's StartedAt, so it holds whoever started the node: this run,
# an earlier interrupted one, Docker or a person. Pods of finished Jobs are
# left out.

starts="$(for n in "${nodes[@]}"; do
  printf '%s %s\n' "$n" "$(date -u -d "$(docker inspect -f '{{.State.StartedAt}}' "$n")" +%Y-%m-%dT%H:%M:%SZ)"
done | jq -R 'split(" ") | {(.[0]): .[1]}' | jq -s add)"
not_fresh() {  # pods not yet Ready since their node started; prints them
  local only=""
  (( cluster_only )) && only="kube-system"
  kc get pods -A -o json | jq -r --argjson starts "$starts" --arg only "$only" '
    .items[]
    | select($only == "" or .metadata.namespace == $only)
    | select(.status.phase != "Succeeded" and .status.phase != "Failed")
    | ($starts[.spec.nodeName] // "") as $since
    | select([.status.conditions[]? | select(.type == "Ready" and .status == "True" and .lastTransitionTime >= $since)] | length == 0)
    | "\(.metadata.namespace)/\(.metadata.name)"'
}

kc wait --for=condition=Ready node --all --timeout="${READY_TIMEOUT}s" >/dev/null \
  || die "recover: not every node is Ready"
deadline=$(( $(mono) + READY_TIMEOUT))
pending="$(not_fresh)"
while [[ -n "$pending" ]] && (( $(mono) < deadline )); do
  sleep 5
  pending="$(not_fresh)"
done
[[ -z "$pending" ]] || die "recover: not Ready since their node started, after ${READY_TIMEOUT}s: $(echo "$pending" | tr '\n' ' ')"
if (( ! cluster_only )); then
  kc wait --for=condition=Available deploy --all -A --timeout="${READY_TIMEOUT}s" >/dev/null \
    || die "recover: not every deployment is Available after ${READY_TIMEOUT}s"
fi

what="every deployment Available"
(( cluster_only )) && what="kube-system ready"
if (( changed )); then
  ok "recover: $CLUSTER_NAME is back, $what ($(( $(mono) - start ))s)"
else
  ok "recover: $CLUSTER_NAME was healthy; nothing changed ($(( $(mono) - start ))s)"
fi
