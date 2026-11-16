#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: the
# repository Secret install.sh creates (P4-14, D5). Exit 0 when it is as
# install.sh would leave it, 1 when it is missing or holds another URL or
# key, 2 when the cluster cannot be asked. Read-only; never prints the key,
# only compares its checksum with the key file's.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq

if ! out="$(kc -n argocd get secret repo-homelab -o json 2>&1)"; then
  if grep -q NotFound <<<"$out"; then
    printf '      Secret argocd/repo-homelab: missing (install.sh creates it)\n'; exit 1
  fi
  err "argocd drift: cannot read Secret argocd/repo-homelab"; exit 2
fi
url="$(jq -r '.data.url // "" | @base64d' <<<"$out")"
label="$(jq -r '.metadata.labels["argocd.argoproj.io/secret-type"] // ""' <<<"$out")"
have="$(jq -r '.data.sshPrivateKey // ""' <<<"$out" | base64 -d | sha256sum | cut -d' ' -f1)"
want="$(sha256sum < "$HL_DEPLOY_KEY" 2>/dev/null | cut -d' ' -f1 || true)"
if [[ "$label" != repository || "$url" != "$GITOPS_REPO_URL" ]]; then
  printf '      Secret argocd/repo-homelab: label "%s", url "%s", want repository and %s\n' "$label" "$url" "$GITOPS_REPO_URL"; exit 1
fi
if [[ -z "$want" || "$have" != "$want" ]]; then
  printf '      Secret argocd/repo-homelab: its key is not the one at %s (delete the Secret and run up)\n' "$HL_DEPLOY_KEY"; exit 1
fi
