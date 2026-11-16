#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: the two
# Secrets install.sh makes (D5). Exit 0 when each holds what install.sh would
# put in it now (oauth2-proxy's client, this cluster's GitHub OAuth app and
# callback URL), 1 when one is missing or differs, 2 when the cluster cannot
# be asked. Read-only; compares checksums, never prints a value.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq python3
oauth="$HL_GITHUB_OAUTH_DIR/github-oauth-$CLUSTER_NAME.env"

[[ -r "$oauth" ]] || { printf '      no GitHub OAuth app at %s to compare with\n' "$oauth"; exit 1; }
ef="$(mktemp)"; trap 'rm -f "$ef"' EXIT
if ! src="$(kc -n oauth2-proxy get secret oauth2-proxy -o json 2>"$ef")"; then
  if grep -q NotFound "$ef"; then printf "      Secret oauth2-proxy/oauth2-proxy: missing, so Dex's client cannot match it (install oauth2-proxy)\n"; exit 1; fi
  err "dex drift: cannot read oauth2-proxy's Secret"; exit 2
fi
desired="$(printf '%s' "$src" | python3 -I "$HL_ROOT/components/dex/secrets.py" "$oauth" "$PLATFORM_URL/dex")" \
  || { printf '      cannot build the Secrets install.sh would make\n'; exit 1; }
rc=0
for s in dex-oidc-client dex-env; do
  if ! have="$(kc -n auth get secret "$s" -o json 2>"$ef")"; then
    if grep -q NotFound "$ef"; then printf '      Secret auth/%s: missing (install.sh creates it)\n' "$s"; rc=1; continue; fi
    err "dex drift: cannot read Secret auth/$s"; exit 2
  fi
  want="$(printf '%s' "$desired" | jq -cS --arg n "$s" '.items[] | select(.metadata.name == $n) | .data' | sha256sum)"
  if [[ "$(printf '%s' "$have" | jq -cS '.data' | sha256sum)" != "$want" ]]; then
    printf '      Secret auth/%s: not what install.sh would make now (run up)\n' "$s"; rc=1
  fi
done
exit "$rc"
