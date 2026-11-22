#!/usr/bin/env bash
#
# verify.sh — has every Profile namespace its own Redis for Feast, and may
# only that namespace's pods reach it? One `ok` or `FAIL` line per
# assertion; exit 1 if any failed.
#
#   verify.sh           read-only: the DecoratorController as rendered, its
#                       hook Available on the pinned image, metacontroller's
#                       right to NetworkPolicies; in each Profile namespace,
#                       feast-redis Available on REDIS_IMAGE, PING and the
#                       no-persistence settings (asked inside the pod), its
#                       NetworkPolicy's exact rule, and that no policy there
#                       admits another namespace to it; on a GitOps profile,
#                       that Argo CD has synced this commit and finds it
#                       healthy
#   verify.sh --smoke   also two throwaway Profiles A and B, without the
#                       wall install.sh puts around a listed person's
#                       namespace, so feast-redis's own policy is all that
#                       stands: metacontroller gives each its store; a pod
#                       in A outside the mesh and one with a sidecar use A's
#                       at feast-redis:6379; a pod in B finds its own store
#                       without A's key, and is refused A's (C7)
#
# Smoke objects carry homelab.dagship.io/smoke=true and go with their Profiles.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/dashboard/lib.sh
source "$HL_ROOT/components/dashboard/lib.sh"
# shellcheck source=components/kfp-multi-user/lib.sh
source "$HL_ROOT/components/kfp-multi-user/lib.sh"
hl_load_profile
hl_require jq python3-yaml
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/redis-multi-user"
DC=decoratorcontrollers.metacontroller.k8s.io

# The DecoratorController the cluster runs is the rendered one.
controller_as_rendered() {
  local want have
  want="$(python3 -I -c '
import json, sys, yaml
d = [x for x in yaml.safe_load_all(open(sys.argv[1])) if x and x["kind"] == "DecoratorController"]
print(json.dumps(d[0]["spec"], sort_keys=True))' "$here/manifests/01-controller.yaml")" || return 1
  have="$(kc get "$DC" redis-profile-controller -o json | jq -cS '.spec')" || return 1
  [[ "$(jq -cS . <<<"$want")" == "$have" ]] || { echo "spec differs: $have"; return 1; }
}
hook_available() { [[ "$(kc -n kubeflow get deploy redis-profile-controller -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]; }
hook_pinned() {
  [[ "$(kc -n kubeflow get deploy redis-profile-controller -o jsonpath='{.spec.template.spec.containers[0].image}')" == "$PYTHON312_BASE_IMAGE" ]]
}
metacontroller_may() { hl_can system:serviceaccount:kubeflow:meta-controller-service create networkpolicies.networking.k8s.io -n default; }

# store_ok NAMESPACE: its feast-redis is up, pinned, and set as rendered.
# Prints what is not.
store_ok() {
  local n="$1" out bad=()
  [[ "$(kc -n "$n" get deploy feast-redis -o jsonpath='{.status.availableReplicas}' 2>/dev/null)" -ge 1 ]] || { echo "$n: feast-redis not Available"; return 1; }
  [[ "$(kc -n "$n" get deploy feast-redis -o jsonpath='{.spec.template.spec.containers[0].image}')" == "$REDIS_IMAGE" ]] || bad+=("not on REDIS_IMAGE")
  cli() { kc -n "$n" exec deploy/feast-redis -c redis -- redis-cli "$@"; }
  [[ "$(cli PING)" == PONG ]] || bad+=("no PONG")
  # CONFIG GET answers the name, then the value. A failed exec fails it.
  local kv
  for kv in "save=" "appendonly=no" "maxmemory=268435456" "maxmemory-policy=noeviction" "protected-mode=no"; do
    out="$(cli CONFIG GET "${kv%%=*}")" || { bad+=("cannot ask ${kv%%=*}"); continue; }
    [[ "$(sed -n 1p <<<"$out")" == "${kv%%=*}" && "$(sed -n 2p <<<"$out")" == "${kv#*=}" ]] || bad+=("${kv%%=*} is not '${kv#*=}'")
  done
  (( ${#bad[@]} == 0 )) || { echo "$n: ${bad[*]}"; return 1; }
}

# walled NAMESPACE: feast-redis's NetworkPolicy is the rendered one, and no
# policy in the namespace that selects the store admits a pod of another
# namespace or an address. Policies add up, so one wider rule anywhere would
# open it. Prints what is not.
walled() {
  kc -n "$1" get deploy feast-redis -o json | jq '.spec.template.metadata.labels' > "$tmp/labels" || return 1
  kc -n "$1" get networkpolicies -o json | python3 -I -c '
import json, sys
labels = json.load(open(sys.argv[1]))
ns = sys.argv[2]
items = json.load(sys.stdin)["items"]

def selects(sel):
    for k, v in (sel.get("matchLabels") or {}).items():
        if labels.get(k) != v:
            return False
    for e in sel.get("matchExpressions") or []:
        k, op, vals = e["key"], e["operator"], e.get("values") or []
        if op == "In" and labels.get(k) not in vals: return False
        if op == "NotIn" and k in labels and labels[k] in vals: return False
        if op == "Exists" and k not in labels: return False
        if op == "DoesNotExist" and k in labels: return False
    return True

bad = []
own = [p for p in items if p["metadata"]["name"] == "feast-redis"]
want = {"podSelector": {"matchLabels": {"app.kubernetes.io/name": "feast-redis"}}, "policyTypes": ["Ingress"],
        "ingress": [{"from": [{"podSelector": {}}], "ports": [{"port": 6379, "protocol": "TCP"}]}]}
if not own or own[0]["spec"] != want:
    bad.append("NetworkPolicy feast-redis is not the rendered one")
for p in items:
    s = p["spec"]
    if not selects(s.get("podSelector") or {}) or "Ingress" not in (s.get("policyTypes") or ["Ingress"]):
        continue
    for r in s.get("ingress") or []:
        peers = r.get("from")
        if not peers:
            bad.append(p["metadata"]["name"] + " admits every source")
        for peer in peers or []:
            if set(peer) != {"podSelector"}:
                bad.append(p["metadata"]["name"] + " admits " + json.dumps(peer, sort_keys=True))
if bad:
    print(ns + ": " + "; ".join(bad)); sys.exit(1)' "$tmp/labels" "$1"
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
chmod 700 "$tmp"

hl_check "DecoratorController redis-profile-controller is the rendered one" controller_as_rendered
hl_check "its hook redis-profile-controller Available" hook_available
hl_check "the hook runs PYTHON312_BASE_IMAGE (${PYTHON312_BASE_IMAGE%@*})" hook_pinned
hl_check "metacontroller may manage NetworkPolicies" metacontroller_may

profiles="$(kc get ns -l app.kubernetes.io/part-of=kubeflow-profile -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')"
each() {  # each CHECK: CHECK on every Profile namespace
  local n rc=0
  while read -r n; do
    [[ -n "$n" ]] || continue
    "$1" "$n" || rc=1
  done <<<"$profiles"
  return "$rc"
}
hl_check "each Profile namespace: feast-redis Available on REDIS_IMAGE (${REDIS_IMAGE%@*}), answering PING, nothing on disk, noeviction under its limit" each store_ok
hl_check "each Profile namespace: feast-redis admits that namespace's pods only, on 6379, and no policy there admits more" each walled
if hl_gitops; then
  hl_check "Argo CD synced redis-multi-user at its branch's GitHub commit, and finds it healthy" hl_app_synced redis-multi-user
fi

if (( smoke )); then
  A=hl-smoke-redis-a B=hl-smoke-redis-b
  cleanup() {
    local p
    for p in "$A" "$B"; do
      kc delete profiles.kubeflow.org "$p" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    done
    for p in "$A" "$B"; do
      kc delete profiles.kubeflow.org "$p" --ignore-not-found --wait=true --timeout=180s >/dev/null 2>&1 || true
      kc -n default delete serviceaccount "$p-owner" --ignore-not-found >/dev/null 2>&1 || true
    done
    # The store users Kubeflow Pipelines gave the two namespaces.
    if kc -n kubeflow get deploy kubeflow-pipelines-profile-controller >/dev/null 2>&1; then
      kfp_store_forget "$A" "$B"
    fi
    rm -rf "$tmp"
  }
  trap cleanup EXIT
  cleanup; mkdir -m 700 "$tmp"

  # Two Profiles, and nothing else: no outside-the-mesh wall from
  # components/dashboard, as a Profile made between two `up`s has none.
  profiles() {
    local p i
    for p in "$A" "$B"; do
      kc -n default create serviceaccount "$p-owner" >/dev/null && kc -n default label serviceaccount "$p-owner" "${HL_SMOKE_LABEL}=true" >/dev/null || return 1
      kc create -f - >/dev/null <<YAML || return 1
apiVersion: kubeflow.org/v1
kind: Profile
metadata: {name: $p, labels: {${HL_SMOKE_LABEL}: "true"}}
spec: {owner: {kind: User, name: "system:serviceaccount:default:$p-owner"}}
YAML
    done
    for (( i = 0; i < 90; i++ )); do
      dashboard_made "$A" "system:serviceaccount:default:$A-owner" && dashboard_made "$B" "system:serviceaccount:default:$B-owner" && break
      sleep 2
    done
    (( i < 90 )) || { echo "the Profile controller did not finish the two namespaces in 3 min"; return 1; }
  }
  stores() {
    local p i
    for p in "$A" "$B"; do
      for (( i = 0; i < 60; i++ )); do kc -n "$p" get deploy feast-redis >/dev/null 2>&1 && break; sleep 3; done
      (( i < 60 )) || { echo "no feast-redis in $p after 3 min"; return 1; }
      kc -n "$p" rollout status deploy/feast-redis --timeout=180s >/dev/null || { echo "feast-redis in $p not ready"; return 1; }
    done
    store_ok "$A" && store_ok "$B" && walled "$A" && walled "$B"
  }
  # No other policy selects the store in A: what is refused below is
  # refused by feast-redis's own.
  alone() {
    [[ "$(kc -n "$A" get networkpolicies -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep -vx feast-redis | wc -l)" -eq 0 ]] \
      || { echo "$A has other NetworkPolicies:"; kc -n "$A" get networkpolicies -o name; return 1; }
  }
  RUN="$(date -u +%Y%m%d%H%M%S)-$RANDOM"
  create() {  # create POD: render smoke/pods.yaml.tmpl and create the one named POD
    # shellcheck disable=SC2016   # the literal variable names envsubst replaces
    A="$A" B="$B" RUN="$RUN" envsubst '${A} ${B} ${RUN} ${REDIS_IMAGE}' < "$here/smoke/pods.yaml.tmpl" \
      | python3 -I -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["metadata"]["name"] == sys.argv[1]:
        yaml.safe_dump(d, sys.stdout)' "$1" | kc create -f - >/dev/null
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
  says() { local log; log="$(kc -n "$1" logs "$2" -c "$3")"; grep -q "^$4" <<<"$log"; }
  run() {  # run NS POD CONTAINER PREFIX
    create "$2" || { echo "could not create $2"; return 1; }
    succeeded "$1" "$2" && says "$1" "$2" "$3" "$4"
  }
  report() { { kc -n "$1" logs "$2" -c "$3" 2>/dev/null | grep 'HL-SMOKE' | sed 's/^/      /'; } || true; }

  hl_check "smoke: two throwaway Profiles A and B" profiles
  if (( HL_LAST_OK )); then
    hl_check "smoke: metacontroller gives each its own feast-redis, set and walled as in a listed person's" stores
    hl_check "smoke: in A, feast-redis's policy is the only one" alone
    hl_check "smoke: a pod in A outside the mesh SETs, GETs and DELs a key at feast-redis:6379" run "$A" hl-smoke-redis-step client 'HL-SMOKE OK:'
    report "$A" hl-smoke-redis-step client
    if (( HL_LAST_OK )); then
      hl_check "smoke: a pod in A with a sidecar SETs and GETs a key at feast-redis:6379" run "$A" hl-smoke-redis-mesh client 'HL-SMOKE OK:'
      report "$A" hl-smoke-redis-mesh client
      # Only once A's store answered A: a refusal means nothing otherwise.
      if (( HL_LAST_OK )); then
        hl_check "smoke: a pod in B finds its own store without A's key, and A's store does not answer it (C7)" run "$B" hl-smoke-redis-other other 'HL-SMOKE REFUSED:'
        report "$B" hl-smoke-redis-other other
      fi
    fi
  fi
fi

hl_verify_done
