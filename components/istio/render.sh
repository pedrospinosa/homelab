#!/usr/bin/env bash
#
# render.sh — regenerate components/istio/manifests/ (spec P4-2), from the
# Kubeflow Community Distribution at KUBEFLOW_DIST_VERSION, as its example
# kustomization installs Istio: the default (sidecar) mode, with the
# oauth2-proxy overlay.
#
#   manifests/01-crds.yaml          common/istio/istio-crds/base
#   manifests/02-istio-system.yaml  common/istio/istio-namespace/base: the
#                                   namespace (Pod Security restricted) and
#                                   its NetworkPolicies
#   manifests/03-istio.yaml         common/istio/istio-install/overlays/
#                                   oauth2-proxy: istiod, the ingress
#                                   gateway, Istio CNI, the deny-all and
#                                   gateway AuthorizationPolicies, and the
#                                   oauth2-proxy external-auth hook
#   manifests/04-kubeflow.yaml      common/kubeflow-namespace/base and
#                                   common/istio/kubeflow-istio-resources/
#                                   base: the kubeflow and kubeflow-system
#                                   namespaces, and kubeflow-gateway
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Four patches, ours:
#   - the gateway's Service is a NodePort (30880 and 30443), which the
#     platform profiles' kind config maps the host's gateway ports to
#     (docs/kind.md: istio-system's restricted Pod Security forbids a pod's
#     hostPort, so the gateway cannot take the node's 80 and 443);
#   - Istio's own resources (Gateway, AuthorizationPolicy, Sidecar) carry an
#     Argo CD sync wave after the rest, so istiod, whose webhook validates
#     them, is healthy first;
#   - the HorizontalPodAutoscalers for istiod and the gateway are dropped:
#     kind has no metrics API (no metrics-server; neither does the
#     distribution), so they can never compute a replica count, and Argo CD
#     rightly calls them Degraded, which fails the sync. Both run one
#     replica on one box. Bring them back with a metrics-server component;
#   - a NetworkPolicy admitting the gateway's listeners (8080, 8443) from
#     anywhere: the distribution's allow-knative-to-istio-gateways selects
#     the gateway pods, so they admit only knative-serving and their own
#     namespace, and NodePort traffic, which arrives NATed from a node,
#     was dropped (the connection opened and hung). Upstream's kind setup
#     reaches the gateway by port-forward, which no policy sees. The same
#     fix the standalone KFP component needed for seaweedfs.
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require git python3-yaml
hl_tool kustomize
kustomize() { "$HL_BIN_DIR/kustomize" "$@"; }

here="$HL_ROOT/components/istio"
dist="$(hl_kubeflow_dist)"
src="kubeflow/manifests @ ${KUBEFLOW_DIST_VERSION}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

kustomize build "$dist/common/istio/istio-crds/base" > "$tmp/crds.yaml"
kustomize build "$dist/common/istio/istio-namespace/base" > "$tmp/ns.yaml"
kustomize build "$dist/common/istio/istio-install/overlays/oauth2-proxy" > "$tmp/istio.yaml"
{ kustomize build "$dist/common/kubeflow-namespace/base"; echo "---"; kustomize build "$dist/common/istio/kubeflow-istio-resources/base"; } > "$tmp/kubeflow.yaml"

python3 -I - "$tmp" <<'PY'
import sys, yaml
tmp = sys.argv[1]
LATER = {("networking.istio.io", "Gateway"), ("security.istio.io", "AuthorizationPolicy"), ("networking.istio.io", "Sidecar")}
def fix(name, gateway=False):
    p = f"{tmp}/{name}"
    docs = [d for d in yaml.safe_load_all(open(p)) if d]
    if gateway:
        hpas = [d["metadata"]["name"] for d in docs if d["kind"] == "HorizontalPodAutoscaler"]
        assert sorted(hpas) == ["istio-ingressgateway", "istiod"], f"Istio's HPAs changed upstream: {hpas}"
        docs = [d for d in docs if d["kind"] != "HorizontalPodAutoscaler"]
    for d in docs:
        if (d["apiVersion"].split("/")[0], d["kind"]) in LATER:
            d["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-wave"] = "1"
        if gateway and d["kind"] == "Service" and d["metadata"]["name"] == "istio-ingressgateway":
            assert d["spec"]["type"] == "ClusterIP", "istio-ingressgateway's Service changed upstream; review the patch"
            d["spec"]["type"] = "NodePort"
            ports = {p["name"]: p for p in d["spec"]["ports"]}
            assert ports["http2"]["port"] == 80 and ports["https"]["port"] == 443, ports
            ports["http2"]["nodePort"] = 30880
            ports["https"]["nodePort"] = 30443
    open(p, "w").write(yaml.safe_dump_all(docs, sort_keys=False, default_flow_style=False, width=1000))
fix("ns.yaml"); fix("istio.yaml", gateway=True); fix("kubeflow.yaml")
p = f"{tmp}/ns.yaml"
docs = [d for d in yaml.safe_load_all(open(p)) if d]
docs.append({"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy",
             "metadata": {"name": "allow-gateway-listeners-from-anywhere", "namespace": "istio-system"},
             "spec": {"podSelector": {"matchLabels": {"app": "istio-ingressgateway", "istio": "ingressgateway"}},
                      "ingress": [{"from": [{"ipBlock": {"cidr": "0.0.0.0/0"}}],
                                   "ports": [{"protocol": "TCP", "port": 8080}, {"protocol": "TCP", "port": 8443}]}],
                      "policyTypes": ["Ingress"]}})
open(p, "w").write(yaml.safe_dump_all(docs, sort_keys=False, default_flow_style=False, width=1000))
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/istio/render.sh "$src common/istio/istio-crds/base"; cat "$tmp/crds.yaml"; } > "$tmp/01-crds.yaml"
{ hl_rendered_header components/istio/render.sh "$src common/istio/istio-namespace/base (+ the gateway's listeners from anywhere)"; cat "$tmp/ns.yaml"; } > "$tmp/02-istio-system.yaml"
{ hl_rendered_header components/istio/render.sh "$src common/istio/istio-install/overlays/oauth2-proxy (+ NodePort gateway, sync waves, no HPAs)"; cat "$tmp/istio.yaml"; } > "$tmp/03-istio.yaml"
{ hl_rendered_header components/istio/render.sh "$src common/kubeflow-namespace/base + common/istio/kubeflow-istio-resources/base (+ sync waves)"; cat "$tmp/kubeflow.yaml"; } > "$tmp/04-kubeflow.yaml"
for f in 01-crds.yaml 02-istio-system.yaml 03-istio.yaml 04-kubeflow.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
