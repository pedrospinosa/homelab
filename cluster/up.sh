#!/usr/bin/env bash
#
# up.sh — the profile's registry wiring and kind cluster. Unprivileged.
#
#   HL_PROFILE=test cluster/up.sh        (normally through `./hl -p test up`)
#
# Needs Docker, this user in the `docker` group and the inotify limits raised:
# scripts/05-k8s-host.sh in t2-mac-ubuntu-server, the one host step that needs
# root. Refuses to run until that is done.
#
# Safe to re-run after an interruption (C11): every step checks for its
# result first. Components are not installed here; `hl up` does that next.
#
# Never changes kubectl's current context (D10): kind writes only to a
# temporary kubeconfig, and hl_merge_kubeconfig copies the new cluster's
# entries into the real one without touching its current context.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_profile

[[ $EUID -eq 0 ]] && die "Run as a normal user; nothing here needs root."

# --- preflight: the privileged host step has to have happened -----------------

command -v docker >/dev/null || die "docker not installed: run scripts/05-k8s-host.sh in t2-mac-ubuntu-server first."
if ! docker info >/dev/null 2>&1; then
  if id -nG | grep -qw docker; then
    die "docker daemon not reachable. Is it running? (systemctl status docker)"
  fi
  die "this user is not in the docker group yet: run scripts/05-k8s-host.sh, then log in again."
fi

# kind's floor is 524288 / 512; scripts/05-k8s-host.sh sets more. Below the
# floor, pods on a multi-node cluster fail with "too many open files".
# https://kind.sigs.k8s.io/docs/user/known-issues/#pod-errors-due-to-too-many-open-files
watches="$(sysctl -n fs.inotify.max_user_watches)"
instances="$(sysctl -n fs.inotify.max_user_instances)"
if (( watches < 524288 || instances < 512 )); then
  die "inotify limits too low (max_user_watches=$watches max_user_instances=$instances): run scripts/05-k8s-host.sh."
fi

hl_require docker curl jq envsubst git python3-yaml
hl_tool kind
hl_tool kubectl

# --- local registry -----------------------------------------------------------
#
# A sibling container, not a cluster workload: it outlives every cluster, so
# images survive `hl down && hl up`, and all profiles share it (spec R4).
# Published on all interfaces so the laptop can push to <host>:5001;
# unauthenticated by design, since no dagship compiler emits imagePullSecrets.
# https://kind.sigs.k8s.io/docs/user/local-registry/

if [[ "$(docker inspect -f '{{.State.Running}}' "$REGISTRY_NAME" 2>/dev/null || true)" != "true" ]]; then
  if docker inspect "$REGISTRY_NAME" >/dev/null 2>&1; then
    info "starting the stopped registry $REGISTRY_NAME"
    docker start "$REGISTRY_NAME" >/dev/null
  else
    info "creating registry $REGISTRY_NAME on 0.0.0.0:$REGISTRY_PORT"
    docker volume create "$REGISTRY_VOLUME" >/dev/null
    # Deletes enabled (P2-3, for `hl registry-gc`). registry:3 enables them
    # in its default config already; set here so it does not depend on that.
    docker run -d --restart=always --name "$REGISTRY_NAME" --network bridge \
      -e REGISTRY_STORAGE_DELETE_ENABLED=true \
      -p "0.0.0.0:${REGISTRY_PORT}:5000" \
      -v "${REGISTRY_VOLUME}:/var/lib/registry" \
      "$REGISTRY_IMAGE" >/dev/null
  fi
fi
ok "registry $REGISTRY_NAME (localhost:$REGISTRY_PORT)"

# --- cluster ------------------------------------------------------------------

tmpkube="$(mktemp)"
trap 'rm -f "$tmpkube"' EXIT
created=0
if hl_cluster_exists; then
  ok "kind cluster '$CLUSTER_NAME' exists"
else
  created=1
  hl_kind_network
  info "creating kind cluster '$CLUSTER_NAME' from cluster/kind.yaml.tmpl"
  config="$(mktemp)"
  "$HL_ROOT/cluster/render-kind.sh" > "$config"
  kind create cluster --name "$CLUSTER_NAME" --config "$config" --kubeconfig "$tmpkube" --wait 180s
  rm -f "$config"
fi

# The context must be in the real kubeconfig for `kc` to work. Merged only
# when missing, so a re-run leaves the kubeconfig untouched; a run interrupted
# between create and merge lands here on the next try.
if ! kubectl config get-contexts -o name 2>/dev/null | grep -qx "$KCTX"; then
  kind export kubeconfig --name "$CLUSTER_NAME" --kubeconfig "$tmpkube" >/dev/null 2>&1
  hl_merge_kubeconfig "$tmpkube"
fi
ok "context $KCTX (current context unchanged)"

# Nodes stopped by a reboot are not "missing". recover.sh starts them on the
# addresses they were created with, which a plain `docker start` does not
# guarantee (see "node addresses" in lib/common.sh); on a running cluster it
# changes nothing. --cluster-only: wait for the cluster, not its workloads,
# since repairing a component that is down is what the rest of `up` is for.
"$HL_ROOT/cluster/recover.sh" --cluster-only

# Record each node's address, once, while every source agrees on it, so a
# later recover can pin it (hl_record_node_ips).
hl_record_node_ips

# A new cluster's nodes are pinned at once: until a node is pinned, Docker
# restarting it (at boot, by kind's on-failure policy) gives it whatever
# address is free, another cluster's included (2026-11-18: platform-test,
# made that morning, took the live worker's at the next reboot). Pinning
# needs a stopped node, so they are stopped and recover starts them pinned.
# A cluster made before this is pinned the next time recover starts it.
if (( created )); then
  mapfile -t new_nodes < <(hl_nodes)
  info "pinning the new nodes to their recorded addresses"
  docker stop "${new_nodes[@]}" >/dev/null
  "$HL_ROOT/cluster/recover.sh" --cluster-only
fi

# --- registry wiring, on every node of this cluster --------------------------
#
# Any image ref spelled localhost:5001/..., <host>:5001/... or
# <host>.local:5001/... (<host> this box's hostname) resolves to the registry
# container over the `kind` Docker network, so an image pushed from the
# laptop as <host>:5001/foo
# pulls without rewriting the ref. Rewritten each run: cheap, and it is how
# a node added by a rebuild gets it.

host="$(hostname)"
for node in $(kind get nodes --name "$CLUSTER_NAME"); do
  for name in "localhost:${REGISTRY_PORT}" "${host}:${REGISTRY_PORT}" "${host}.local:${REGISTRY_PORT}"; do
    dir="/etc/containerd/certs.d/${name}"
    docker exec "$node" mkdir -p "$dir"
    printf '[host."http://%s:5000"]\n' "$REGISTRY_NAME" | docker exec -i "$node" cp /dev/stdin "$dir/hosts.toml"
  done
done
if [[ "$(docker inspect -f='{{json .NetworkSettings.Networks.kind}}' "$REGISTRY_NAME")" == "null" ]]; then
  docker network connect kind "$REGISTRY_NAME"
fi

# Tells kind-aware tooling where the registry is.
# https://github.com/kubernetes/enhancements/tree/master/keps/sig-cluster-lifecycle/generic/1755-communicating-a-local-registry
hl_apply -f - >/dev/null <<CM
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-registry-hosting
  namespace: kube-public
data:
  localRegistryHosting.v1: |
    host: "localhost:${REGISTRY_PORT}"
    help: "https://kind.sigs.k8s.io/docs/user/local-registry/"
CM
ok "registry wired into every node of $CLUSTER_NAME"
