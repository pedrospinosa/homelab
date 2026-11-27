#!/usr/bin/env bash
#
# render.sh — regenerate components/kfp-multi-user/manifests/ (spec P4-2),
# from the Kubeflow Community Distribution at KUBEFLOW_DIST_VERSION:
# applications/pipeline/overlays, Kubeflow Pipelines (KUBEFLOW_DIST_KFP_VERSION) in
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
#   - SeaweedFS is SEAWEEDFS_IMAGE, which KFP 2.18 ships (components/kfp
#     overlays it on 2.16: the older one breaks every Spark write);
#   - the Pipelines profile controller sets its bucket policy (a namespace
#     lists its own prefixes, never another's) and each namespace's user
#     policy on every sync, not only when it makes the store user;
#   - artifacts only through each namespace's own artifact server
#     (ARTIFACTS_PROXY_ENABLED), and the UI server without the store
#     administrator's key, with which it read anyone's artifact for anyone;
#   - people only read Viewers (the UI server makes them): a Viewer's pod
#     template ran a view-only contributor's pod as an editor;
#   - a ValidatingAdmissionPolicy: only Kubeflow Pipelines labels a Workflow
#     with a run (pipeline/runid), which another person's Workflow used to
#     rewrite one's run's state;
#   - no default retryStrategy on Argo's templates: upstream's OnError
#     default stopped a step's own retries from retrying its failures;
#   - no v1 pipelines (BLOCK_V1_PIPELINES), whose cache one person could
#     fill for another;
#   - the gateway serves MLMD's reads only (manifests/04-gateway.yaml), so
#     nobody rewrites another person's lineage or cached outputs through it;
#   - KFP's v2 step cache off platform-wide (CACHEENABLED=false on the
#     apiserver) and an Istio DENY on ml-pipeline's v1 task paths: the task
#     API checks no caller, so the cache could cross namespaces (upstream
#     defers the fix to KFP 3.0; README patch 15);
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

for v in SEAWEEDFS_IMAGE KUBEFLOW_DIST_KFP_VERSION; do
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
python3 -I - "$tmp" "$SEAWEEDFS_IMAGE" "$KUBEFLOW_DIST_KFP_VERSION" "$here/patches/ensure_user_policy.py" "$here/patches/ensure_bucket_list_policy.py" <<'PY'
import hashlib, json, re, sys, yaml
tmp, seaweedfs, kfp_version, user_policy, bucket_policy = sys.argv[1:6]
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
assert one("ConfigMap", "pipeline-install-config")["data"]["appVersion"] == kfp_version, "KFP's version is not KUBEFLOW_DIST_KFP_VERSION"

# No Secret in git (D5).
secrets = sorted(d["metadata"]["name"] for d in docs if d["kind"] == "Secret")
assert secrets == ["ml-pipeline-ui-tensorboard-proxy", "mlpipeline-minio-artifact", "mysql-secret"], secrets
# KFP 2.18's UI signing key: upstream ships the Secret empty and a Job that
# fills it with a random key. install.sh makes the Secret with that key
# instead, as it makes the other two, so the Job (a one-off, which Argo CD
# would hold as part of the Application) and its rights go.
assert "data" not in one("Secret", "ml-pipeline-ui-tensorboard-proxy") and "stringData" not in one("Secret", "ml-pipeline-ui-tensorboard-proxy")
init = [d for d in docs if d["metadata"]["name"].startswith("ml-pipeline-ui-signing-key-init")]
assert sorted(d["kind"] for d in init) == ["ConfigMap", "Job", "Role", "RoleBinding", "ServiceAccount"], [(d["kind"], d["metadata"]["name"]) for d in init]
(job,) = [d for d in init if d["kind"] == "Job"]
assert job["spec"]["template"]["spec"]["containers"][0]["command"] == ["node", "dist/initialize-tensorboard-signing-key.js"], job
docs = [d for d in docs if d not in init]
assert one("Secret", "mysql-secret")["stringData"] == {"password": "", "username": "root"}
docs = [d for d in docs if d["kind"] != "Secret"]
mysql = container("mysql")
assert mysql["env"] == [{"name": "MYSQL_ALLOW_EMPTY_PASSWORD", "value": "true"}], mysql["env"]
mysql["env"] = [{"name": "MYSQL_ROOT_PASSWORD", "valueFrom": {"secretKeyRef": {"name": "mysql-secret", "key": "password"}}}]

# SeaweedFS: KFP 2.18 ships SEAWEEDFS_IMAGE itself (digest included), the
# image components/kfp overlays on 2.16. Checked, not replaced.
sw = container("seaweedfs")
assert sw["image"] == seaweedfs, f"upstream's SeaweedFS is {sw['image']}, not SEAWEEDFS_IMAGE"

# The store's list rights. SEAWEEDFS_IMAGE checks ListBucket against the
# bucket, where the per-namespace user policy grants object access only, so
# KFP 2.18's profile controller sets a bucket policy (ensure_bucket_list_policy)
# letting each namespace list its own private prefixes and denying the
# others'; and its user policy has s3:DeleteObject. Upstream sets both only
# when it makes a namespace's store user. Here they are set on every sync:
# a namespace made before gets them, and a policy that goes is put back.
code = [d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"].startswith("kubeflow-pipelines-profile-controller-code-")]
assert len(code) == 1, code
sync = code[0]["data"]["sync.py"]
# The policy is the only wall between namespaces' listings: upstream's
# method must be exactly patches/ensure_bucket_list_policy.py's (comments aside).
want = open(bucket_policy).read()
want = want[want.index("        def ensure_bucket_list_policy(self, bucket_name):\n"):]
got = sync[sync.index("        def ensure_bucket_list_policy(self, bucket_name):\n"):sync.index("        def sync(self, parent, attachments):\n")]
assert got.rstrip() == want.rstrip(), "upstream's bucket policy changed: compare it with patches/ensure_bucket_list_policy.py"
assert sync.count("self.ensure_bucket_list_policy(S3_BUCKET_NAME)") == 1
# The user policy: upstream's call, as a method (patches/ensure_user_policy.py,
# asserted equal to it), called on both branches.
inline = re.search(r"\n( +)iam\.put_user_policy\(\n.*?\}\)\)\n", sync, re.S)
assert inline and sync.count("iam.put_user_policy(") == 1, "upstream's user policy changed"
method = open(user_policy).read()
body = re.search(r"\n( +)iam\.put_user_policy\(\n.*?\}\)\)\n", method, re.S)
def dedent(t, n): return "\n".join(l[n:] if l.strip() else l for l in t.split("\n"))
assert dedent(inline.group(0), len(inline.group(1))) == dedent(body.group(0), len(body.group(1))), \
    "upstream's user policy is not patches/ensure_user_policy.py's"
sync = sync.replace(inline.group(0), "\n" + inline.group(1) + "self.ensure_user_policy(namespace)\n")
existing = "                desired_resources.append(s3_secret)\n                print('Using existing secret')\n"
assert sync.count(existing) == 1, "upstream's existing-secret branch changed"
sync = sync.replace(existing, existing + "                self.ensure_user_policy(namespace)\n")
anchor = "        def sync(self, parent, attachments):\n"
assert sync.count(anchor) == 1
sync = sync.replace(anchor, method + anchor)
gate = '            if pipeline_enabled != "true":\n                return {"status": {}, "attachments": []}\n'
assert sync.count(gate) == 1, "upstream's sync no longer starts with the pipelines-enabled check"
sync = sync.replace(gate, gate + "\n            self.ensure_bucket_list_policy(S3_BUCKET_NAME)\n")
code[0]["data"]["sync.py"] = sync

# KFP 2.18 ships kubernetes-sigs' Application CRD (applications.app.k8s.io)
# and one Application describing itself, metadata that nothing here reads.
# Its plural is Argo CD's, and kubectl resolves `application` to it first:
# with it installed, `kubectl -n argocd get application X` (and every script
# that said so) answered NotFound (seen on platform-test). Both are dropped.
sig = [d for d in docs if (d["kind"] == "CustomResourceDefinition" and d["metadata"]["name"] == "applications.app.k8s.io")
       or (d["kind"] == "Application" and d.get("apiVersion", "").startswith("app.k8s.io/"))]
assert sorted((d["kind"], d["metadata"]["name"]) for d in sig) == [("Application", "kubeflow"), ("CustomResourceDefinition", "applications.app.k8s.io")], sig
docs = [d for d in docs if d not in sig]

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

# Caching off, platform-wide, and the v1 task API walled off. Upstream leaves
# the v2 step cache cross-namespace in multi-user mode and defers the fix to KFP
# 3.0. Two walls, both asserted here: (1) CACHEENABLED=false on the apiserver, so
# no run reads or writes a task; (2) an Istio DENY on the v1 task API, so even a
# forged call is refused (403). Either closes it; together, caching cannot be
# re-enabled into an open task API. Exploitation details withheld. Drop both once upstream fixes it (KFP >= 3.0).
apiserver = container("ml-pipeline", "ml-pipeline-api-server")
assert not [e for e in apiserver["env"] if e["name"] == "CACHEENABLED"], \
    "upstream now sets CACHEENABLED on the apiserver: reconcile with this patch"
apiserver["env"].append({"name": "CACHEENABLED", "value": "false"})
docs.append({
    "apiVersion": "security.istio.io/v1", "kind": "AuthorizationPolicy",
    "metadata": {"name": "ml-pipeline-no-v1-tasks", "namespace": "kubeflow",
                 "labels": {"app.kubernetes.io/part-of": "homelab"}},
    "spec": {"selector": {"matchLabels": {"app": "ml-pipeline"}},
             "action": "DENY",
             "rules": [{"to": [{"operation": {"paths": [
                 "/apis/v1alpha1/tasks", "/apis/v1alpha1/tasks/*", "/api.TaskService/*"]}}]}]},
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
# KFP 2.18 ships it so (its RBAC migration); checked, so a release that
# gives the create back stops here.
assert vr["verbs"] == ["get"], vr

# A step's retries retry its failures. KFP 2.18's Argo configuration gives
# every template a default retryStrategy, {limit: '2', retryPolicy: OnError}.
# KFP's retry template (a step with set_retry, or dagship's `retries`) sets
# its limit and backoff and no retryPolicy, so it inherits OnError, and Argo
# then retries only its own errors, never a container's non-zero exit: seen on
# platform-test, a step with three retries failed once ("Node not set to be
# retried ... policy=OnError"). Without the default, a template's
# retryStrategy is its own, as on KFP 2.16 (components/kfp): a step retries
# what it asked for, on failure, and a step that asked for none runs once.
# What goes: Argo retrying its own errors (an init or wait container failing)
# on templates that set no retryStrategy. README patch 16.
wcc = one("ConfigMap", "workflow-controller-configmap")["data"]
defaults = yaml.safe_load(wcc["workflowDefaults"])
assert defaults["spec"].get("templateDefaults") == {"retryStrategy": {"limit": "2", "retryPolicy": "OnError"}}, \
    f"upstream's templateDefaults changed: {defaults['spec'].get('templateDefaults')}"
del defaults["spec"]["templateDefaults"]
assert list(defaults["spec"]) == ["ttlStrategy"], defaults
wcc["workflowDefaults"] = yaml.safe_dump(defaults, sort_keys=False, default_flow_style=False)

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
