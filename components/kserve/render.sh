#!/usr/bin/env bash
#
# render.sh — regenerate components/kserve/manifests/ (spec P5-1), from the
# Kubeflow Community Distribution at KUBEFLOW_DIST_VERSION:
# applications/kserve/kserve (KServe, in namespace kserve, serving on
# Knative: components/knative-serving) and applications/kserve/kserve-ui
# (its Models web application, at /kserve-endpoints/ on the gateway).
#
#   manifests/01-namespace.yaml  kserve
#   manifests/02-crds.yaml       KServe's CRDs
#   manifests/03-cluster.yaml    ClusterRoles and bindings, webhook
#                                configurations, the stock serving runtimes
#                                and storage container, the name guard
#   manifests/04-kserve.yaml     in kserve: the controllers, their
#                                certificates and configuration
#   manifests/05-ui.yaml         in kserve: the Models web application
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Our patches, each asserting what it expects upstream
# to ship so a change there fails the render:
#   - a model answers at <name>-<namespace>.SERVING_DOMAIN (upstream's
#     template: one label under the domain, which P4-5's wildcard
#     certificate covers), and only there: upstream's second route, by path
#     on the bare domain, is turned off;
#   - and no two namespaces can produce the same host: every Profile
#     namespace begins with "kubeflow-", and a ValidatingAdmissionPolicy
#     refuses an InferenceService or InferenceGraph whose name contains
#     "kubeflow", so a host's first "-kubeflow-" is always where the
#     namespace starts. Without it, a name chosen in one namespace could
#     take another's host (its VirtualService);
#   - no LLMInferenceServices for a Profile's people: serving here is CPU
#     only (P5-5), and that controller makes Gateway API routes, which this
#     platform does not use. Its controller stays as upstream ships it,
#     with nothing to serve;
#   - nothing in git that a controller rewrites (C12): the aggregated
#     roles' empty rules. The webhook-certificate Secret stays, empty;
#     cert-manager fills the webhooks' caBundle;
#   - Argo CD keeps the namespace and the CRDs (Delete=false) when the
#     Application is deleted by hand: deleting a CRD deletes every person's
#     InferenceServices. uninstall.sh deletes them.
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require git python3-yaml
hl_tool kustomize
kustomize() { "$HL_BIN_DIR/kustomize" "$@"; }

[[ -n "${SERVING_DOMAIN:-}" ]] || die "kserve render: SERVING_DOMAIN is not set (profiles/common.env)"
here="$HL_ROOT/components/kserve"
dist="$(hl_kubeflow_dist)"
src="kubeflow/manifests @ ${KUBEFLOW_DIST_VERSION} applications/kserve/kserve + kserve-ui"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

kustomize build "$dist/applications/kserve/kserve" > "$tmp/kserve.yaml"
kustomize build "$dist/applications/kserve/kserve-ui" > "$tmp/ui.yaml"
python3 -I - "$tmp" "$SERVING_DOMAIN" <<'PY'
import json, sys, yaml
tmp, domain = sys.argv[1:3]
load = lambda n: [d for d in yaml.safe_load_all(open(f"{tmp}/{n}")) if d]
ks, ui = load("kserve.yaml"), load("ui.yaml")
docs = ks + ui
def save(n, ds):
    open(f"{tmp}/{n}", "w").write(yaml.safe_dump_all(ds, sort_keys=False, default_flow_style=False, width=1000))
def one(kind, name, among=None):
    found = [d for d in (among or docs) if d["kind"] == kind and d["metadata"]["name"] == name]
    assert len(found) == 1, f"upstream changed: {len(found)} {kind}/{name}"
    return found[0]

ns = {d["metadata"].get("namespace") for d in docs}
assert ns == {None, "kserve"}, f"upstream changed namespaces: {ns}"

# Where a model answers: <name>-<namespace>.SERVING_DOMAIN, on the Kubeflow
# gateway (oauth2-proxy authenticates every request there) and, in the
# cluster, on the cluster-local gateway (a service account's token).
cfg = one("ConfigMap", "inferenceservice-config")
ingress = json.loads(cfg["data"]["ingress"])
assert ingress["ingressDomain"] == "example.com" and ingress["domainTemplate"] == "{{ .Name }}-{{ .Namespace }}.{{ .IngressDomain }}", ingress
assert ingress["ingressGateway"] == "kubeflow/kubeflow-gateway" and ingress["localGateway"] == "knative-serving/knative-local-gateway", ingress
assert ingress["enableGatewayApi"] is False and ingress["disableIngressCreation"] is False, ingress
ingress["ingressDomain"] = domain
# A model answers on its host alone. Upstream also routes it by path, at
# SERVING_DOMAIN/serving/<namespace>/<name>, and then reports that path as
# its URL (seen on platform-test): a second way in, on the bare domain,
# which P4-5's wildcard certificate (*.SERVING_DOMAIN) does not cover.
assert ingress["pathTemplate"] == "/serving/{{ .Namespace }}/{{ .Name }}", ingress
ingress["pathTemplate"] = ""
cfg["data"]["ingress"] = json.dumps(ingress, indent=2)
assert json.loads(cfg["data"]["deploy"]) == {"defaultDeploymentMode": "Serverless"}, cfg["data"]["deploy"]
for feature in ("localModel", "kernelcache"):
    assert json.loads(cfg["data"][feature])["enabled"] is False, f"upstream turned {feature} on"

# The name guard: no InferenceService or InferenceGraph named with "kubeflow".
GUARD = "kserve-name-guard"
docs.append({
    "apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicy",
    "metadata": {"name": GUARD, "labels": {"app.kubernetes.io/part-of": "homelab"}},
    "spec": {
        "failurePolicy": "Fail",
        "matchConstraints": {"resourceRules": [{"apiGroups": ["serving.kserve.io"], "apiVersions": ["*"],
                                                "operations": ["CREATE"], "resources": ["inferenceservices", "inferencegraphs"]}]},
        "validations": [{
            "expression": "!object.metadata.name.contains('kubeflow')",
            "message": "a model's name may not contain \"kubeflow\": its host is <name>-<namespace>." + domain
                       + ", and every namespace here begins with \"kubeflow-\" (components/kserve)",
        }],
    },
})
docs.append({
    "apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicyBinding",
    "metadata": {"name": GUARD, "labels": {"app.kubernetes.io/part-of": "homelab"}},
    "spec": {"policyName": GUARD, "validationActions": ["Deny"]},
})

# What a Profile's people get, exactly; LLMInferenceServices taken out.
LLM = "llminferenceservices"
for role in ("kubeflow-kserve-edit", "kubeflow-kserve-view"):
    rules = one("ClusterRole", role)["rules"]
    assert [LLM in r["resources"] for r in rules] == [True, False], f"{role}: upstream's grants changed"
    rules[0]["resources"] = [r for r in rules[0]["resources"] if r != LLM]
person = {(g, r, v) for n in ("kubeflow-kserve-edit", "kubeflow-kserve-view")
          for rule in one("ClusterRole", n)["rules"]
          for g in rule["apiGroups"] for r in rule["resources"] for v in rule["verbs"]}
KS = ("inferencegraphs", "inferenceservices", "servingruntimes", "trainedmodels")
KN = ("services", "services/status", "routes", "routes/status", "configurations", "configurations/status", "revisions", "revisions/status")
ALL = ("get", "list", "watch", "create", "delete", "deletecollection", "patch", "update")
want = {("serving.kserve.io", r, v) for r in KS for v in ALL} | {("serving.knative.dev", r, v) for r in KN for v in ALL}
assert person == want, f"KServe's person-facing grants changed: +{sorted(person - want)} -{sorted(want - person)}"
assert one("ClusterRole", "kubeflow-kserve-edit")["metadata"]["labels"].get("rbac.authorization.kubeflow.org/aggregate-to-kubeflow-edit") == "true"

# The Models web application admits the gateway alone.
ap = one("AuthorizationPolicy", "kserve-models-web-application")
assert ap["spec"]["rules"] == [{"from": [{"source": {"principals": ["cluster.local/ns/istio-system/sa/istio-ingressgateway-service-account"]}}]}], ap["spec"]

# Secrets: the webhook's certificate, empty; no webhook ships a caBundle.
assert sorted(d["metadata"]["name"] for d in docs if d["kind"] == "Secret") == ["kserve-webhook-server-secret"]
for d in docs:
    if d["kind"] == "Secret":
        assert not d.get("data") and not d.get("stringData"), f"Secret {d['metadata']['name']} now ships with data"
    if d["kind"].endswith("WebhookConfiguration"):
        assert d["metadata"].get("annotations", {}).get("cert-manager.io/inject-ca-from", "").startswith("kserve/"), d["metadata"]["name"]
        for w in d["webhooks"]:
            assert "caBundle" not in w["clientConfig"], f"{d['metadata']['name']} now ships a caBundle"
    if d["kind"] == "ClusterRole" and "aggregationRule" in d:
        assert not d.get("rules"), f"aggregated ClusterRole {d['metadata']['name']} now has rules in git"
        d.pop("rules", None)
    if d["kind"] in ("Namespace", "CustomResourceDefinition"):
        d["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-options"] = "Delete=false"
    # The runtimes and storage containers need KServe's CRDs and webhook first.
    if d["kind"] in ("ClusterServingRuntime", "ClusterStorageContainer"):
        d["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-wave"] = "1"

CLUSTER = {"ClusterRole", "ClusterRoleBinding", "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration",
           "ClusterServingRuntime", "ClusterStorageContainer", "ValidatingAdmissionPolicy", "ValidatingAdmissionPolicyBinding"}
nsd = [d for d in docs if d["kind"] == "Namespace"]
crds = [d for d in docs if d["kind"] == "CustomResourceDefinition"]
cluster = [d for d in docs if d["kind"] in CLUSTER]
ui_ns = [d for d in ui if d["kind"] not in CLUSTER]
rest = [d for d in docs if d not in nsd and d not in crds and d not in cluster and d not in ui_ns]
assert all(d["metadata"].get("namespace") == "kserve" for d in rest + ui_ns)
save("01.yaml", nsd); save("02.yaml", crds); save("03.yaml", cluster); save("04.yaml", rest); save("05.yaml", ui_ns)
PY

mkdir -p "$here/manifests"
out() {  # out FILE NAME SOURCE
  { hl_rendered_header components/kserve/render.sh "$3"; cat "$tmp/$1"; } > "$tmp/$2"
  mv "$tmp/$2" "$here/manifests/$2"
  ok "rendered manifests/$2 ($(grep -c '^kind:' "$here/manifests/$2") objects)"
}
out 01.yaml 01-namespace.yaml "$src (the namespace, kept by Argo CD)"
out 02.yaml 02-crds.yaml "$src (CRDs, kept by Argo CD)"
out 03.yaml 03-cluster.yaml "$src (cluster-scoped; no LLMInferenceServices for people; the name guard)"
out 04.yaml 04-kserve.yaml "$src (hosts under SERVING_DOMAIN)"
out 05.yaml 05-ui.yaml "$src (the Models web application)"
