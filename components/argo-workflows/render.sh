#!/usr/bin/env bash
#
# render.sh — regenerate components/argo-workflows/manifests/.
#
# Argo Workflows as a host, in the namespace Kubeflow Pipelines runs in
# (KFP_NAMESPACE), presenting what Kubeflow Pipelines presents: the same
# runs namespace, the ServiceAccount workflow-runner, the store at
# seaweedfs.<namespace>:8333 with the Secret mlpipeline-minio-artifact and
# the bucket mlpipeline. So a component that works beside one host works
# beside the other, and a dagship Run Config for Argo is the same with or
# without Kubeflow Pipelines.
#
# Kubeflow Pipelines already runs Argo's workflow controller, at
# ARGO_WORKFLOWS_VERSION, namespaced to that namespace, with a store. What it
# does not run is argo-server, the API dagship's Argo adapter calls. So:
#
#   on a profile with kfp      only argo-server and the submitter are applied:
#     manifests/05-server.yaml          argo-server, from Argo's release
#     manifests/06-submitter.yaml       who may submit through it
#
#   on a profile without kfp   also the Argo half of Kubeflow Pipelines, taken
#                              from components/kfp/manifests as rendered, so it
#                              is the same controller with the same settings:
#     manifests/01-cluster-scoped.no-kfp.yaml   the namespace and Argo's CRDs
#     manifests/02-controller.no-kfp.yaml       the workflow controller
#     manifests/03-store.no-kfp.yaml            seaweedfs, object-store, its NodePort
#     manifests/04-runs.no-kfp.yaml             workflow-runner
#
# A file named *.no-kfp.yaml is applied only where the profile does not
# install kfp (hl_manifests). argo-server is the release asset
# namespace-install.yaml at ARGO_WORKFLOWS_VERSION, refused unless it matches
# ARGO_WORKFLOWS_NAMESPACE_INSTALL_SHA256 (C2); only its server objects are
# used, and what it ships is checked against the lists below, so a release
# that adds or moves something stops the render. Two patches to argo-server,
# each checked against what upstream ships:
#
#   --auth-mode=client   each call is made with the caller's bearer token
#                        (upstream's default, said explicitly)
#   --secure=false       plain HTTP: upstream's TLS is a certificate it makes
#                        up on every start, which no client can trust except
#                        by not checking. Its readiness probe follows.
#
# Run after components/kfp/render.sh (`hl render` does, by components/ORDER).
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require curl python3-yaml
for v in ARGO_WORKFLOWS_VERSION ARGO_WORKFLOWS_NAMESPACE_INSTALL_SHA256 KFP_VERSION KFP_NAMESPACE; do
  [[ -n "${!v:-}" ]] || die "argo-workflows render: $v is not set (versions.env, profiles/common.env)"
done

here="$HL_ROOT/components/argo-workflows"
kfp="$HL_ROOT/components/kfp/manifests"
[[ -r "$kfp/01-cluster-scoped.yaml" && -r "$kfp/02-kfp.yaml" ]] || die "argo-workflows render: components/kfp/manifests is not rendered; run components/kfp/render.sh first"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
hl_fetch "https://github.com/argoproj/argo-workflows/releases/download/${ARGO_WORKFLOWS_VERSION}/namespace-install.yaml" \
  "$ARGO_WORKFLOWS_NAMESPACE_INSTALL_SHA256" "$tmp/namespace-install.yaml"

python3 -I - "$tmp/namespace-install.yaml" "$kfp" "$tmp" "$ARGO_WORKFLOWS_VERSION" "$KFP_NAMESPACE" <<'PY'
import sys, yaml
src, kfp, out, version, ns = sys.argv[1:6]
load = lambda p: [d for d in yaml.safe_load_all(open(p)) if d]
key = lambda d: (d["kind"], d["metadata"]["name"])
dump = lambda docs: yaml.safe_dump_all(docs, sort_keys=False, default_flow_style=False, width=1000)

# --- argo-server, from Argo's own namespace install ---------------------------
SERVER = [("ServiceAccount", "argo-server"), ("Role", "argo-server-role"), ("RoleBinding", "argo-server-binding"),
          ("Service", "argo-server"), ("Deployment", "argo-server")]
# The controller's half, which Kubeflow Pipelines brings (below).
CONTROLLER = [("ServiceAccount", "argo"), ("Role", "argo-role"), ("RoleBinding", "argo-binding"),
              ("ConfigMap", "workflow-controller-configmap"), ("PriorityClass", "workflow-controller"),
              ("Deployment", "workflow-controller")]
upstream = load(src)
names = sorted(key(d) for d in upstream if d["kind"] != "CustomResourceDefinition")
assert names == sorted(SERVER + CONTROLLER), f"render: Argo's namespace install ships {names}; review"
upstream_crds = sorted(d["metadata"]["name"] for d in upstream if d["kind"] == "CustomResourceDefinition")
server = []
for d in upstream:
    if key(d) not in SERVER:
        continue
    assert "namespace" not in d["metadata"], f"{key(d)}: upstream names a namespace now"
    d["metadata"]["namespace"] = ns
    if d["kind"] == "RoleBinding":
        for s in d["subjects"]:
            assert s["kind"] == "ServiceAccount" and "namespace" not in s, s
            s["namespace"] = ns
    if d["kind"] == "Deployment":
        c = d["spec"]["template"]["spec"]["containers"][0]
        assert c["name"] == "argo-server" and c["args"] == ["server", "--namespaced"], f"argo-server's args changed upstream: {c['args']}"
        assert c["image"].endswith(":" + version), c["image"]
        assert c["readinessProbe"]["httpGet"]["scheme"] == "HTTPS", "argo-server's probe changed upstream"
        c["args"] = ["server", "--namespaced", "--auth-mode=client", "--secure=false"]
        c["readinessProbe"]["httpGet"]["scheme"] = "HTTP"
    server.append(d)
assert sorted(key(d) for d in server) == sorted(SERVER)
# argo-server from the host: ARGO_PORT, mapped to this NodePort by
# cluster/kind.yaml.tmpl. A Service of our own, so upstream's stays as it is.
server.append({"apiVersion": "v1", "kind": "Service",
               "metadata": {"name": "argo-server-nodeport", "namespace": ns, "labels": {"app": "argo-server"}},
               "spec": {"type": "NodePort", "selector": {"app": "argo-server"},
                        "ports": [{"name": "web", "port": 2746, "targetPort": 2746, "nodePort": 32746, "protocol": "TCP"}]}})

# --- the Argo half of Kubeflow Pipelines, for a profile without it ------------
cluster = load(f"{kfp}/01-cluster-scoped.yaml")
namespaced = load(f"{kfp}/02-kfp.yaml")
pick = lambda docs, keys: [next(d for d in docs if key(d) == k) for k in keys]
(namespace,) = [d for d in cluster if d["kind"] == "Namespace"]
assert namespace["metadata"]["name"] == ns, f"Kubeflow Pipelines renders namespace {namespace['metadata']['name']}, not {ns}"
crds = [d for d in cluster if d["kind"] == "CustomResourceDefinition" and d["spec"]["group"] == "argoproj.io"]
assert sorted(d["metadata"]["name"] for d in crds) == upstream_crds, "Kubeflow Pipelines' Argo CRDs are not this Argo release's"
controller = pick(namespaced, CONTROLLER)
(dep,) = [d for d in controller if d["kind"] == "Deployment"]
c = dep["spec"]["template"]["spec"]["containers"][0]
assert c["image"].endswith("workflow-controller:" + version), f"Kubeflow Pipelines runs {c['image']}, not Argo {version}: argo-server would not match its controller"
assert "--namespaced" in c["args"], c["args"]
STORE = [("ServiceAccount", "seaweedfs"), ("PersistentVolumeClaim", "seaweedfs-pvc"), ("Deployment", "seaweedfs"),
         ("Service", "seaweedfs"), ("NetworkPolicy", "seaweedfs"), ("Service", "object-store"),
         ("Service", "seaweedfs-s3-nodeport")]
store = pick(namespaced, STORE)
for d in controller + store:
    assert d["kind"] == "PriorityClass" or d["metadata"].get("namespace") == ns, key(d)
# workflow-runner, the ServiceAccount a dagship step runs as. Kubeflow
# Pipelines binds it to its own pipeline-runner Role; without that Role it
# gets what Argo's executor needs and no more.
runs = [
    {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": "workflow-runner", "namespace": ns}},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": "workflow-runner", "namespace": ns},
     "rules": [{"apiGroups": ["argoproj.io"], "resources": ["workflowtaskresults"], "verbs": ["create", "patch"]}]},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": "workflow-runner", "namespace": ns},
     "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": "workflow-runner"},
     "subjects": [{"kind": "ServiceAccount", "name": "workflow-runner", "namespace": ns}]},
]
# Who may submit through argo-server: one ServiceAccount whose token a client
# presents. In this namespace only, and nothing but Workflows and their logs.
submitter = [
    {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": "workflow-submitter", "namespace": ns}},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": "workflow-submitter", "namespace": ns},
     "rules": [{"apiGroups": ["argoproj.io"], "resources": ["workflows"], "verbs": ["create", "get", "list", "watch", "delete", "patch"]},
               {"apiGroups": [""], "resources": ["pods"], "verbs": ["get", "list", "watch"]},
               {"apiGroups": [""], "resources": ["pods/log"], "verbs": ["get"]}]},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": "workflow-submitter", "namespace": ns},
     "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": "workflow-submitter"},
     "subjects": [{"kind": "ServiceAccount", "name": "workflow-submitter", "namespace": ns}]},
]
for name, docs in [("01-cluster-scoped.no-kfp", [namespace] + crds), ("02-controller.no-kfp", controller),
                   ("03-store.no-kfp", store), ("04-runs.no-kfp", runs), ("05-server", server), ("06-submitter", submitter)]:
    open(f"{out}/{name}.yaml", "w").write(dump(docs))
PY

argo="argoproj/argo-workflows namespace-install.yaml @ ${ARGO_WORKFLOWS_VERSION}"
from_kfp="components/kfp/manifests (Kubeflow Pipelines ${KFP_VERSION})"
mkdir -p "$here/manifests"
rm -f "$here/manifests"/*.yaml
emit() {  # emit FILE SOURCE
  { hl_rendered_header components/argo-workflows/render.sh "$2"; cat "$tmp/$1"; } > "$here/manifests/$1"
  ok "rendered manifests/$1 ($(grep -c '^kind:' "$here/manifests/$1") objects)"
}
emit 01-cluster-scoped.no-kfp.yaml "$from_kfp: the namespace and Argo's CRDs"
emit 02-controller.no-kfp.yaml     "$from_kfp: the workflow controller"
emit 03-store.no-kfp.yaml          "$from_kfp: seaweedfs, object-store and its NodePort"
emit 04-runs.no-kfp.yaml           "components/argo-workflows/render.sh itself: workflow-runner"
emit 05-server.yaml                "$argo (argo-server, client auth over HTTP, argo-server-nodeport)"
emit 06-submitter.yaml             "components/argo-workflows/render.sh itself: workflow-submitter"
