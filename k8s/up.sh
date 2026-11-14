#!/usr/bin/env bash
#
# up.sh — local registry, kind cluster, KFP 2.16.0 standalone. Unprivileged.
#
# Needs: Docker installed and this user in the `docker` group, inotify limits
# raised — all of which is scripts/05-k8s-host.sh, the one step that needs
# root. Refuses to run until that is done.
#
# Safe to re-run: every step checks for its result first. Re-applying the
# manifests is how an overlay change is rolled out.
#
# See k8s/README.md, docs/10-kind.md, docs/11-kubeflow-pipelines.md.

set -euo pipefail

K8S_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=k8s/versions.env
source "$K8S_DIR/versions.env"

BIN_DIR="$HOME/.local/bin"
READY_TIMEOUT="${KFP_READY_TIMEOUT:-900s}"

err()  { printf '\033[31m!!\033[0m %s\n' "$*" >&2; }
info() { printf '\033[36m::\033[0m %s\n' "$*"; }
ok()   { printf '\033[32mok\033[0m %s\n' "$*"; }

[[ $EUID -eq 0 ]] && { err "Run as a normal user; nothing here needs root."; exit 1; }

# --- preflight: the privileged block has to have happened ---------------------

command -v docker >/dev/null || { err "docker not installed — run scripts/05-k8s-host.sh first."; exit 1; }
if ! docker info >/dev/null 2>&1; then
  if id -nG | grep -qw docker; then
    err "docker daemon not reachable. Is it running? (systemctl status docker)"
  else
    err "this user is not in the docker group yet — run scripts/05-k8s-host.sh, then log in again."
  fi
  exit 1
fi

# kind's floor is 524288 / 512; scripts/05-k8s-host.sh sets more. Below the
# floor, pods on a multi-node cluster fail with "too many open files".
# https://kind.sigs.k8s.io/docs/user/known-issues/#pod-errors-due-to-too-many-open-files
watches="$(sysctl -n fs.inotify.max_user_watches)"
instances="$(sysctl -n fs.inotify.max_user_instances)"
if (( watches < 524288 || instances < 512 )); then
  err "inotify limits too low (max_user_watches=$watches max_user_instances=$instances) — run scripts/05-k8s-host.sh."
  exit 1
fi

# --- tools into ~/.local/bin, pinned and checksummed --------------------------

mkdir -p "$BIN_DIR"
case ":$PATH:" in *":$BIN_DIR:"*) ;; *) export PATH="$BIN_DIR:$PATH" ;; esac

fetch_bin() {  # name url sha256
  local name="$1" url="$2" sum="$3" tmp
  tmp="$(mktemp)"
  curl -fsSLo "$tmp" "$url"
  echo "$sum  $tmp" | sha256sum -c --quiet - || { err "checksum mismatch for $name"; rm -f "$tmp"; exit 1; }
  install -m 755 "$tmp" "$BIN_DIR/$name"
  rm -f "$tmp"
}

if [[ "$(kind version 2>/dev/null | awk '{print $2}')" != "$KIND_VERSION" ]]; then
  info "installing kind $KIND_VERSION into $BIN_DIR"
  fetch_bin kind "https://github.com/kubernetes-sigs/kind/releases/download/${KIND_VERSION}/kind-linux-amd64" "$KIND_SHA256"
fi
ok "kind $(kind version | awk '{print $2}')"

if [[ "$(kubectl version --client -o json 2>/dev/null | sed -n 's/.*"gitVersion": *"\([^"]*\)".*/\1/p')" != "$KUBECTL_VERSION" ]]; then
  info "installing kubectl $KUBECTL_VERSION into $BIN_DIR"
  fetch_bin kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl" "$KUBECTL_SHA256"
fi
ok "kubectl $(kubectl version --client -o json | sed -n 's/.*"gitVersion": *"\([^"]*\)".*/\1/p')"

# --- local registry -----------------------------------------------------------
# A sibling container, not a cluster workload: it outlives the cluster, so
# images survive `down.sh && up.sh`. Data in a named volume for the same
# reason. Published on all interfaces so the laptop can push to homelab:5001;
# unauthenticated by design — no axl compiler emits imagePullSecrets.
# https://kind.sigs.k8s.io/docs/user/local-registry/

if [[ "$(docker inspect -f '{{.State.Running}}' "$REGISTRY_NAME" 2>/dev/null || true)" != "true" ]]; then
  info "starting registry $REGISTRY_NAME on 0.0.0.0:$REGISTRY_PORT"
  docker volume create "$REGISTRY_VOLUME" >/dev/null
  docker run -d --restart=always --name "$REGISTRY_NAME" --network bridge \
    -p "0.0.0.0:${REGISTRY_PORT}:5000" \
    -v "${REGISTRY_VOLUME}:/var/lib/registry" \
    "$REGISTRY_IMAGE" >/dev/null
fi
ok "registry $REGISTRY_NAME (localhost:$REGISTRY_PORT)"

# --- cluster ------------------------------------------------------------------

if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  ok "kind cluster '$CLUSTER_NAME' exists"
else
  info "creating kind cluster '$CLUSTER_NAME' from k8s/kind/cluster.yaml"
  kind create cluster --config "$K8S_DIR/kind/cluster.yaml" --wait 180s
fi
kind export kubeconfig --name "$CLUSTER_NAME" >/dev/null
kubectl config use-context "kind-$CLUSTER_NAME" >/dev/null

# Registry redirects on every node. Any image ref spelled localhost:5001/...,
# homelab:5001/... or homelab.local:5001/... resolves to the registry
# container over the `kind` Docker network — so an image pushed from the
# laptop as homelab:5001/foo pulls without rewriting the ref.
for node in $(kind get nodes --name "$CLUSTER_NAME"); do
  for host in "localhost:${REGISTRY_PORT}" "$(hostname):${REGISTRY_PORT}" "$(hostname).local:${REGISTRY_PORT}"; do
    dir="/etc/containerd/certs.d/${host}"
    docker exec "$node" mkdir -p "$dir"
    printf '[host."http://%s:5000"]\n' "$REGISTRY_NAME" | docker exec -i "$node" cp /dev/stdin "$dir/hosts.toml"
  done
done
if [[ "$(docker inspect -f='{{json .NetworkSettings.Networks.kind}}' "$REGISTRY_NAME")" == "null" ]]; then
  docker network connect kind "$REGISTRY_NAME"
fi
# Tells tooling (e.g. kind-aware tools such as skaffold) where the registry is.
kubectl apply -f - >/dev/null <<CM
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
ok "registry wired into every node"

# --- KFP standalone -----------------------------------------------------------
# Two applies, in this order, because the second contains a CR whose CRD the
# first creates. Remote kustomize refs need git and network; both are here.

info "applying KFP cluster-scoped resources"
kubectl apply -k "$K8S_DIR/manifests/cluster-scoped"
kubectl wait --for=condition=established --timeout=120s crd/applications.app.k8s.io >/dev/null

info "applying KFP platform-agnostic env + overlays"
kubectl apply -k "$K8S_DIR/manifests"

info "waiting up to $READY_TIMEOUT for every deployment in '$KFP_NAMESPACE' (first run pulls ~10 images)"
kubectl -n "$KFP_NAMESPACE" wait deploy --all --for=condition=Available --timeout="$READY_TIMEOUT"
ok "KFP is up"

# --- smoke --------------------------------------------------------------------

curl -fsS --max-time 5 "http://localhost:8080/apis/v2beta1/healthz" >/dev/null \
  && ok "KFP UI server answers on http://$(hostname):8080" \
  || err "KFP UI server not answering on :8080 — check the NodePort service and cluster.yaml mappings"
curl -fsS --max-time 5 "http://localhost:8333/status" >/dev/null \
  && ok "seaweedfs S3 answers on http://$(hostname):8333" \
  || err "seaweedfs not answering on :8333 — check the NetworkPolicy patch and the NodePort service"

cat <<MSG

  kubeconfig context : kind-$CLUSTER_NAME
  KFP UI / axl       : http://$(hostname):8080     (axl submit --endpoint http://$(hostname):8080 ...)
  S3 (seaweedfs)     : http://$(hostname):8333     bucket mlpipeline, creds in secret axl-object-store
  registry           : from this box, docker push localhost:$REGISTRY_PORT/<image>
                       by hostname ($(hostname):$REGISTRY_PORT) only from a daemon with
                       "insecure-registries": ["$(hostname):$REGISTRY_PORT"] — it is plain HTTP,
                       and Docker exempts only 127.0.0.0/8. Nodes pull either name.
  disk               : docker system df; du -sh /var/lib/docker
MSG
