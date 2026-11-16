#!/usr/bin/env bash
#
# install.sh — oauth2-proxy, and the gateway's authentication (P4-2). Server-
# side apply, nothing fetched, safe to re-run.
#
# Secret oauth2-proxy (D5, never in git): the OIDC client ID Dex knows
# oauth2-proxy by, a random client secret Dex's install copies, and a random
# cookie secret. Generated here, handed to kubectl on stdin, never printed or
# put on a command line; kept if present, so re-running changes nothing.
# Created anew (it was deleted, to rotate it), it restarts oauth2-proxy, whose
# pods read it only at start. drift.sh checks its shape.
#
# Secret oauth2-proxy-users: who may log in (P4-3), the emails on the
# untracked list at HL_USERS (hl_users), set from it on every run; a change
# restarts oauth2-proxy. The list is never printed.
#
# ConfigMap oauth2-proxy-platform: Dex's issuer on this cluster,
# PLATFORM_URL/dex, which the tokens oauth2-proxy accepts must name.
#
# On a GITOPS=1 profile the namespace is applied first, so the Secret can be
# created before Argo CD syncs the rest (C13). Elsewhere the files are applied
# in order: oauth2-proxy and cluster-jwks-proxy roll out before the gateway's
# policies send requests to the one and make istiod fetch keys from the other
# (a failed fetch refuses every token for a minute).

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/oauth2-proxy/manifests"

users="$(hl_users)" || die "oauth2-proxy: fix the list of who may log in first"
[[ -n "${PLATFORM_URL:-}" ]] || die "oauth2-proxy: profile '$HL_PROFILE' sets no PLATFORM_URL"
hl_apply -f "$m/01-namespace.yaml" >/dev/null
restart=0
if kc -n oauth2-proxy get secret oauth2-proxy >/dev/null 2>&1; then
  ok "oauth2-proxy: Secret oauth2-proxy present, kept"
else
  python3 -I -c '
import base64, json, secrets
b64 = lambda s: base64.b64encode(s.encode()).decode()
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                  "metadata": {"name": "oauth2-proxy", "namespace": "oauth2-proxy"},
                  "data": {"client-id": b64("kubeflow-oidc-authservice"),
                           "client-secret": b64(secrets.token_urlsafe(32)),
                           # 32 characters: oauth2-proxy takes 16, 24 or 32 bytes for AES.
                           "cookie-secret": b64(secrets.token_hex(16))}}))' \
    | kc create -f - >/dev/null
  ok "oauth2-proxy: Secret oauth2-proxy created (random client and cookie secrets)"
  restart=1
fi
# Who may log in: the list, as it is now, every time.
want="$(printf '%s\n' "$users" | sha256sum | cut -d' ' -f1)"
# Missing reads as different; an API error then stops the apply below.
have="$(kc -n oauth2-proxy get secret oauth2-proxy-users -o jsonpath='{.data.emails}' 2>/dev/null | base64 -d | sha256sum | cut -d' ' -f1)" || have=""
if [[ "$have" != "$want" ]]; then
  printf '%s\n' "$users" | python3 -I -c '
import base64, json, sys
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                  "metadata": {"name": "oauth2-proxy-users", "namespace": "oauth2-proxy"},
                  "data": {"emails": base64.b64encode(sys.stdin.read().encode()).decode()}}))' \
    | hl_apply -f - >/dev/null
  ok "oauth2-proxy: Secret oauth2-proxy-users set from $HL_USERS ($(wc -l <<<"$users") people)"
  restart=1
else
  ok "oauth2-proxy: Secret oauth2-proxy-users matches $HL_USERS"
fi
# Dex's issuer on this cluster (see components/dex/README.md).
issuer="$PLATFORM_URL/dex"
if [[ "$(kc -n oauth2-proxy get configmap oauth2-proxy-platform -o jsonpath='{.data.OIDC_ISSUER_URL}' 2>/dev/null || true)" != "$issuer" ]]; then
  kc -n oauth2-proxy create configmap oauth2-proxy-platform --from-literal=OIDC_ISSUER_URL="$issuer" --dry-run=client -o yaml \
    | hl_apply -f - >/dev/null
  ok "oauth2-proxy: ConfigMap oauth2-proxy-platform: Dex's issuer is $issuer"
  restart=1
fi
# Running pods read these at start: a changed one needs new pods.
if (( restart )) && kc -n oauth2-proxy get deploy oauth2-proxy >/dev/null 2>&1; then
  kc -n oauth2-proxy rollout restart deploy/oauth2-proxy >/dev/null
  kc -n oauth2-proxy rollout status deploy/oauth2-proxy --timeout=600s >/dev/null || die "oauth2-proxy: it did not finish restarting"
  ok "oauth2-proxy: restarted onto its new Secrets"
fi

if hl_gitops; then
  hl_app_install oauth2-proxy
  exit
fi
hl_restore_replicas "$m/02-oauth2-proxy.yaml" "$m/03-cluster-jwks-proxy.yaml"
hl_apply -f "$m/02-oauth2-proxy.yaml" >/dev/null
hl_apply -f "$m/03-cluster-jwks-proxy.yaml" >/dev/null
kc -n oauth2-proxy rollout status deploy/oauth2-proxy --timeout=600s >/dev/null || die "oauth2-proxy: it did not finish rolling out"
kc -n istio-system rollout status deploy/cluster-jwks-proxy --timeout=600s >/dev/null || die "oauth2-proxy: cluster-jwks-proxy did not finish rolling out"
hl_apply -f "$m/04-gateway-auth.yaml" >/dev/null
ok "oauth2-proxy: ready; the gateway authenticates every request"
