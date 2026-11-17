#!/usr/bin/env bash
#
# render.sh — regenerate components/spark-operator-multi-user/manifests/
# (spec P4-7), from the Kubeflow Community Distribution at
# KUBEFLOW_DIST_VERSION: applications/spark/spark-operator/overlays/kubeflow,
# the Kubeflow Spark Operator in namespace kubeflow (components/istio's),
# watching every namespace, and the roles that give a Profile's owner and
# contributors SparkApplications in their own namespace.
#
#   manifests/01-crds.yaml      the operator's three CRDs
#   manifests/02-cluster.yaml   ClusterRoles and their bindings, the webhook
#                               configurations
#   manifests/03-operator.yaml  in kubeflow: the controller and the webhook
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Our patches, each asserting what it expects upstream
# to ship so a change there fails the render:
#   - the version is the distribution's
#     (KUBEFLOW_DIST_SPARK_OPERATOR_VERSION): a bump that moves it stops here;
#   - a ClusterRole and a ClusterRoleBinding have no namespace (kustomize's
#     namespace transformer gives the operator's a `namespace: kubeflow`);
#   - nothing in git that a controller rewrites (C12): no webhook ships a
#     caBundle, and no Secret is shipped (the webhook makes its certificate);
#   - Argo CD keeps the CRDs (Delete=false) when the Application is deleted
#     by hand: deleting them deletes every person's SparkApplications.
#     uninstall.sh deletes them.
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require python3-yaml
hl_tool kustomize
kustomize() { "$HL_BIN_DIR/kustomize" "$@"; }

here="$HL_ROOT/components/spark-operator-multi-user"
dist="$(hl_kubeflow_dist)"
overlay="applications/spark/spark-operator/overlays/kubeflow"
src="kubeflow/manifests @ ${KUBEFLOW_DIST_VERSION} $overlay"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

kustomize build "$dist/$overlay" > "$tmp/all.yaml"
python3 -I - "$tmp" "$KUBEFLOW_DIST_SPARK_OPERATOR_VERSION" <<'PY'
import sys, yaml
tmp, version = sys.argv[1:3]
docs = [d for d in yaml.safe_load_all(open(f"{tmp}/all.yaml")) if d]
def save(n, ds):
    open(f"{tmp}/{n}", "w").write(yaml.safe_dump_all(ds, sort_keys=False, default_flow_style=False, width=1000))
def one(kind, name):
    found = [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name]
    assert len(found) == 1, f"upstream changed: {len(found)} {kind}/{name}"
    return found[0]

# The version is the distribution's, and both Deployments are the operator.
want = f"ghcr.io/kubeflow/spark-operator/controller:{version}"
for name in ("spark-operator-controller", "spark-operator-webhook"):
    pod = one("Deployment", name)["spec"]["template"]
    (c,) = pod["spec"]["containers"]
    assert c["image"] == want, f"the distribution's {name} is {c['image']}, not KUBEFLOW_DIST_SPARK_OPERATOR_VERSION"
    # Upstream keeps them out of the mesh (the API server calls the webhook,
    # and has no sidecar).
    assert pod["metadata"]["labels"].get("sidecar.istio.io/inject") == "false", f"{name} is no longer labelled out of the mesh"
    # It watches every namespace: a Profile's namespace is made later.
    assert '--namespaces=""' in c["args"], f"{name} no longer watches every namespace"

CLUSTER = {"CustomResourceDefinition", "ClusterRole", "ClusterRoleBinding",
           "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration"}
assert not any(d["kind"] in ("Namespace", "Secret") for d in docs), "upstream now ships a Namespace or a Secret"
for d in docs:
    ns = d["metadata"].get("namespace")
    if d["kind"] in ("ClusterRole", "ClusterRoleBinding"):
        # kustomize gave these cluster-scoped objects a namespace.
        assert ns in (None, "kubeflow"), f"{d['kind']}/{d['metadata']['name']} carries namespace {ns}"
        d["metadata"].pop("namespace", None)
    elif d["kind"] not in CLUSTER:
        assert ns == "kubeflow", f"{d['kind']}/{d['metadata']['name']} is not in kubeflow"
for d in docs:
    if d["kind"].endswith("WebhookConfiguration"):
        for w in d["webhooks"]:
            assert "caBundle" not in w["clientConfig"], f"{d['metadata']['name']} now ships a caBundle"
            assert w["clientConfig"]["service"]["namespace"] == "kubeflow"
assert not any("aggregationRule" in d for d in docs if d["kind"] == "ClusterRole"), "upstream now ships an aggregated role (C12: drop its rules)"

# A Profile's people get SparkApplications through kubeflow-edit (their
# default-editor too), and read them through kubeflow-view. They never write
# a status: that is the operator's, and would let a step fake COMPLETED.
edit = one("ClusterRole", "kubeflow-spark-edit")
assert edit["metadata"]["labels"].get("rbac.authorization.kubeflow.org/aggregate-to-kubeflow-edit") == "true"
assert one("ClusterRole", "kubeflow-spark-view")["metadata"]["labels"].get("rbac.authorization.kubeflow.org/aggregate-to-kubeflow-view") == "true"
for role in ("kubeflow-spark-edit", "kubeflow-spark-view", "kubeflow-spark-admin"):
    for rule in one("ClusterRole", role).get("rules") or []:
        for r in rule["resources"]:
            if r.endswith("/status"):
                assert set(rule["verbs"]) <= {"get", "list", "watch"}, f"{role} now writes {r}"
            assert r.split("/")[0] != "sparkconnects", f"{role} now grants SparkConnects"

crds = [d for d in docs if d["kind"] == "CustomResourceDefinition"]
assert sorted(d["metadata"]["name"] for d in crds) == [
    "scheduledsparkapplications.sparkoperator.k8s.io", "sparkapplications.sparkoperator.k8s.io",
    "sparkconnects.sparkoperator.k8s.io"], "upstream's CRDs changed"
for d in crds:
    d["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-options"] = "Delete=false"

cluster = [d for d in docs if d["kind"] in CLUSTER and d["kind"] != "CustomResourceDefinition"]
namespaced = [d for d in docs if d["kind"] not in CLUSTER]
assert len(crds) + len(cluster) + len(namespaced) == len(docs)
save("01.yaml", crds); save("02.yaml", cluster); save("03.yaml", namespaced)
PY

mkdir -p "$here/manifests"
out() {  # out FILE NAME SOURCE
  { hl_rendered_header components/spark-operator-multi-user/render.sh "$3"; cat "$tmp/$1"; } > "$tmp/$2"
  mv "$tmp/$2" "$here/manifests/$2"
  ok "rendered manifests/$2 ($(grep -c '^kind:' "$here/manifests/$2") objects)"
}
out 01.yaml 01-crds.yaml "$src (CRDs)"
out 02.yaml 02-cluster.yaml "$src (cluster-scoped)"
out 03.yaml 03-operator.yaml "$src (kubeflow)"
