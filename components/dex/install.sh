#!/usr/bin/env bash
#
# install.sh — Dex, the platform's login (P4-2, P4-3). Server-side apply,
# nothing fetched, safe to re-run.
#
# Two Secrets, never in git (D5), set on every run from their sources and
# never printed or put on a command line; a change restarts Dex, whose pods
# read them only at start. drift.sh compares them with their sources.
#   dex-oidc-client  the client ID and secret oauth2-proxy logs in with,
#                    copied from oauth2-proxy's own Secret, so the two agree
#   dex-env          this cluster's GitHub OAuth app (GITHUB_CLIENT_ID and
#                    GITHUB_CLIENT_SECRET, from the file
#                    $HL_GITHUB_OAUTH_DIR/github-oauth-$CLUSTER_NAME.env), and
#                    Dex's issuer, DEX_ISSUER, PLATFORM_URL/dex (so GitHub's
#                    callback is PLATFORM_URL/dex/callback)
#
# On a GITOPS=1 profile the namespace is applied first, so the Secrets exist
# before Argo CD syncs the rest (C13). Elsewhere the files are applied in
# order.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq python3
m="$HL_ROOT/components/dex/manifests"
oauth="$HL_GITHUB_OAUTH_DIR/github-oauth-$CLUSTER_NAME.env"

[[ -n "${PLATFORM_URL:-}" ]] || die "dex: profile '$HL_PROFILE' sets no PLATFORM_URL"
[[ -r "$oauth" ]] || die "dex: no GitHub OAuth app at $oauth (see components/dex/README.md)"
src="$(kc -n oauth2-proxy get secret oauth2-proxy -o json)" || die "dex: cannot read oauth2-proxy's Secret (install oauth2-proxy first)"

hl_apply -f "$m/01-namespace.yaml" >/dev/null
desired="$(printf '%s' "$src" | python3 -I "$HL_ROOT/components/dex/secrets.py" "$oauth" "$PLATFORM_URL/dex")" \
  || die "dex: could not build its Secrets"
restart=0
for s in dex-oidc-client dex-env; do
  want="$(printf '%s' "$desired" | jq -cS --arg n "$s" '.items[] | select(.metadata.name == $n) | .data' | sha256sum)"
  # Missing reads as different; an API error then stops the apply below.
  have="$(kc -n auth get secret "$s" -o json 2>/dev/null | jq -cS '.data' | sha256sum)" || have=""
  if [[ "$have" != "$want" ]]; then
    printf '%s' "$desired" | jq --arg n "$s" '.items[] | select(.metadata.name == $n)' | hl_apply -f - >/dev/null
    ok "dex: Secret $s set"
    restart=1
  fi
done
if (( restart )) && kc -n auth get deploy dex >/dev/null 2>&1; then
  kc -n auth rollout restart deploy/dex >/dev/null
  kc -n auth rollout status deploy/dex --timeout=600s >/dev/null || die "dex: it did not finish restarting"
  ok "dex: restarted onto its new Secrets"
fi

if hl_gitops; then
  hl_app_install dex
  exit
fi
hl_restore_replicas "$m/03-dex.yaml"
hl_apply -f "$m/02-crds.yaml" >/dev/null
hl_crds_established -f "$m/02-crds.yaml" || die "dex: its CRD was not established in 2 min"
hl_apply -f "$m/03-dex.yaml" >/dev/null
kc -n auth rollout status deploy/dex --timeout=600s >/dev/null || die "dex: it did not finish rolling out"
ok "dex: ready; logins go to GitHub"
