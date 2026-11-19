#!/usr/bin/env bash
#
# render.sh — regenerate components/trainer-multi-user/manifests/ (spec
# P4-7), from the Kubeflow Community Distribution at KUBEFLOW_DIST_VERSION:
# applications/trainer/overlays, Kubeflow Trainer and JobSet in
# kubeflow-system (components/istio's namespace), the stock
# ClusterTrainingRuntimes, and the roles that give a Profile's owner and
# contributors TrainJobs in their own namespace; plus dagship's runtime.
#
#   manifests/01-crds.yaml      Trainer's and JobSet's CRDs
#   manifests/02-cluster.yaml   ClusterRoles and their bindings, the webhook
#                               configurations
#   manifests/03-trainer.yaml   in kubeflow-system: the two controllers
#   manifests/04-runtimes.yaml  the stock ClusterTrainingRuntimes
#   manifests/05-dagship.yaml   dagship's deploy/kubeflow-trainer/ at
#                               v$DAGSHIP_VERSION: the dagship-torch runtime
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Our patches, each asserting what it expects upstream
# to ship so a change there fails the render:
#   - the versions are the distribution's (KUBEFLOW_DIST_TRAINER_VERSION,
#     KUBEFLOW_DIST_JOBSET_VERSION): a bump that moves either stops here;
#   - a ClusterTrainingRuntime has no namespace (kustomize's namespace
#     transformer gives the cluster-scoped kind one);
#   - the runtimes are applied after the controllers (an Argo CD sync wave):
#     Trainer's webhook validates each one, and refuses while it is starting;
#   - every runtime's pods are outside the mesh (the pod label
#     sidecar.istio.io/inject: "false"), dagship's too. A Profile namespace
#     injects Istio's sidecar, and through it a rank does not reach its
#     peers: they talk pod to pod on ports no Service declares, which a
#     sidecar sends in plain text and the namespace's Istio policy then
#     refuses (seen on platform-test: a two-node TrainJob never met). What
#     walls those pods instead is the NetworkPolicy components/dashboard
#     puts in every Profile namespace;
#   - nothing in git that a controller rewrites (C12): the aggregated
#     kubeflow-trainer-admin role's empty rules. The two webhook-certificate
#     Secrets stay, empty, as upstream ships them: the controllers fill them;
#   - JobSet's CRD without its cert-manager annotation, which upstream
#     ships with its placeholders unfilled and cert-manager's cainjector
#     logs an error for on every pass;
#   - Argo CD keeps the CRDs (Delete=false) when the Application is deleted
#     by hand: deleting them deletes every person's TrainJobs. uninstall.sh
#     deletes them;
#   - from dagship only its runtime. Its dispatcher Role is not needed here:
#     a Profile's default-editor is bound to kubeflow-edit, which Trainer's
#     kubeflow-trainer-edit already gives everything that Role grants (the
#     render checks it does).
# dagship stays the source of truth for its file (spec section 4): read from
# the git tag in a dagship checkout ($DAGSHIP_SRC), never its working tree.
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require git python3-yaml
hl_tool kustomize
kustomize() { "$HL_BIN_DIR/kustomize" "$@"; }

here="$HL_ROOT/components/trainer-multi-user"
dist="$(hl_kubeflow_dist)"
overlay="applications/trainer/overlays"
src="kubeflow/manifests @ ${KUBEFLOW_DIST_VERSION} $overlay"
tag="v${DAGSHIP_VERSION}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

kustomize build "$dist/$overlay" > "$tmp/all.yaml"
[[ -d "$DAGSHIP_SRC/.git" ]] || die "No dagship checkout at $DAGSHIP_SRC (set DAGSHIP_SRC)."
git -C "$DAGSHIP_SRC" rev-parse -q --verify "refs/tags/$tag" >/dev/null \
  || die "dagship checkout at $DAGSHIP_SRC has no tag $tag (DAGSHIP_VERSION). Fetch tags, or fix the pin."
git -C "$DAGSHIP_SRC" show "$tag:deploy/kubeflow-trainer/rbac.yaml" > "$tmp/dagship-rbac.yaml"
git -C "$DAGSHIP_SRC" show "$tag:deploy/kubeflow-trainer/dagship-torch.yaml" > "$tmp/dagship-torch.yaml"

python3 -I - "$tmp" "$KUBEFLOW_DIST_TRAINER_VERSION" "$KUBEFLOW_DIST_JOBSET_VERSION" <<'PY'
import sys, yaml
tmp, trainer_version, jobset_version = sys.argv[1:4]
docs = [d for d in yaml.safe_load_all(open(f"{tmp}/all.yaml")) if d]
def save(n, ds):
    open(f"{tmp}/{n}", "w").write(yaml.safe_dump_all(ds, sort_keys=False, default_flow_style=False, width=1000))
def one(kind, name):
    found = [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name]
    assert len(found) == 1, f"upstream changed: {len(found)} {kind}/{name}"
    return found[0]
def image(deployment):
    (c,) = one("Deployment", deployment)["spec"]["template"]["spec"]["containers"]
    return c["image"]

# The versions are the distribution's.
want = f"ghcr.io/kubeflow/trainer/trainer-controller-manager:{trainer_version}"
assert image("kubeflow-trainer-controller-manager") == want, f"the distribution's Trainer is {image('kubeflow-trainer-controller-manager')}, not KUBEFLOW_DIST_TRAINER_VERSION"
want = f"registry.k8s.io/jobset/jobset:{jobset_version}"
assert image("jobset-controller-manager") == want, f"the distribution's JobSet is {image('jobset-controller-manager')}, not KUBEFLOW_DIST_JOBSET_VERSION"

# Everything namespaced is in kubeflow-system, which components/istio makes.
CLUSTER = {"CustomResourceDefinition", "ClusterRole", "ClusterRoleBinding", "ClusterTrainingRuntime",
           "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration"}
assert not any(d["kind"] == "Namespace" for d in docs), "upstream now ships a Namespace"
for d in docs:
    if d["kind"] in CLUSTER:
        continue
    assert d["metadata"].get("namespace") == "kubeflow-system", f"{d['kind']}/{d['metadata']['name']} is not in kubeflow-system"

# A ClusterTrainingRuntime has no namespace, and waits for the controllers.
runtimes = [d for d in docs if d["kind"] == "ClusterTrainingRuntime"]
assert len(runtimes) == 8 and one("ClusterTrainingRuntime", "torch-distributed"), f"upstream ships {len(runtimes)} runtimes"
for d in runtimes:
    assert d["metadata"].pop("namespace", None) == "kubeflow-system", f"runtime {d['metadata']['name']} carried no namespace"
    d["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-wave"] = "1"

# Every pod a runtime makes is outside the mesh.
def outside_the_mesh(runtime):
    jobs = runtime["spec"]["template"]["spec"]["replicatedJobs"]
    assert jobs, f"runtime {runtime['metadata']['name']} has no replicatedJobs"
    for job in jobs:
        pod = job["template"]["spec"]["template"]
        labels = pod.setdefault("metadata", {}).setdefault("labels", {})
        assert "sidecar.istio.io/inject" not in labels, f"runtime {runtime['metadata']['name']} now sets sidecar.istio.io/inject itself"
        labels["sidecar.istio.io/inject"] = "false"
for d in runtimes:
    outside_the_mesh(d)

# C12: an aggregated role's rules are the controller's.
aggregated = [d for d in docs if d["kind"] == "ClusterRole" and "aggregationRule" in d]
assert [d["metadata"]["name"] for d in aggregated] == ["kubeflow-trainer-admin"], f"aggregated roles: {[d['metadata']['name'] for d in aggregated]}"
for d in aggregated:
    assert not d.get("rules"), f"aggregated ClusterRole {d['metadata']['name']} now has rules in git"
    d.pop("rules", None)

# The two certificate Secrets ship empty; the controllers fill them.
secrets = [d for d in docs if d["kind"] == "Secret"]
assert sorted(d["metadata"]["name"] for d in secrets) == ["jobset-webhook-server-cert", "kubeflow-trainer-webhook-cert"], "upstream's Secrets changed"
for d in secrets:
    assert not d.get("data") and not d.get("stringData"), f"Secret {d['metadata']['name']} now ships with data"
# And no webhook ships a caBundle, which a controller injects.
for d in docs:
    if d["kind"].endswith("WebhookConfiguration"):
        for w in d["webhooks"]:
            assert "caBundle" not in w["clientConfig"], f"{d['metadata']['name']} now ships a caBundle"

# A Profile's people get TrainJobs through kubeflow-edit (their
# default-editor too), and read them through kubeflow-view.
edit = one("ClusterRole", "kubeflow-trainer-edit")
assert edit["metadata"]["labels"].get("rbac.authorization.kubeflow.org/aggregate-to-kubeflow-edit") == "true"
assert one("ClusterRole", "kubeflow-trainer-view")["metadata"]["labels"].get("rbac.authorization.kubeflow.org/aggregate-to-kubeflow-view") == "true"
# What a Profile's people get is exactly this: a release that grants more
# (OptimizationJobs, from Trainer 2.4, or any other kind) stops here.
person = {(g, r, v) for n in ("kubeflow-trainer-edit", "kubeflow-trainer-view")
          for rule in one("ClusterRole", n)["rules"]
          for g in rule["apiGroups"] for r in rule["resources"] for v in rule["verbs"]}
want = {("trainer.kubeflow.org", r, v) for r in ("trainingruntimes", "trainjobs") for v in ("get", "list", "watch")} \
     | {("trainer.kubeflow.org", "trainjobs", v) for v in ("create", "patch", "delete")} \
     | {("", r, v) for r in ("pods", "pods/log", "events") for v in ("get", "list", "watch")}
assert person == want, f"Trainer's person-facing grants changed: +{sorted(person - want)} -{sorted(want - person)}"
# dagship's dispatcher Role is covered by it: nothing of dagship's RBAC is
# installed here.
def grants(rules):
    return {(g, r, v) for rule in rules for g in rule["apiGroups"] for r in rule["resources"] for v in rule["verbs"]}
dagship_rbac = [d for d in yaml.safe_load_all(open(f"{tmp}/dagship-rbac.yaml")) if d]
(role,) = [d for d in dagship_rbac if d["kind"] == "Role"]
missing = grants(role["rules"]) - grants(edit["rules"])
assert not missing, f"kubeflow-trainer-edit no longer covers dagship's dispatcher Role: {sorted(missing)}"

# The CRDs outlive a deleted Application.
crds = [d for d in docs if d["kind"] == "CustomResourceDefinition"]
# Trainer 2.4 adds OptimizationJob (hyperparameter search). No role a person
# holds grants it (the person-facing grants are pinned above), so only its CRD
# and the controller's own rights arrive with it.
assert sorted(d["metadata"]["name"] for d in crds) == [
    "clustertrainingruntimes.trainer.kubeflow.org", "jobsets.jobset.x-k8s.io", "optimizationjobs.trainer.kubeflow.org",
    "trainingruntimes.trainer.kubeflow.org", "trainjobs.trainer.kubeflow.org"], f"upstream's CRDs: {[d['metadata']['name'] for d in crds]}"
for d in crds:
    d["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-options"] = "Delete=false"
# JobSet's CRD ships a cert-manager annotation with its placeholders never
# filled in. cert-manager's cainjector, which this cluster runs, logs an
# error for it on every pass (seen on platform-test). JobSet makes its own
# certificate; nothing reads the annotation.
jobset = one("CustomResourceDefinition", "jobsets.jobset.x-k8s.io")
assert jobset["metadata"]["annotations"].pop("cert-manager.io/inject-ca-from") == "$(CERTIFICATE_NAMESPACE)/$(CERTIFICATE_NAME)", "JobSet's CRD no longer ships the unfilled cert-manager annotation"

(torch,) = [d for d in yaml.safe_load_all(open(f"{tmp}/dagship-torch.yaml")) if d]
assert torch["kind"] == "ClusterTrainingRuntime" and torch["metadata"]["name"] == "dagship-torch", "dagship's runtime changed"
torch["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-wave"] = "1"
outside_the_mesh(torch)

cluster = [d for d in docs if d["kind"] in CLUSTER and d["kind"] not in ("CustomResourceDefinition", "ClusterTrainingRuntime")]
namespaced = [d for d in docs if d["kind"] not in CLUSTER]
assert len(crds) + len(cluster) + len(namespaced) + len(runtimes) == len(docs)
save("01.yaml", crds); save("02.yaml", cluster); save("03.yaml", namespaced); save("04.yaml", runtimes); save("05.yaml", [torch])
PY

mkdir -p "$here/manifests"
out() {  # out FILE NAME SOURCE
  { hl_rendered_header components/trainer-multi-user/render.sh "$3"; cat "$tmp/$1"; } > "$tmp/$2"
  mv "$tmp/$2" "$here/manifests/$2"
  ok "rendered manifests/$2 ($(grep -c '^kind:' "$here/manifests/$2") objects)"
}
out 01.yaml 01-crds.yaml "$src (CRDs)"
out 02.yaml 02-cluster.yaml "$src (cluster-scoped)"
out 03.yaml 03-trainer.yaml "$src (kubeflow-system)"
out 04.yaml 04-runtimes.yaml "$src (runtimes)"
out 05.yaml 05-dagship.yaml "dagship-io/dagship deploy/kubeflow-trainer/dagship-torch.yaml @ $tag (pods outside the mesh)"
