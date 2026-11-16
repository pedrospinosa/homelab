#!/usr/bin/env bash
#
# render.sh — regenerate components/dex/manifests/ (spec P4-2, P4-3), from the
# Kubeflow Community Distribution at KUBEFLOW_DIST_VERSION:
# common/dex/overlays/oauth2-proxy, as the distribution's example installs it.
#
#   manifests/01-namespace.yaml  the auth namespace (Pod Security
#                                restricted), alone, so install.sh can create
#                                the Secrets in it before Argo CD syncs
#   manifests/02-crds.yaml       the one Dex CRD upstream ships (Dex creates
#                                the rest of its storage CRDs itself, at start)
#   manifests/03-dex.yaml        Dex: its ServiceAccount and RBAC,
#                                configuration, Deployment, Service, the
#                                gateway's /dex/ route, and NetworkPolicies
#                                admitting the gateway, istiod and
#                                oauth2-proxy
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Our patches, each asserting what it expects upstream
# to ship so a change there fails the render:
#   - no default user (P4-3): upstream's configuration enables Dex's password
#     database with user@example.com, whose password hash is published.
#     Ours disables the password database and has no static passwords; the
#     dex-passwords Secret and the Deployment's reference to it go;
#   - GitHub login (Q5): one connector, GitHub's, whose client ID and secret
#     Dex reads from its environment (the Secret dex-env, which install.sh
#     makes from a file outside the repository);
#   - the issuer is this cluster's PLATFORM_URL/dex (DEX_ISSUER, also in
#     dex-env), not the in-cluster address: GitHub sends the browser back to
#     the connector's callback, which Dex insists is under its issuer. Dex
#     reads $VARS only in a connector's config, so the configuration is a
#     template (config.yaml.tpl) that the image's entrypoint renders at
#     start, which the Deployment now goes through. Secrets stay $VARS, out
#     of the rendered file. Who may log in is not Dex's to decide: the
#     GitHub connector can only restrict to organizations, so oauth2-proxy
#     admits the emails on an untracked list (components/oauth2-proxy);
#   - no Secret in git (D5): upstream generates dex-oidc-client with the
#     published client secret. It is dropped; install.sh copies oauth2-proxy's
#     client ID and secret into it, so the two always agree;
#   - only the authorization code flow (responseTypes [code], grantTypes
#     [authorization_code]), where upstream leaves Dex's defaults (implicit
#     tokens, device flow, token exchange, refresh): a Dex token is then only
#     ever minted for oauth2-proxy, which alone has the client secret and
#     checks the list of who may log in;
#   - the log level is info, not debug: Dex's debug log is no place for a
#     login's details;
#   - the configuration's hash is a pod-template annotation, so a changed
#     configuration rolls the pods (upstream turns kustomize's name hash
#     off, and nothing else would).
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require git python3-yaml
hl_tool kustomize
kustomize() { "$HL_BIN_DIR/kustomize" "$@"; }

here="$HL_ROOT/components/dex"
dist="$(hl_kubeflow_dist)"
overlay="common/dex/overlays/oauth2-proxy"
src="kubeflow/manifests @ ${KUBEFLOW_DIST_VERSION} $overlay"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

kustomize build "$dist/$overlay" > "$tmp/all.yaml"

python3 -I - "$tmp" <<'PY'
import hashlib, json, sys, yaml
tmp = sys.argv[1]
ISSUER = "http://dex.auth.svc.cluster.local:5556/dex"   # oauth2-proxy and Istio's dex-jwt name it
docs = [d for d in yaml.safe_load_all(open(f"{tmp}/all.yaml")) if d]
def save(n, ds):
    open(f"{tmp}/{n}", "w").write(yaml.safe_dump_all(ds, sort_keys=False, default_flow_style=False, width=1000))
def one(kind, name):
    found = [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name]
    assert len(found) == 1, f"upstream changed: {len(found)} {kind}/{name}"
    return found[0]

secrets = sorted(d["metadata"]["name"] for d in docs if d["kind"] == "Secret")
assert secrets == ["dex-oidc-client", "dex-passwords"], secrets
oidc = one("Secret", "dex-oidc-client")
assert sorted(oidc.get("data", {})) == ["OIDC_CLIENT_ID", "OIDC_CLIENT_SECRET"], sorted(oidc.get("data", {}))
docs = [d for d in docs if d["kind"] != "Secret"]

cm = one("ConfigMap", "dex")
up = yaml.safe_load(cm["data"]["config.yaml"])
assert up["issuer"] == ISSUER, up["issuer"]
assert up["enablePasswordDB"] is True and [p["email"] for p in up["staticPasswords"]] == ["user@example.com"], "upstream's default user changed"
assert up["storage"] == {"type": "kubernetes", "config": {"inCluster": True}}, up["storage"]
assert up["logger"]["level"] == "debug", up["logger"]
assert "connectors" not in up, "upstream ships connectors now; review the patch"
assert up["oauth2"] == {"skipApprovalScreen": True}, f"upstream's oauth2 settings changed: {up['oauth2']}"
assert up["web"] == {"http": "0.0.0.0:5556"}, f"upstream's web settings changed: {up['web']}"
(client,) = up["staticClients"]
assert client == {"idEnv": "OIDC_CLIENT_ID", "redirectURIs": ["/oauth2/callback"],
                  "name": "Dex Login Application", "secretEnv": "OIDC_CLIENT_SECRET"}, client
ISSUER_TPL = '{{ getenv "DEX_ISSUER" }}'
config = {
    "issuer": ISSUER_TPL,
    "storage": up["storage"],
    "web": up["web"],
    "logger": dict(up["logger"], level="info"),
    # Only the code flow, which needs oauth2-proxy's client secret: no implicit
    # tokens, device flow, password or token-exchange grant, so oauth2-proxy,
    # which checks the list, is the only way to a Dex token.
    "oauth2": dict(up["oauth2"], responseTypes=["code"], grantTypes=["authorization_code"]),
    "enablePasswordDB": False,
    "staticClients": [client],
    # Dex expands $VARS in a connector's config from its environment.
    "connectors": [{"type": "github", "id": "github", "name": "GitHub", "config": {
        "clientID": "$GITHUB_CLIENT_ID",
        "clientSecret": "$GITHUB_CLIENT_SECRET",
        "redirectURI": ISSUER_TPL + "/callback"}}],
}
assert set(up) == set(config) - {"connectors"} | {"staticPasswords"}, f"upstream's configuration has new keys: {sorted(set(up) - set(config))}"
# A template, which the image's entrypoint renders with gomplate at start:
# Dex expands $VARS only inside a connector's config, and its issuer must be
# this cluster's PLATFORM_URL/dex. Secrets stay $VARS, so the rendered file
# holds none.
del cm["data"]["config.yaml"]
cm["data"]["config.yaml.tpl"] = yaml.safe_dump(config, sort_keys=False, default_flow_style=False)

dep = one("Deployment", "dex")
pod = dep["spec"]["template"]
(c,) = pod["spec"]["containers"]
refs = [e["secretRef"]["name"] for e in c["envFrom"]]
assert refs == ["dex-oidc-client", "dex-passwords"], refs
c["envFrom"] = [{"secretRef": {"name": "dex-oidc-client"}}, {"secretRef": {"name": "dex-env"}}]
# Through the image's entrypoint (which renders *.tpl), not around it.
assert c["command"] == ["dex", "serve", "/etc/dex/cfg/config.yaml"] and "args" not in c, c["command"]
del c["command"]
c["args"] = ["dex", "serve", "/etc/dex/cfg/config.yaml.tpl"]
(vol,) = [v for v in pod["spec"]["volumes"] if v["name"] == "config"]
assert vol["configMap"]["items"] == [{"key": "config.yaml", "path": "config.yaml"}], vol
vol["configMap"]["items"] = [{"key": "config.yaml.tpl", "path": "config.yaml.tpl"}]
digest = hashlib.sha256(cm["data"]["config.yaml.tpl"].encode()).hexdigest()
pod["metadata"].setdefault("annotations", {})["homelab.dagship.io/config-sha256"] = digest
left = [d["kind"] + "/" + d["metadata"]["name"] for d in docs if "dex-passwords" in json.dumps(d)]
assert not left, left

files = {"01-namespace.yaml": [], "02-crds.yaml": [], "03-dex.yaml": []}
for d in docs:
    if d["kind"] == "Namespace":
        assert d["metadata"]["name"] == "auth", d["metadata"]["name"]
        files["01-namespace.yaml"].append(d)
    elif d["kind"] == "CustomResourceDefinition":
        files["02-crds.yaml"].append(d)
    else:
        assert d["metadata"].get("namespace", "auth") == "auth" or d["kind"].startswith("Cluster"), \
            f"upstream put {d['kind']}/{d['metadata']['name']} in {d['metadata'].get('namespace')}"
        files["03-dex.yaml"].append(d)
assert len(files["01-namespace.yaml"]) == 1
for n, ds in files.items():
    save(n, ds)
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/dex/render.sh "$src (the namespace)"; cat "$tmp/01-namespace.yaml"; } > "$tmp/01.yaml"
{ hl_rendered_header components/dex/render.sh "$src (its CRD)"; cat "$tmp/02-crds.yaml"; } > "$tmp/02.yaml"
{ hl_rendered_header components/dex/render.sh "$src (no password database or default user, GitHub login, its Secrets left to install.sh)"; cat "$tmp/03-dex.yaml"; } > "$tmp/03.yaml"
mv "$tmp/01.yaml" "$here/manifests/01-namespace.yaml"
mv "$tmp/02.yaml" "$here/manifests/02-crds.yaml"
mv "$tmp/03.yaml" "$here/manifests/03-dex.yaml"
for f in 01-namespace.yaml 02-crds.yaml 03-dex.yaml; do
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
