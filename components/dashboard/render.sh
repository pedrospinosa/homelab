#!/usr/bin/env bash
#
# render.sh — regenerate components/dashboard/manifests/ (spec P4-2, P4-4),
# from the Kubeflow Community Distribution at KUBEFLOW_DIST_VERSION:
# applications/dashboard/overlays/istio, which is the central dashboard, the
# Profile controller with its access-management API (KFAM), and the
# PodDefaults webhook. Upstream's Profile controller overlay is
# `kubeflow-pss`, which labels every Profile's namespace with Pod Security
# `baseline`.
#
#   manifests/01-crds.yaml       the Profile and PodDefault CRDs
#   manifests/02-dashboard.yaml  in namespace kubeflow (components/istio's):
#                                the dashboard (the gateway's `/`), the
#                                Profile controller and KFAM, the PodDefaults
#                                webhook and its certificate, their RBAC,
#                                NetworkPolicies and AuthorizationPolicies
#
# The Profiles themselves are not here: they name people by email, so
# install.sh makes them from the untracked list (P4-4, HL_USERS).
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Our patches, each asserting what it expects upstream
# to ship so a change there fails the render:
#   - Profile namespaces enforce Pod Security `baseline` (asserted, not
#     changed): without it, anyone who may create a pod in their namespace
#     owns the node (components/kubeflow-roles);
#   - nobody makes a Profile from the dashboard: its "create a namespace"
#     call takes the owner and the namespace from the request, so anyone
#     with a token could make a namespace for anyone, named anything.
#     Upstream turns the dashboard's registration page off but leaves the
#     call open. The dashboard's route answers it, and two calls no page of
#     ours uses (every namespace's owner; deleting one's own Profile), with
#     a 403 at the gateway. Profiles come from the list;
#   - the menu lists what this platform installs (Kubeflow Pipelines), not
#     upstream's applications that are not here;
#   - nothing in git that a controller rewrites (C12): the webhook's empty
#     caBundle, which cert-manager's CA injector fills in, and the empty
#     rules of the two aggregated PodDefault roles;
#   - stable ConfigMap names: kustomize appends a hash of the contents, so a
#     changed configuration would be a new object and the old one would stay
#     (pruning is off, P4-13). The hash moves to a pod-template annotation,
#     which still rolls the pods when the configuration changes.
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require git python3-yaml
hl_tool kustomize
kustomize() { "$HL_BIN_DIR/kustomize" "$@"; }

here="$HL_ROOT/components/dashboard"
dist="$(hl_kubeflow_dist)"
overlay="applications/dashboard/overlays/istio"
src="kubeflow/manifests @ ${KUBEFLOW_DIST_VERSION} $overlay"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

kustomize build "$dist/$overlay" > "$tmp/all.yaml"
python3 -I - "$tmp" <<'PY'
import hashlib, json, re, sys, yaml
tmp = sys.argv[1]
docs = [d for d in yaml.safe_load_all(open(f"{tmp}/all.yaml")) if d]
def save(n, ds):
    open(f"{tmp}/{n}", "w").write(yaml.safe_dump_all(ds, sort_keys=False, default_flow_style=False, width=1000))
def one(kind, name):
    found = [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name]
    assert len(found) == 1, f"upstream changed: {len(found)} {kind}/{name}"
    return found[0]
def walk(x, f):
    """Call f on every dict below x."""
    if isinstance(x, dict):
        f(x)
        for v in x.values():
            walk(v, f)
    elif isinstance(x, list):
        for v in x:
            walk(v, f)

ns = {d["metadata"].get("namespace") for d in docs}
assert ns == {"kubeflow", None}, f"upstream changed namespaces: {ns}"
assert not [d for d in docs if d["kind"] in ("Namespace", "Profile")], "upstream ships a Namespace or a Profile here now"
crds = sorted(d["metadata"]["name"] for d in docs if d["kind"] == "CustomResourceDefinition")
assert crds == ["poddefaults.kubeflow.org", "profiles.kubeflow.org"], crds

# The generated ConfigMaps: name-hash -> name, everywhere they are used.
generated = {}
for d in docs:
    m = re.fullmatch(r"(.+)-([a-z0-9]{10})", d["metadata"]["name"])
    if d["kind"] in ("ConfigMap", "Secret") and m:
        generated[d["metadata"]["name"]] = (d["kind"], m.group(1))
assert sorted(generated.values()) == [("ConfigMap", "dashboard-parameters"), ("ConfigMap", "profiles-config"),
                                      ("ConfigMap", "profiles-namespace-labels-data")], generated
for d in docs:
    if d["metadata"]["name"] in generated:
        d["metadata"]["name"] = generated[d["metadata"]["name"]][1]
def ref(x):  # a volume's configMap, an envFrom's configMapRef, an env var's configMapKeyRef
    for k in ("configMap", "configMapRef", "configMapKeyRef"):
        if isinstance(x.get(k), dict) and x[k].get("name") in generated:
            x[k]["name"] = generated[x[k]["name"]][1]
walk(docs, ref)
assert not [n for n in generated if n in yaml.safe_dump_all(docs)], "a generated name is still referenced"

# Pod Security baseline on every Profile's namespace (kubeflow-pss).
labels = yaml.safe_load(one("ConfigMap", "profiles-namespace-labels-data")["data"]["namespace-labels.yaml"])
assert labels.get("pod-security.kubernetes.io/enforce") == "baseline", labels

# The dashboard's registration page is off; its call is closed below.
params = one("ConfigMap", "dashboard-parameters")["data"]
assert params == {"COLLECT_METRICS": "true", "REGISTRATION_FLOW": "false", "USERID_HEADER": "kubeflow-userid",
                  "USERID_PREFIX": ""}, params
prof = one("ConfigMap", "profiles-config")["data"]
assert prof["USERID_HEADER"] == "kubeflow-userid" and prof["USERID_PREFIX"] == "" and prof["ADMIN"] == "", prof

# Three of the dashboard's calls are answered by the gateway with a 403 and
# never reach it, matched without case as Express (the dashboard's server)
# matches routes:
#   /api/workgroup/create              makes a Profile whose owner and name
#                                      the request body gives: anyone with a
#                                      token (a pod's service account
#                                      included, seen on platform-test) could
#                                      make a namespace for anyone, named
#                                      anything. Profiles come from the list.
#   /api/workgroup/get-all-namespaces  every namespace and its owner's email,
#                                      to anyone; its page is for cluster
#                                      administrators, and there are none
#   /api/workgroup/nuke-self           deletes the caller's Profile; no page
#                                      calls it, and the list decides
REFUSED = ["/api/workgroup/create", "/api/workgroup/get-all-namespaces", "/api/workgroup/nuke-self"]
vs = one("VirtualService", "dashboard")
assert [r["match"] for r in vs["spec"]["http"]] == [[{"uri": {"prefix": "/"}}]], vs["spec"]["http"]
vs["spec"]["http"].insert(0, {
    "name": "refused",
    "match": [{"uri": {"prefix": p}, "ignoreUriCase": True} for p in REFUSED],
    "directResponse": {"status": 403, "body": {"string": "refused by the platform (components/dashboard)"}},
})
assert one("AuthorizationPolicy", "dashboard")["spec"]["rules"] == [{"from": [{"source": {"principals": [
    "cluster.local/ns/istio-system/sa/istio-ingressgateway-service-account"]}}]}], "the dashboard admits more than the gateway upstream now"

# The menu: Kubeflow Pipelines (kfp-multi-user), which this platform
# installs, and none of upstream's applications it does not.
cfg = one("ConfigMap", "dashboard-config")
links = json.loads(cfg["data"]["links"])
texts = [i["text"] for i in links["menuLinks"]]
assert texts == ["Notebooks", "TensorBoards", "Volumes", "Katib Experiments", "KServe Endpoints", "Model Registry", "Pipelines"], texts
links["menuLinks"] = [i for i in links["menuLinks"] if i["text"] == "Pipelines"]
links["quickLinks"] = [i for i in links["quickLinks"] if i["link"].startswith("/pipeline/")]
assert len(links["quickLinks"]) == 2, links["quickLinks"]
links["documentationItems"] = [i for i in links["documentationItems"] if i["text"] in ("Kubeflow Website", "Kubeflow Pipelines Documentation")]
assert len(links["documentationItems"]) == 2, links["documentationItems"]
assert links["externalLinks"] == [], links["externalLinks"]
cfg["data"]["links"] = json.dumps(links, indent=4)

# The aggregated ClusterRoles' rules are the aggregation controller's to
# fill in (C12), as components/kubeflow-roles does for its own.
aggregated = sorted(d["metadata"]["name"] for d in docs if "aggregationRule" in d)
assert aggregated == ["poddefaults-webhook-kubeflow-poddefaults-admin", "poddefaults-webhook-kubeflow-poddefaults-edit"], aggregated
for d in docs:
    if "aggregationRule" in d:
        assert not d.get("rules"), f"aggregated ClusterRole {d['metadata']['name']} now has rules in git"
        d.pop("rules", None)

# The webhook's caBundle is cert-manager's to fill in (C12).
mwc = one("MutatingWebhookConfiguration", "poddefaults-webhook-mutating-webhook-configuration")
assert mwc["metadata"]["annotations"]["cert-manager.io/inject-ca-from"] == "kubeflow/poddefaults-webhook-cert"
(hook,) = mwc["webhooks"]
assert hook["clientConfig"].get("caBundle") == "", hook["clientConfig"]
del hook["clientConfig"]["caBundle"]

# The configuration's hash on each pod that reads a generated ConfigMap.
def digest(*names):
    return hashlib.sha256(json.dumps(sorted((n, one("ConfigMap", n)["data"]) for n in names), sort_keys=True).encode()).hexdigest()
for dep, names in (("dashboard", ["dashboard-parameters"]),
                   ("profiles-deployment", ["profiles-config", "profiles-namespace-labels-data"])):
    pod = one("Deployment", dep)["spec"]["template"]
    pod["metadata"].setdefault("annotations", {})["homelab.dagship.io/config-sha256"] = digest(*names)

files = {"01-crds.yaml": [], "02-dashboard.yaml": []}
for d in docs:
    files["01-crds.yaml" if d["kind"] == "CustomResourceDefinition" else "02-dashboard.yaml"].append(d)
for n, ds in files.items():
    save(n, ds)
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/dashboard/render.sh "$src (the CRDs)"; cat "$tmp/01-crds.yaml"; } > "$tmp/01.yaml"
{ hl_rendered_header components/dashboard/render.sh "$src (three dashboard calls refused at its route, Pipelines in the menu, no caBundle or aggregated rules, ConfigMaps without the hash suffix)"; cat "$tmp/02-dashboard.yaml"; } > "$tmp/02.yaml"
mv "$tmp/01.yaml" "$here/manifests/01-crds.yaml"
mv "$tmp/02.yaml" "$here/manifests/02-dashboard.yaml"
for f in 01-crds.yaml 02-dashboard.yaml; do
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
