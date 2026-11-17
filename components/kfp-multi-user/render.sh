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
#   manifests/04-gateway.yaml   in istio-system: the gateway's MLMD policy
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
#     own namespace's prefix, and which denies listing another's; and 2.18's
#     per-namespace policy, with s3:DeleteObject, on every sync;
#   - artifacts only through each namespace's own artifact server
#     (ARTIFACTS_PROXY_ENABLED), and the UI server without the store
#     administrator's key, with which it read anyone's artifact for anyone;
#   - people only read Viewers (the UI server makes them): a Viewer's pod
#     template ran a view-only contributor's pod as an editor;
#   - a ValidatingAdmissionPolicy: only Kubeflow Pipelines labels a Workflow
#     with a run (pipeline/runid), which another person's Workflow used to
#     rewrite one's run's state;
#   - no v1 pipelines (BLOCK_V1_PIPELINES), whose cache one person could
#     fill for another;
#   - the gateway serves MLMD's reads only (manifests/04-gateway.yaml), so
#     nobody rewrites another person's lineage or cached outputs through it;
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
python3 -I - "$tmp" "$SEAWEEDFS_IMAGE" "$SEAWEEDFS_REPLACED_IMAGE" "$KFP_VERSION" "$here/patches/ensure_bucket_list_policy.py" "$here/patches/ensure_user_policy.py" <<'PY'
import hashlib, json, re, sys, yaml
tmp, seaweedfs, seaweedfs_upstream, kfp_version, list_policy, user_policy = sys.argv[1:7]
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
# istio-system holds only what render adds (the gateway's MLMD policy).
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
# The namespace's user's policy: KFP 2.18's (s3:DeleteObject too, without
# which nobody deletes even their own objects: seen on platform-test),
# defined once (patches/ensure_user_policy.py) and put on every sync with a
# store user, so a namespace made before gets it as well.
old_policy = re.search(r"\n( +)iam\.put_user_policy\(\n.*?\n\1\)\n", sync, re.S)
assert old_policy and old_policy.group(0).count('"s3:List*"') == 1 and "s3:Delete" not in old_policy.group(0), "upstream's user policy changed"
assert sync.count("iam.put_user_policy(") == 1
sync = sync.replace(old_policy.group(0), "\n" + old_policy.group(1) + "self.ensure_user_policy(namespace)\n")
existing = "                desired_resources.append(s3_secret)\n                print('Using existing secret')\n"
assert sync.count(existing) == 1, "upstream's existing-secret branch changed"
sync = sync.replace(existing, existing + "                self.ensure_user_policy(namespace)\n")
anchor = "        def sync(self, parent, attachments):\n"
assert sync.count(anchor) == 1
sync = sync.replace(anchor, open(list_policy).read() + "\n" + open(user_policy).read() + anchor)
gate = '            if pipeline_enabled != "true":\n                return {"status": {}, "attachments": []}\n'
assert sync.count(gate) == 1, "upstream's sync no longer starts with the pipelines-enabled check"
sync = sync.replace(gate, gate + "\n            self.ensure_bucket_list_policy(S3_BUCKET_NAME)\n")
code[0]["data"]["sync.py"] = sync

# No v1 pipelines (BLOCK_V1_PIPELINES, new in KFP_VERSION): dagship submits v2
# only, and v1's cache server keys a step on its template alone, cluster
# wide, so one person's v1 pod could fill another's v1 cache. With no v1
# runs there is nobody to fill it for.
cfg = one("ConfigMap", "pipeline-install-config")["data"]
assert cfg["BLOCK_V1_PIPELINES"] == "false" and cfg["V1_ALLOWED_NAMESPACES"] == "", cfg
cfg["BLOCK_V1_PIPELINES"] = "true"

# MLMD through the gateway reads only. Its API (/ml_metadata, which the
# Pipelines UI calls with grpc-web) admits anyone and holds every
# namespace's executions and artifacts; a write there could point another
# person's cached step at data of one's own. An Istio policy on the gateway
# refuses every MLMD call but its Get* ones. (A step writes MLMD directly,
# from inside the mesh, as upstream does.)
vs = one("VirtualService", "metadata-grpc")
assert [r["match"] for r in vs["spec"]["http"]] == [[{"uri": {"prefix": "/ml_metadata"}}]], vs["spec"]["http"]
docs.append({
    "apiVersion": "security.istio.io/v1", "kind": "AuthorizationPolicy",
    "metadata": {"name": "ml-metadata-read-only", "namespace": "istio-system",
                 "labels": {"app.kubernetes.io/part-of": "homelab"}},
    "spec": {"selector": {"matchLabels": {"app": "istio-ingressgateway", "istio": "ingressgateway"}},
             "action": "DENY",
             "rules": [{"to": [{"operation": {"paths": ["/ml_metadata*"],
                                              "notPaths": ["/ml_metadata.MetadataStoreService/Get*"]}}]}]},
})

# Artifacts through each namespace's own artifact server. Upstream's UI
# server reads any artifact with the store administrator's key for anyone
# who asks (its /artifacts handlers check no permission): on platform-test
# one person read another's run output so. With ARTIFACTS_PROXY_ENABLED, a
# request naming a namespace goes to that namespace's ml-pipeline-ui-artifact
# (the Pipelines profile controller makes it, with the namespace's own store
# user), which the namespace's Istio policy opens to its owner and
# contributors only; and the UI server no longer has the administrator's key,
# so a request naming none has nothing to read with.
cfg["ARTIFACTS_PROXY_ENABLED"] = "true"
ui = container("ml-pipeline-ui")
keys = [e for e in ui["env"] if e["name"] in ("MINIO_ACCESS_KEY", "MINIO_SECRET_KEY")]
assert [e["valueFrom"]["secretKeyRef"]["name"] for e in keys] == ["mlpipeline-minio-artifact"] * 2, keys
ui["env"] = [e for e in ui["env"] if e not in keys]
assert {e["name"]: e.get("valueFrom", {}).get("configMapKeyRef", {}).get("key") for e in ui["env"]}.get("ARTIFACTS_SERVICE_PROXY_ENABLED") == "ARTIFACTS_PROXY_ENABLED"

# A Viewer's pod template is the Viewer's to give, and the viewer controller
# runs it in the namespace (as its default-editor, say): upstream lets
# kubeflow-view create Viewers, so a view-only contributor ran pods as an
# editor (seen on platform-test). People only read Viewers; the UI server
# makes them (TensorBoard), with its own service account and pod template,
# after asking the API server whether the person may.
view = one("ClusterRole", "aggregate-to-kubeflow-pipelines-view")
(vr,) = [r for r in view["rules"] if "viewers" in r["resources"]]
assert vr["verbs"] == ["create", "get", "delete"], vr
vr["verbs"] = ["get"]

# Nobody but Kubeflow Pipelines itself labels a Workflow with a run: the
# persistence agent reports a Workflow's state to the run its pipeline/runid
# label names, wherever the Workflow is, so a Workflow of one's own labelled
# with another person's run id rewrote that run's state (seen on
# platform-test: a succeeded run became FAILED). A ValidatingAdmissionPolicy
# refuses setting or changing that label to anyone outside the kubeflow
# namespace's service accounts; a step runs as its namespace's.
LABEL = "pipeline/runid"
docs.append({
    "apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicy",
    "metadata": {"name": "kfp-run-label", "labels": {"app.kubernetes.io/part-of": "homelab"}},
    "spec": {
        "failurePolicy": "Fail",
        "matchConstraints": {"resourceRules": [{"apiGroups": ["argoproj.io"], "apiVersions": ["*"],
                                                "operations": ["CREATE", "UPDATE"], "resources": ["workflows"]}]},
        "variables": [
            {"name": "label", "expression": f"has(object.metadata.labels) && '{LABEL}' in object.metadata.labels ? object.metadata.labels['{LABEL}'] : ''"},
            {"name": "old", "expression": f"oldObject != null && has(oldObject.metadata.labels) && '{LABEL}' in oldObject.metadata.labels ? oldObject.metadata.labels['{LABEL}'] : ''"},
        ],
        "validations": [{
            "expression": "request.userInfo.username.startsWith('system:serviceaccount:kubeflow:') || variables.label == variables.old",
            "message": f"only Kubeflow Pipelines sets a Workflow's {LABEL} label (components/kfp-multi-user)",
        }],
    },
})
docs.append({
    "apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicyBinding",
    "metadata": {"name": "kfp-run-label", "labels": {"app.kubernetes.io/part-of": "homelab"}},
    "spec": {"policyName": "kfp-run-label", "validationActions": ["Deny"]},
})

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

files = {"01-crds.yaml": [], "02-cluster.yaml": [], "03-pipelines.yaml": [], "04-gateway.yaml": []}
for d in docs:
    if d["metadata"].get("namespace") == "istio-system":
        files["04-gateway.yaml"].append(d)
    elif d["kind"] == "CustomResourceDefinition":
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
{ hl_rendered_header components/kfp-multi-user/render.sh "$src (istio-system: the gateway serves MLMD's reads only)"; cat "$tmp/04-gateway.yaml"; } > "$tmp/04.yaml"
mv "$tmp/03.yaml" "$here/manifests/03-pipelines.yaml"
mv "$tmp/04.yaml" "$here/manifests/04-gateway.yaml"
for f in 01-crds.yaml 02-cluster.yaml 03-pipelines.yaml 04-gateway.yaml; do
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
