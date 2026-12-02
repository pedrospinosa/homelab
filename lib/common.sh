# shellcheck shell=bash
#
# lib/common.sh — sourced by every script in this repository. Loads the
# profile, and holds the few helpers the contracts in docs/spec.md section 5
# depend on, so each script states them once:
#
#   hl_load_profile   versions.env, then profiles/common.env, then the profile
#   kc                kubectl, always with --context (D10: never the current one)
#   hl_tool           a pinned, checksummed binary in ~/.local/bin (D12, C2)
#   hl_apply          server-side apply under one field manager
#   hl_check          one `ok` or `FAIL` line per verify assertion
#
# It does nothing when sourced except define these and HL_ROOT.

HL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Used by the scripts that source this file, which shellcheck cannot see.
# shellcheck disable=SC2034
HL_FIELD_MANAGER="hl"
# shellcheck disable=SC2034
HL_SMOKE_LABEL="homelab.dagship.io/smoke"

err()  { printf '\033[31m!!\033[0m %s\n' "$*" >&2; }
info() { printf '\033[36m::\033[0m %s\n' "$*"; }
ok()   { printf '\033[32mok\033[0m %s\n' "$*"; }
die()  { err "$*"; exit 1; }

# --- profile -----------------------------------------------------------------
#
# There is no default profile. A verb that destroys things must never pick a
# cluster by itself, and the cheapest way to guarantee that is for no verb to.

hl_profiles() { local f; for f in "$HL_ROOT"/profiles/*.env; do f="${f##*/}"; [[ "$f" == common.env ]] || printf '%s ' "${f%.env}"; done; }

hl_load_profile() {
  local p="${HL_PROFILE:-}"
  [[ -n "$p" ]] || die "No profile. Pass -p <profile> to ./hl, or set HL_PROFILE. Profiles: $(hl_profiles)"
  [[ "$p" != common && -f "$HL_ROOT/profiles/$p.env" ]] \
    || die "Unknown profile '$p'. Profiles: $(hl_profiles)"
  set -a
  # shellcheck source=versions.env
  source "$HL_ROOT/versions.env"
  # shellcheck source=profiles/common.env
  source "$HL_ROOT/profiles/common.env"
  # shellcheck source=/dev/null
  source "$HL_ROOT/profiles/$p.env"
  # TOOLS=platform: the kind, node image and kubectl the Kubeflow distribution
  # is tested on (versions.env), in place of the standalone profiles' ones.
  if [[ "${TOOLS:-}" == platform ]]; then
    KIND_VERSION="$PLATFORM_KIND_VERSION" KIND_SHA256="$PLATFORM_KIND_SHA256"
    KIND_NODE_IMAGE="$PLATFORM_KIND_NODE_IMAGE"
    KUBECTL_VERSION="$PLATFORM_KUBECTL_VERSION" KUBECTL_SHA256="$PLATFORM_KUBECTL_SHA256"
  elif [[ -n "${TOOLS:-}" ]]; then
    set +a; die "Profile '$p': unknown TOOLS='$TOOLS' (empty, or platform)."
  fi
  set +a
  HL_PROFILE="$p"
  KCTX="kind-$CLUSTER_NAME"
  export HL_PROFILE KCTX
  case ":$PATH:" in *":$HL_BIN_DIR:"*) ;; *) export PATH="$HL_BIN_DIR:$PATH" ;; esac
}

# The cluster name a profile file sets, read without sourcing it, so a
# script can look at every profile without one leaking into its own settings.
hl_profile_cluster() { sed -n 's/^CLUSTER_NAME="\(.*\)"$/\1/p' "$HL_ROOT/profiles/$1.env"; }

# Pins and shared settings only, for scripts that never touch a cluster
# (render.sh, image builds, lint): they need no profile, so they take none.
hl_load_versions() {
  set -a
  # shellcheck source=versions.env
  source "$HL_ROOT/versions.env"
  # shellcheck source=profiles/common.env
  source "$HL_ROOT/profiles/common.env"
  set +a
  case ":$PATH:" in *":$HL_BIN_DIR:"*) ;; *) export PATH="$HL_BIN_DIR:$PATH" ;; esac
}

# Components of the loaded profile, in components/ORDER's order (C6).
hl_components() {
  local c
  while read -r c; do
    [[ -z "$c" || "$c" == \#* ]] && continue
    [[ " $COMPONENTS " == *" $c "* ]] && printf '%s\n' "$c"
  done < "$HL_ROOT/components/ORDER"
}

# Does the loaded profile install this component?
hl_installs() { [[ " $COMPONENTS " == *" $1 "* ]]; }

# A component's committed manifests that the loaded profile applies, in order:
# every manifests/*.yaml, except that one named *.kfp.yaml is only for a
# profile that installs kfp (it names KFP_NAMESPACE or its ServiceAccounts).
# `hl diff` and install.sh both go by this list.
hl_manifests() {
  local f
  for f in "$HL_ROOT/components/$1"/manifests/*.yaml; do
    [[ "$f" == *.kfp.yaml ]] && ! hl_installs kfp && continue
    printf '%s\n' "$f"
  done
}

# --- kubectl -----------------------------------------------------------------

# kind and kubectl are the profile's versions (TOOLS, above), installed side by
# side as kind-<version> and kubectl-<version>, so every call in these
# scripts goes through these two functions and never through whatever `kind`
# or `kubectl` is first on PATH. They never fetch: recover runs at boot, when
# the network may be down, and a download there would hang or fail where the
# journal does not show it. A missing binary is an error that names the fix;
# `up`, `down`, `render` and `registry-gc` fetch with hl_tool, and hl_need
# checks up front (it can adopt a matching plain binary, offline).
hl_tool_bin() { case "$1" in kind) printf '%s\n' "$HL_BIN_DIR/kind-$KIND_VERSION" ;; kubectl) printf '%s\n' "$HL_BIN_DIR/kubectl-$KUBECTL_VERSION" ;; esac; }
kind() {
  local b; b="$(hl_tool_bin kind)"
  [[ -x "$b" ]] || { err "kind $KIND_VERSION is not installed: run ./hl -p ${HL_PROFILE:-<profile>} up"; return 127; }
  "$b" "$@"
}
kubectl() {
  local b; b="$(hl_tool_bin kubectl)"
  [[ -x "$b" ]] || { err "kubectl $KUBECTL_VERSION is not installed: run ./hl -p ${HL_PROFILE:-<profile>} up"; return 127; }
  "$b" "$@"
}
# hl_need kind kubectl: each is installed, or is adopted from a plain binary
# in HL_BIN_DIR whose checksum is the pin, without the network; otherwise die
# in the calling shell, so no check downstream mistakes it for "no cluster".
hl_need() {
  local t
  for t in "$@"; do
    [[ -x "$(hl_tool_bin "$t")" ]] || hl_tool_adopt "$t" \
      || die "$(basename "$(hl_tool_bin "$t")") is not installed: run ./hl -p ${HL_PROFILE:-<profile>} up"
  done
}

# Every kubectl call names its cluster. With two clusters on one box, a
# script that trusts the current context eventually acts on the wrong one.
kc() { kubectl --context "$KCTX" "$@"; }

hl_cluster_exists() { hl_need kind; kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

# The kubeconfig kubectl reads by default: the first entry of KUBECONFIG, or
# ~/.kube/config.
hl_kubeconfig() { local k="${KUBECONFIG:-$HOME/.kube/config}"; printf '%s\n' "${k%%:*}"; }

# Merge a kubeconfig kind wrote (`kind ... --kubeconfig <tmp>`) into the real
# one, leaving the current context exactly as it was (D10).
#
# kind never writes the real kubeconfig: create and export both switch its
# current context, and doing that and switching back is not safe, since an
# interruption in between (the normal case here, C11) would leave it switched.
# Entries from <tmp> win over same-named old ones, so a recreated cluster's
# new certificates replace the stale ones. The result is written beside the
# real file and moved over it, so a reader never sees half a file.
hl_merge_kubeconfig() {
  local tmp="$1" real cur merged
  real="$(hl_kubeconfig)"
  mkdir -p "$(dirname "$real")"
  [[ -f "$real" ]] || install -m 600 /dev/null "$real"
  cur="$(KUBECONFIG="$real" kubectl config current-context 2>/dev/null || true)"
  merged="$(mktemp "$real.hl.XXXXXX")"
  KUBECONFIG="$tmp:$real" kubectl config view --flatten --raw > "$merged"
  if [[ -n "$cur" ]]; then
    KUBECONFIG="$merged" kubectl config use-context "$cur" >/dev/null
  else
    KUBECONFIG="$merged" kubectl config unset current-context >/dev/null
  fi
  chmod 600 "$merged"
  mv "$merged" "$real"
}

# --- node addresses (P2) -----------------------------------------------------
#
# A kind node should come back on the address it was created with. After a
# reboot Docker may hand it another: the registry (restart=always) rejoins
# the `kind` network first and takes the lowest free address, and nodes
# start in whatever order something starts them. kind's entrypoint repairs a
# moved node's own certificate and kubelet flags, but the cluster still
# broke when it happened on the test cluster on 2026-11-14: two nodes
# swapped addresses, both reported the same InternalIP, JobSet crash-looped
# and KFP stopped answering.
#
# So each node's address is recorded inside the node, once, and recover.sh
# pins it with a static IP before the node starts, so it never moves.
# Docker reads the file from a stopped container too.

HL_NODE_IP_FILE="/kind/homelab-node-ip"

# The Docker network every kind cluster shares, made before kind makes it.
# kind creates `kind` with an IPv6 subnet it derives from the name and
# whatever IPv4 subnet Docker picks. Some Docker releases (the hosted runner's
# on 2026-11-25; not 29.8, which this was written on) give a static address
# only on a network whose IPv4 subnet was declared when it was created
# ("user specified IP address is supported only when connecting to networks
# with user configured subnets"), and pinning a node is a static address: on
# such a Docker the first `up` of a machine died right after creating its
# cluster (the hosted runner, 2026-11-25). So the network is made here the
# way kind makes it (cluster/provider/docker/network.go: bridge, masquerade,
# the default bridge's MTU, kind's IPv6 subnet for this name, and IPv4 alone
# where the host has no IPv6), with the IPv4 subnet Docker would have picked
# declared. kind uses a network of that name as it finds it. One that already
# exists is left alone: recover.sh says so if it cannot pin on it.
hl_kind_network() {
  docker network inspect kind >/dev/null 2>&1 && return 0
  local probe="hl-subnet-probe-$$" subnet mtu
  docker network create "$probe" >/dev/null || die "could not ask Docker for a free subnet (docker network create)"
  subnet="$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{"\n"}}{{end}}' "$probe" | grep -v : | head -n 1)"
  docker network rm "$probe" >/dev/null
  [[ -n "$subnet" ]] || die "Docker gave the probe network no IPv4 subnet"
  mtu="$(docker network inspect bridge -f '{{index .Options "com.docker.network.driver.mtu"}}' 2>/dev/null || true)"
  local opts=(-d bridge -o com.docker.network.bridge.enable_ip_masquerade=true -o "com.docker.network.driver.mtu=${mtu:-1500}" --subnet "$subnet")
  docker network create "${opts[@]}" --ipv6 --subnet fc00:f853:ccd:e793::/64 kind >/dev/null 2>&1 \
    || docker network create "${opts[@]}" kind >/dev/null \
    || die "could not create the Docker network 'kind' on $subnet"
  ok "Docker network 'kind' created on $subnet (declared, so a node's address can be pinned)"
}

# Nodes of the profile's cluster, control plane first.
hl_nodes() {
  docker ps -a --filter "label=io.x-k8s.kind.cluster=$CLUSTER_NAME" --format '{{.Names}}' \
    | sort | awk '/control-plane/ { print; next } { rest[n++] = $0 } END { for (i = 0; i < n; i++) print rest[i] }'
}

hl_node_current_ip() { docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' "$1" 2>/dev/null; }
hl_node_recorded_ip() { docker cp "$1:$HL_NODE_IP_FILE" - 2>/dev/null | tar -xO 2>/dev/null || true; }

# Record each running node's address, once, and only when the container's
# address, the kubelet's node-ip and, on a control plane, the API server's
# advertise address agree. That is the address the cluster is configured
# for now; kind rewrites the other two after a move, so it is not proof of
# the creation address, only of a consistent one.
hl_record_node_ips() {
  local node cur flags adv
  while read -r node; do
    [[ -n "$(hl_node_recorded_ip "$node")" ]] && continue
    [[ "$(docker inspect -f '{{.State.Running}}' "$node")" == true ]] || continue
    cur="$(hl_node_current_ip "$node")"
    flags="$(docker exec "$node" sh -c 'grep -o "node-ip=[0-9.]*" /var/lib/kubelet/kubeadm-flags.env' | cut -d= -f2)"
    adv="$cur"
    if [[ "$node" == *control-plane* ]]; then
      adv="$(docker exec "$node" sh -c 'grep -o -- "--advertise-address=[0-9.]*" /etc/kubernetes/manifests/kube-apiserver.yaml' | cut -d= -f2)"
    fi
    if [[ -n "$cur" && "$cur" == "$flags" && "$cur" == "$adv" ]]; then
      printf '%s\n' "$cur" | docker exec -i "$node" sh -c "cat > $HL_NODE_IP_FILE"
      ok "recorded $node's address $cur"
    else
      err "$node: address $cur, kubelet node-ip $flags, advertised $adv: they disagree, so nothing is recorded. Recreate this cluster."
    fi
  done < <(hl_nodes)
}

# Server-side apply under one field manager, so `hl diff` predicts what
# `hl up` would apply; the replicas `up` restores are reported separately
# (hl_replicas_drift). HL_FORCE_CONFLICTS=1 takes over fields another
# manager owns: needed once, to adopt objects created by client-side apply.
hl_apply() {
  local force=()
  [[ "${HL_FORCE_CONFLICTS:-0}" == 1 ]] && force=(--force-conflicts)
  kc apply --server-side --field-manager="$HL_FIELD_MANAGER" "${force[@]}" "$@"
}

# hl_crds_established KUBECTL-GET-ARGS...: wait up to two minutes until every
# CRD named (crd/NAME..., or -f FILE) is Established. In place of
# `kubectl wait --for=condition=established`, which kubectl 1.36 can fail at
# once on a CRD created a moment ago ("accessor error: <nil>"), before its
# status has any conditions: seen in T2, it stopped Argo CD's install.
hl_crds_established() {
  local names n i left
  names="$(kc get "$@" -o name)" || return 1
  for (( i = 0; i < 60; i++ )); do
    left=0
    while read -r n; do
      [[ "$(kc get "$n" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null || true)" == True ]] || left=1
    done <<<"$names"
    (( left )) || return 0
    sleep 2
  done
  return 1
}

# Put every Deployment and StatefulSet in the given manifests back to the
# replicas its manifest declares, or to 1 (Kubernetes' default) when it
# declares none.
#
# Server-side apply cannot do this alone. Most upstream Deployments leave
# replicas out, so apply never owns the field and a `kubectl scale` to 0
# survives every `up`. Where a manifest does set it, `kubectl scale` takes
# the field over and the next apply conflicts. Scaling to the declared value
# first fixes both: afterwards apply and the live object agree, so there is
# nothing to conflict over. Found by tests/negative.sh (T5). Run before apply.
# "<kind> <namespace> <name> <replicas>" for each Deployment and StatefulSet
# in the given manifests: the replicas it declares, or 1, Kubernetes'
# default, when it declares none. (Argo CD's controller is a StatefulSet.)
hl_manifest_replicas() {
  python3 -I -c '
import sys, yaml
KIND = {"Deployment": "deploy", "StatefulSet": "statefulset"}
for f in sys.argv[1:]:
    for d in yaml.safe_load_all(open(f)):
        if isinstance(d, dict) and d.get("kind") in KIND:
            m = d["metadata"]
            print(KIND[d["kind"]], m.get("namespace", ""), m["name"], d["spec"].get("replicas", 1))
' "$@"
}

hl_restore_replicas() {
  local kind ns name want have
  hl_manifest_replicas "$@" | while read -r kind ns name want; do
    have="$(kc -n "$ns" get "$kind" "$name" -o jsonpath='{.spec.replicas}' 2>/dev/null)" || continue
    [[ -z "$have" || "$have" == "$want" ]] && continue
    info "restoring $ns/$name to $want replicas (found $have)"
    kc -n "$ns" scale "$kind" "$name" --replicas="$want" >/dev/null
  done
}

# For `hl diff`: print each Deployment whose live replicas differ from what
# hl_restore_replicas would set, and fail if there is one. A field apply does
# not own is invisible to `kubectl diff`, so this is how diff sees it.
hl_replicas_drift() {
  local kind ns name want have drift=0
  while read -r kind ns name want; do
    have="$(kc -n "$ns" get "$kind" "$name" -o jsonpath='{.spec.replicas}' 2>/dev/null)" || continue
    if [[ -n "$have" && "$have" != "$want" ]]; then
      printf '      %s/%s: %s replicas, %s wanted\n' "$ns" "$name" "$have" "$want"
      drift=1
    fi
  done < <(hl_manifest_replicas "$@")
  return "$drift"
}

# --- prerequisites -----------------------------------------------------------
#
# What the host must already have. D12 fetches the cluster tools, but these
# come from the distribution, and finding one missing halfway through `up`
# is the expensive way. `python3-yaml` means python3 that can import yaml.

hl_require() {
  local t missing=()
  for t in "$@"; do
    case "$t" in
      python3-yaml) python3 -I -c 'import yaml' >/dev/null 2>&1 || missing+=("python3 with PyYAML (apt: python3-yaml)") ;;
      envsubst)     command -v envsubst >/dev/null || missing+=("envsubst (apt: gettext-base)") ;;
      uv)           command -v uv >/dev/null || missing+=("uv (https://docs.astral.sh/uv/)") ;;
      *)            command -v "$t" >/dev/null || missing+=("$t") ;;
    esac
  done
  (( ${#missing[@]} == 0 )) || die "Missing on this host: ${missing[*]}. See README, 'From a clean clone'."
}

# --- tools (D12, C2) ---------------------------------------------------------
#
# A tool is left alone only when its checksum matches the pin: the binary's
# own for kind and kubectl (each under its version: kind-<version>), a stamp of
# the verified archive for the others.
# So a re-run neither downloads again nor executes anything to ask its
# version, and a mismatch is never installed.

# The pinned checksum of kind or kubectl for the loaded profile.
hl_tool_sha() { case "$1" in kind) printf '%s\n' "$KIND_SHA256" ;; kubectl) printf '%s\n' "$KUBECTL_SHA256" ;; esac; }

# hl_tool_adopt kind|kubectl: install the versioned binary from the plain one
# already in HL_BIN_DIR (the name before versions were kept apart) when its
# checksum is the pin. No network; 1 when there is nothing to adopt.
hl_tool_adopt() {
  local name="$1" bin plain sha
  bin="$(hl_tool_bin "$name")" plain="$HL_BIN_DIR/$name" sha="$(hl_tool_sha "$name")"
  [[ -n "$bin" && -x "$plain" && "$(sha256sum < "$plain" | cut -d' ' -f1)" == "$sha" ]] || return 1
  install -m 755 "$plain" "$bin.tmp.$$" && mv -f "$bin.tmp.$$" "$bin"
}

hl_tool() {
  local name="$1" url sha member="" bin stamp tmp
  bin="$HL_BIN_DIR/$name"
  # kind and kubectl differ per profile (TOOLS), so they live under their
  # version; the kind() and kubectl() functions above call them by it.
  case "$name" in kind) bin+="-$KIND_VERSION" ;; kubectl) bin+="-$KUBECTL_VERSION" ;; esac
  stamp="$HL_BIN_DIR/.hl-$name.sha256"
  case "$name" in
    kind)        url="https://github.com/kubernetes-sigs/kind/releases/download/${KIND_VERSION}/kind-linux-amd64"
                 sha="$KIND_SHA256" ;;
    kubectl)     url="https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl"
                 sha="$KUBECTL_SHA256" ;;
    kustomize)   url="https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2F${KUSTOMIZE_VERSION}/kustomize_${KUSTOMIZE_VERSION}_linux_amd64.tar.gz"
                 sha="$KUSTOMIZE_SHA256"; member="kustomize" ;;
    helm)        url="https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz"
                 sha="$HELM_SHA256"; member="linux-amd64/helm" ;;
    kubeconform) url="https://github.com/yannh/kubeconform/releases/download/${KUBECONFORM_VERSION}/kubeconform-linux-amd64.tar.gz"
                 sha="$KUBECONFORM_SHA256"; member="kubeconform" ;;
    shellcheck)  url="https://github.com/koalaman/shellcheck/releases/download/${SHELLCHECK_VERSION}/shellcheck-${SHELLCHECK_VERSION}.linux.x86_64.tar.xz"
                 sha="$SHELLCHECK_SHA256"; member="shellcheck-${SHELLCHECK_VERSION}/shellcheck" ;;
    *) die "hl_tool: no pin for '$name'" ;;
  esac
  if [[ -x "$bin" ]]; then
    if [[ -z "$member" && "$(sha256sum < "$bin" | cut -d' ' -f1)" == "$sha" ]]; then return 0; fi
    if [[ -n "$member" && "$(cat "$stamp" 2>/dev/null)" == "$sha" ]]; then return 0; fi
  fi
  if [[ "$name" == kind || "$name" == kubectl ]] && hl_tool_adopt "$name"; then
    ok "$name: adopted the matching $HL_BIN_DIR/$name"
    return 0
  fi
  info "fetching $name into $HL_BIN_DIR"
  mkdir -p "$HL_BIN_DIR"
  tmp="$(mktemp -d)"
  if ! curl -fsSL --retry 3 -o "$tmp/download" "$url"; then
    rm -rf "$tmp"; die "download failed: $url"
  fi
  if ! echo "$sha  $tmp/download" | sha256sum -c --quiet - >/dev/null 2>&1; then
    rm -rf "$tmp"; die "checksum mismatch for $name ($url); nothing installed"
  fi
  if [[ -n "$member" ]]; then
    tar -xf "$tmp/download" -C "$tmp" "$member"
    # Written beside and renamed: a run cut off mid-install (C11) never
    # leaves a truncated binary under the real name.
    install -m 755 "$tmp/$member" "$bin.tmp.$$" && mv -f "$bin.tmp.$$" "$bin"
    printf '%s\n' "$sha" > "$stamp"
  else
    install -m 755 "$tmp/download" "$bin.tmp.$$" && mv -f "$bin.tmp.$$" "$bin"
  fi
  rm -rf "$tmp"
  ok "$name installed"
}

# hl_fetch URL SHA256 OUT: put the file at URL in OUT, refusing it unless its
# SHA-256 is SHA256 (C2). Kept in a cache by checksum, so an image rebuild does
# not download half a gigabyte again; a cached file is checked again on every
# use. OUT is a hard link into the cache when the two share a file system;
# cached files are read-only, so a write through the link fails instead of
# changing the cache. An interrupted download is resumed by the next call
# (C11), and a part that does not check out is discarded.
HL_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/homelab"
hl_fetch() {
  local url="$1" sha="$2" out="$3" cached part
  cached="$HL_CACHE_DIR/downloads/$sha"
  part="$cached.part"
  mkdir -p "$HL_CACHE_DIR/downloads"
  if ! { [[ -f "$cached" ]] && echo "$sha  $cached" | sha256sum -c --quiet - >/dev/null 2>&1; }; then
    rm -f "$cached"
    if ! curl -fsSL --retry 3 -C - -o "$part" "$url"; then
      # A part the server cannot resume from is useless; the next call starts over.
      rm -f "$part"; die "download failed: $url"
    fi
    if ! echo "$sha  $part" | sha256sum -c --quiet - >/dev/null 2>&1; then
      rm -f "$part"; die "checksum mismatch for $url; refused"
    fi
    chmod 444 "$part"
    mv "$part" "$cached"
  fi
  ln -f "$cached" "$out" 2>/dev/null || cp "$cached" "$out"
}

# --- rendered files ----------------------------------------------------------

# The first line of every rendered file (component contract: render.sh).
hl_rendered_header() { printf '# Rendered by %s from %s. Do not edit.\n' "$1" "$2"; }

# --- verify ------------------------------------------------------------------
#
# verify.sh prints one line per assertion and exits 1 if any failed. Each
# assertion is a command: ok when it succeeds, FAIL when it does not.

#
# hl_check always returns 0, so a script under `set -e` reports every
# assertion instead of stopping at the first FAIL. HL_LAST_OK says how the
# last one went, for a caller that wants to print details after a FAIL.

HL_FAILED=0
# shellcheck disable=SC2034   # read by the caller after hl_check
HL_LAST_OK=1
hl_check() {
  local what="$1" out; shift
  # In this shell, not a subshell: a check may set variables later ones read.
  out="$(mktemp)"
  if "$@" >"$out" 2>&1; then
    printf 'ok    %s\n' "$what"
    HL_LAST_OK=1
  else
    printf 'FAIL  %s\n' "$what"
    # HL_VERBOSE=1: what the failed check itself said (it can quote what the
    # cluster answered, so it is off unless asked for).
    if [[ "${HL_VERBOSE:-0}" == 1 ]]; then head -n 20 "$out" | cut -c1-300 | sed 's/^/      /' >&2; fi
    HL_FAILED=1
    # shellcheck disable=SC2034
    HL_LAST_OK=0
  fi
  rm -f "$out"
}
hl_verify_done() { return "$HL_FAILED"; }

# For C7: an assertion that something is refused.
hl_refused() { ! "$@"; }

# `kubectl auth can-i` as a service account; succeeds on "yes".
hl_can() { local sa="$1"; shift; [[ "$(kc auth can-i "$@" --as="$sa" 2>/dev/null)" == yes ]]; }
# The refusal itself: `no`, not a failed request. `hl_refused hl_can` would
# also pass on an API error.
hl_cannot() { local sa="$1"; shift; [[ "$(kc auth can-i "$@" --as="$sa" 2>/dev/null)" == no ]]; }

# --- the Kubeflow distribution (P4) --------------------------------------------
#
# hl_kubeflow_dist: print a checkout of kubeflow/manifests at
# KUBEFLOW_DIST_VERSION, cloned once into the cache and refused unless HEAD is
# KUBEFLOW_DIST_COMMIT. Render scripts build its kustomizations from there.
hl_kubeflow_dist() {
  local d="$HL_CACHE_DIR/kubeflow-manifests-$KUBEFLOW_DIST_VERSION" head
  if [[ ! -d "$d/.git" ]]; then
    mkdir -p "$HL_CACHE_DIR"
    rm -rf "$d.tmp.$$"
    git -c advice.detachedHead=false clone -q --depth 1 --branch "$KUBEFLOW_DIST_VERSION" https://github.com/kubeflow/manifests.git "$d.tmp.$$" >&2 \
      || { rm -rf "$d.tmp.$$"; die "could not clone kubeflow/manifests at $KUBEFLOW_DIST_VERSION"; }
    mv "$d.tmp.$$" "$d"
  fi
  head="$(git -C "$d" rev-parse HEAD)"
  [[ "$head" == "$KUBEFLOW_DIST_COMMIT" ]] \
    || die "kubeflow/manifests at $KUBEFLOW_DIST_VERSION is $head, not KUBEFLOW_DIST_COMMIT ($KUBEFLOW_DIST_COMMIT): the tag moved, or the cache is stale ($d)"
  [[ -z "$(git -C "$d" status --porcelain)" ]] \
    || die "the kubeflow/manifests checkout at $d has local changes; delete it and render again"
  printf '%s\n' "$d"
}

# --- GitOps (P4-12 to P4-15, C13) ------------------------------------------------
#
# On a profile with GITOPS=1, Argo CD applies each component (but itself):
# its install.sh creates the component's Secrets, then hl_app_install
# applies a generated Application and, on an auto-sync profile, waits until
# Argo CD has synced this commit and finds it healthy. The Applications are
# generated here, from components/ORDER and the profile, never committed, so
# the install order still has one source (C6). A component whose Secrets live
# in its own namespace applies that namespace's file itself first
# (hl_apply -f manifests/01-namespace.yaml): Argo CD would create it only
# later, and owning it alongside Argo CD is harmless (same fields).

hl_gitops() { [[ "${GITOPS:-0}" == 1 ]]; }

# The git branch Argo CD follows: the profile's GITOPS_REVISION, or, when that
# is empty, the branch this checkout is on (platform-test follows the branch
# under test, P4-15). HL_GITOPS_REVISION overrides both.
hl_gitops_revision() {
  local r="${HL_GITOPS_REVISION:-${GITOPS_REVISION:-}}"
  if [[ -z "$r" ]]; then
    r="$(git -C "$HL_ROOT" symbolic-ref --quiet --short HEAD)" \
      || die "gitops: this checkout is on no branch; Argo CD follows a branch"
  fi
  printf '%s\n' "$r"
}

# GITOPS_REPO_URL in the HTTPS form this box reads with its own git login.
hl_gitops_https() { local u="${GITOPS_REPO_URL#git@github.com:}"; printf 'https://github.com/%s\n' "${u#https://github.com/}"; }

# hl_gitops_remote BRANCH: the commit BRANCH is at on GitHub, in the
# repository Argo CD reads (GITOPS_REPO_URL, not `origin`, which may be a
# fork); empty when there is no such branch. Returns 2 when GitHub cannot be
# asked. Never prompts for a password, never waits more than 30 s.
hl_gitops_remote() {
  local out
  out="$(GIT_TERMINAL_PROMPT=0 timeout 30 git -C "$HL_ROOT" ls-remote "$(hl_gitops_https)" "refs/heads/$1" 2>/dev/null)" || return 2
  printf '%s\n' "${out%%$'\t'*}"
}

# The commit Argo CD will apply, which must be this checkout's: Argo CD reads
# GitHub, not this disk, so an unpushed or diverged branch would apply
# something other than what was tested here.
hl_gitops_commit() {
  local rev="$1" local_c remote_c rc=0
  local_c="$(git -C "$HL_ROOT" rev-parse HEAD)"
  remote_c="$(hl_gitops_remote "$rev")" || rc=$?
  (( rc == 0 )) || die "gitops: cannot ask GitHub where $rev is ($(hl_gitops_https)); check the network and this box's git login"
  [[ -n "$remote_c" ]] || die "gitops: branch $rev is not on GitHub; push it, Argo CD reads from there"
  [[ "$remote_c" == "$local_c" ]] \
    || die "gitops: $rev is ${remote_c:0:12} on GitHub, this checkout is ${local_c:0:12}; push (or pull) first"
  [[ -z "$(git -C "$HL_ROOT" status --porcelain -- components/)" ]] \
    || die "gitops: uncommitted changes under components/; Argo CD would not see them"
  printf '%s\n' "$remote_c"
}

# The Application for component C at branch REV.
hl_app_yaml() {
  local c="$1" rev="$2" wave
  wave="$(grep -v -E '^\s*(#|$)' "$HL_ROOT/components/ORDER" | grep -n -x "$c" | cut -d: -f1)"
  [[ -n "$wave" ]] || die "gitops: $c is not in components/ORDER"
  cat <<APP
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: $c
  namespace: argocd
  labels:
    app.kubernetes.io/part-of: homelab
  annotations:
    # Its place in components/ORDER. Argo CD reads waves only on resources
    # inside an Application, so this orders nothing by itself today: on an
    # auto-sync profile hl up installs in ORDER and waits for each; on a
    # manual one the syncs go in ORDER. It is ready for a parent Application.
    argocd.argoproj.io/sync-wave: "$wave"
  # Deleting the Application deletes what it applied: that is uninstall (C13).
  finalizers:
  - resources-finalizer.argocd.argoproj.io/foreground
spec:
  project: default
  source:
    repoURL: "$GITOPS_REPO_URL"
    targetRevision: "$rev"
    path: "components/$c/manifests"
  destination:
    server: https://kubernetes.default.svc
  syncPolicy:
APP
  if [[ "${GITOPS_AUTOSYNC:-0}" == 1 ]]; then
    # Pruning off at first (P4-13): an object dropped from git stays until
    # someone removes it on purpose.
    printf '    automated:\n      prune: false\n      selfHeal: true\n'
  fi
  # A failed sync is retried with backoff: the ClusterIssuer, say, can be
  # refused while its webhook's certificate is still being injected.
  printf '    retry:\n      limit: 5\n      backoff:\n        duration: 10s\n        factor: 2\n        maxDuration: 3m\n'
  printf '    syncOptions:\n    - ServerSideApply=true\n'
}

# hl_app_json C: the Application as JSON. Returns 1 when there is none, 2 when
# the cluster cannot be asked.
hl_app_json() {
  local out ef rc=0
  ef="$(mktemp)"
  out="$(kc -n argocd get applications.argoproj.io "$1" -o json 2>"$ef")" || rc=$?
  if (( rc == 0 )); then rm -f "$ef"; printf '%s\n' "$out"; return 0; fi
  if grep -q NotFound "$ef"; then rm -f "$ef"; return 1; fi
  rm -f "$ef"; return 2
}

# "sync health revision" of C's Application; empty when there is none.
hl_app_status() {
  local j rc=0
  j="$(hl_app_json "$1")" || rc=$?
  (( rc == 1 )) && return 0
  (( rc == 0 )) || return 2
  jq -r '"\(.status.sync.status // "") \(.status.health.status // "") \(.status.sync.revision // "")"' <<<"$j"
}

# hl_app_spec_ok C: C's Application is the one this profile would generate:
# same repository, branch and path, auto-sync and pruning as the profile says.
# A change made in Argo CD's UI (auto-sync turned on for platform, another
# branch) is drift, not a new truth. Prints what differs.
hl_app_spec_ok() {
  local j want_auto
  j="$(hl_app_json "$1")" || { echo "no Application $1"; return 1; }
  want_auto=false; [[ "${GITOPS_AUTOSYNC:-0}" == 1 ]] && want_auto=true
  jq -r --arg repo "$GITOPS_REPO_URL" --arg rev "$(hl_gitops_revision)" --arg path "components/$1/manifests" --argjson auto "$want_auto" '
    [ (if .spec.source.repoURL != $repo then "repoURL \(.spec.source.repoURL)" else empty end),
      (if .spec.source.targetRevision != $rev then "targetRevision \(.spec.source.targetRevision), want \($rev)" else empty end),
      (if .spec.source.path != $path then "path \(.spec.source.path)" else empty end),
      (if (.spec.syncPolicy.automated != null) != $auto then "automated sync \(.spec.syncPolicy.automated != null), want \($auto)" else empty end),
      (if (.spec.syncPolicy.automated.prune // false) then "pruning on" else empty end) ] | .[]' <<<"$j" | grep . && return 1
  return 0
}

# hl_app_synced C: C's Application is synced at the commit its own branch
# (.spec.source.targetRevision) is at on GitHub now, and healthy. For
# verify.sh and hl diff: read-only. 0 yes, 1 no, 2 GitHub or the cluster
# cannot be asked.
hl_app_synced() {
  local j rev commit rc=0
  j="$(hl_app_json "$1")" || rc=$?
  (( rc == 0 )) || return "$(( rc == 1 ? 1 : 2 ))"
  rev="$(jq -r '.spec.source.targetRevision' <<<"$j")"
  commit="$(hl_gitops_remote "$rev")" || return 2
  [[ -n "$commit" && "$(jq -r '"\(.status.sync.status) \(.status.health.status) \(.status.sync.revision)"' <<<"$j")" == "Synced Healthy $commit" ]]
}

# hl_app_install C: apply C's Application; on an auto-sync profile, wait until
# Argo CD has synced this checkout's commit and C is healthy, and stop early,
# saying why, when that cannot happen. On a manual profile, report and leave
# the sync to a person (P4-15).
hl_app_install() {
  local c="$1" rev commit st j rc=0 i orphans o phase op_rev before now
  rev="$(hl_gitops_revision)"
  commit="$(hl_gitops_commit "$rev")"
  j="$(hl_app_json "$c")" || rc=$?
  (( rc != 2 )) || die "gitops: cannot read Application $c"
  if (( rc == 0 )) && [[ "$(jq -r '.metadata.deletionTimestamp // ""' <<<"$j")" != "" ]]; then
    die "gitops: Application $c is being deleted (is Argo CD's controller running?); wait for it to go, then run up again"
  fi
  hl_app_yaml "$c" "$rev" | hl_apply -f - >/dev/null
  kc -n argocd annotate applications.argoproj.io "$c" argocd.argoproj.io/refresh=hard --overwrite >/dev/null
  if [[ "${GITOPS_AUTOSYNC:-0}" != 1 ]]; then
    st="$(hl_app_status "$c")"
    info "$c: Application applied at $rev, NOT synced (${st:-not compared yet}): $GITOPS_SYNC_HINT"
    return 0
  fi
  # A sync of this commit that already failed is not retried by Argo CD on its
  # own; start a fresh one.
  j="$(hl_app_json "$c")"
  before="$(jq -r '.status.operationState.startedAt // ""' <<<"$j")"
  phase="$(jq -r '.status.operationState.phase // ""' <<<"$j")"
  op_rev="$(jq -r '.status.operationState.syncResult.revision // .status.operationState.operation.sync.revision // ""' <<<"$j")"
  if [[ "$op_rev" == "$commit" && ( "$phase" == Failed || "$phase" == Error ) ]]; then
    info "$c: the last sync of ${commit:0:12} failed; starting another"
    kc -n argocd patch applications.argoproj.io "$c" --type merge \
      -p "{\"operation\":{\"initiatedBy\":{\"username\":\"hl\"},\"sync\":{\"revision\":\"$commit\",\"syncOptions\":[\"ServerSideApply=true\"]}}}" >/dev/null
  fi
  for (( i = 0; i < 180; i++ )); do
    j="$(hl_app_json "$c")" || { sleep 5; continue; }
    st="$(jq -r '"\(.status.sync.status // "") \(.status.health.status // "") \(.status.sync.revision // "")"' <<<"$j")"
    [[ "$st" == "Synced Healthy $commit" ]] && { ok "$c: synced by Argo CD at ${commit:0:12}, healthy"; return 0; }
    # A sync of this commit that ran out of retries.
    phase="$(jq -r '.status.operationState.phase // ""' <<<"$j")"
    now="$(jq -r '.status.operationState.startedAt // ""' <<<"$j")"
    op_rev="$(jq -r '.status.operationState.syncResult.revision // .status.operationState.operation.sync.revision // ""' <<<"$j")"
    if [[ "$now" != "$before" && "$op_rev" == "$commit" && ( "$phase" == Failed || "$phase" == Error ) ]]; then
      err "$c: Argo CD's sync of ${commit:0:12} failed after its retries: $(jq -r '.status.operationState.message // ""' <<<"$j")"
      jq -r '.status.operationState.syncResult.resources[]? | select(.status != "Synced") | "      \(.kind)/\(.name): \(.message)"' <<<"$j" >&2
      return 1
    fi
    # Pruning is off (P4-13): what git no longer has stays, and keeps the
    # Application OutOfSync. Once that is all that is left at this commit,
    # waiting cannot help; say what to remove, on purpose.
    if [[ "$st" == "OutOfSync "*" $commit" ]]; then
      orphans="$(jq -r '
        [.status.resources[]? | select(.status == "OutOfSync")] as $o
        | if ($o | length) > 0 and ($o | all(.requiresPruning == true))
          then $o[] | "\(.kind)/\(.namespace // "")/\(.name)" else empty end' <<<"$j")"
      if [[ -n "$orphans" ]]; then
        err "$c: synced at ${commit:0:12}, but these are no longer in git and pruning is off; delete them on purpose:"
        while IFS= read -r o; do printf '      %s\n' "$o" >&2; done <<<"$orphans"
        return 1
      fi
    fi
    sleep 5
  done
  err "$c: Argo CD did not sync ${commit:0:12} healthy in 15 min (now: ${st:-no status})"
  jq -r '.status.conditions[]? | "      \(.type): \(.message)"' <<<"$j" >&2 || true
  return 1
}

# hl_users: the emails on the list of who may log in (HL_USERS, P4-3), one
# per line, as written (a Profile names its owner exactly as Dex reports the
# email, so case is kept), in the file's order; blank lines and # comments
# skipped. Fails, naming the line, on anything that is not one email, on a
# duplicate (in any case), or on an empty list; never prints the list on
# error.
hl_users() {
  [[ -r "$HL_USERS" ]] || { err "no list of who may log in at $HL_USERS (P4-3; see profiles/users.example)"; return 1; }
  python3 -I - "$HL_USERS" <<'PY'
import re, sys
seen, out = set(), []
for n, line in enumerate(open(sys.argv[1]), 1):
    e = line.split("#", 1)[0].strip()
    if not e:
        continue
    if not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+", e):
        sys.exit(f"{sys.argv[1]}:{n}: not one email address")
    if e.lower() in seen:
        sys.exit(f"{sys.argv[1]}:{n}: listed twice")
    seen.add(e.lower()); out.append(e)
if not out:
    sys.exit(f"{sys.argv[1]}: nobody is listed")
print("\n".join(out))
PY
}

# hl_apps_after C: the components after C in this profile's install order
# that have an Application, one per line. Exit 2 when one cannot be read, so
# an error never reads as "none". For an uninstall that later components
# depend on.
hl_apps_after() {
  local c after=0 rc
  for c in $(hl_components); do
    if (( after )); then
      rc=0; hl_app_json "$c" >/dev/null || rc=$?
      (( rc == 0 )) && printf '%s\n' "$c"
      (( rc <= 1 )) || { err "gitops: cannot read Application $c"; return 2; }
    fi
    [[ "$c" == "$1" ]] && after=1
  done
  return 0
}

# hl_app_uninstall C: delete C's Application, which deletes what it applied
# (its finalizer), and wait until it is gone (C13). Refused while Argo CD's
# controller is not running: the finalizer would never run. Argo CD keeps
# what is marked to survive its Application (`helm.sh/resource-policy: keep`,
# which upstream charts put on their CRDs, and `Delete=false`), so that
# deleting an Application by hand cannot take every custom resource or a
# shared namespace with it; uninstall removes those itself, from the
# component's own manifests, so it still removes all that install added.
hl_app_uninstall() {
  local rc=0 kept
  hl_require python3-yaml
  hl_app_json "$1" >/dev/null || rc=$?
  if (( rc == 0 )); then
    [[ "$(kc -n argocd get statefulset argocd-application-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" -ge 1 ]] \
      || die "gitops: Argo CD's application controller is not running; deleting $1 now would leave it stuck"
    kc -n argocd delete applications.argoproj.io "$1" --wait=true --timeout=600s >/dev/null
  elif (( rc != 1 )); then
    die "gitops: cannot read Application $1"
  fi
  kept="$(mktemp)"
  python3 -I - "$HL_ROOT/components/$1/manifests" > "$kept" <<'PY'
import glob, sys, yaml
docs = []
for f in sorted(glob.glob(f"{sys.argv[1]}/*.yaml")):
    for d in yaml.safe_load_all(open(f)):
        a = (d or {}).get("metadata", {}).get("annotations") or {}
        if a.get("helm.sh/resource-policy") == "keep" or "Delete=false" in a.get("argocd.argoproj.io/sync-options", ""):
            docs.append(d)
print(yaml.safe_dump_all(docs, sort_keys=False), end="")
PY
  if [[ -s "$kept" ]]; then
    kc delete --ignore-not-found --timeout=300s -f "$kept" >/dev/null || { rm -f "$kept"; die "gitops: could not delete what Argo CD kept of $1"; }
  fi
  rm -f "$kept"
}
