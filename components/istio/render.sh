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
#                                   gateway, Istio CNI, the deny-all
#                                   policy and the gateway's ALLOW-all one,
#                                   and oauth2-proxy declared as the mesh's
#                                   external authorizer (unused until the
#                                   oauth2-proxy component's CUSTOM policy)
#   manifests/04-kubeflow.yaml      common/kubeflow-namespace/base and
#                                   common/istio/kubeflow-istio-resources/
#                                   base: the kubeflow and kubeflow-system
#                                   namespaces, kubeflow-gateway and the
#                                   kubeflow-istio-* ClusterRoles
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Our patches, each asserting what it expects upstream
# to ship so a change there fails the render:
#   - the gateway is a NodePort Service on 30008 (HTTP) and 30043 (HTTPS),
#     which the platform profiles' kind config maps the host's gateway ports
#     to (GATEWAY_NODE_*_PORT, checked by lint). istio-system's restricted Pod
#     Security forbids a pod's hostPort (docs/kind.md). Both sit in the
#     NodePort range's static band, which the API server never hands out on
#     its own, so no other Service can take them first;
#   - the gateway runs on the control plane, the ingress-ready node kind
#     publishes the ports on, and its Service has externalTrafficPolicy
#     Local: traffic reaches it with its client's address, unNATed, so the
#     policy below can tell pods from everyone else (ingress-nginx's kind
#     pattern; a nodeSelector and a toleration, both allowed by Pod Security);
#   - no rule opening ml-pipeline's 8443 (26.10's, for a Pipelines webhook
#     that does not run with pipelines in MySQL);
#   - a NetworkPolicy admitting the gateway's listeners (8080, 8443) from
#     everywhere but the cluster's pods: the distribution's
#     allow-knative-to-istio-gateways selects the gateway pods, so they admit
#     only knative-serving and their own namespace, and traffic from the host
#     was dropped (the connection opened and hung). Upstream's kind setup
#     reaches the gateway by port-forward, which no policy sees;
#   - no HorizontalPodAutoscalers for istiod and the gateway: kind has no
#     metrics API (no metrics-server; neither does the distribution), so they
#     can never compute a replica count, and Argo CD rightly calls them
#     Degraded, which fails the sync. Both Deployments get replicas: 1
#     instead, which upstream leaves to the HPA: a field git does not set is
#     a field neither Argo CD nor `hl diff` compares;
#   - no Kubernetes Ingress on the gateway (mesh ingressControllerMode OFF):
#     Istio's default serves any Ingress of class istio there, and a
#     Profile's editors may create Ingresses (components/kubeflow-roles), so
#     one could otherwise route the gateway, /dex/ included;
#   - nothing in git that a controller rewrites (C12): the validating
#     webhook's failurePolicy is Fail, which istiod sets once it serves (git
#     says Ignore), and an aggregated ClusterRole carries no rules, which the
#     aggregation controller fills in;
#   - the two Sidecars upstream puts in namespace kubeflow move to the file
#     that creates it;
#   - the kubeflow and kubeflow-system namespaces survive their
#     Application's deletion (Delete=false): later components live in them,
#     and uninstall.sh removes them itself once nothing else does.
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
kustomize build "$dist/common/istio/cluster-local-gateway/overlays/m2m-auth" > "$tmp/local.yaml"
# Each platform profile's Dex issuer, as components/oauth2-proxy renders the
# Kubeflow gateway's.
grep -h '^PLATFORM_URL=' "$HL_ROOT"/profiles/*.env | sed -E 's/^PLATFORM_URL="([^"]+)"$/\1\/dex/' | LC_ALL=C sort -u > "$tmp/issuers"

python3 -I - "$tmp" <<'PY'
import sys, yaml
tmp = sys.argv[1]
DEX_ISSUERS = [l.strip() for l in open(f"{tmp}/issuers") if l.strip()]
HTTP, HTTPS, POD_CIDR = 30008, 30043, "10.244.0.0/16"  # POD_CIDR: kind's default podSubnet
GATEWAY = {"app": "istio-ingressgateway", "istio": "ingressgateway"}
load = lambda n: [d for d in yaml.safe_load_all(open(f"{tmp}/{n}")) if d]
def save(n, docs):
    open(f"{tmp}/{n}", "w").write(yaml.safe_dump_all(docs, sort_keys=False, default_flow_style=False, width=1000))
def one(docs, kind, name):
    found = [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name]
    assert len(found) == 1, f"upstream changed: {len(found)} {kind}/{name}"
    return found[0]

istio, kf, ns = load("istio.yaml"), load("kubeflow.yaml"), load("ns.yaml")

hpas = sorted(d["metadata"]["name"] for d in istio if d["kind"] == "HorizontalPodAutoscaler")
assert hpas == ["istio-ingressgateway", "istiod"], f"Istio's HPAs changed upstream: {hpas}"
istio = [d for d in istio if d["kind"] != "HorizontalPodAutoscaler"]
for name in hpas:
    spec = one(istio, "Deployment", name)["spec"]
    assert "replicas" not in spec, f"{name} now sets replicas upstream; review the patch"
    spec["replicas"] = 1

gw = one(istio, "Deployment", "istio-ingressgateway")
pod = gw["spec"]["template"]
assert all(pod["metadata"]["labels"].get(k) == v for k, v in GATEWAY.items()), "the gateway's pod labels changed upstream"
placed = [k for k in ("nodeSelector", "tolerations") if pod["spec"].get(k)] + \
         [k for k, v in (pod["spec"].get("affinity") or {}).items() if v]  # Helm leaves nodeAffinity: {}
assert not placed, f"the gateway is placed upstream now ({placed}); review the patch"
pod["spec"]["nodeSelector"] = {"ingress-ready": "true"}
pod["spec"]["tolerations"] = [{"key": "node-role.kubernetes.io/control-plane", "operator": "Exists", "effect": "NoSchedule"}]

svc = one(istio, "Service", "istio-ingressgateway")["spec"]
assert svc["type"] == "ClusterIP" and "externalTrafficPolicy" not in svc, "istio-ingressgateway's Service changed upstream; review the patch"
assert svc["selector"] == GATEWAY, svc["selector"]
ports = {p["name"]: p for p in svc["ports"]}
assert ports["http2"]["port"] == 80 and ports["http2"]["targetPort"] == 8080, ports
assert ports["https"]["port"] == 443 and ports["https"]["targetPort"] == 8443, ports
svc["type"] = "NodePort"
svc["externalTrafficPolicy"] = "Local"
ports["http2"]["nodePort"], ports["https"]["nodePort"] = HTTP, HTTPS

# No Kubernetes Ingress: Istio's default (STRICT) serves every Ingress of
# class istio on the ingress gateway, and a Profile's editors may create
# Ingresses (kubeflow-roles). Routes come from VirtualServices only, which no
# user may write.
mesh_cm = one(istio, "ConfigMap", "istio")
mesh = yaml.safe_load(mesh_cm["data"]["mesh"])
assert "ingressControllerMode" not in mesh, "upstream sets ingressControllerMode now; review the patch"
mesh_cm["data"]["mesh"] = mesh_cm["data"]["mesh"].rstrip("\n") + "\ningressControllerMode: \"OFF\""
assert yaml.safe_load(mesh_cm["data"]["mesh"])["ingressControllerMode"] == "OFF"

vwc = [d for d in istio if d["kind"] == "ValidatingWebhookConfiguration"]
assert len(vwc) == 1 and len(vwc[0]["webhooks"]) == 1 and vwc[0]["webhooks"][0]["failurePolicy"] == "Ignore", "Istio's validating webhook changed upstream"
vwc[0]["webhooks"][0]["failurePolicy"] = "Fail"
for d in istio + kf:
    if d["kind"] == "ClusterRole" and "aggregationRule" in d:
        assert not d.get("rules"), f"aggregated ClusterRole {d['metadata']['name']} now has rules in git"
        d.pop("rules", None)

moved = [d for d in istio if d["metadata"].get("namespace") in ("kubeflow", "kubeflow-system")]
assert sorted(d["kind"] + "/" + d["metadata"]["name"] for d in moved) == \
    ["Sidecar/ml-pipeline-ui-exception", "Sidecar/notebook-controller-exception"], [d["metadata"]["name"] for d in moved]
istio = [d for d in istio if d not in moved]
kf += moved
for name in ("kubeflow", "kubeflow-system"):
    one(kf, "Namespace", name)["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-options"] = "Delete=false"

# 26.10 opens ml-pipeline's 8443 to every source, for Pipelines' PipelineVersion
# webhook. That webhook runs only when pipelines are stored as Kubernetes
# objects, which this install does not do (kfp-multi-user keeps them in
# MySQL): nothing listens there and no Service serves it, so the rule goes.
mlp = one(kf, "NetworkPolicy", "ml-pipeline")
hook = {"ports": [{"port": 8443, "protocol": "TCP"}]}
assert mlp["spec"]["ingress"].count(hook) == 1, mlp["spec"]["ingress"]
mlp["spec"]["ingress"].remove(hook)
ns.append({"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy",
           "metadata": {"name": "allow-gateway-listeners-from-outside", "namespace": "istio-system"},
           "spec": {"podSelector": {"matchLabels": dict(GATEWAY)},
                    "ingress": [{"from": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": [POD_CIDR]}}],
                                 "ports": [{"protocol": "TCP", "port": 8080}, {"protocol": "TCP", "port": 8443}]}],
                    "policyTypes": ["Ingress"]}})

# The cluster-local gateway (P5-1): what Knative's in-cluster names route
# through (components/knative-serving), so a pod reaches a served model
# without leaving the cluster. Every call needs a service account's token,
# whose subject becomes kubeflow-userid (as on the Kubeflow gateway), so the
# model's namespace policy judges the caller.
local = load("local.yaml")
assert {d["metadata"].get("namespace") for d in local} == {"istio-system"}, "the local gateway left istio-system"
LOCAL = {"app": "cluster-local-gateway", "istio": "cluster-local-gateway"}
deny = one(local, "AuthorizationPolicy", "cluster-local-gateway-require-jwt")
assert deny["spec"]["action"] == "DENY" and deny["spec"]["selector"]["matchLabels"] == LOCAL \
    and [r["from"] for r in deny["spec"]["rules"]] == [[{"source": {"notRequestPrincipals": ["*"]}}]], deny["spec"]
ra = one(local, "RequestAuthentication", "cluster-local-gateway-jwt")
assert sorted(r["issuer"] for r in ra["spec"]["jwtRules"]) == ["https://kubernetes.default.svc", "https://kubernetes.default.svc.cluster.local"]
assert all(r["outputClaimToHeaders"] == [{"claim": "sub", "header": "kubeflow-userid"}] for r in ra["spec"]["jwtRules"]), ra["spec"]
assert all(r["jwksUri"] == "http://cluster-jwks-proxy.istio-system.svc.cluster.local/openid/v1/jwks" for r in ra["spec"]["jwtRules"])
# The tokens it takes are the Kubeflow gateway's (components/oauth2-proxy):
# a service account's, for the audiences the gateway takes (upstream sets
# none, so any audience was taken), and a Dex login's, its email as
# kubeflow-userid. Without the latter a person who logs in (a Profile owned
# by an email) was refused every model: the gateway forwards Dex's token,
# which this gateway did not know.
assert DEX_ISSUERS and all(i.endswith("/dex") for i in DEX_ISSUERS), DEX_ISSUERS
bearer = {"fromHeaders": [{"name": "Authorization", "prefix": "Bearer "}], "forwardOriginalToken": True}
ra["spec"]["jwtRules"] = [
    dict(bearer, issuer=iss, jwksUri="http://cluster-jwks-proxy.istio-system.svc.cluster.local/openid/v1/jwks",
         audiences=["https://kubernetes.default.svc", "pipelines.kubeflow.org"],
         outputClaimToHeaders=[{"claim": "sub", "header": "kubeflow-userid"}])
    for iss in ("https://kubernetes.default.svc.cluster.local", "https://kubernetes.default.svc")
] + [
    dict(bearer, issuer=iss, jwksUri="http://dex.auth.svc.cluster.local:5556/dex/keys",
         audiences=["kubeflow-oidc-authservice"],
         outputClaimToHeaders=[{"claim": "email", "header": "kubeflow-userid"}, {"claim": "groups", "header": "kubeflow-groups"}])
    for iss in DEX_ISSUERS
]
# No HPA (kind has no metrics server), as for the Kubeflow gateway.
assert [d["metadata"]["name"] for d in local if d["kind"] == "HorizontalPodAutoscaler"] == ["cluster-local-gateway"]
local = [d for d in local if d["kind"] != "HorizontalPodAutoscaler"]
assert one(local, "Service", "cluster-local-gateway")["spec"]["type"] == "ClusterIP"

# Who reaches the cluster-local gateway, which components/knative-serving
# trusts as it trusts the Kubeflow gateway: Knative's namespace and
# istio-system's own pods, nothing a person runs. Pinned, as that trust
# rests on it.
kn = one(ns, "NetworkPolicy", "allow-knative-to-istio-gateways")
assert kn["spec"]["podSelector"] == {"matchExpressions": [{"key": "app", "operator": "In", "values": ["istio-ingressgateway", "cluster-local-gateway"]}]}, kn["spec"]
assert kn["spec"]["ingress"] == [{"from": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "knative-serving"}}}],
                                  "ports": [{"port": 8080, "protocol": "TCP"}]}], kn["spec"]["ingress"]
save("istio.yaml", istio); save("kubeflow.yaml", kf); save("ns.yaml", ns); save("local.yaml", local)
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/istio/render.sh "$src common/istio/istio-crds/base"; cat "$tmp/crds.yaml"; } > "$tmp/01-crds.yaml"
{ hl_rendered_header components/istio/render.sh "$src common/istio/istio-namespace/base (+ the gateway's listeners from outside the cluster)"; cat "$tmp/ns.yaml"; } > "$tmp/02-istio-system.yaml"
{ hl_rendered_header components/istio/render.sh "$src common/istio/istio-install/overlays/oauth2-proxy (+ the gateway as a NodePort on the control plane, one replica each and no HPAs, no controller-owned fields)"; cat "$tmp/istio.yaml"; } > "$tmp/03-istio.yaml"
{ hl_rendered_header components/istio/render.sh "$src common/kubeflow-namespace/base + common/istio/kubeflow-istio-resources/base (+ the two kubeflow Sidecars, namespaces kept on Application deletion)"; cat "$tmp/kubeflow.yaml"; } > "$tmp/04-kubeflow.yaml"
{ hl_rendered_header components/istio/render.sh "$src common/istio/cluster-local-gateway/overlays/m2m-auth (+ no HPA)"; cat "$tmp/local.yaml"; } > "$tmp/05-cluster-local-gateway.yaml"
for f in 01-crds.yaml 02-istio-system.yaml 03-istio.yaml 04-kubeflow.yaml 05-cluster-local-gateway.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
