#!/usr/bin/env bash
#
# render.sh — regenerate components/kfp-multi-user/manifests/ (spec P4-2),
# from the Kubeflow Community Distribution at KUBEFLOW_DIST_VERSION:
# applications/pipeline/overlays, Kubeflow Pipelines (KFP_VERSION) in
# multi-user mode, with its bundled Argo workflow controller, MySQL,
# SeaweedFS as the artifact store, and the Pipelines profile controller
# (metacontroller), which gives every Profile namespace its own store
# credentials and configuration.
#
#   manifests/01-crds.yaml      Argo Workflows', metacontroller's and KFP's
#                               CRDs
#   manifests/02-cluster.yaml   ClusterRoles and their bindings, the workflow
#                               controller's PriorityClass, the cache webhook
#   manifests/03-pipelines.yaml in namespace kubeflow (components/istio's):
#                               everything else
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Our patches, each asserting what it expects upstream
# to ship so a change there fails the render:
#   - no Secret in git (D5): upstream ships `mlpipeline-minio-artifact` (the
#     store's administrator, minio/minio123) and `mysql-secret` (root, no
#     password). Both are dropped; install.sh makes them with random values,
#     and MySQL takes its root password from `mysql-secret` instead of
#     upstream's MYSQL_ALLOW_EMPTY_PASSWORD;
#   - SeaweedFS runs SEAWEEDFS_IMAGE, as components/kfp does: upstream's
#     SEAWEEDFS_REPLACED_IMAGE breaks every Spark write
#     (components/kfp/README.md);
#   - the Pipelines profile controller sets KFP 2.18's bucket policy
#     (backported), without which SEAWEEDFS_IMAGE refuses a step listing its
#     own namespace's prefix, and which denies listing another's;
#   - nothing in git that a controller rewrites (C12): the aggregated
#     kubeflow-pipelines-edit and -view roles' empty rules;
#   - Argo CD keeps the two volumes and the CRDs (Delete=false) when the
#     Application is deleted by hand: they hold every person's runs and
#     artifacts. uninstall.sh deletes them;
#   - stable names for what kustomize generates with a hash suffix (pruning
#     is off, P4-13, so a changed one would leave the old one behind); the
#     hash moves to a pod-template annotation where a pod reads it.
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require git python3-yaml
hl_tool kustomize
kustomize() { "$HL_BIN_DIR/kustomize" "$@"; }

for v in SEAWEEDFS_IMAGE SEAWEEDFS_REPLACED_IMAGE KFP_VERSION; do
  [[ -n "${!v:-}" ]] || die "kfp-multi-user render: $v is not set in versions.env"
done
here="$HL_ROOT/components/kfp-multi-user"
dist="$(hl_kubeflow_dist)"
overlay="applications/pipeline/overlays"
src="kubeflow/manifests @ ${KUBEFLOW_DIST_VERSION} $overlay"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Upstream's kustomization still uses `vars`, which kustomize warns about.
kustomize build "$dist/$overlay" > "$tmp/all.yaml" 2> "$tmp/warnings" || { cat "$tmp/warnings" >&2; die "kustomize failed"; }
python3 -I - "$tmp" "$SEAWEEDFS_IMAGE" "$SEAWEEDFS_REPLACED_IMAGE" "$KFP_VERSION" "$here/patches/ensure_bucket_list_policy.py" <<'PY'
import hashlib, json, re, sys, yaml
tmp, seaweedfs, seaweedfs_upstream, kfp_version, list_policy = sys.argv[1:6]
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
def container(dep, name=None):
    cs = one("Deployment", dep)["spec"]["template"]["spec"]["containers"]
    found = [c for c in cs if name is None or c["name"] == name]
    assert len(found) == 1, f"{dep}: {[c['name'] for c in cs]}"
    return found[0]

ns = {d["metadata"].get("namespace") for d in docs}
assert ns == {"kubeflow", None}, f"upstream changed namespaces: {ns}"
assert not [d for d in docs if d["kind"] == "Namespace"], "upstream ships a Namespace here now"
assert one("ConfigMap", "pipeline-install-config")["data"]["appVersion"] == kfp_version, "KFP's version is not KFP_VERSION"

# No Secret in git (D5).
secrets = sorted(d["metadata"]["name"] for d in docs if d["kind"] == "Secret")
assert secrets == ["mlpipeline-minio-artifact", "mysql-secret"], secrets
assert one("Secret", "mysql-secret")["stringData"] == {"password": "", "username": "root"}
docs = [d for d in docs if d["kind"] != "Secret"]
mysql = container("mysql")
assert mysql["env"] == [{"name": "MYSQL_ALLOW_EMPTY_PASSWORD", "value": "true"}], mysql["env"]
mysql["env"] = [{"name": "MYSQL_ROOT_PASSWORD", "valueFrom": {"secretKeyRef": {"name": "mysql-secret", "key": "password"}}}]

# SeaweedFS: SEAWEEDFS_IMAGE.
sw = container("seaweedfs")
assert sw["image"] == seaweedfs_upstream, sw["image"]
sw["image"] = seaweedfs

# SEAWEEDFS_IMAGE checks ListBucket against the bucket, where upstream's
# per-namespace policy grants List* on its object prefixes only: a step
# cannot list its own inputs (seen on platform-test: the second step of a
# run failed with AccessDenied). KFP 2.18, which moved to that SeaweedFS,
# added a bucket policy letting each namespace list its own private
# prefixes and denying the others'. Backported verbatim
# (patches/ensure_bucket_list_policy.py), and run on every sync, not only
# when a namespace's store user is made, so the policy is put back if it
# goes.
code = [d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"].startswith("kubeflow-pipelines-profile-controller-code-")]
assert len(code) == 1, code
sync = code[0]["data"]["sync.py"]
assert "ensure_bucket_list_policy" not in sync, "upstream has the bucket policy now: drop the backport"
anchor = "        def sync(self, parent, attachments):\n"
assert sync.count(anchor) == 1
sync = sync.replace(anchor, open(list_policy).read() + "\n" + anchor)
gate = '            if pipeline_enabled != "true":\n                return {"status": {}, "attachments": []}\n'
assert sync.count(gate) == 1, "upstream's sync no longer starts with the pipelines-enabled check"
sync = sync.replace(gate, gate + "\n            self.ensure_bucket_list_policy(S3_BUCKET_NAME)\n")
code[0]["data"]["sync.py"] = sync

# The aggregated roles' rules are the aggregation controller's (C12).
aggregated = sorted(d["metadata"]["name"] for d in docs if "aggregationRule" in d)
assert aggregated == ["kubeflow-pipelines-edit", "kubeflow-pipelines-view"], aggregated
for d in docs:
    if "aggregationRule" in d:
        assert not d.get("rules"), f"aggregated ClusterRole {d['metadata']['name']} now has rules in git"
        d.pop("rules", None)

# Generated ConfigMaps: name-hash -> name, everywhere they are used.
generated = {}
for d in docs:
    m = re.fullmatch(r"(.+)-([a-z0-9]{10})", d["metadata"]["name"])
    if d["kind"] == "ConfigMap" and m:
        generated[d["metadata"]["name"]] = m.group(1)
assert sorted(generated.values()) == ["kubeflow-pipelines-profile-controller-code", "kubeflow-pipelines-profile-controller-env",
                                      "pipeline-api-server-config"], generated
users = {}
for d in docs:
    if d["metadata"]["name"] in generated:
        d["metadata"]["name"] = generated[d["metadata"]["name"]]
for d in docs:
    if d["kind"] not in ("Deployment", "StatefulSet"):
        continue
    def ref(x, d=d):
        for k in ("configMap", "configMapRef", "configMapKeyRef"):
            if isinstance(x.get(k), dict) and x[k].get("name") in generated:
                x[k]["name"] = generated[x[k]["name"]]
                users.setdefault(d["metadata"]["name"], set()).add(x[k]["name"])
    walk(d["spec"]["template"], ref)
assert not [n for n in generated if n in yaml.safe_dump_all(docs)], "a generated name is still referenced"
for dep, names in sorted(users.items()):
    pod = one("Deployment", dep)["spec"]["template"]
    digest = hashlib.sha256(json.dumps(sorted((n, one("ConfigMap", n)["data"]) for n in names), sort_keys=True).encode()).hexdigest()
    pod["metadata"].setdefault("annotations", {})["homelab.dagship.io/config-sha256"] = digest

# Deleting the Application by hand (Argo CD's UI has the button next to
# Sync) must not delete everyone's runs and artifacts: the two volumes (the
# database, the store) and the CRDs (every Workflow and ScheduledWorkflow in
# every namespace) are kept by Argo CD; uninstall.sh deletes them itself.
pvcs = sorted(d["metadata"]["name"] for d in docs if d["kind"] == "PersistentVolumeClaim")
assert pvcs == ["mysql-pv-claim", "seaweedfs-pvc"], pvcs
for d in docs:
    if d["kind"] in ("PersistentVolumeClaim", "CustomResourceDefinition"):
        d["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-options"] = "Delete=false"

files = {"01-crds.yaml": [], "02-cluster.yaml": [], "03-pipelines.yaml": []}
for d in docs:
    if d["kind"] == "CustomResourceDefinition":
        files["01-crds.yaml"].append(d)
    elif "namespace" not in d["metadata"]:
        files["02-cluster.yaml"].append(d)
    else:
        files["03-pipelines.yaml"].append(d)
for n, ds in files.items():
    save(n, ds)
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/kfp-multi-user/render.sh "$src (the CRDs, kept by Argo CD when the Application is deleted)"; cat "$tmp/01-crds.yaml"; } > "$tmp/01.yaml"
{ hl_rendered_header components/kfp-multi-user/render.sh "$src (cluster-scoped, aggregated rules out of git)"; cat "$tmp/02-cluster.yaml"; } > "$tmp/02.yaml"
{ hl_rendered_header components/kfp-multi-user/render.sh "$src (no Secrets: install.sh makes them; MySQL with a root password; SEAWEEDFS_IMAGE; volumes kept by Argo CD; ConfigMaps without the hash suffix)"; cat "$tmp/03-pipelines.yaml"; } > "$tmp/03.yaml"
mv "$tmp/01.yaml" "$here/manifests/01-crds.yaml"
mv "$tmp/02.yaml" "$here/manifests/02-cluster.yaml"
mv "$tmp/03.yaml" "$here/manifests/03-pipelines.yaml"
for f in 01-crds.yaml 02-cluster.yaml 03-pipelines.yaml; do
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
