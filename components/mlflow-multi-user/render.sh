#!/usr/bin/env bash
#
# render.sh — regenerate components/mlflow-multi-user/manifests/ (spec P4-7):
# MLflow with Kubeflow's integration, so that an MLflow workspace is a
# Profile's namespace and Kubernetes RBAC decides who reads and writes in it.
#
#   manifests/01-roles.yaml    ours: kubeflow-mlflow-edit / -view, aggregated
#                              into kubeflow-edit / -view, so a Profile's
#                              people get MLflow in their namespace
#   manifests/02-cluster.yaml  the server's ClusterRoles and bindings
#   manifests/03-mlflow.yaml   in kubeflow: the server, its Service, PVC and
#                              NetworkPolicy, and its Istio route and policy
#
# From the integration's own chart (oci://ghcr.io/kubeflow/charts/mlflow at
# MLFLOW_K8S_PLUGINS_VERSION), fetched with the pinned helm and checked
# against MLFLOW_K8S_CHART_SHA256 before helm renders it (D2), with our image
# (images/mlflow-kubeflow: the same MLflow as everywhere else, pinned). The
# Kubeflow distribution at KUBEFLOW_DIST_VERSION has no MLflow.
#
# How a request is authorized. MLflow is reachable only from Istio's ingress
# gateway (the chart's AuthorizationPolicy, by mesh identity). The gateway
# authenticates every request and writes kubeflow-userid / kubeflow-groups
# itself (a person's Dex email, or a service account's
# system:serviceaccount:<ns>:<name>), replacing any a client sent
# (components/oauth2-proxy proves it). MLflow, in trusted-proxy mode
# (subject_access_review), asks Kubernetes whether that user may do the
# request's verb on mlflow.kubeflow.org experiments, registeredmodels or
# datasets in the request's workspace, which is a namespace.
#
# Our patches, each asserting what it expects upstream to ship so a change
# there fails the render:
#   - the server's arguments and environment, read whole: workspaces on, the
#     kubernetes-auth app, trusted-proxy mode on our gateway's headers,
#     MLflow's own security middleware on, no job runner;
#   - its ClusterRole without the cluster-wide read of Secrets named
#     mlflow-artifact-connection: those serve the optional MLflowConfig CRD
#     (a namespace's own artifact root), which is not installed here, and
#     the integration reads them only when an MLflowConfig exists;
#   - only the ingress gateway's identity is admitted;
#   - nothing in git that holds a credential: the S3 key is the Secret
#     mlflow-multi-user-s3, which install.sh makes (C8, C12).
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require python3-yaml
hl_tool helm
helm() { "$HL_BIN_DIR/helm" "$@"; }

here="$HL_ROOT/components/mlflow-multi-user"
v="$MLFLOW_K8S_PLUGINS_VERSION"
src="kubeflow/mlflow-integration chart @ ${v}"
image="$("$HL_ROOT/images/mlflow-kubeflow/build.sh" --print-image)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

helm pull "oci://ghcr.io/kubeflow/charts/mlflow" --version "$v" --destination "$tmp" >/dev/null 2>&1 \
  || die "mlflow-multi-user: cannot fetch the chart $v"
echo "$MLFLOW_K8S_CHART_SHA256  $tmp/mlflow-$v.tgz" | sha256sum -c --quiet - >/dev/null 2>&1 \
  || die "mlflow-multi-user: chart does not match MLFLOW_K8S_CHART_SHA256"
tar -xzf "$tmp/mlflow-$v.tgz" -C "$tmp"

# The hosts MLflow answers (its Host allow-list): each platform profile's
# gateway, and the gateway's in-cluster names, which a pipeline step uses.
hosts="$(grep -h '^PLATFORM_URL=' "$HL_ROOT"/profiles/*.env | sed -E 's|^PLATFORM_URL="https?://([^/"]+)/?"$|\1|' | LC_ALL=C sort -u)"
[[ -n "$hosts" ]] || die "no profile sets PLATFORM_URL"
origins="$(grep -h '^PLATFORM_URL=' "$HL_ROOT"/profiles/*.env | sed -E 's|^PLATFORM_URL="([^"]+)"$|\1|' | sed 's|/$||' | LC_ALL=C sort -u | paste -sd, -)"

HL_HOSTS="$hosts" HL_ORIGINS="$origins" HL_IMAGE="$image" python3 -I - > "$tmp/values.yaml" <<'PY'
import os, yaml
image, tag = os.environ["HL_IMAGE"].rsplit(":", 1)
gw = "istio-ingressgateway.istio-system"
hosts = [h for h in os.environ["HL_HOSTS"].split("\n") if h]
for h in (gw, gw + ".svc", gw + ".svc.cluster.local"):
    hosts += [h, h + ":*"]
print(yaml.safe_dump({
    "image": {"repository": image, "tag": tag, "pullPolicy": "Always"},
    "mlflow": {
        "backendStoreUri": "sqlite:////mlflow/mlflow.db",
        "artifactsDestination": "s3://mlpipeline/mlflow-multi-user",
        "authorizationMode": "subject_access_review",
        "staticPrefix": "/mlflow",
        "allowedHosts": hosts,
        "corsAllowedOrigins": os.environ["HL_ORIGINS"],
        "workspaceLabelSelector": "app.kubernetes.io/part-of=kubeflow-profile",
    },
    "env": [
        {"name": "MLFLOW_K8S_AUTH_REMOTE_USER_HEADER", "value": "kubeflow-userid"},
        {"name": "MLFLOW_K8S_AUTH_REMOTE_GROUPS_HEADER", "value": "kubeflow-groups"},
        {"name": "MLFLOW_S3_ENDPOINT_URL", "value": "http://seaweedfs.kubeflow:8333"},
        {"name": "AWS_DEFAULT_REGION", "value": "us-east-1"},
        {"name": "AWS_ACCESS_KEY_ID", "valueFrom": {"secretKeyRef": {"name": "mlflow-multi-user-s3", "key": "accesskey"}}},
        {"name": "AWS_SECRET_ACCESS_KEY", "valueFrom": {"secretKeyRef": {"name": "mlflow-multi-user-s3", "key": "secretkey"}}},
    ],
    "storage": {"enabled": True, "size": "5Gi"},
    "istio": {
        "enabled": True,
        "virtualService": {"enabled": True, "gateways": ["kubeflow/kubeflow-gateway"], "hosts": ["*"]},
        "authorizationPolicy": {"enabled": True, "action": "ALLOW", "rules": [
            {"from": [{"source": {"principals": ["cluster.local/ns/istio-system/sa/istio-ingressgateway-service-account"]}}]}]},
        "destinationRule": {"enabled": True},
    },
    "networkPolicy": {"enabled": True},
    "metrics": {"enabled": False},
    "garbageCollection": {"enabled": False},
    "traceArchival": {"enabled": False},
}, sort_keys=False))
PY
helm template mlflow "$tmp/mlflow" --namespace kubeflow --no-hooks -f "$tmp/values.yaml" > "$tmp/all.yaml"

HL_IMAGE="$image" HL_HOSTS="$hosts" HL_ORIGINS="$origins" python3 -I - "$tmp" <<'PY'
import os, sys, yaml
tmp = sys.argv[1]
docs = [d for d in yaml.safe_load_all(open(f"{tmp}/all.yaml")) if d]
def save(n, ds):
    open(f"{tmp}/{n}", "w").write(yaml.safe_dump_all(ds, sort_keys=False, default_flow_style=False, width=1000))
def one(kind, name):
    found = [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name]
    assert len(found) == 1, f"upstream changed: {len(found)} {kind}/{name}"
    return found[0]

kinds = sorted((d["kind"], d["metadata"]["name"]) for d in docs)
assert kinds == [("AuthorizationPolicy", "mlflow"), ("ClusterRole", "mlflow"), ("ClusterRole", "mlflow-sar-scope"),
                 ("ClusterRoleBinding", "mlflow"), ("ClusterRoleBinding", "mlflow-sar-scope"), ("Deployment", "mlflow"),
                 ("DestinationRule", "mlflow"), ("NetworkPolicy", "mlflow"), ("PersistentVolumeClaim", "mlflow"),
                 ("Service", "mlflow"), ("ServiceAccount", "mlflow"), ("VirtualService", "mlflow")], f"upstream's objects changed: {kinds}"
CLUSTER = {"ClusterRole", "ClusterRoleBinding"}
for d in docs:
    if d["kind"] not in CLUSTER:
        assert d["metadata"].get("namespace") == "kubeflow", f"{d['kind']}/{d['metadata']['name']} is not in kubeflow"

# The server, read whole.
dep = one("Deployment", "mlflow")
pod = dep["spec"]["template"]
assert dep["spec"]["replicas"] == 1 and dep["spec"]["strategy"]["type"] == "Recreate", "one process tree on the SQLite file"
assert pod["spec"]["serviceAccountName"] == "mlflow"
assert pod["metadata"].get("labels", {}).get("sidecar.istio.io/inject") != "false" and \
       (pod["metadata"].get("annotations") or {}).get("sidecar.istio.io/inject") != "false", "the server must be in the mesh: its policy admits by mesh identity"
(c,) = pod["spec"]["containers"]
assert c["image"] == os.environ["HL_IMAGE"], c["image"]
assert c["command"] == ["mlflow"], c["command"]
hosts = [h for h in os.environ["HL_HOSTS"].split("\n") if h]
args = c["args"]
want = ["server", "--serve-artifacts", "--artifacts-destination=s3://mlpipeline/mlflow-multi-user", "--app-name=kubernetes-auth",
        "--enable-workspaces", "--workspace-store-uri=kubernetes://", "--host=0.0.0.0", "--port=5000", "--workers=1",
        "--allowed-hosts", args[args.index("--allowed-hosts") + 1], "--static-prefix=/mlflow"]
assert args == want, f"the server's arguments changed: {args}"
allowed = args[args.index("--allowed-hosts") + 1].split(",")
for h in hosts:
    assert h in allowed, f"{h} is not an allowed host"
env = {e["name"]: e for e in c["env"]}
assert sorted(env) == sorted(["MLFLOW_DISABLE_TELEMETRY", "MLFLOW_SERVER_ENABLE_JOB_EXECUTION", "MLFLOW_BACKEND_STORE_URI",
    "MLFLOW_K8S_AUTH_AUTHORIZATION_MODE", "MLFLOW_K8S_WORKSPACE_LABEL_SELECTOR", "MLFLOW_SERVER_DISABLE_SECURITY_MIDDLEWARE",
    "MLFLOW_K8S_AUTH_REMOTE_USER_HEADER", "MLFLOW_K8S_AUTH_REMOTE_GROUPS_HEADER", "MLFLOW_S3_ENDPOINT_URL",
    "AWS_DEFAULT_REGION", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "MLFLOW_SERVER_CORS_ALLOWED_ORIGINS"]), \
    f"the server's environment changed: {sorted(env)}"
assert env["MLFLOW_SERVER_CORS_ALLOWED_ORIGINS"]["value"] == os.environ["HL_ORIGINS"], env["MLFLOW_SERVER_CORS_ALLOWED_ORIGINS"]
for k in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"):
    assert env[k] == {"name": k, "valueFrom": {"secretKeyRef": {"name": "mlflow-multi-user-s3", "key": "accesskey" if "ACCESS_KEY_ID" in k else "secretkey"}}}, k
for k, v in (("MLFLOW_SERVER_ENABLE_JOB_EXECUTION", "false"), ("MLFLOW_SERVER_DISABLE_SECURITY_MIDDLEWARE", "false"),
             ("MLFLOW_K8S_AUTH_AUTHORIZATION_MODE", "subject_access_review"), ("MLFLOW_K8S_AUTH_REMOTE_USER_HEADER", "kubeflow-userid"),
             ("MLFLOW_K8S_AUTH_REMOTE_GROUPS_HEADER", "kubeflow-groups"), ("MLFLOW_DISABLE_TELEMETRY", "true"),
             ("MLFLOW_K8S_WORKSPACE_LABEL_SELECTOR", "app.kubernetes.io/part-of=kubeflow-profile")):
    assert env[k].get("value") == v, f"{k} is {env[k]}"
assert "MLFLOW_K8S_DEFAULT_WORKSPACE" not in env, "a request without a workspace must be refused, not given one"

# Only the gateway's identity reaches it.
ap = one("AuthorizationPolicy", "mlflow")["spec"]
assert ap["action"] == "ALLOW" and ap["rules"] == [{"from": [{"source": {"principals": [
    "cluster.local/ns/istio-system/sa/istio-ingressgateway-service-account"]}}]}], ap
assert ap["selector"]["matchLabels"] == {k: pod["metadata"]["labels"][k] for k in ap["selector"]["matchLabels"]}, "the policy no longer selects the server"
vs = one("VirtualService", "mlflow")["spec"]
assert vs["gateways"] == ["kubeflow/kubeflow-gateway"], vs["gateways"]

# The server's cluster-wide rights.
def rules(name):
    return [(tuple(r["apiGroups"]), tuple(r["resources"]), tuple(r.get("resourceNames", ())), tuple(r["verbs"]))
            for r in one("ClusterRole", name)["rules"]]
server = one("ClusterRole", "mlflow")
assert rules("mlflow") == [
    (("",), ("namespaces",), (), ("get", "list", "watch")),
    (("",), ("secrets",), ("mlflow-artifact-connection",), ("get", "list", "watch")),
    (("mlflow.kubeflow.org",), ("mlflowconfigs",), (), ("get", "list", "watch")),
    (("authorization.k8s.io",), ("subjectaccessreviews",), (), ("create",)),
], f"the server's ClusterRole changed: {rules('mlflow')}"
server["rules"] = [r for r in server["rules"] if r["resources"] != ["secrets"]]
assert rules("mlflow-sar-scope") == [
    (("authentication.k8s.io",), ("users", "groups"), (), ("impersonate:user-info",)),
    (("authorization.k8s.io",), ("selfsubjectrulesreviews",), (), ("impersonate-on:user-info:create",)),
], f"the server's impersonation changed: {rules('mlflow-sar-scope')}"
assert not any(d["kind"] in ("Secret", "CustomResourceDefinition") for d in docs)

# Ours: what a Profile's people (and its default-editor) may do in MLflow,
# in their own namespace. Only tracking, the registry and datasets: not
# MLflow's AI gateway (its secrets are provider API keys), assistants,
# skills or MCP servers, which nobody is given.
RES = ["experiments", "registeredmodels", "datasets"]
def role(name, verbs, aggregate):
    return {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole",
            "metadata": {"name": name, "labels": {f"rbac.authorization.kubeflow.org/aggregate-to-{a}": "true" for a in aggregate}},
            "rules": [{"apiGroups": ["mlflow.kubeflow.org"], "resources": RES, "verbs": verbs}]}
roles = [role("kubeflow-mlflow-edit", ["get", "list", "create", "update", "delete"], ["kubeflow-edit", "kubeflow-admin"]),
         role("kubeflow-mlflow-view", ["get", "list"], ["kubeflow-view"])]

cluster = [d for d in docs if d["kind"] in CLUSTER]
namespaced = [d for d in docs if d["kind"] not in CLUSTER]
save("01.yaml", roles); save("02.yaml", cluster); save("03.yaml", namespaced)
PY

mkdir -p "$here/manifests"
out() {  # out FILE NAME SOURCE
  { hl_rendered_header components/mlflow-multi-user/render.sh "$3"; cat "$tmp/$1"; } > "$tmp/$2"
  mv "$tmp/$2" "$here/manifests/$2"
  ok "rendered manifests/$2 ($(grep -c '^kind:' "$here/manifests/$2") objects)"
}
out 01.yaml 01-roles.yaml "components/mlflow-multi-user/render.sh (ours: the roles)"
out 02.yaml 02-cluster.yaml "$src (cluster-scoped)"
out 03.yaml 03-mlflow.yaml "$src (kubeflow)"
