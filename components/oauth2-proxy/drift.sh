#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: the Secret
# install.sh creates (D5). Exit 0 when it is as install.sh would leave it
# (the client ID Dex knows, a client secret, a cookie secret oauth2-proxy can
# use), 1 when it is missing or not, 2 when the cluster cannot be asked.
# Read-only; never prints a secret, only the shape.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq

ef="$(mktemp)"; trap 'rm -f "$ef"' EXIT
if ! j="$(kc -n oauth2-proxy get secret oauth2-proxy -o json 2>"$ef")"; then
  if grep -q NotFound "$ef"; then printf '      Secret oauth2-proxy/oauth2-proxy: missing (install.sh creates it)\n'; exit 1; fi
  err "oauth2-proxy drift: cannot read Secret oauth2-proxy/oauth2-proxy"; exit 2
fi
# What is wrong, by name, never by value.
why="$(jq -r '.data as $d
  | ($d["client-id"] // "" | @base64d) as $id
  | ($d["client-secret"] // "" | @base64d | length) as $cs
  | ($d["cookie-secret"] // "" | @base64d | length) as $ck
  | [ (if $id != "kubeflow-oidc-authservice" then "client-id is not kubeflow-oidc-authservice" else empty end),
      (if $cs == 0 then "client-secret is empty" else empty end),
      (if [16, 24, 32] | index($ck) | not then "cookie-secret is not 16, 24 or 32 bytes" else empty end) ]
  | join("; ")' <<<"$j")"
if [[ -n "$why" ]]; then
  printf '      Secret oauth2-proxy/oauth2-proxy: %s (delete it and run up)\n' "$why"; exit 1
fi
