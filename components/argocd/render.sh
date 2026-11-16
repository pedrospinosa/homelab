#!/usr/bin/env bash
#
# render.sh — regenerate components/argocd/manifests/ (spec P4-12).
#
#   manifests/01-namespace.yaml   argocd
#   manifests/02-crds.yaml        Application, ApplicationSet, AppProject
#   manifests/03-argocd.yaml      the rest of upstream's install.yaml
#
# Upstream's manifests/install.yaml at ARGOCD_VERSION, refused unless it
# matches ARGOCD_INSTALL_SHA256 (C2). Every namespaced object gets the
# namespace `argocd`, which upstream leaves to `kubectl -n` and its
# ClusterRoleBindings already name; a kind this script does not know stops
# the render instead of being guessed at. Two patches, ours. argocd-cm tells
# Argo CD to ignore differences in fields owned by the controllers that
# rewrite them on purpose (C12's documented list): istiod (`pilot-discovery`:
# its webhook's caBundle and failurePolicy) and Kubernetes'
# `clusterrole-aggregation-controller` (an aggregated ClusterRole's rules). A
# person's edit uses another field manager and still shows as drift. And
# upstream's argocd-server-network-policy admits everything, so any pod in the cluster
# could reach Argo CD's API and try its admin login; it admits only the
# argocd namespace here. `kubectl port-forward` goes through the kubelet, not
# the pod network, so the UI over SSH (P4-16) still works. Never touches a
# cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require curl python3-yaml

here="$HL_ROOT/components/argocd"
src="argoproj/argo-cd manifests/install.yaml @ ${ARGOCD_VERSION}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
hl_fetch "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" \
  "$ARGOCD_INSTALL_SHA256" "$tmp/install.yaml"

python3 -I - "$tmp/install.yaml" "$tmp" <<'PY'
import sys, yaml
src, out = sys.argv[1], sys.argv[2]
CLUSTER_SCOPED = {"Namespace", "CustomResourceDefinition", "ClusterRole", "ClusterRoleBinding"}
NAMESPACED = {"ServiceAccount", "ConfigMap", "Secret", "Service", "Deployment", "StatefulSet",
              "Role", "RoleBinding", "NetworkPolicy"}
crds, rest = [], []
for d in yaml.safe_load_all(open(src)):
    if not d:
        continue
    if d["kind"] in NAMESPACED:
        d["metadata"].setdefault("namespace", "argocd")
    elif d["kind"] not in CLUSTER_SCOPED:
        sys.exit(f"render: Argo CD ships a {d['kind']}, which this script does not know the scope of")
    if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "argocd-cm":
        data = d.get("data") or {}
        assert "resource.customizations.ignoreDifferences.all" not in data, "argocd-cm changed upstream; review the patch"
        data["resource.customizations.ignoreDifferences.all"] = (
            "managedFieldsManagers:\n- pilot-discovery\n- clusterrole-aggregation-controller\n")
        d["data"] = data
    if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == "argocd-server-network-policy":
        assert d["spec"].get("ingress") == [{}], "argocd-server-network-policy changed upstream; review the patch"
        d["spec"]["ingress"] = [{"from": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "argocd"}}}]}]
    (crds if d["kind"] == "CustomResourceDefinition" else rest).append(d)
dump = lambda docs: yaml.safe_dump_all(docs, sort_keys=False, default_flow_style=False, width=1000)
open(f"{out}/crds.yaml", "w").write(dump(crds))
open(f"{out}/rest.yaml", "w").write(dump(rest))
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/argocd/render.sh "$src"
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: argocd\n'; } > "$tmp/01-namespace.yaml"
{ hl_rendered_header components/argocd/render.sh "$src (CRDs)"; cat "$tmp/crds.yaml"; } > "$tmp/02-crds.yaml"
{ hl_rendered_header components/argocd/render.sh "$src (+ ignore controller-owned fields, argocd-server ingress from argocd only)"; cat "$tmp/rest.yaml"; } > "$tmp/03-argocd.yaml"
for f in 01-namespace.yaml 02-crds.yaml 03-argocd.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
