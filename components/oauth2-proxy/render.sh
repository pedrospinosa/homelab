#!/usr/bin/env bash
#
# render.sh — regenerate components/oauth2-proxy/manifests/ (spec P4-2), from
# the Kubeflow Community Distribution at KUBEFLOW_DIST_VERSION: the overlay
# for kind clusters, common/oauth2-proxy/overlays/m2m-dex-and-kind, which
# also accepts Kubernetes service account tokens at the gateway (what
# upstream's own kind test installs).
#
#   manifests/01-namespace.yaml     the oauth2-proxy namespace (Pod Security
#                                   restricted), alone, so install.sh can
#                                   create the Secret in it before Argo CD
#                                   syncs
#   manifests/02-oauth2-proxy.yaml  oauth2-proxy itself: its NetworkPolicies
#                                   (only the gateway and its own namespace
#                                   reach it), configuration, Deployment,
#                                   Service, and the gateway's /oauth2/ route
#   manifests/03-gateway-auth.yaml  in istio-system, what makes the gateway
#                                   authenticate: the CUSTOM policy sending
#                                   every request without an Authorization
#                                   header to oauth2-proxy, the DENY policy
#                                   refusing one without a verified JWT, the
#                                   two RequestAuthentications that verify
#                                   them (Dex's, and the cluster's service
#                                   account tokens), and cluster-jwks-proxy,
#                                   which serves the cluster's signing keys
#                                   to Istio over plain HTTP
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Our patches, each asserting what it expects upstream
# to ship so a change there fails the render:
#   - no Secret in git (D5): upstream generates `oauth2-proxy` with a
#     published client secret and cookie secret. It is dropped, and the
#     Deployment reads `oauth2-proxy`, which install.sh creates with random
#     values (Dex's install reads the client secret from it);
#   - stable ConfigMap names: kustomize appends a hash of the contents, so a
#     changed configuration would be a new object and the old one would stay
#     (pruning is off, P4-13) and stop the next install. The hash moves to a
#     pod-template annotation instead, which still rolls the pods when the
#     configuration changes;
#   - cluster-jwks-proxy runs CLUSTER_JWKS_PROXY_IMAGE, not
#     bitnamisecure/kubectl:latest: an unpinned tag, and the only one that
#     repository publishes for free. That image runs as root by default, so
#     the pod names a non-root user (Pod Security restricted).
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require git python3-yaml
hl_tool kustomize
kustomize() { "$HL_BIN_DIR/kustomize" "$@"; }

here="$HL_ROOT/components/oauth2-proxy"
dist="$(hl_kubeflow_dist)"
overlay="common/oauth2-proxy/overlays/m2m-dex-and-kind"
src="kubeflow/manifests @ ${KUBEFLOW_DIST_VERSION} $overlay"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

kustomize build "$dist/$overlay" > "$tmp/all.yaml"

python3 -I - "$tmp" "$CLUSTER_JWKS_PROXY_IMAGE" <<'PY'
import hashlib, json, re, sys, yaml
tmp, jwks_image = sys.argv[1], sys.argv[2]
NONROOT = 65532  # the distroless nonroot user; registry.k8s.io/kubectl defaults to root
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

ns = {d["metadata"].get("namespace") for d in docs if d["kind"] != "Namespace"}
assert ns <= {"oauth2-proxy", "istio-system", None}, f"upstream added namespaces: {ns}"

# The generated objects: name-hash -> name.
generated = {}
for d in docs:
    if d["kind"] in ("ConfigMap", "Secret"):
        m = re.fullmatch(r"(.+)-([a-z0-9]{10})", d["metadata"]["name"])
        assert m, f"{d['kind']}/{d['metadata']['name']} is not a kustomize-generated name"
        generated[d["metadata"]["name"]] = (d["kind"], m.group(1))
assert sorted(generated.values()) == [("ConfigMap", "oauth2-proxy"), ("ConfigMap", "oauth2-proxy-parameters"),
                                      ("ConfigMap", "oauth2-proxy-theme"), ("Secret", "oauth2-proxy")], generated

secret = [d for d in docs if d["kind"] == "Secret"][0]
assert sorted(secret.get("data", {})) == ["client-id", "client-secret", "cookie-secret"], sorted(secret.get("data", {}))
docs.remove(secret)

dep = one("Deployment", "oauth2-proxy")
pod = dep["spec"]["template"]
used = set()
def ref(d):  # a volume's configMap/secret, an env var's configMapKeyRef/secretKeyRef
    for k in ("configMap", "secret", "configMapKeyRef", "secretKeyRef"):
        if isinstance(d.get(k), dict) and d[k].get("name") in generated:
            used.add(d[k]["name"]); d[k]["name"] = generated[d[k]["name"]][1]
walk(pod, ref)
assert used == set(generated), f"the Deployment's references changed upstream: {sorted(used)} of {sorted(generated)}"
for d in docs:
    if d["kind"] == "ConfigMap":
        d["metadata"]["name"] = generated[d["metadata"]["name"]][1]
others = [d for d in docs if d is not dep and any(n in json.dumps(d) for n in generated)]
assert not others, f"something else refers to a generated name: {[o['metadata']['name'] for o in others]}"

config = sorted((d["metadata"]["name"], d.get("data", {})) for d in docs if d["kind"] == "ConfigMap")
digest = hashlib.sha256(json.dumps(config, sort_keys=True).encode()).hexdigest()
pod["metadata"].setdefault("annotations", {})["homelab.dagship.io/config-sha256"] = digest

jwks = one("Deployment", "cluster-jwks-proxy")["spec"]["template"]["spec"]
(c,) = jwks["containers"]
assert c["image"] == "docker.io/bitnamisecure/kubectl:latest", c["image"]
assert "command" not in c and c["args"][0] == "proxy", "cluster-jwks-proxy's command changed upstream"
assert "securityContext" not in jwks, "cluster-jwks-proxy has a pod securityContext upstream now; review the patch"
c["image"] = jwks_image
jwks["securityContext"] = {"runAsNonRoot": True, "runAsUser": NONROOT, "runAsGroup": NONROOT}

files = {"01-namespace.yaml": [], "02-oauth2-proxy.yaml": [], "03-gateway-auth.yaml": []}
for d in docs:
    if d["kind"] == "Namespace":
        assert d["metadata"]["name"] == "oauth2-proxy", d["metadata"]["name"]
        files["01-namespace.yaml"].append(d)
    elif d["metadata"].get("namespace") == "oauth2-proxy":
        files["02-oauth2-proxy.yaml"].append(d)
    elif d["metadata"].get("namespace") == "istio-system":
        files["03-gateway-auth.yaml"].append(d)
    else:
        raise AssertionError(f"upstream added a cluster-scoped {d['kind']}/{d['metadata']['name']}")
assert len(files["01-namespace.yaml"]) == 1
auth = sorted(d["kind"] + "/" + d["metadata"]["name"] for d in files["03-gateway-auth.yaml"] if d["apiVersion"].startswith("security.istio.io"))
assert auth == ["AuthorizationPolicy/istio-ingressgateway-oauth2-proxy", "AuthorizationPolicy/istio-ingressgateway-require-jwt",
                "RequestAuthentication/dex-jwt", "RequestAuthentication/m2m-token-issuer"], auth
for n, ds in files.items():
    save(n, ds)
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/oauth2-proxy/render.sh "$src (the namespace)"; cat "$tmp/01-namespace.yaml"; } > "$tmp/01.yaml"
{ hl_rendered_header components/oauth2-proxy/render.sh "$src (oauth2-proxy; its Secret left to install.sh, ConfigMaps without the hash suffix)"; cat "$tmp/02-oauth2-proxy.yaml"; } > "$tmp/02.yaml"
{ hl_rendered_header components/oauth2-proxy/render.sh "$src (istio-system: the gateway's authentication; cluster-jwks-proxy on a pinned kubectl)"; cat "$tmp/03-gateway-auth.yaml"; } > "$tmp/03.yaml"
mv "$tmp/01.yaml" "$here/manifests/01-namespace.yaml"
mv "$tmp/02.yaml" "$here/manifests/02-oauth2-proxy.yaml"
mv "$tmp/03.yaml" "$here/manifests/03-gateway-auth.yaml"
for f in 01-namespace.yaml 02-oauth2-proxy.yaml 03-gateway-auth.yaml; do
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
