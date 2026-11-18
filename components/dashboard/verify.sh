#!/usr/bin/env bash
#
# verify.sh — the dashboard, the Profiles, and the walls between them. One
# `ok` or `FAIL` line per assertion; exit 1 if any failed. Requests go to the
# host's GATEWAY_HTTP_PORT, the way a peer's would.
#
#   verify.sh           read-only but for one short-lived token: the
#                       dashboard, the Profile controller and the PodDefaults
#                       webhook rolled out, the webhook's CA injected; each
#                       listed person has their Profile (P4-4), its
#                       namespace annotated with and bound to them, and its
#                       Istio policy (lib.sh); every Profile's namespace
#                       enforces Pod Security baseline or stricter; refused
#                       for each listed person: changing their namespace
#                       (its Pod Security label), making a Profile, pods in
#                       kubeflow; through the gateway, a token reaches the
#                       dashboard as itself, the dashboard's API beyond what
#                       its pages call is refused (any case), among it
#                       making a Profile and listing namespaces or owners,
#                       and /kfam/ is not routed; what its service accounts
#                       may not do (C7); on a GitOps profile, that Argo CD
#                       has synced this commit and finds it healthy. The
#                       token is the `default` service account's in
#                       `default`, valid ten minutes, kept in a file, never
#                       on a command line
#   verify.sh --smoke   also, with a throwaway Profile owned by a throwaway
#                       service account (whose token is then that person's
#                       login): its namespace, Pod Security and the owner's
#                       pods (a privileged one refused); a PodDefault
#                       applied by the webhook; through the gateway, the
#                       owner reaches a backend in the namespace and another
#                       identity is refused, the dashboard lists the
#                       namespace for the owner alone, and only the owner
#                       adds or removes a contributor; a pod in it reaches
#                       neither the dashboard, KFAM nor the PodDefaults
#                       webhook directly. Labelled
#                       homelab.dagship.io/smoke=true, deleted on exit.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/dashboard/lib.sh
source "$(dirname "$0")/lib.sh"
# shellcheck source=components/kfp-multi-user/lib.sh
source "$HL_ROOT/components/kfp-multi-user/lib.sh"
hl_load_profile
hl_require jq curl python3
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/dashboard"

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
ca_injected() {
  [[ -n "$(kc get mutatingwebhookconfiguration poddefaults-webhook-mutating-webhook-configuration -o jsonpath='{.webhooks[0].clientConfig.caBundle}')" ]]
}

# The Profiles the list asks for. A list that cannot be read fails every
# check that needs it, rather than passing them.
desired=""
if users="$(hl_users)"; then desired="$(printf '%s\n' "$users" | python3 -I "$here/profiles.py")" || desired=""; fi
listed() {
  local pairs n o
  pairs="$(dashboard_pairs "$desired")" || return 1
  while IFS=$'\t' read -r n o; do dashboard_made "$n" "$o" || { echo "$n"; return 1; }; done <<<"$pairs"
}
# Every Profile's namespace, the list's or not: Pod Security at least
# baseline, without which anyone who may create a pod there owns the node.
pod_security() {
  local weak
  weak="$(dashboard_weak_namespaces)" || return 1
  [[ -z "$weak" ]] || { echo "$weak"; return 1; }
}
# What a Profile's owner may not do: change their namespace (so its Pod
# Security label), make a Profile, or run pods in kubeflow.
owners_kept_in() {
  local pairs n o
  pairs="$(dashboard_pairs "$desired")" || return 1
  while IFS=$'\t' read -r n o; do
    hl_cannot "$o" patch "namespaces/$n" && hl_cannot "$o" create profiles.kubeflow.org \
      && hl_cannot "$o" create pods -n kubeflow && hl_can "$o" create pods -n "$n" || return 1
  done <<<"$pairs"
}

# The gateway, as oauth2-proxy's verify asks it.
code() {
  local h=()
  [[ -n "${2:-}" ]] && h=(-H "@$2")
  curl -s --path-as-is --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 "${h[@]}" "http://127.0.0.1:${GATEWAY_HTTP_PORT}$1"
}
body() {  # body PATH HEADER-FILE [CURL-ARGS...]
  local path="$1" hf="$2"; shift 2
  curl -s --path-as-is --noproxy '*' --max-time 10 -H "@$hf" "$@" "http://127.0.0.1:${GATEWAY_HTTP_PORT}$path"
}
token() {  # token SERVICE-ACCOUNT FILE: an Authorization header for default/SERVICE-ACCOUNT, valid ten minutes
  local t
  t="$(kc -n default create token "$1" --duration=10m)" || return 1
  printf 'Authorization: Bearer %s\nContent-Type: application/json\n' "$t" > "$2"
}
real="$tmp/real"
dashboard() {
  token default "$real" && [[ "$(code / "$real")" == 200 ]] \
    && body / "$real" | grep -q '<title>Kubeflow Central Dashboard</title>'
}
as_itself() {
  body /api/workgroup/env-info "$real" | jq -e '.user == "system:serviceaccount:default:default" and .namespaces == [] and .isClusterAdmin == false' >/dev/null
}
REFUSAL="refused by the platform (components/dashboard)"
refused_calls() {
  local p got
  [[ -s "$real" ]] || token default "$real" || return 1
  for p in "POST /api/workgroup/create" "POST /API/Workgroup/Create" "POST /api/workgroup/create/" \
           "GET /api/workgroup/get-all-namespaces" "GET /api/workgroup/Get-All-Namespaces" "DELETE /api/workgroup/nuke-self" \
           "GET /api/namespaces" "GET /Api/Namespaces" "GET /api/metrics" "GET /api"; do
    got="$(body "${p#* }" "$real" -X "${p%% *}" -d '{"namespace":"hl-verify-squat","user":"hl-verify@example.invalid"}' -w ' %{http_code}')"
    [[ "$got" == "$REFUSAL 403" ]] || { echo "$p: $got"; return 1; }
  done
  if kc get profiles.kubeflow.org hl-verify-squat >/dev/null 2>&1; then
    kc delete profiles.kubeflow.org hl-verify-squat --wait=false >/dev/null 2>&1 || true
    echo "a Profile was made"; return 1
  fi
}
# Nothing routes /kfam/ on the gateway: it falls to the dashboard's pages.
kfam_unrouted() {
  [[ -s "$real" ]] || token default "$real" || return 1
  body /kfam/v1/bindings "$real" | grep -q '<title>Kubeflow Central Dashboard</title>'
}

hl_check "the dashboard, the Profile controller and the PodDefaults webhook rolled out" rolled_out kubeflow deploy dashboard profiles-deployment poddefaults-webhook-deployment
hl_check "cert-manager injected the PodDefaults webhook's CA" ca_injected
hl_check "each listed person has their Profile, a namespace bound to them, and its gateway policy (P4-4)" listed
hl_check "every Profile's namespace enforces Pod Security baseline or stricter" pod_security
walled() {
  local open
  open="$(dashboard_open_namespaces)" || return 1
  [[ -z "$open" ]] || { echo "without NetworkPolicy $DASHBOARD_WALL as install.sh makes it: ${open//$'\n'/ }"; return 1; }
}
hl_check "every Profile's namespace walls its pods labelled out of the mesh from other namespaces (NetworkPolicy $DASHBOARD_WALL)" walled
hl_check "refused for each listed person: changing their namespace, making a Profile, pods in kubeflow" owners_kept_in
hl_check "through the gateway, a token reaches the dashboard" dashboard
(( HL_LAST_OK )) && hl_check "the dashboard sees the token's identity, with no namespace of its own" as_itself
hl_check "refused: the dashboard's API beyond what its pages call: making a Profile, listing namespaces or owners, deleting one's own Profile (in any case)" refused_calls
hl_check "refused: KFAM through the gateway (no route; only the dashboard calls it)" kfam_unrouted
DASH="system:serviceaccount:kubeflow:dashboard"
HOOK="system:serviceaccount:kubeflow:poddefaults-webhook-service-account"
dash_kept() { hl_cannot "$DASH" get secrets -n kubeflow && hl_cannot "$DASH" create pods -n kubeflow && hl_cannot "$DASH" create profiles.kubeflow.org; }
hl_check "refused: the dashboard's ServiceAccount reads Secrets, creates pods or Profiles (C7)" dash_kept
hl_check "refused: the PodDefaults webhook's ServiceAccount reads Secrets (C7)" hl_cannot "$HOOK" get secrets -n kubeflow
if hl_gitops; then
  hl_check "Argo CD synced dashboard at its branch's GitHub commit, and finds it healthy" hl_app_synced dashboard
fi

if (( smoke )); then
  ns=hl-smoke-dashboard owner_sa=hl-smoke-dashboard-owner
  OWNER="system:serviceaccount:default:$owner_sa"
  cleanup() {
    # The route goes now: while it exists the gateway routes something
    # (Dex's uninstall refuses); the Profile, so the dashboard's uninstall
    # does not refuse.
    kc -n "$ns" delete virtualservice.networking.istio.io "$ns" --ignore-not-found --wait=true >/dev/null 2>&1 || true
    kc delete profiles.kubeflow.org "$ns" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
    kc -n default delete serviceaccount "$owner_sa" --ignore-not-found >/dev/null 2>&1 || true
    # Where Kubeflow Pipelines is installed, its profile controller gave the
    # namespace a store user, which outlives it (components/kfp-multi-user).
    # Deleted once the namespace is gone: one deleted earlier comes back.
    if kc -n kubeflow get deploy kubeflow-pipelines-profile-controller >/dev/null 2>&1; then
      kfp_store_forget "$ns"
    fi
    rm -rf "$tmp"
  }
  trap cleanup EXIT
  cleanup; mkdir -m 700 "$tmp"
  kc wait --for=delete "namespace/$ns" --timeout=120s >/dev/null 2>&1 || true
  # A Profile owned by a service account: its token is then the owner's
  # login at the gateway (kubeflow-userid is the token's subject).
  profile() {
    kc -n default create serviceaccount "$owner_sa" >/dev/null || return 1
    kc -n default label serviceaccount "$owner_sa" homelab.dagship.io/smoke=true >/dev/null || return 1
    kc create -f - >/dev/null <<YAML || return 1
apiVersion: kubeflow.org/v1
kind: Profile
metadata:
  name: $ns
  labels: {homelab.dagship.io/smoke: "true"}
spec:
  owner: {kind: User, name: "$OWNER"}
YAML
    local i
    for (( i = 0; i < 60; i++ )); do dashboard_made "$ns" "$OWNER" && return 0; sleep 2; done
    return 1
  }
  hl_check "smoke: a Profile gets its namespace, the owner's binding and gateway policy" profile
  if (( HL_LAST_OK )); then
    labelled() {
      kc get namespace "$ns" -o json | jq -e '.metadata.labels["pod-security.kubernetes.io/enforce"] == "baseline"
        and .metadata.labels["app.kubernetes.io/part-of"] == "kubeflow-profile" and .metadata.labels["istio-injection"] == "enabled"' >/dev/null
    }
    hl_check "smoke: its namespace enforces Pod Security baseline, in the mesh" labelled
    # Server-side dry runs as the owner: admission (the PodDefaults webhook,
    # Pod Security) runs, nothing is created.
    as_owner() { kc --as="$OWNER" -n "$ns" create --dry-run=server -o json -f - 2>&1; }
    owner_pods() {
      local out
      cat > "$tmp/plain.yaml" <<YAML
apiVersion: v1
kind: Pod
metadata: {name: hl-smoke-plain}
spec:
  containers: [{name: main, image: $SMOKE_KUBECTL_IMAGE}]
YAML
      cat > "$tmp/privileged.yaml" <<YAML
apiVersion: v1
kind: Pod
metadata: {name: hl-smoke-privileged}
spec:
  containers:
  - {name: main, image: $SMOKE_KUBECTL_IMAGE, securityContext: {privileged: true}}
YAML
      out="$(as_owner < "$tmp/plain.yaml")" || { echo "$out"; return 1; }
      jq -e '.kind == "Pod"' >/dev/null <<<"$out" || { echo "$out"; return 1; }
      out="$(as_owner < "$tmp/privileged.yaml")" && { echo "admitted"; return 1; }
      grep -q 'violates PodSecurity' <<<"$out" || { echo "$out"; return 1; }
    }
    hl_check "smoke: the owner creates pods there, and is refused a privileged one (Pod Security)" owner_pods
    poddefault() {
      kc -n "$ns" create -f - >/dev/null <<'YAML' || return 1
apiVersion: kubeflow.org/v1alpha1
kind: PodDefault
metadata: {name: hl-smoke}
spec:
  desc: hl smoke
  selector: {matchLabels: {hl-smoke-poddefault: "true"}}
  env: [{name: HL_SMOKE, value: applied}]
YAML
      as_owner <<YAML | jq -e '.spec.containers[0].env | any(.name == "HL_SMOKE" and .value == "applied")' >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: hl-smoke-poddefault, labels: {hl-smoke-poddefault: "true"}}
spec:
  containers: [{name: main, image: $SMOKE_KUBECTL_IMAGE}]
YAML
    }
    hl_check "smoke: the PodDefaults webhook applies a PodDefault to the owner's pod" poddefault
    # A backend in the namespace that echoes the identity it is given, routed
    # on the gateway: the owner reaches it, another identity does not.
    echo_py="$(jq -Rn --arg c 'from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def do_GET(s):
        b = "".join(f"{k.lower()}: {v}\n" for k, v in s.headers.items() if k.lower() == "kubeflow-userid").encode()
        s.send_response(200); s.send_header("content-length", str(len(b))); s.end_headers(); s.wfile.write(b)
HTTPServer(("", 8080), H).serve_forever()' '$c')"
    own="$tmp/owner"
    walls() {
      kc -n "$ns" create -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata: {name: echo, labels: {app: echo}}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: main
    image: $SMOKE_KUBECTL_IMAGE
    command: [python3, -c, $echo_py]
    readinessProbe: {tcpSocket: {port: 8080}, periodSeconds: 1}
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
---
apiVersion: v1
kind: Service
metadata: {name: echo}
spec:
  selector: {app: echo}
  ports: [{name: http, port: 80, targetPort: 8080}]
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata: {name: $ns, labels: {homelab.dagship.io/smoke: "true"}}
spec:
  gateways: [kubeflow/kubeflow-gateway]
  hosts: ["*"]
  http:
  - match: [{uri: {prefix: /$ns/}}]
    route: [{destination: {host: echo.$ns.svc.cluster.local, port: {number: 80}}}]
YAML
      kc -n "$ns" wait --for=condition=Ready pod/echo --timeout=180s >/dev/null || return 1
      token "$owner_sa" "$own" && token default "$real" || return 1
      local got i
      for (( i = 0; i < 45; i++ )); do  # until the gateway routes to the backend
        got="$(body "/$ns/" "$own")"
        [[ "$got" == kubeflow-userid:* ]] && break; sleep 2
      done
      [[ "$got" == "kubeflow-userid: $OWNER" ]] || { echo "owner: $got"; return 1; }
      got="$(body "/$ns/" "$real" -w ' %{http_code}')"
      [[ "$got" == "RBAC: access denied 403" ]] || { echo "other: $got"; return 1; }
    }
    hl_check "smoke: through the gateway the owner reaches a backend in their namespace, and another identity is refused (403)" walls
    listing() {
      body /api/workgroup/env-info "$own" | jq -e --arg ns "$ns" '.namespaces == [{namespace: $ns, role: "owner", user: .user}]' >/dev/null \
        && body /api/workgroup/env-info "$real" | jq -e '.namespaces == []' >/dev/null
    }
    (( HL_LAST_OK )) && hl_check "smoke: the dashboard lists the namespace for its owner, and for no one else" listing
    # Contributors and (dashboard 2.0.1) viewers, through the dashboard to
    # KFAM (cluster-admin): another identity cannot add one, nor remove one;
    # the owner can do both, and a viewer is bound to kubeflow-view.
    bindings() { kc -n "$ns" get rolebindings,authorizationpolicies.security.istio.io -o name | LC_ALL=C sort; }
    grantee() {  # grantee ROLE KIND: KIND (contributor or viewer) added, removed, with ROLE
      local role="$1" kind="$2" before got c='{"contributor":"hl-smoke-contributor@example.invalid"}'
      before="$(bindings)" || return 1
      got="$(body "/api/workgroup/add-$kind/$ns" "$real" -X POST -d "$c" -o /dev/null -w '%{http_code}')"
      [[ "$got" != 2* && "$(bindings)" == "$before" ]] || { echo "another identity added a $kind: $got"; return 1; }
      got="$(body "/api/workgroup/add-$kind/$ns" "$own" -X POST -d "$c" -o /dev/null -w '%{http_code}')"
      [[ "$got" == 200 && "$(bindings)" != "$before" ]] || { echo "the owner could not add a $kind: $got"; return 1; }
      got="$(kc -n "$ns" get rolebindings -o json | jq -r '[.items[] | select(.subjects // [] | any(.name == "hl-smoke-contributor@example.invalid")) | .roleRef.name] | join(",")')"
      [[ "$got" == "$role" ]] || { echo "a $kind is bound to '$got', not $role"; return 1; }
      got="$(body "/api/workgroup/remove-$kind/$ns" "$real" -X DELETE -d "$c" -o /dev/null -w '%{http_code}')"
      [[ "$got" != 2* && "$(bindings)" != "$before" ]] || { echo "another identity removed a $kind: $got"; return 1; }
      got="$(body "/api/workgroup/remove-$kind/$ns" "$own" -X DELETE -d "$c" -o /dev/null -w '%{http_code}')"
      [[ "$got" == 200 && "$(bindings)" == "$before" ]] || { echo "the owner could not remove a $kind: $got"; return 1; }
    }
    (( HL_LAST_OK )) && hl_check "smoke: refused: another identity adding or removing a contributor through the dashboard; the owner does both" grantee kubeflow-edit contributor
    (( HL_LAST_OK )) && hl_check "smoke: refused: another identity adding or removing a viewer through the dashboard; the owner does both, bound to kubeflow-view" grantee kubeflow-view viewer
    # Each curl prints its HTTP code, 000 when no answer came. Expanded in the pod.
    # shellcheck disable=SC2016
    probe='for u in https://kubernetes.default.svc/healthz http://dashboard.kubeflow/healthz http://profiles-kfam.kubeflow:8081/metrics https://poddefaults-webhook-service.kubeflow/apply-poddefault; do printf "%s " "$(curl -sk -o /dev/null -w "%{http_code}" --max-time 5 "$u")"; done; echo; true'
    cmd="$(jq -Rn --arg c "$probe" '$c')"
    kept_out() {
      kc -n "$ns" create -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata:
  name: probe
  annotations: {sidecar.istio.io/inject: "false"}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: main
    image: $SMOKE_KUBECTL_IMAGE
    command: [sh, -c, $cmd]
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
YAML
      local i phase out
      for (( i = 0; i < 60; i++ )); do
        phase="$(kc -n "$ns" get pod probe -o jsonpath='{.status.phase}')"
        [[ "$phase" == Succeeded || "$phase" == Failed ]] && break; sleep 3
      done
      [[ "$phase" == Succeeded ]] || return 1
      out="$(kc -n "$ns" logs probe)"
      [[ "$out" =~ ^[1-5][0-9][0-9]\ 000\ 000\ 000 ]] || { echo "$out"; return 1; }
    }
    hl_check "smoke: a pod in the namespace reaches the API server, and neither the dashboard, KFAM nor the PodDefaults webhook directly" kept_out
  fi
fi

hl_verify_done
