#!/usr/bin/env bash
#
# verify.sh — does the gateway authenticate? One `ok` or `FAIL` line per
# assertion; exit 1 if any failed. Every request goes to the host's
# GATEWAY_HTTP_PORT, the way a peer's would.
#
#   verify.sh           read-only but for one short-lived token: oauth2-proxy
#                       and cluster-jwks-proxy rolled out; the mesh sends
#                       authorization to oauth2-proxy and the gateway's
#                       CUSTOM and DENY policies are in place; through the
#                       gateway, a request without credentials gets the
#                       sign-in page (an API path a 401), a forged token a
#                       401, and a real service account token gets through
#                       (a 404: nothing is routed yet), and /oauth2/ reaches
#                       oauth2-proxy; refusals of what its service accounts
#                       hold (C7); on a GitOps profile, that Argo CD has
#                       synced this commit and finds it healthy. The token is
#                       the `default` service account's in `default`, valid
#                       ten minutes, kept in a file, never on a command line
#   verify.sh --smoke   also: a pod elsewhere reaches the API server but
#                       neither oauth2-proxy nor cluster-jwks-proxy (their
#                       NetworkPolicies admit the gateway and their own
#                       namespace). Labelled homelab.dagship.io/smoke=true,
#                       deleted on exit.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require jq curl python3
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac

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
# The mesh's external authorizer (istio's overlay declares it) is this
# component's Service.
provider() {
  kc -n istio-system get configmap istio -o jsonpath='{.data.mesh}' | python3 -I -c '
import sys, yaml
p = [x for x in yaml.safe_load(sys.stdin).get("extensionProviders", []) if x.get("name") == "oauth2-proxy"]
a = p[0]["envoyExtAuthzHttp"] if len(p) == 1 else {}
sys.exit(0 if (a.get("service"), a.get("port")) == ("oauth2-proxy.oauth2-proxy.svc.cluster.local", 80) else 1)'
}
policy() {  # policy NAME ACTION: an AuthorizationPolicy on the gateway
  kc -n istio-system get authorizationpolicy.security.istio.io "$1" -o json | jq -e --arg a "$2" '
    .spec.action == $a and .spec.selector.matchLabels.app == "istio-ingressgateway"
    and ($a != "CUSTOM" or .spec.provider.name == "oauth2-proxy")' >/dev/null
}

# code PATH [HEADER-FILE]: the HTTP code the gateway answers on the host.
code() {
  local h=()
  [[ -n "${2:-}" ]] && h=(-H "@$2")
  curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 "${h[@]}" "http://127.0.0.1:${GATEWAY_HTTP_PORT}$1"
}
is() { local want="$1" got; shift; got="$(code "$@")"; [[ "$got" == "$want" ]] || { echo "got $got"; return 1; }; }
sign_in_page() {  # oauth2-proxy's page, not Envoy's or the ext-authz error
  curl -s --noproxy '*' --max-time 10 "http://127.0.0.1:${GATEWAY_HTTP_PORT}/" | grep -q 'oauth2_proxy\|Sign in with'
}
# A token Istio cannot verify: the cluster's issuer, a key it never signed with.
forged="$tmp/forged"
python3 -I -c '
import base64, json, time
e = lambda o: base64.urlsafe_b64encode(json.dumps(o).encode()).rstrip(b"=").decode()
print("Authorization: Bearer " + e({"alg": "RS256", "kid": "hl-forged"}) + "." + e({
    "iss": "https://kubernetes.default.svc", "sub": "system:serviceaccount:kubeflow:admin",
    "aud": ["https://kubernetes.default.svc"], "exp": int(time.time()) + 600}) + ".c2lnbmF0dXJl")' > "$forged"
real="$tmp/real"
real_token() {
  local t
  t="$(kc -n default create token default --duration=10m)" || return 1
  printf 'Authorization: Bearer %s\n' "$t" > "$real"
}

hl_check "oauth2-proxy rolled out, two replicas" rolled_out oauth2-proxy deploy oauth2-proxy
hl_check "cluster-jwks-proxy rolled out" rolled_out istio-system deploy cluster-jwks-proxy
hl_check "oauth2-proxy enforces the restricted Pod Security standard" restricted oauth2-proxy
hl_check "the mesh's external authorizer oauth2-proxy is oauth2-proxy.oauth2-proxy.svc.cluster.local:80" provider
hl_check "the gateway sends requests without an Authorization header to oauth2-proxy (CUSTOM)" policy istio-ingressgateway-oauth2-proxy CUSTOM
hl_check "the gateway refuses requests without a verified JWT (DENY)" policy istio-ingressgateway-require-jwt DENY
hl_check "refused: no credentials, / gets the sign-in page (403)" is 403 /
hl_check "it is oauth2-proxy's sign-in page" sign_in_page
hl_check "refused: no credentials, an API path gets 401" is 401 /apis/v1beta1/healthz
hl_check "refused: a forged service account token gets 401" is 401 /apis/v1beta1/healthz "$forged"
passes() { real_token && is 404 /apis/v1beta1/healthz "$real"; }
hl_check "a service account token passes (404: nothing routed yet)" passes
hl_check "/oauth2/ reaches oauth2-proxy without credentials" is 200 /oauth2/sign_in
# C7: what each service account holds, and what it does not.
PROXY="system:serviceaccount:oauth2-proxy:oauth2-proxy"
JWKS="system:serviceaccount:istio-system:cluster-jwks-proxy"
hl_check "refused: oauth2-proxy's ServiceAccount reads Secrets in its namespace" hl_cannot "$PROXY" get secrets -n oauth2-proxy
hl_check "cluster-jwks-proxy's ServiceAccount reads the cluster's signing keys" hl_can "$JWKS" get /openid/v1/jwks
hl_check "refused: cluster-jwks-proxy's ServiceAccount reads Secrets in istio-system" hl_cannot "$JWKS" get secrets -n istio-system
if hl_gitops; then
  hl_check "Argo CD synced oauth2-proxy at its branch's GitHub commit, and finds it healthy" hl_app_synced oauth2-proxy
fi

if (( smoke )); then
  pod=hl-smoke-oauth2-proxy ns=hl-smoke-oauth2-proxy
  cleanup() {
    kc delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    rm -rf "$tmp"
  }
  trap cleanup EXIT
  kc delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kc wait --for=delete "namespace/$ns" --timeout=120s >/dev/null 2>&1 || true
  # Each curl prints its HTTP code, 000 when no answer came. Expanded in the pod.
  # shellcheck disable=SC2016
  probe='for u in https://kubernetes.default.svc/healthz http://oauth2-proxy.oauth2-proxy/ping http://cluster-jwks-proxy.istio-system/openid/v1/jwks; do printf "%s " "$(curl -sk -o /dev/null -w "%{http_code}" --max-time 5 "$u")"; done; echo; true'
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
    [[ "$out" =~ ^[1-5][0-9][0-9]\ 000\ 000 ]] || { echo "$out"; return 1; }
  }
  hl_check "smoke: a pod outside the mesh is admitted" admitted
  (( HL_LAST_OK )) && hl_check "smoke: it reaches the API server, and neither oauth2-proxy nor cluster-jwks-proxy (refused: only the gateway is their client)" kept_out
fi

hl_verify_done
