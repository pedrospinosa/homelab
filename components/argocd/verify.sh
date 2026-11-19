#!/usr/bin/env bash
#
# verify.sh — is Argo CD up, reading this repository, and applying the
# profile's components as the profile says, and nothing else? One `ok` or
# `FAIL` line per assertion; exit 1 if any failed.
#
#   verify.sh           read-only
#   verify.sh --smoke   also proves the argocd-server NetworkPolicy both ways
#                       (a pod in `default` is refused, one in `argocd` gets
#                       through) and that port-forward still reaches it (the
#                       UI over SSH, P4-16). Pods labelled
#                       homelab.dagship.io/smoke=true, deleted on exit.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/argocd"

established() { [[ "$(kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" == True ]]; }
# Rolled out as `kubectl rollout status` judges it: as many pods as asked for,
# all updated to a spec the controller has seen, and ready.
rolled_out() {
  local bad
  bad="$(kc -n argocd get deploy,statefulset -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.replicas}{" "}{.status.replicas}{" "}{.status.updatedReplicas}{" "}{.status.readyReplicas}{" "}{.metadata.generation}{" "}{.status.observedGeneration}{"\n"}{end}' \
    | awk '$2 != $3 || $2 != $4 || $2 != $5 || $6 != $7 { print $1 }')"
  [[ -z "$bad" ]]
}
apps() { kc -n argocd get applications.argoproj.io -o json; }
# Argo CD reads the repository: no Application reports a ComparisonError
# (which is what a refused clone or a bad path shows as).
reads_repo() { [[ "$(apps | jq '[.items[] | .status.conditions[]? | select(.type == "ComparisonError")] | length')" == 0 ]]; }
not_self_managed() { [[ "$(apps | jq '[.items[] | select(.spec.source.path | test("(^|/)components/argocd(/|$)"))] | length')" == 0 ]]; }
# Exactly one Application per component of the profile but argocd (C13).
one_app_each() {
  local want have
  want="$(hl_components | grep -vx argocd | sort | tr '\n' ' ')"
  have="$(apps | jq -r '.items[].metadata.name' | sort | tr '\n' ' ')"
  [[ "$want" == "$have" ]]
}
# Each Application is the one this profile generates: a change made in the
# UI (auto-sync turned on for platform, another branch) is a FAIL here.
apps_as_profile() { local c; for c in $(hl_components | grep -vx argocd); do hl_app_spec_ok "$c" >/dev/null || return 1; done; }
unpublished() { [[ "$(kc -n argocd get svc argocd-server -o jsonpath='{.spec.type}')" == ClusterIP ]]; }
server_policy() {
  [[ "$(kc -n argocd get networkpolicy argocd-server-network-policy -o jsonpath='{.spec.ingress}')" \
     == '[{"from":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"argocd"}}}]}]' ]]
}
DEF="system:serviceaccount:default:default"

hl_check "CRD applications established" established applications.argoproj.io
hl_check "CRD applicationsets established" established applicationsets.argoproj.io
hl_check "CRD appprojects established" established appprojects.argoproj.io
hl_check "every Argo CD workload rolled out" rolled_out
hl_check "repository Secret repo-homelab holds the deploy key (drift.sh)" "$here/drift.sh"
hl_check "Argo CD reads $GITOPS_REPO_URL (no Application has a ComparisonError)" reads_repo
hl_check "Argo CD has no Application for itself (applied by script, P4-12)" not_self_managed
hl_check "one Application per component of profile $HL_PROFILE, and no other" one_app_each
hl_check "every Application is this profile's (repository, branch, path, sync mode, no pruning)" apps_as_profile
hl_check "argocd-server is not published (ClusterIP; reached by port-forward, P4-16)" unpublished
hl_check "argocd-server admits only the argocd namespace (NetworkPolicy)" server_policy
# C7: what an ordinary workload must not do to the thing that applies everything.
hl_check "refused: a pod's default ServiceAccount reads secrets in argocd" hl_cannot "$DEF" get secrets -n argocd
hl_check "refused: a pod's default ServiceAccount creates Applications" hl_cannot "$DEF" create applications.argoproj.io -n argocd
hl_check "refused: a pod's default ServiceAccount edits AppProjects" hl_cannot "$DEF" patch appprojects.argoproj.io -n argocd

if (( smoke )); then
  pods=(hl-smoke-argocd-out:default hl-smoke-argocd-in:argocd)
  cleanup() {
    local p; for p in "${pods[@]}"; do kc -n "${p#*:}" delete pod "${p%%:*}" --ignore-not-found --wait=false >/dev/null 2>&1 || true; done
    [[ -n "${pf:-}" ]] && kill "$pf" 2>/dev/null || true
  }
  trap cleanup EXIT
  cleanup
  # A pod that asks argocd-server for its version: the API answers without a
  # login. It succeeds when it gets an answer.
  probe() {  # name namespace
    kc -n "$2" run "$1" --restart=Never --image="$SMOKE_KUBECTL_IMAGE" --labels=homelab.dagship.io/smoke=true \
      --overrides='{"spec":{"automountServiceAccountToken":false}}' --command -- \
      sh -c 'curl -sk --max-time 8 -o /dev/null -w "%{http_code}" https://argocd-server.argocd.svc/api/version' >/dev/null
    local phase="" i
    for (( i = 0; i < 40; i++ )); do
      phase="$(kc -n "$2" get pod "$1" -o jsonpath='{.status.phase}')"
      [[ "$phase" == Succeeded || "$phase" == Failed ]] && break; sleep 3
    done
    [[ "$(kc -n "$2" logs "$1" 2>/dev/null)" == 200 ]]
  }
  outsider_refused() { ! probe hl-smoke-argocd-out default; }
  insider_admitted() { probe hl-smoke-argocd-in argocd; }
  port_forward() {
    kc -n argocd port-forward svc/argocd-server 18081:443 >/dev/null 2>&1 & pf=$!
    local i; for (( i = 0; i < 20; i++ )); do
      [[ "$(curl -sk --max-time 3 -o /dev/null -w '%{http_code}' https://localhost:18081/api/version)" == 200 ]] && return 0; sleep 1
    done; return 1
  }
  hl_check "smoke: a pod in argocd reaches argocd-server's API" insider_admitted
  if (( HL_LAST_OK )); then
    hl_check "smoke: a pod in default is refused by its NetworkPolicy" outsider_refused
  fi
  hl_check "smoke: port-forward still reaches it (the UI over SSH, P4-16)" port_forward
fi

hl_verify_done
