#!/usr/bin/env bash
#
# idle-resources.sh — what the stack uses when nothing runs (spec P3-5): CPU
# and memory per namespace, and the kind nodes' totals. Read-only; prints a
# Markdown table for the README.
#
#   HL_PROFILE=homelab tests/idle-resources.sh [SECONDS]
#
# There is no metrics-server on these clusters, so it asks containerd on each
# node (`crictl stats`) for its running containers: CPU is the growth of each
# container's cumulative CPU time over SECONDS (default 60), memory is the
# working set at the end, as the kubelet would report it. Node totals come
# from `docker stats`, so they include the kubelet, containerd and kube-proxy,
# which no namespace shows. Run it when no pipeline or job is running; it
# warns if a pod in the KFP namespace is not Running, since a workflow's pods
# would count.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_profile
hl_require docker python3
hl_cluster_exists || die "No cluster '$CLUSTER_NAME'."
seconds="${1:-60}"

busy="$(kc -n "$KFP_NAMESPACE" get pods --no-headers 2>/dev/null | awk '$3 != "Running" && $3 != "Completed"' || true)"
[[ -z "$busy" ]] || err "pods in $KFP_NAMESPACE are not idle; the numbers include them:"$'\n'"$busy"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
sample() {  # sample FILE: every node's running containers' stats, one JSON per line
  local n
  for n in $(hl_nodes); do
    docker exec "$n" crictl stats -o json \
      | python3 -I -c 'import json, sys; [print(json.dumps(s)) for s in json.load(sys.stdin)["stats"]]'
  done > "$1"
}
running() { local n; for n in $(hl_nodes); do docker exec "$n" crictl ps -q; done > "$tmp/running"; }

info "sampling $CLUSTER_NAME's containers for ${seconds}s"
sample "$tmp/a"
sleep "$seconds"
sample "$tmp/b"
running
mapfile -t nodes < <(hl_nodes)
docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}}' "${nodes[@]}" > "$tmp/nodes"

python3 -I - "$tmp" "$seconds" <<'PY'
import json, sys
from collections import defaultdict

tmp, seconds = sys.argv[1], float(sys.argv[2])
running = set(open(f"{tmp}/running").read().split())

def load(name):
    out = {}
    for line in open(f"{tmp}/{name}"):
        s = json.loads(line)
        cid = s["attributes"]["id"]
        if cid in running:
            out[cid] = s
    return out

a, b = load("a"), load("b")
rows = defaultdict(lambda: [0, 0.0, 0.0])  # containers, millicores, MiB
for cid, s in b.items():
    ns = s["attributes"]["labels"]["io.kubernetes.pod.namespace"]
    cpu = 0.0
    if cid in a:
        t0 = int(a[cid]["cpu"]["timestamp"]); t1 = int(s["cpu"]["timestamp"])
        u0 = int(a[cid]["cpu"]["usageCoreNanoSeconds"]["value"]); u1 = int(s["cpu"]["usageCoreNanoSeconds"]["value"])
        if t1 > t0:
            cpu = (u1 - u0) / (t1 - t0) * 1000  # millicores
    mem = int(s["memory"]["workingSetBytes"]["value"]) / 2**20
    r = rows[ns]; r[0] += 1; r[1] += cpu; r[2] += mem

print(f"Idle, {int(seconds)} s of CPU time per container; memory is the working set.\n")
print("| Namespace | Containers | CPU (millicores) | Memory (MiB) |")
print("|---|---:|---:|---:|")
for ns, (n, cpu, mem) in sorted(rows.items(), key=lambda kv: -kv[1][2]):
    print(f"| `{ns}` | {n} | {cpu:.0f} | {mem:.0f} |")
total = [sum(r[i] for r in rows.values()) for i in range(3)]
print(f"| **all pods** | {total[0]} | {total[1]:.0f} | {total[2]:.0f} |")
print("\n| kind node | CPU | Memory |")
print("|---|---:|---:|")
for line in open(f"{tmp}/nodes"):
    name, cpu, used, _, _limit = line.split()
    print(f"| `{name}` | {cpu} | {used} |")
PY
