#!/usr/bin/env bash
#
# verify.sh — is Dex up, and does a login go where it should? One `ok` or
# `FAIL` line per assertion; exit 1 if any failed. Requests go to the host's
# GATEWAY_HTTP_PORT, as a browser's would.
#
#   verify.sh           read-only: Dex rolled out under the restricted Pod
#                       Security standard; its discovery document, through
#                       the gateway, names this cluster's issuer,
#                       PLATFORM_URL/dex; the upstream default login does not exist
#                       (P4-3: no password database, so neither the password
#                       form nor user@example.com); a login started at
#                       oauth2-proxy ends at GitHub's authorization page, for
#                       this cluster's OAuth app and PLATFORM_URL/dex/callback;
#                       oauth2-proxy admits only the listed emails; refusals
#                       of what Dex's service account holds (C7); on a GitOps
#                       profile, that Argo CD has synced this commit and finds
#                       it healthy
#   verify.sh --smoke   also: a pod elsewhere reaches the API server and not
#                       Dex (its NetworkPolicies admit the gateway, istiod
#                       and oauth2-proxy). Labelled homelab.dagship.io/smoke=true,
#                       deleted on exit.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq curl python3
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
ISSUER="$PLATFORM_URL/dex"   # this cluster's (render.sh)
GW="http://127.0.0.1:${GATEWAY_HTTP_PORT}"
oauth="$HL_GITHUB_OAUTH_DIR/github-oauth-$CLUSTER_NAME.env"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
chmod 700 "$tmp"

rolled_out() {  # namespace kind name...: replicas set, all updated and available, generation observed
  local ns="$1" kind="$2" n; shift 2
  for n in "$@"; do
    kc -n "$ns" get "$kind" "$n" -o json | jq -e '
      (.spec.replicas // 0) as $want | $want > 0
      and (.status.replicas // 0) == $want and (.status.updatedReplicas // 0) == $want
      and (.status.availableReplicas // 0) == $want
      and .metadata.generation == (.status.observedGeneration // 0)' >/dev/null || return 1
  done
}
restricted() { [[ "$(kc get ns "$1" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" == restricted ]]; }
discovery() {
  curl -s --noproxy '*' --max-time 10 "$GW/dex/.well-known/openid-configuration" | jq -e --arg i "$ISSUER" '.issuer == $i' >/dev/null
}
code() { curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 "$@"; }
# P4-3: Dex has no password database, so its password connector, where
# upstream's user@example.com logged in, does not exist (with it, this
# request is a 302 to the password form), and a login offers GitHub alone.
no_password_login() {
  local q="client_id=kubeflow-oidc-authservice&redirect_uri=%2Foauth2%2Fcallback&response_type=code&scope=openid+email&state=hl-verify"
  local got
  got="$(code "$GW/dex/auth/local?$q")"; [[ "$got" == 404 || "$got" == 400 ]] || { echo "GET local: $got"; return 1; }
  got="$(curl -s --noproxy '*' -o /dev/null -w '%{redirect_url}' --max-time 10 "$GW/dex/auth?$q")"
  [[ "$got" == "$GW/dex/auth/github?"* ]] || { echo "GET auth: $got"; return 1; }
}
# A login, followed hop by hop from oauth2-proxy's start to the first URL
# outside the gateway, which must be GitHub's authorization page for this
# cluster's app, sending people back to PLATFORM_URL/dex/callback.
to_github() {
  local url="$GW/oauth2/start?rd=%2F" next i
  for (( i = 0; i < 6; i++ )); do
    next="$(curl -s --noproxy '*' -o /dev/null -b "$tmp/jar" -c "$tmp/jar" -w '%{redirect_url}' --max-time 10 "$url")"
    [[ -n "$next" ]] || { echo "no redirect from $url"; return 1; }
    [[ "$next" == "$GW"* ]] || break
    url="$next"
  done
  python3 -I - "$next" "$oauth" "$PLATFORM_URL/dex/callback" <<'PY'
import re, sys, urllib.parse as u
url, oauth, callback = sys.argv[1:]
p = u.urlparse(url); q = u.parse_qs(p.query)
ids = [m.group(1) for m in (re.fullmatch(r"GITHUB_CLIENT_ID=[\"']?([^\"'\s]+)[\"']?", l.strip()) for l in open(oauth)) if m]
ok = (p.scheme, p.netloc, p.path) == ("https", "github.com", "/login/oauth/authorize") \
     and q.get("client_id") == ids and q.get("redirect_uri") == [callback]
sys.exit(0 if ok else f"ended at {p.scheme}://{p.netloc}{p.path}, client_id {'matches' if q.get('client_id') == ids else 'differs'}, redirect_uri {q.get('redirect_uri')}")
PY
}
# P4-3: oauth2-proxy admits the listed emails, not every address Dex vouches for.
listed_only() {
  local cfg
  cfg="$(kc -n oauth2-proxy get configmap oauth2-proxy -o jsonpath='{.data.oauth2_proxy\.cfg}')" || return 1
  grep -q '^authenticated_emails_file = "/etc/oauth2_proxy/users/emails"$' <<<"$cfg" && ! grep -q '^email_domains' <<<"$cfg"
}
DEX="system:serviceaccount:auth:dex"

hl_check "Dex rolled out, two replicas" rolled_out auth deploy dex
hl_check "auth enforces the restricted Pod Security standard" restricted auth
hl_check "Dex's discovery document, through the gateway, names $ISSUER" discovery
hl_check "refused: the upstream default login (no password database: user@example.com cannot log in)" no_password_login
hl_check "a login goes to GitHub, for this cluster's OAuth app and $PLATFORM_URL/dex/callback" to_github
hl_check "oauth2-proxy admits only the emails on the list (no email_domains)" listed_only
# C7: what Dex's service account holds, and what it does not.
hl_check "Dex's ServiceAccount manages its own storage (dex.coreos.com)" hl_can "$DEX" create authcodes.dex.coreos.com -n auth
hl_check "Dex's ServiceAccount creates CRDs (upstream: its storage makes its own)" hl_can "$DEX" create customresourcedefinitions
dex_refused() {
  hl_cannot "$DEX" get secrets -n auth && hl_cannot "$DEX" update customresourcedefinitions \
    && hl_cannot "$DEX" delete customresourcedefinitions && hl_cannot "$DEX" create pods -n auth
}
hl_check "refused: Dex's ServiceAccount reads Secrets, changes or deletes CRDs, or creates pods" dex_refused
if hl_gitops; then
  hl_check "Argo CD synced dex at its branch's GitHub commit, and finds it healthy" hl_app_synced dex
fi

if (( smoke )); then
  pod=hl-smoke-dex ns=hl-smoke-dex
  cleanup() {
    kc delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    rm -rf "$tmp"
  }
  trap cleanup EXIT
  kc delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kc wait --for=delete "namespace/$ns" --timeout=120s >/dev/null 2>&1 || true
  # Each curl prints its HTTP code, 000 when no answer came. Expanded in the pod.
  # shellcheck disable=SC2016
  probe='for u in https://kubernetes.default.svc/healthz http://dex.auth:5556/dex/healthz; do printf "%s " "$(curl -sk -o /dev/null -w "%{http_code}" --max-time 5 "$u")"; done; echo; true'
  cmd="$(jq -Rn --arg c "$probe" '$c')"  # a JSON string is a YAML one
  admitted() {
    kc create namespace "$ns" >/dev/null && kc label namespace "$ns" homelab.dagship.io/smoke=true >/dev/null || return 1
    kc create -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $ns
  labels:
    homelab.dagship.io/smoke: "true"
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    seccompProfile: {type: RuntimeDefault}
  containers:
  - name: main
    image: $SMOKE_KUBECTL_IMAGE
    command: [sh, -c, $cmd]
    securityContext:
      allowPrivilegeEscalation: false
      capabilities: {drop: [ALL]}
YAML
  }
  kept_out() {
    local i phase out
    for (( i = 0; i < 60; i++ )); do
      phase="$(kc -n "$ns" get pod "$pod" -o jsonpath='{.status.phase}')"
      [[ "$phase" == Succeeded || "$phase" == Failed ]] && break; sleep 3
    done
    [[ "$phase" == Succeeded ]] || return 1
    out="$(kc -n "$ns" logs "$pod")"
    [[ "$out" =~ ^[1-5][0-9][0-9]\ 000 ]] || { echo "$out"; return 1; }
  }
  hl_check "smoke: a pod outside the mesh is admitted" admitted
  (( HL_LAST_OK )) && hl_check "smoke: it reaches the API server and not Dex (refused: only the gateway, istiod and oauth2-proxy are its clients)" kept_out
fi

hl_verify_done
