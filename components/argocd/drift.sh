#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: the
# repository Secret install.sh creates (P4-14, D5). Exit 0 when it is as
# install.sh would leave it, 1 when it is missing or holds another type, URL
# or key, 2 when the cluster cannot be asked. Read-only; never prints the
# key, only compares its checksum with the key file's.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq

field() { kc -n argocd get secret repo-homelab -o json | jq -r "$1"; }
ef="$(mktemp)"; trap 'rm -f "$ef"' EXIT
if ! kc -n argocd get secret repo-homelab -o name >/dev/null 2>"$ef"; then
  if grep -q NotFound "$ef"; then printf '      Secret argocd/repo-homelab: missing (install.sh creates it)\n'; exit 1; fi
  err "argocd drift: cannot read Secret argocd/repo-homelab"; exit 2
fi
type="$(field '.data.type // "" | @base64d')"
url="$(field '.data.url // "" | @base64d')"
label="$(field '.metadata.labels["argocd.argoproj.io/secret-type"] // ""')"
if [[ "$label" != repository || "$type" != git || "$url" != "$GITOPS_REPO_URL" ]]; then
  printf '      Secret argocd/repo-homelab: label "%s", type "%s", url "%s"; want repository, git, %s\n' "$label" "$type" "$url" "$GITOPS_REPO_URL"
  exit 1
fi
if [[ ! -r "$HL_DEPLOY_KEY" ]]; then
  printf '      Secret argocd/repo-homelab: no key file at %s to compare with\n' "$HL_DEPLOY_KEY"; exit 1
fi
have="$(field '.data.sshPrivateKey // ""' | base64 -d | sha256sum | cut -d' ' -f1)"
want="$(sha256sum < "$HL_DEPLOY_KEY" | cut -d' ' -f1)"
if [[ "$have" != "$want" ]]; then
  printf '      Secret argocd/repo-homelab: its key is not the one at %s (delete the Secret and run up)\n' "$HL_DEPLOY_KEY"; exit 1
fi
