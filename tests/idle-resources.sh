#!/usr/bin/env bash
#
# idle-resources.sh — what the stack uses when nothing runs (spec P3-5): CPU
# and memory per namespace, and the kind nodes' memory. Read-only; prints
# Markdown tables (the README's are condensed from them).
#
#   HL_PROFILE=homelab tests/idle-resources.sh [SECONDS]
#
# There is no metrics-server on these clusters, so it asks containerd on each
# node (`crictl stats`) about its running containers: CPU is each container's
# average rate over SECONDS (default 60), from its cumulative CPU time at both
# ends; memory is the working set at the end, as the kubelet reports it. Node
# memory comes from `docker stats`, so it includes the kubelet, containerd
# and kube-proxy, which no namespace shows.
#
# "Idle" means no workload: no pipeline step (an Argo pod), Spark driver or
# executor, or TrainJob pod Running or Pending, checked before and after the
# window. If one is, the numbers include it and the script says so. Leftover
# Completed, Failed or Error pods use nothing and are not counted as work.
# A container that started during the window (a new one, or a restart) has no
# rate to report; it is counted and named, never shown as 0.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_profile
hl_require docker python3 kubectl kind
seconds="${1:-60}"
if ! [[ "$seconds" =~ ^[0-9]+$ ]] || (( seconds < 10 )); then
  die "SECONDS must be a whole number, 10 or more (got '$seconds')."
fi
hl_cluster_exists || die "No cluster '$CLUSTER_NAME'."
mapfile -t nodes < <(hl_nodes)
(( ${#nodes[@]} > 0 )) || die "No nodes found for '$CLUSTER_NAME'."
for n in "${nodes[@]}"; do
  [[ "$(docker inspect -f '{{.State.Running}}' "$n")" == true ]] || die "Node $n is not running."
done

# Workload pods, Running or Pending, in any namespace. A kubectl error stops
# the script rather than reading as "idle".
workloads() {
  local sel
  for sel in workflows.argoproj.io/workflow spark-role jobset.sigs.k8s.io/jobset-name; do
    kc get pods -A -l "$sel" --field-selector=status.phase!=Succeeded,status.phase!=Failed \
      -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name} {.status.phase}{"\n"}{end}'
  done
}
busy_before="$(workloads)"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
sample() {  # sample FILE: every node's container stats, one JSON per line
  local n
  for n in "${nodes[@]}"; do
    docker exec "$n" crictl stats -o json \
      | python3 -I -c 'import json, sys; [print(json.dumps(s)) for s in json.load(sys.stdin)["stats"]]'
  done > "$1"
}

info "sampling $CLUSTER_NAME's containers for ${seconds}s"
sample "$tmp/a"
sleep "$seconds"
sample "$tmp/b"
for n in "${nodes[@]}"; do docker exec "$n" crictl ps -q; done > "$tmp/running"
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "${nodes[@]}" > "$tmp/nodes"
busy_after="$(workloads)"

python3 -I - "$tmp" "$seconds" <<'PY'
import json, sys
from collections import defaultdict

tmp, seconds = sys.argv[1], int(sys.argv[2])
running = set(open(f"{tmp}/running").read().split())


def value(stat, *path):
    for key in path:
        stat = stat.get(key) if isinstance(stat, dict) else None
    return stat


def load(name):
    out = {}
    for line in open(f"{tmp}/{name}"):
        s = json.loads(line)
        out[s["attributes"]["id"]] = s
    return out


a, b = load("a"), load("b")
rows = defaultdict(lambda: [0, 0.0, 0.0])  # containers, millicores, MiB
started, incomplete = [], []
for cid, s in b.items():
    if cid not in running:
        continue
    labels = s["attributes"]["labels"]
    ns = labels["io.kubernetes.pod.namespace"]
    who = f'{ns}/{labels["io.kubernetes.pod.name"]}'
    mem = value(s, "memory", "workingSetBytes", "value")
    t1, u1 = value(s, "cpu", "timestamp"), value(s, "cpu", "usageCoreNanoSeconds", "value")
    if mem is None or t1 is None or u1 is None:
        incomplete.append(who)
        continue
    r = rows[ns]
    r[0] += 1
    r[2] += int(mem) / 2**20
    t0, u0 = value(a.get(cid, {}), "cpu", "timestamp"), value(a.get(cid, {}), "cpu", "usageCoreNanoSeconds", "value")
    if t0 is None or u0 is None or int(t1) <= int(t0):
        started.append(who)  # memory counted, CPU unknown
        continue
    r[1] += (int(u1) - int(u0)) / (int(t1) - int(t0)) * 1000  # ns per ns, as millicores

print(f"CPU is each container's average over {seconds} s; memory is its working set at the end.\n")
print("| Namespace | Containers | CPU (millicores) | Memory (MiB) |")
print("|---|---:|---:|---:|")
for ns, (n, cpu, mem) in sorted(rows.items(), key=lambda kv: -kv[1][2]):
    print(f"| `{ns}` | {n} | {cpu:.0f} | {mem:.0f} |")
total = [sum(r[i] for r in rows.values()) for i in range(3)]
print(f"| **all pods** | {total[0]} | {total[1]:.0f} | {total[2]:.0f} |")
if started:
    print(f"\n{len(started)} container(s) started during the window, so their CPU is not in the table "
          f"(a restart gives a container a new id): {', '.join(sorted(set(started)))}")
if incomplete:
    print(f"\n{len(incomplete)} running container(s) had no stats yet and are left out: {', '.join(sorted(set(incomplete)))}")
print("\n| kind node | Memory, kubelet and containerd included |")
print("|---|---:|")
for line in open(f"{tmp}/nodes"):
    name, used = line.split()[:2]
    print(f"| `{name}` | {used} |")
PY

if [[ -n "$busy_before$busy_after" ]]; then
  err "not idle: workload pods were Running or Pending, and the numbers include them:"
  sort -u <<<"$busy_before"$'\n'"$busy_after" | sed '/^$/d; s/^/      /' >&2
  exit 1
fi
