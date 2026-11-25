#!/usr/bin/env bash
#
# render.sh — regenerate components/argo-workflows/manifests/.
#
#   manifests/01-namespaces.yaml       argo, and the runs namespace
#   manifests/02-crds.yaml             Argo's eight CRDs
#   manifests/03-argo-workflows.yaml   the rest of upstream's install.yaml,
#                                      patched (below), and argo-server's NodePort
#   manifests/04-seaweedfs.yaml        extra/seaweedfs.yaml.tmpl: the store
#   manifests/05-runs.yaml             extra/runs.yaml.tmpl: the runs
#                                      namespace's ServiceAccounts and Roles
#
# Upstream is the release asset install.yaml at ARGO_WORKFLOWS_VERSION (the
# cluster-wide install, controller and server in `argo`), refused unless it
# matches ARGO_WORKFLOWS_INSTALL_SHA256 (C2). Three patches, each checked
# against what upstream ships so a release that changes it stops the render:
#
#   argo-server   `--auth-mode=client` (each call made with the caller's
#                 bearer token; upstream's default) said explicitly, and
#                 `--secure=false`: plain HTTP, since upstream's TLS is a
#                 certificate it makes up on every start, which no client can
#                 trust except by not checking. Its readiness probe follows.
#   controller    the default artifact repository: the store's bucket, read
#                 with the Secret every run namespace holds.
#
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require curl envsubst python3-yaml
for v in ARGO_WORKFLOWS_VERSION ARGO_WORKFLOWS_INSTALL_SHA256 SEAWEEDFS_IMAGE ARGO_RUNS_NAMESPACE ARGO_BUCKET; do
  [[ -n "${!v:-}" ]] || die "argo-workflows render: $v is not set (versions.env, profiles/common.env)"
done

here="$HL_ROOT/components/argo-workflows"
src="argoproj/argo-workflows install.yaml @ ${ARGO_WORKFLOWS_VERSION}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
hl_fetch "https://github.com/argoproj/argo-workflows/releases/download/${ARGO_WORKFLOWS_VERSION}/install.yaml" \
  "$ARGO_WORKFLOWS_INSTALL_SHA256" "$tmp/install.yaml"

python3 -I - "$tmp/install.yaml" "$tmp" "$ARGO_WORKFLOWS_VERSION" "$ARGO_BUCKET" <<'PY'
import sys, yaml
src, out, version, bucket = sys.argv[1:5]
CLUSTER_SCOPED = {"CustomResourceDefinition", "ClusterRole", "ClusterRoleBinding", "PriorityClass"}
NAMESPACED = {"ServiceAccount", "ConfigMap", "Service", "Deployment", "Role", "RoleBinding"}
crds, rest, seen = [], [], set()
for d in yaml.safe_load_all(open(src)):
    if not d:
        continue
    k, m = d["kind"], d["metadata"]
    if k in NAMESPACED:
        assert m.get("namespace") == "argo", f"{k} {m['name']}: upstream's namespace changed"
    elif k not in CLUSTER_SCOPED:
        sys.exit(f"render: Argo Workflows ships a {k}, which this script does not know the scope of")
    if k == "Deployment" and m["name"] == "argo-server":
        c = d["spec"]["template"]["spec"]["containers"][0]
        assert c["name"] == "argo-server" and c["args"] == ["server"], "argo-server's args changed upstream; review the patch"
        assert c["image"].endswith(":" + version), c["image"]
        assert c["readinessProbe"]["httpGet"]["scheme"] == "HTTPS", "argo-server's probe changed upstream"
        c["args"] = ["server", "--auth-mode=client", "--secure=false"]
        c["readinessProbe"]["httpGet"]["scheme"] = "HTTP"
        seen.add(k + "/" + m["name"])
    if k == "Deployment" and m["name"] == "workflow-controller":
        assert d["spec"]["template"]["spec"]["containers"][0]["image"].endswith(":" + version)
        seen.add(k + "/" + m["name"])
    if k == "ConfigMap" and m["name"] == "workflow-controller-configmap":
        assert not d.get("data"), "workflow-controller-configmap has data upstream now; review the patch"
        d["data"] = {"artifactRepository": yaml.safe_dump({
            "archiveLogs": False,
            "s3": {
                "bucket": bucket,
                "endpoint": "seaweedfs.argo.svc.cluster.local:8333",
                "insecure": True,
                "accessKeySecret": {"name": "mlpipeline-minio-artifact", "key": "accesskey"},
                "secretKeySecret": {"name": "mlpipeline-minio-artifact", "key": "secretkey"},
            }}, sort_keys=False)}
        seen.add(k + "/" + m["name"])
    (crds if k == "CustomResourceDefinition" else rest).append(d)
want = {"Deployment/argo-server", "Deployment/workflow-controller", "ConfigMap/workflow-controller-configmap"}
assert seen == want, f"render: patched {sorted(seen)}, want {sorted(want)}"
assert len(crds) == 8, f"render: {len(crds)} CRDs, want 8; review"
# argo-server from the host: ARGO_PORT, mapped to this NodePort by
# cluster/kind.yaml.tmpl. A Service of our own, so upstream's stays as it is.
rest.append({"apiVersion": "v1", "kind": "Service",
             "metadata": {"name": "argo-server-nodeport", "namespace": "argo", "labels": {"app": "argo-server"}},
             "spec": {"type": "NodePort", "selector": {"app": "argo-server"},
                      "ports": [{"name": "web", "port": 2746, "targetPort": 2746, "nodePort": 32746, "protocol": "TCP"}]}})
dump = lambda docs: yaml.safe_dump_all(docs, sort_keys=False, default_flow_style=False, width=1000)
open(f"{out}/crds.yaml", "w").write(dump(crds))
open(f"{out}/rest.yaml", "w").write(dump(rest))
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/argo-workflows/render.sh "the argo and $ARGO_RUNS_NAMESPACE namespaces"
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: argo\n---\napiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n' "$ARGO_RUNS_NAMESPACE"
} > "$tmp/01-namespaces.yaml"
{ hl_rendered_header components/argo-workflows/render.sh "$src (CRDs)"; cat "$tmp/crds.yaml"; } > "$tmp/02-crds.yaml"
{ hl_rendered_header components/argo-workflows/render.sh "$src (+ argo-server client auth over HTTP, the artifact repository, argo-server-nodeport)"
  cat "$tmp/rest.yaml"; } > "$tmp/03-argo-workflows.yaml"
# shellcheck disable=SC2016   # the literal variable names envsubst replaces
{ hl_rendered_header components/argo-workflows/render.sh "extra/seaweedfs.yaml.tmpl @ ${SEAWEEDFS_IMAGE%@*}"
  envsubst '${SEAWEEDFS_IMAGE} ${ARGO_BUCKET}' < "$here/extra/seaweedfs.yaml.tmpl"; } > "$tmp/04-seaweedfs.yaml"
# shellcheck disable=SC2016
{ hl_rendered_header components/argo-workflows/render.sh "extra/runs.yaml.tmpl"
  envsubst '${ARGO_RUNS_NAMESPACE}' < "$here/extra/runs.yaml.tmpl"; } > "$tmp/05-runs.yaml"

for f in 01-namespaces.yaml 02-crds.yaml 03-argo-workflows.yaml 04-seaweedfs.yaml 05-runs.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
