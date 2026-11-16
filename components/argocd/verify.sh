#!/usr/bin/env bash
#
# verify.sh — is Argo CD up, reading this repository, and applying the
# profile's components and nothing else? One `ok` or `FAIL` line per
# assertion; exit 1 if any failed. Read-only.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
case "${1:-}" in --smoke*|"") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/argocd"

established() { [[ "$(kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" == True ]]; }
# Rolled out as `kubectl rollout status` judges it: as many pods as asked for,
# all updated and available (see components/kfp/verify.sh).
rolled_out() {
  local bad
  bad="$(kc -n argocd get deploy,statefulset -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.replicas}{" "}{.status.replicas}{" "}{.status.updatedReplicas}{" "}{.status.readyReplicas}{"\n"}{end}' \
    | awk '$2 != $3 || $2 != $4 || $2 != $5 { print $1 }')"
  [[ -z "$bad" ]]
}
apps() { kc -n argocd get applications -o json; }
# Argo CD reads the repository: no Application reports a ComparisonError
# (which is what a refused clone or a bad path shows as).
reads_repo() { [[ "$(apps | jq '[.items[] | .status.conditions[]? | select(.type == "ComparisonError")] | length')" == 0 ]]; }
not_self_managed() { [[ "$(apps | jq '[.items[] | select(.spec.source.path == "components/argocd/manifests")] | length')" == 0 ]]; }
# Exactly one Application per component of the profile but argocd (C13).
one_app_each() {
  local want have
  want="$(hl_components | grep -vx argocd | sort | tr '\n' ' ')"
  have="$(apps | jq -r '.items[].metadata.name' | sort | tr '\n' ' ')"
  [[ "$want" == "$have" ]]
}
unpublished() { [[ "$(kc -n argocd get svc argocd-server -o jsonpath='{.spec.type}')" == ClusterIP ]]; }

hl_check "CRD applications established" established applications.argoproj.io
hl_check "CRD applicationsets established" established applicationsets.argoproj.io
hl_check "CRD appprojects established" established appprojects.argoproj.io
hl_check "every Argo CD workload rolled out" rolled_out
hl_check "repository Secret repo-homelab holds the deploy key (drift.sh)" "$here/drift.sh"
hl_check "Argo CD reads $GITOPS_REPO_URL (no Application has a ComparisonError)" reads_repo
hl_check "Argo CD has no Application for itself (applied by script, P4-12)" not_self_managed
hl_check "one Application per component of profile $HL_PROFILE, and no other" one_app_each
hl_check "argocd-server is not published (ClusterIP; reached by port-forward, P4-16)" unpublished

hl_verify_done
