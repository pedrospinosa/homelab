#!/usr/bin/env bash
#
# install.sh — Argo CD (spec P4-12), and the repository credential it reads
# this repository with (P4-14). On a GITOPS=1 profile it is the one
# component a script applies directly; it never gets an Application of its
# own, so it does not manage itself. Server-side apply, nothing fetched,
# safe to re-run.
#
# repo-homelab: Argo CD's repository Secret for GITOPS_REPO_URL, holding the
# read-only deploy key at HL_DEPLOY_KEY (outside the repository, never in
# git). The key goes to kubectl as a file, never as an argument a `ps` could
# show, and is never printed. Kept if present; drift.sh reports a mismatch.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq
m="$HL_ROOT/components/argocd/manifests"

hl_restore_replicas "$m/03-argocd.yaml"
hl_apply -f "$m/01-namespace.yaml" >/dev/null
hl_apply -f "$m/02-crds.yaml" >/dev/null
hl_crds_established crd/applications.argoproj.io crd/applicationsets.argoproj.io crd/appprojects.argoproj.io \
  || die "argocd: its CRDs were not established in 2 min"
hl_apply -f "$m/03-argocd.yaml" >/dev/null

if kc -n argocd get secret repo-homelab >/dev/null 2>&1; then
  ok "argocd: repository Secret repo-homelab present, kept"
else
  [[ -r "$HL_DEPLOY_KEY" ]] || die "argocd: no deploy key at $HL_DEPLOY_KEY (spec P4-14; see components/argocd/README.md)"
  kc -n argocd create secret generic repo-homelab \
    --from-literal=type=git --from-literal=url="$GITOPS_REPO_URL" --from-file=sshPrivateKey="$HL_DEPLOY_KEY" \
    --dry-run=client -o json \
    | jq '.metadata.labels["argocd.argoproj.io/secret-type"] = "repository"' \
    | kc create -f - >/dev/null
  ok "argocd: repository Secret repo-homelab created from $HL_DEPLOY_KEY"
fi

for w in $(kc -n argocd get deploy,statefulset -o name); do
  kc -n argocd rollout status "$w" --timeout=600s >/dev/null || die "argocd: $w did not finish rolling out"
done
ok "argocd: every workload rolled out; reads $GITOPS_REPO_URL"
