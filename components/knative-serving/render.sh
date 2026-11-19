#!/usr/bin/env bash
#
# render.sh — regenerate components/knative-serving/manifests/ (spec P5-1),
# from the Kubeflow Community Distribution at KUBEFLOW_DIST_VERSION:
# common/knative/knative-serving/overlays/gateways, Knative Serving with
# net-istio, routing on the Kubeflow gateway (components/istio) and on the
# cluster-local gateway. KServe serves models through it (components/kserve).
#
#   manifests/01-namespace.yaml   knative-serving
#   manifests/02-crds.yaml        Knative's CRDs
#   manifests/03-cluster.yaml     ClusterRoles and their bindings, the webhook
#                                 configurations
#   manifests/04-serving.yaml     in knative-serving (and the one Service
#                                 upstream puts in istio-system)
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Our patches, each asserting what it expects upstream
# to ship so a change there fails the render:
#   - a service's hostname is <name>.<namespace>.SERVING_DOMAIN (one
#     domain for every service; the namespace is part of the name, so one
#     namespace cannot answer for another's service);
#   - no domain claimed by itself: a DomainMapping (which a Profile's
#     editors may create) is routed only once a ClusterDomainClaim gives its
#     namespace that host, and nobody but the cluster's administrator makes
#     those (autocreate-cluster-domain-claims stays false, asserted);
#   - a service is cluster-local unless it asks to be public: no, Knative's
#     default stays (public on the Kubeflow gateway), because that is where
#     oauth2-proxy authenticates every request (components/oauth2-proxy);
#   - no HorizontalPodAutoscalers: kind has no metrics server, and an HPA
#     without metrics fails Argo CD's first sync (as components/istio);
#   - nothing in git that a controller rewrites (C12): the aggregated roles'
#     empty rules, and the rules of Knative's two resource webhooks, which
#     its webhook reconciles. The two webhook-certificate Secrets stay,
#     empty, as upstream ships them: the webhooks fill them;
#   - Argo CD keeps the namespace and the CRDs (Delete=false) when the
#     Application is deleted by hand: deleting a CRD deletes every person's
#     services of that kind. uninstall.sh deletes them.
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require git python3-yaml
hl_tool kustomize
kustomize() { "$HL_BIN_DIR/kustomize" "$@"; }

[[ -n "${SERVING_DOMAIN:-}" ]] || die "knative-serving render: SERVING_DOMAIN is not set (profiles/common.env)"
here="$HL_ROOT/components/knative-serving"
dist="$(hl_kubeflow_dist)"
overlay="common/knative/knative-serving/overlays/gateways"
src="kubeflow/manifests @ ${KUBEFLOW_DIST_VERSION} $overlay"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

kustomize build "$dist/$overlay" > "$tmp/all.yaml"
python3 -I - "$tmp" "$SERVING_DOMAIN" <<'PY'
import sys, yaml
tmp, domain = sys.argv[1:3]
docs = [d for d in yaml.safe_load_all(open(f"{tmp}/all.yaml")) if d]
def save(n, ds):
    open(f"{tmp}/{n}", "w").write(yaml.safe_dump_all(ds, sort_keys=False, default_flow_style=False, width=1000))
def one(kind, name):
    found = [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name]
    assert len(found) == 1, f"upstream changed: {len(found)} {kind}/{name}"
    return found[0]

ns = {d["metadata"].get("namespace") for d in docs}
assert ns == {None, "knative-serving", "istio-system"}, f"upstream changed namespaces: {ns}"
assert [d["metadata"]["name"] for d in docs if d["metadata"].get("namespace") == "istio-system"] == ["knative-local-gateway"], \
    "upstream puts more than the local gateway's Service in istio-system"

# Hostnames: <name>.<namespace>.SERVING_DOMAIN, for every service.
cfg = one("ConfigMap", "config-domain")
assert {k: v for k, v in cfg["data"].items() if k != "_example"} == {"example.com": ""}, cfg["data"]
cfg["data"] = {domain: ""}
net = one("ConfigMap", "config-network")
data = net.get("data") or {}
assert set(data) <= {"_example"}, data
# Upstream sets nothing; set explicitly what this platform relies on, each
# asserted to be Knative's documented default, so a release that changes a
# default is read before it applies.
for key, value in (("autocreate-cluster-domain-claims", '"false"'),
                   ("domain-template", '"{{.Name}}.{{.Namespace}}.{{.Domain}}"'),
                   ("mesh-compatibility-mode", '"auto"')):
    assert f"{key}: {value}" in data.get("_example", ""), f"Knative's default for {key} changed"
# mesh-compatibility-mode enabled: the activator reaches a service through
# its Service, which Istio carries over mTLS, not straight at a pod's IP,
# which Istio passes through in plain text. Through a pod IP the request
# arrives with no identity, and the namespace's Istio policy refuses even
# the owner (seen on platform-test: rbac_access_denied_matched_policy[none]).
net["data"] = {"autocreate-cluster-domain-claims": "false", "domain-template": "{{.Name}}.{{.Namespace}}.{{.Domain}}",
               "mesh-compatibility-mode": "enabled"}
# The Kubeflow gateway serves the services, and the cluster-local one their
# in-cluster names.
assert {k: v for k, v in one("ConfigMap", "config-istio")["data"].items() if k != "_example"} == \
    {"gateway.kubeflow.kubeflow-gateway": "istio-ingressgateway.istio-system.svc.cluster.local"}, "upstream's gateway changed"

# The activator sees every namespace. The distribution's mesh-wide Sidecar
# (istio-system/default, components/istio) lets a workload reach its own
# namespace and Kubeflow's only, so the activator, which forwards every
# request to a service that is scaled down or below its burst capacity,
# did not know a Profile namespace's services, and its calls left in plain
# text (seen on platform-test). As the distribution does for the Pipelines
# UI and the notebook controller, one Sidecar for that workload alone.
docs.append({"apiVersion": "networking.istio.io/v1", "kind": "Sidecar",
             "metadata": {"name": "activator-exception", "namespace": "knative-serving",
                          "labels": {"app.kubernetes.io/part-of": "homelab"}},
             "spec": {"workloadSelector": {"labels": {"app": "activator"}}, "egress": [{"hosts": ["*/*"]}]}})
# The two hops in front of a service, trusted as the Kubeflow gateway is. A
# Profile namespace's Istio policies (the Profile controller's
# ns-owner-access-istio, KFAM's one per contributor) admit a person's
# kubeflow-userid only from the Kubeflow gateway's identity, and a request
# to a Knative service arrives from the cluster-local gateway or the
# activator instead. A MutatingAdmissionPolicy adds those two identities,
# under the same conditions, to each rule there that admits the gateway.
# They are as trustworthy: the cluster-local gateway takes kubeflow-userid
# from the token it verifies, and the activator is reachable from the two
# gateways alone (allow-istio-gateways-to-activator), forwarding their
# headers. The controllers rewrite their policies on each reconcile; the
# mutation gives the same result each time, so that is no loop.
GW = "cluster.local/ns/istio-system/sa/istio-ingressgateway-service-account"
HOPS = ["cluster.local/ns/istio-system/sa/cluster-local-gateway-service-account",
        "cluster.local/ns/knative-serving/sa/activator"]
# A source that names principals and nothing else (as the Profile controller
# and KFAM write them): the hops are added beside it, so a rule carrying
# other conditions on its source is left alone rather than loosened.
admits_gw = "has(f.source) && has(f.source.principals) && size(f.source) == 1 && variables.gw in f.source.principals"
# The Profile controller's rule admitting the namespace's own pods
# (source.namespace): through the hops a pod's namespace is lost, so its
# counterpart admits the namespace's service accounts by the identity the
# cluster-local gateway verified (a pipeline step calling its namespace's
# model as default-editor).
own_ns = ("has(r.when) && r.when.exists(w, w.key == 'source.namespace' && w.values == [object.metadata.namespace])")
own_ns_hops = ("r.when.exists(w, w.key == 'request.headers[kubeflow-userid]' "
               "&& w.values == ['system:serviceaccount:' + object.metadata.namespace + ':*'])")
has_hops = "has(f.source) && has(f.source.principals) && f.source.principals == variables.hops"
docs += [
    {"apiVersion": "admissionregistration.k8s.io/v1", "kind": "MutatingAdmissionPolicy",
     "metadata": {"name": "knative-gateway-principals"},
     "spec": {
         "failurePolicy": "Fail", "reinvocationPolicy": "Never",
         "matchConstraints": {
             "namespaceSelector": {"matchLabels": {"app.kubernetes.io/part-of": "kubeflow-profile"}},
             "resourceRules": [{"apiGroups": ["security.istio.io"], "apiVersions": ["*"],
                                "operations": ["CREATE", "UPDATE"], "resources": ["authorizationpolicies"]}]},
         "matchConditions": [{"name": "admits-the-gateway", "expression":
             f"has(object.spec) && has(object.spec.rules) && (object.spec.rules.exists(r, has(r.from) && r.from.exists(f, {admits_gw})) "
             f"|| object.spec.rules.exists(r, {own_ns}))"
             .replace("variables.gw", f"'{GW}'")}],
         "variables": [{"name": "gw", "expression": f"'{GW}'"},
                       {"name": "hops", "expression": "[" + ", ".join(f"'{h}'" for h in HOPS) + "]"}],
         "mutations": [{"patchType": "JSONPatch", "jsonPatch": {"expression":
             '[JSONPatch{op: "replace", path: "/spec/rules", value: dyn(object.spec.rules.map(r, '
             f'has(r.from) && r.from.exists(f, {admits_gw}) && !r.from.exists(f, {has_hops}) '
             '? dyn({"from": dyn(r.from + [{"source": {"principals": variables.hops}}]), '
             '?"to": has(r.to) ? optional.of(dyn(r.to)) : optional.none(), '
             '?"when": has(r.when) ? optional.of(dyn(r.when)) : optional.none()}) '
             ': dyn(r))) + dyn('
             f'object.spec.rules.exists(r, {own_ns}) && !object.spec.rules.exists(r, has(r.from) && has(r.when) && {own_ns_hops}) '
             '? [dyn({"from": dyn([{"source": {"principals": variables.hops}}]), '
             '"when": dyn([{"key": dyn("request.headers[kubeflow-userid]"), '
             '"values": dyn(["system:serviceaccount:" + object.metadata.namespace + ":*"])}])})] '
             ': [])}]'}}]}},
    {"apiVersion": "admissionregistration.k8s.io/v1", "kind": "MutatingAdmissionPolicyBinding",
     "metadata": {"name": "knative-gateway-principals"},
     "spec": {"policyName": "knative-gateway-principals"}},
]
for d in docs:
    if d["kind"].startswith("MutatingAdmissionPolicy"):
        d["metadata"].setdefault("labels", {})["app.kubernetes.io/part-of"] = "homelab"

# What the trust in the activator rests on (the MutatingAdmissionPolicy
# above): its own policy admits anything (activator-service: rules [{}]), so
# this NetworkPolicy, the two Istio gateways alone on its ports, is its wall.
act = one("NetworkPolicy", "allow-istio-gateways-to-activator")
assert act["spec"]["podSelector"] == {"matchExpressions": [{"key": "app", "operator": "In", "values": ["activator"]}]}, act["spec"]
assert act["spec"]["ingress"] == [{"from": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "istio-system"}},
                                            "podSelector": {"matchExpressions": [{"key": "app", "operator": "In",
                                                                                  "values": ["istio-ingressgateway", "cluster-local-gateway"]}]}}],
                                    "ports": [{"port": 8012, "protocol": "TCP"}]}], act["spec"]["ingress"]
assert one("AuthorizationPolicy", "activator-service")["spec"]["rules"] == [{}]
# Every role a Profile's people hold through kubeflow-admin too.
admin = one("ClusterRole", "knative-serving-namespaced-admin")
assert {(g, r, tuple(rule["verbs"])) for rule in admin["rules"] for g in rule["apiGroups"] for r in rule["resources"]} == \
    {("serving.knative.dev", "*", ("*",))} | {(g, "*", ("get", "list", "watch")) for g in
     ("networking.internal.knative.dev", "autoscaling.internal.knative.dev", "caching.internal.knative.dev")}, admin["rules"]
assert sorted(d["metadata"]["name"] for d in docs if d["kind"] == "ClusterRole"
              and any(k.startswith("rbac.authorization.kubeflow.org/aggregate-to-kubeflow") for k in d["metadata"].get("labels", {}))) == \
    ["knative-serving-namespaced-admin", "knative-serving-namespaced-edit", "knative-serving-namespaced-view"]

# No HPAs (kind has no metrics server).
hpas = sorted(d["metadata"]["name"] for d in docs if d["kind"] == "HorizontalPodAutoscaler")
assert hpas == ["activator", "webhook"], hpas
docs = [d for d in docs if d["kind"] != "HorizontalPodAutoscaler"]

# Who may do what: the namespaced roles aggregate into a Profile's kubeflow-*.
edit = one("ClusterRole", "knative-serving-namespaced-edit")
assert edit["metadata"]["labels"].get("rbac.authorization.kubeflow.org/aggregate-to-kubeflow-edit") == "true"
person = {(g, r, v) for n in ("knative-serving-namespaced-edit", "knative-serving-namespaced-view")
          for rule in one("ClusterRole", n)["rules"]
          for g in rule["apiGroups"] for r in rule["resources"] for v in rule["verbs"]}
want = {("serving.knative.dev", "*", v) for v in ("create", "update", "patch", "delete", "get", "list", "watch")} \
     | {(g, "*", v) for g in ("networking.internal.knative.dev", "autoscaling.internal.knative.dev", "caching.internal.knative.dev")
        for v in ("get", "list", "watch")}
assert person == want, f"Knative's person-facing grants changed: +{sorted(person - want)} -{sorted(want - person)}"

# Secrets: the webhooks' certificates, empty.
secrets = sorted(d["metadata"]["name"] for d in docs if d["kind"] == "Secret")
assert secrets == ["net-istio-webhook-certs", "webhook-certs"], secrets
for d in docs:
    if d["kind"] == "Secret":
        assert not d.get("data") and not d.get("stringData"), f"Secret {d['metadata']['name']} now ships with data"
    if d["kind"].endswith("WebhookConfiguration"):
        for w in d["webhooks"]:
            assert "caBundle" not in w["clientConfig"], f"{d['metadata']['name']} now ships a caBundle"

# Knative's webhook reconciles the rules of its resource webhooks itself,
# expanding upstream's into one rule per kind and version (seen on
# platform-test: both configurations OutOfSync in Argo CD right after the
# sync). Those rules are the controller's (C12), so they stay out of git; the
# webhook fills them in as it starts. The other webhooks keep theirs.
OWNED = {("MutatingWebhookConfiguration", "webhook.serving.knative.dev"),
         ("ValidatingWebhookConfiguration", "validation.webhook.serving.knative.dev")}
hooks = {(d["kind"], d["metadata"]["name"]) for d in docs if d["kind"].endswith("WebhookConfiguration")}
assert OWNED <= hooks, hooks
for d in docs:
    if (d["kind"], d["metadata"]["name"]) in OWNED:
        (w,) = d["webhooks"]
        assert w["clientConfig"]["service"] == {"name": "webhook", "namespace": "knative-serving"}, w["clientConfig"]
        assert w.pop("rules"), "upstream ships no rules here now"

# The aggregated roles' rules are the aggregation controller's (C12).
for d in docs:
    if d["kind"] == "ClusterRole" and "aggregationRule" in d:
        d.pop("rules", None)

# Kept by Argo CD when the Application is deleted by hand.
for d in docs:
    if d["kind"] in ("Namespace", "CustomResourceDefinition"):
        d["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-options"] = "Delete=false"

CLUSTER = {"ClusterRole", "ClusterRoleBinding", "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration",
           "MutatingAdmissionPolicy", "MutatingAdmissionPolicyBinding"}
nsd = [d for d in docs if d["kind"] == "Namespace"]
crds = [d for d in docs if d["kind"] == "CustomResourceDefinition"]
cluster = [d for d in docs if d["kind"] in CLUSTER]
rest = [d for d in docs if d not in nsd and d not in crds and d not in cluster]
assert all(d["metadata"].get("namespace") for d in rest), [d["metadata"]["name"] for d in rest if not d["metadata"].get("namespace")]
save("01.yaml", nsd); save("02.yaml", crds); save("03.yaml", cluster); save("04.yaml", rest)
PY

mkdir -p "$here/manifests"
out() {  # out FILE NAME SOURCE
  { hl_rendered_header components/knative-serving/render.sh "$3"; cat "$tmp/$1"; } > "$tmp/$2"
  mv "$tmp/$2" "$here/manifests/$2"
  ok "rendered manifests/$2 ($(grep -c '^kind:' "$here/manifests/$2") objects)"
}
out 01.yaml 01-namespace.yaml "$src (the namespace, kept by Argo CD)"
out 02.yaml 02-crds.yaml "$src (CRDs, kept by Argo CD)"
out 03.yaml 03-cluster.yaml "$src (cluster-scoped, aggregated rules out of git)"
out 04.yaml 04-serving.yaml "$src (hostnames under SERVING_DOMAIN, no domain claimed by itself, no HPAs)"
