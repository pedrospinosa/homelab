#!/usr/bin/env bash
#
# verify.sh — Knative Serving (P5-1): its controllers, the hostnames, that no
# domain is claimed by itself, and who may do what. Read-only. The serving
# path end to end, through the gateway with a token, is components/kserve's
# smoke (an InferenceService is a Knative service).

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
case "${1:-}" in --smoke*|"") ;; *) die "Unknown argument: $1" ;; esac
ns=knative-serving

available() {
  local d
  for d in activator autoscaler controller webhook net-istio-controller net-istio-webhook; do
    [[ "$(kc -n "$ns" get deploy "$d" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')" == True ]] || { echo "$d"; return 1; }
  done
}
hl_check "Knative Serving's activator, autoscaler, controller, webhook and net-istio Available" available
established() { [[ "$(kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" == True ]]; }
hl_check "CRD services.serving.knative.dev established" established services.serving.knative.dev
domain() { [[ "$(kc -n "$ns" get cm config-domain -o json | jq -c '.data | del(._example)')" == "{\"$SERVING_DOMAIN\":\"\"}" ]]; }
hl_check "a service's host is <name>.<namespace>.$SERVING_DOMAIN" domain
claims() { [[ "$(kc -n "$ns" get cm config-network -o jsonpath='{.data.autocreate-cluster-domain-claims}')" == false ]]; }
hl_check "no domain claimed by itself (autocreate-cluster-domain-claims false): a DomainMapping is routed only for a ClusterDomainClaim" claims
filled() {  # Knative's webhook fills the rules render.sh leaves out (C12)
  [[ "$(kc get mutatingwebhookconfiguration webhook.serving.knative.dev -o jsonpath='{.webhooks[0].rules[*].resources}')" == *services* ]] \
    && [[ "$(kc get validatingwebhookconfiguration validation.webhook.serving.knative.dev -o jsonpath='{.webhooks[0].rules[*].resources}')" == *services* ]]
}
hl_check "Knative's webhook filled in its resource webhooks' rules" filled
no_hpa() { [[ -z "$(kc -n "$ns" get hpa -o name)" ]]; }
hl_check "no HorizontalPodAutoscaler in knative-serving (kind has no metrics server)" no_hpa

# Who may do what, in each listed person's namespace: its default-editor
# makes Knative services there, and nowhere else (C7).
names=""
if users="$(hl_users)" && desired="$(printf '%s\n' "$users" | python3 -I "$HL_ROOT/components/dashboard/profiles.py")"; then
  names="$(jq -r '.items[].metadata.name' <<<"$desired")"
fi
KS=services.serving.knative.dev
listed() {
  [[ -n "$names" ]] || { echo "no list of who may log in, so no namespace to check"; return 1; }
  local n o e rc=0
  while read -r n; do
    e="system:serviceaccount:$n:default-editor"
    hl_can "$e" create "$KS" -n "$n" || { echo "$n: cannot create Knative services"; rc=1; }
    hl_cannot "$e" create clusterdomainclaims.networking.internal.knative.dev || { echo "$n: can claim a domain"; rc=1; }
    hl_cannot "$e" create "$KS" -n "$ns" || { echo "$n: can create in $ns"; rc=1; }
    while read -r o; do
      [[ -n "$o" && "$o" != "$n" ]] || continue
      hl_cannot "$e" create "$KS" -n "$o" || { echo "$n: can create in $o"; rc=1; }
    done <<<"$names"
  done <<<"$names"
  return "$rc"
}
hl_check "each listed person's namespace: its default-editor creates Knative services there, and is refused another's, knative-serving, and claiming a domain" listed
hops() {  # every rule in a Profile namespace that admits the gateway also admits the two hops (the MutatingAdmissionPolicy)
  local n bad=""
  for n in $(kc get ns -l app.kubernetes.io/part-of=kubeflow-profile -o jsonpath='{.items[*].metadata.name}'); do
    bad+="$(kc -n "$n" get authorizationpolicies.security.istio.io -o json | jq -r --arg n "$n" '
      .items[] | .metadata.name as $ap | .spec.rules[]? | select([.from[]? | .source.principals // [] | index("cluster.local/ns/istio-system/sa/istio-ingressgateway-service-account")] | any)
      | select(([.from[]? | .source.principals // [] | index("cluster.local/ns/knative-serving/sa/activator")] | any) | not) | "\($n)/\($ap) "')"
  done
  for n in $(kc get ns -l app.kubernetes.io/part-of=kubeflow-profile -o jsonpath='{.items[*].metadata.name}'); do
    bad+="$(kc -n "$n" get authorizationpolicies.security.istio.io -o json | jq -r --arg n "$n" '
      .items[] | select([.spec.rules[]? | .when[]? | select(.key == "source.namespace" and .values == [$n])] | any)
      | select(([.spec.rules[]? | .when[]? | select(.key == "request.headers[kubeflow-userid]" and .values == ["system:serviceaccount:\($n):*"])] | any) | not)
      | "\($n)/\(.metadata.name) (its own service accounts) "')"
  done
  [[ -z "$bad" ]] || { echo "without the hops: $bad"; return 1; }
}
hl_check "every Profile namespace's policy rule that admits the gateway admits its two hops too, and so do its own service accounts through them" hops
# Argo CD reported the Application Synced while the API server refused an
# invalid MutatingAdmissionPolicy and kept the old one (seen on platform-test).
policy_live() {
  local want got
  want="$(python3 -I -c 'import json, sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d["kind"] == "MutatingAdmissionPolicy": print(json.dumps(d["spec"]["mutations"], sort_keys=True))' "$HL_ROOT/components/knative-serving/manifests/03-cluster.yaml")"
  got="$(kc get mutatingadmissionpolicy knative-gateway-principals -o json | jq -cS '.spec.mutations')"
  [[ "$(jq -cS . <<<"$want")" == "$got" ]] || { echo "the live policy is not the rendered one"; return 1; }
}
hl_check "the live MutatingAdmissionPolicy is the rendered one" policy_live
if hl_gitops; then
  hl_check "Argo CD synced knative-serving at its branch's GitHub commit, and finds it healthy" hl_app_synced knative-serving
fi
hl_verify_done
