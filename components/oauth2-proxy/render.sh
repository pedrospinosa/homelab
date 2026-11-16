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
#   manifests/03-cluster-jwks-proxy.yaml
#                                   in istio-system: cluster-jwks-proxy,
#                                   which serves the cluster's signing keys
#                                   to Istio over plain HTTP
#   manifests/04-gateway-auth.yaml  in istio-system, what makes the gateway
#                                   authenticate: the CUSTOM policy sending
#                                   every request without an Authorization
#                                   header to oauth2-proxy, the DENY policy
#                                   refusing one without a verified JWT, and
#                                   the two RequestAuthentications that
#                                   verify them (Dex's, and the cluster's
#                                   service account tokens)
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Our patches, each asserting what it expects upstream
# to ship so a change there fails the render:
#   - no Secret in git (D5): upstream generates `oauth2-proxy` with a
#     published client secret and cookie secret. It is dropped, and the
#     Deployment reads `oauth2-proxy`, which install.sh creates with random
#     values (Dex's install reads the client secret from it);
#   - only listed people log in (P4-3): upstream admits any email Dex
#     vouches for (email_domains "*"), which with GitHub login is anyone with
#     a GitHub account. oauth2-proxy reads authenticated_emails_file instead,
#     from the Secret oauth2-proxy-users that install.sh makes from the
#     untracked list (HL_USERS). Dex cannot restrict GitHub logins to people,
#     only to organizations;
#   - Dex's issuer is each cluster's PLATFORM_URL/dex, the URL browsers reach
#     it at (Dex insists GitHub's callback is under its issuer): oauth2-proxy
#     takes it from the environment (ConfigMap oauth2-proxy-platform, made by
#     install.sh), and Istio's dex-jwt has one rule per platform profile's
#     issuer, read from profiles/*.env, each with the in-cluster Dex's keys;
#   - stable ConfigMap names: kustomize appends a hash of the contents, so a
#     changed configuration would be a new object and the old one would stay
#     (pruning is off, P4-13) and stop the next install. The hash moves to a
#     pod-template annotation instead, which still rolls the pods when the
#     configuration changes;
#   - cluster-jwks-proxy runs CLUSTER_JWKS_PROXY_IMAGE, not
#     bitnamisecure/kubectl:latest: an unpinned tag, and the only one that
#     repository publishes for free. That image runs as root by default, so
#     the pod names a non-root user (Pod Security restricted). Its path
#     filter is exactly the two discovery paths (upstream's regex anchors
#     each half at one end only);
#   - audiences on both RequestAuthentications, which upstream leaves open
#     (any audience): Dex tokens for oauth2-proxy's client, service account
#     tokens for the API server or Kubeflow Pipelines, so a token minted for
#     some other party is not a gateway credential;
#   - the gateway's policies (04) are sync wave 1, so on a GitOps profile
#     Argo CD applies them once oauth2-proxy and cluster-jwks-proxy are
#     healthy: istiod fetches a RequestAuthentication's keys when it
#     arrives, and a failed fetch leaves a placeholder that refuses every
#     token until its next try, a minute later.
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
# Each platform profile's Dex issuer, PLATFORM_URL/dex: Dex's issuer must be
# the URL browsers reach it at (GitHub sends them back to it), so each
# cluster's tokens name its own. Read, not sourced, from the profiles.
grep -h '^PLATFORM_URL=' "$HL_ROOT"/profiles/*.env | sed -E 's/^PLATFORM_URL="([^"]+)"$/\1\/dex/' | LC_ALL=C sort -u > "$tmp/issuers"
[[ -s "$tmp/issuers" ]] || die "no profile sets PLATFORM_URL"

python3 -I - "$tmp" "$CLUSTER_JWKS_PROXY_IMAGE" <<'PY'
import hashlib, json, re, sys, yaml
tmp, jwks_image = sys.argv[1], sys.argv[2]
DEX_ISSUERS = open(f"{tmp}/issuers").read().split()
assert all(re.fullmatch(r"https?://[^/\s]+/dex", i) for i in DEX_ISSUERS), DEX_ISSUERS
DEX_KEYS = "http://dex.auth.svc.cluster.local:5556/dex/keys"   # Dex answers on any host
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
left = [d["kind"] + "/" + d["metadata"]["name"] for d in docs if any(n in json.dumps(d) for n in generated)]
assert not left, f"a generated name is still referred to (envFrom? another object?): {left}"

# Who may log in (P4-3, Q5): the emails on the untracked list, which
# install.sh puts in the Secret oauth2-proxy-users, not every address Dex
# vouches for (upstream's email_domains "*": with GitHub login, anyone).
cfg = one("ConfigMap", "oauth2-proxy")
ANY = 'email_domains = [ "*" ]\n'
assert cfg["data"]["oauth2_proxy.cfg"].count(ANY) == 1, "upstream's email_domains changed"
assert "authenticated_emails_file" not in cfg["data"]["oauth2_proxy.cfg"], "upstream sets authenticated_emails_file now"
cfg["data"]["oauth2_proxy.cfg"] = cfg["data"]["oauth2_proxy.cfg"].replace(
    ANY, 'authenticated_emails_file = "/etc/oauth2_proxy/users/emails"\n')
# The issuer is the cluster's own (PLATFORM_URL/dex): from the environment,
# out of the ConfigMap oauth2-proxy-platform that install.sh makes.
IN_CLUSTER = 'oidc_issuer_url = "http://dex.auth.svc.cluster.local:5556/dex"\n'
assert cfg["data"]["oauth2_proxy.cfg"].count(IN_CLUSTER) == 1, "upstream's oidc_issuer_url changed"
cfg["data"]["oauth2_proxy.cfg"] = cfg["data"]["oauth2_proxy.cfg"].replace(IN_CLUSTER, "")
spec = pod["spec"]
assert all(v["name"] != "users" for v in spec["volumes"]), "upstream has a users volume"
spec["volumes"].append({"name": "users", "secret": {"secretName": "oauth2-proxy-users"}})
(proxy,) = spec["containers"]
proxy["volumeMounts"].append({"name": "users", "mountPath": "/etc/oauth2_proxy/users", "readOnly": True})
assert all(e["name"] != "OAUTH2_PROXY_OIDC_ISSUER_URL" for e in proxy["env"]), "upstream sets the issuer by env now"
proxy["env"].append({"name": "OAUTH2_PROXY_OIDC_ISSUER_URL", "valueFrom": {"configMapKeyRef": {
    "name": "oauth2-proxy-platform", "key": "OIDC_ISSUER_URL"}}})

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
# Upstream's regex is ^(?:A)|(?:B)$: A anchored at the start only, B at the
# end only, and an unescaped dot. Exactly the two discovery paths instead.
paths = [a for a in c["args"] if a.startswith("--accept-paths=")]
assert paths == ["--accept-paths=^(?:/openid/v1/jwks)|(?:/.well-known/openid-configuration)$"], paths
c["args"][c["args"].index(paths[0])] = r"--accept-paths=^(?:/openid/v1/jwks|/\.well-known/openid-configuration)$"

# Audiences: a token is only good at the gateway if it was minted for it.
# Dex's ID tokens name the client (oauth2-proxy's client ID); a service
# account token the API server (the default audience, the issuer) or
# Kubeflow Pipelines (the audience its own token review checks).
AUDIENCES = {"dex-jwt": ["kubeflow-oidc-authservice"],
             "m2m-token-issuer": ["https://kubernetes.default.svc", "pipelines.kubeflow.org"]}
for name, aud in AUDIENCES.items():
    rules = one("RequestAuthentication", name)["spec"]["jwtRules"]
    assert all("audiences" not in r for r in rules), f"{name} sets audiences upstream now; review the patch"
    for r in rules:
        r["audiences"] = list(aud)
# Dex's tokens: one rule per platform profile's issuer, each verified with
# the keys of the Dex in this cluster (a token from the other cluster's Dex
# fails the signature). Upstream's rule names the in-cluster issuer and lets
# istiod discover its keys from it.
(rule,) = one("RequestAuthentication", "dex-jwt")["spec"]["jwtRules"]
assert rule["issuer"] == "http://dex.auth.svc.cluster.local:5556/dex" and "jwksUri" not in rule, rule
one("RequestAuthentication", "dex-jwt")["spec"]["jwtRules"] = [dict(json.loads(json.dumps(rule)), issuer=i, jwksUri=DEX_KEYS) for i in DEX_ISSUERS]  # copies: no YAML aliases
issuers = sorted(r["issuer"] for r in one("RequestAuthentication", "m2m-token-issuer")["spec"]["jwtRules"])
assert issuers == ["https://kubernetes.default.svc", "https://kubernetes.default.svc.cluster.local"], issuers

files = {"01-namespace.yaml": [], "02-oauth2-proxy.yaml": [], "03-cluster-jwks-proxy.yaml": [], "04-gateway-auth.yaml": []}
for d in docs:
    if d["kind"] == "Namespace":
        assert d["metadata"]["name"] == "oauth2-proxy", d["metadata"]["name"]
        files["01-namespace.yaml"].append(d)
    elif d["metadata"].get("namespace") == "oauth2-proxy":
        files["02-oauth2-proxy.yaml"].append(d)
    elif d["metadata"].get("namespace") == "istio-system" and d["apiVersion"].startswith("security.istio.io"):
        files["04-gateway-auth.yaml"].append(d)
    elif d["metadata"].get("namespace") == "istio-system":
        assert d["metadata"]["name"] == "cluster-jwks-proxy", f"upstream added {d['kind']}/{d['metadata']['name']} to istio-system"
        files["03-cluster-jwks-proxy.yaml"].append(d)
    else:
        raise AssertionError(f"upstream added a cluster-scoped {d['kind']}/{d['metadata']['name']}")
assert len(files["01-namespace.yaml"]) == 1
auth = sorted(d["kind"] + "/" + d["metadata"]["name"] for d in files["04-gateway-auth.yaml"])
assert auth == ["AuthorizationPolicy/istio-ingressgateway-oauth2-proxy", "AuthorizationPolicy/istio-ingressgateway-require-jwt",
                "RequestAuthentication/dex-jwt", "RequestAuthentication/m2m-token-issuer"], auth
# Within the Application, the gateway's policies come after what they need is
# healthy (Argo CD waits on each wave), as install.sh orders them without it.
for d in files["04-gateway-auth.yaml"]:
    d["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-wave"] = "1"
for n, ds in files.items():
    save(n, ds)
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/oauth2-proxy/render.sh "$src (the namespace)"; cat "$tmp/01-namespace.yaml"; } > "$tmp/01.yaml"
{ hl_rendered_header components/oauth2-proxy/render.sh "$src (oauth2-proxy; its Secret left to install.sh, ConfigMaps without the hash suffix)"; cat "$tmp/02-oauth2-proxy.yaml"; } > "$tmp/02.yaml"
{ hl_rendered_header components/oauth2-proxy/render.sh "$src (istio-system: cluster-jwks-proxy on a pinned kubectl, exactly the two discovery paths)"; cat "$tmp/03-cluster-jwks-proxy.yaml"; } > "$tmp/03.yaml"
{ hl_rendered_header components/oauth2-proxy/render.sh "$src (istio-system: the gateway's authentication, with audiences, sync wave 1)"; cat "$tmp/04-gateway-auth.yaml"; } > "$tmp/04.yaml"
mv "$tmp/01.yaml" "$here/manifests/01-namespace.yaml"
mv "$tmp/02.yaml" "$here/manifests/02-oauth2-proxy.yaml"
mv "$tmp/03.yaml" "$here/manifests/03-cluster-jwks-proxy.yaml"
mv "$tmp/04.yaml" "$here/manifests/04-gateway-auth.yaml"
for f in 01-namespace.yaml 02-oauth2-proxy.yaml 03-cluster-jwks-proxy.yaml 04-gateway-auth.yaml; do
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
