#!/usr/bin/env bash
#
# render.sh — regenerate components/kserve/manifests/ from KServe's own
# release at KSERVE_VERSION.
#
#   manifests/01-namespace.yaml  kserve
#   manifests/02-crds.yaml       the six CRDs of the core (kserve-crds.yaml)
#   manifests/03-kserve.yaml     the controller, its certificate, webhooks,
#                                configuration and storage container: the
#                                core, taken out of kserve.yaml
#   manifests/04-runtimes.yaml   the fifteen stock ClusterServingRuntimes
#                                (kserve-cluster-resources.yaml)
#   manifests/05-deployers.yaml  extra/deployers.yaml.tmpl: in KFP_NAMESPACE,
#                                who may deploy a model and the
#                                ServiceAccount a model is read as
#
# Three release assets, each refused unless it matches its SHA-256 (C2).
# kserve.yaml bundles three controllers; only KServe's own is kept. The
# core is exactly what upstream's Standard-mode installer applies
# (kserve-standard-mode-full-install-with-manifests.sh): 23 objects, named
# below. The rest must be the local-model cache, the kernel cache or the
# LLMInferenceService controller, or the render stops: a release that adds
# something is looked at, not dropped.
#
# Our changes, each asserting what upstream ships first:
#   - Standard deployment mode by default (a model is a Deployment and a
#     Service; upstream's default, Serverless, needs Knative);
#   - no ingress made for a model: no Istio, Knative or Gateway API here;
#     and the URL in a model's status is its Service's, not a host under
#     example.com;
#   - the controller's image is pulled if absent, not on every start, so it
#     comes back after a reboot with the network down;
#   - MLServer's runtime is Ready only once its model is loaded;
#   - the namespace enforces the restricted Pod Security standard.
# And nothing in git that a controller rewrites (C12): the webhooks carry no
# caBundle, and the webhook Secret upstream ships stays empty.
#
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require curl envsubst python3-yaml
for v in KSERVE_VERSION KSERVE_CRDS_SHA256 KSERVE_SHA256 KSERVE_CLUSTER_RESOURCES_SHA256 KFP_NAMESPACE; do
  [[ -n "${!v:-}" ]] || die "kserve render: $v is not set (versions.env, profiles/common.env)"
done

here="$HL_ROOT/components/kserve"
rel="https://github.com/kserve/kserve/releases/download/${KSERVE_VERSION}"
src="kserve/kserve @ ${KSERVE_VERSION}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
hl_fetch "$rel/kserve-crds.yaml" "$KSERVE_CRDS_SHA256" "$tmp/kserve-crds.yaml"
hl_fetch "$rel/kserve.yaml" "$KSERVE_SHA256" "$tmp/kserve.yaml"
hl_fetch "$rel/kserve-cluster-resources.yaml" "$KSERVE_CLUSTER_RESOURCES_SHA256" "$tmp/kserve-cluster-resources.yaml"

python3 -I - "$tmp" "$KSERVE_VERSION" <<'PY'
import json, re, sys, yaml
tmp, version = sys.argv[1:3]
# libyaml only parses, where it has one (the bundle is 8 MB, a minute in pure
# Python); what is written always comes from the pure-Python dumper, whose
# output the C one does not match byte for byte.
Loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
load = lambda n: [d for d in yaml.load_all(open(f"{tmp}/{n}"), Loader=Loader) if d]
def save(n, ds):
    open(f"{tmp}/{n}", "w").write(yaml.safe_dump_all(ds, sort_keys=False, default_flow_style=False, width=1000))
key = lambda d: (d["kind"], d["metadata"]["name"])

# --- the CRDs ------------------------------------------------------------------
crds = load("kserve-crds.yaml")
CRDS = ["clusterservingruntimes", "clusterstoragecontainers", "inferencegraphs",
        "inferenceservices", "servingruntimes", "trainedmodels"]
assert [d["kind"] for d in crds] == ["CustomResourceDefinition"] * 6, "kserve-crds.yaml is no longer six CRDs"
assert sorted(d["metadata"]["name"] for d in crds) == [f"{c}.serving.kserve.io" for c in CRDS], [d["metadata"]["name"] for d in crds]
for d in crds:
    assert "conversion" not in d["spec"], f"{d['metadata']['name']} now has a conversion webhook, whose caBundle cainjector would write"

# --- the core, out of the bundle -------------------------------------------------
CORE = [
    ("ServiceAccount", "kserve-controller-manager"),
    ("Role", "kserve-leader-election-role"),
    ("ClusterRole", "kserve-manager-role"),
    ("ClusterRole", "kserve-metrics-reader"),
    ("ClusterRole", "kserve-proxy-role"),
    ("RoleBinding", "kserve-leader-election-rolebinding"),
    ("ClusterRoleBinding", "kserve-manager-rolebinding"),
    ("ClusterRoleBinding", "kserve-proxy-rolebinding"),
    ("ConfigMap", "inferenceservice-config"),
    ("Secret", "kserve-webhook-server-secret"),
    ("Service", "kserve-controller-manager-metrics-service"),
    ("Service", "kserve-controller-manager-service"),
    ("Service", "kserve-webhook-server-service"),
    ("Deployment", "kserve-controller-manager"),
    ("Certificate", "serving-cert"),
    ("Issuer", "selfsigned-issuer"),
    ("ClusterStorageContainer", "default"),
    ("MutatingWebhookConfiguration", "inferenceservice.serving.kserve.io"),
    ("ValidatingWebhookConfiguration", "clusterservingruntime.serving.kserve.io"),
    ("ValidatingWebhookConfiguration", "inferencegraph.serving.kserve.io"),
    ("ValidatingWebhookConfiguration", "inferenceservice.serving.kserve.io"),
    ("ValidatingWebhookConfiguration", "servingruntime.serving.kserve.io"),
    ("ValidatingWebhookConfiguration", "trainedmodel.serving.kserve.io"),
]
# What is left out: the two caches and the LLMInferenceService controller,
# with the CRDs of theirs and of the Gateway API inference extension.
LEFT_OUT = re.compile(r"localmodel|kernelcache|llmisvc|llminferenceservice|\.llm-d\.ai$|^inferencepools\.inference\.networking\.")
bundle = load("kserve.yaml")
by_key = {}
for d in bundle:
    assert key(d) not in by_key, f"kserve.yaml has two {key(d)}"
    by_key[key(d)] = d
core = []
for k in CORE:
    assert k in by_key, f"kserve.yaml no longer ships {k}"
    core.append(by_key.pop(k))
for crd in crds:
    assert by_key.pop(key(crd)) == crd, f"{crd['metadata']['name']} differs between kserve.yaml and kserve-crds.yaml"
unknown = [k for k in by_key if not LEFT_OUT.search(k[1])]
assert not unknown, f"kserve.yaml ships objects this render neither keeps nor knows to leave out: {unknown}"
one = lambda kind, name: next(d for d in core if key(d) == (kind, name))

cfg = one("ConfigMap", "inferenceservice-config")["data"]
deploy = json.loads(cfg["deploy"])
assert deploy == {"defaultDeploymentMode": "Serverless"}, f"upstream's deploy configuration changed: {deploy}"
deploy["defaultDeploymentMode"] = "Standard"
cfg["deploy"] = json.dumps(deploy, indent=2)
ingress = json.loads(cfg["ingress"])
assert ingress["enableGatewayApi"] is False and ingress["disableIngressCreation"] is False, ingress
ingress["disableIngressCreation"] = True
# With no ingress the URL KServe reports for a model (status.url) is still
# built from this template, and upstream's gives a host under example.com
# that nothing answers. This one gives the model's own Service, the address
# that works (the same as status.address.url).
assert ingress["ingressDomain"] == "example.com" and ingress["domainTemplate"] == "{{ .Name }}-{{ .Namespace }}.{{ .IngressDomain }}", ingress
ingress["ingressDomain"] = "svc.cluster.local"
ingress["domainTemplate"] = "{{ .Name }}-predictor.{{ .Namespace }}.{{ .IngressDomain }}"
cfg["ingress"] = json.dumps(ingress, indent=2)
# The caches whose controllers are left out are off in the configuration too.
for feature in ("localModel", "kernelcache"):
    assert json.loads(cfg[feature])["enabled"] is False, f"upstream turned {feature} on"
init = f"kserve/storage-initializer:{version}"
assert json.loads(cfg["storageInitializer"])["image"] == init, cfg["storageInitializer"]
assert one("ClusterStorageContainer", "default")["spec"]["container"]["image"] == init
# How a model's store credentials are found: the keys install.sh writes.
s3 = json.loads(cfg["credentials"])["s3"]
assert (s3["s3AccessKeyIDName"], s3["s3SecretAccessKeyName"]) == ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"), s3

manager = one("Deployment", "kserve-controller-manager")
pod = manager["spec"]["template"]["spec"]
assert [c["name"] for c in pod["containers"]] == ["manager", "kube-rbac-proxy"], [c["name"] for c in pod["containers"]]
mc = pod["containers"][0]
assert mc["image"] == f"kserve/kserve-controller:{version}", mc["image"]
assert mc["imagePullPolicy"] == "Always", "the controller's pull policy changed upstream; review the patch"
mc["imagePullPolicy"] = "IfNotPresent"
# The namespace is restricted (below): both containers must meet it.
assert pod["securityContext"] == {"runAsNonRoot": True, "seccompProfile": {"type": "RuntimeDefault"}}, pod["securityContext"]
for c in pod["containers"]:
    sc = c["securityContext"]
    assert sc["allowPrivilegeEscalation"] is False and sc["capabilities"] == {"drop": ["ALL"]} and sc["runAsNonRoot"] is True, f"{c['name']} no longer meets restricted"
# The certificate the webhooks serve: cert-manager's, from the Issuer here.
assert pod["volumes"] == [{"name": "cert", "secret": {"defaultMode": 420, "secretName": "kserve-webhook-server-cert"}}], pod["volumes"]
assert one("Certificate", "serving-cert")["spec"]["secretName"] == "kserve-webhook-server-cert"
assert one("Certificate", "serving-cert")["spec"]["issuerRef"] == {"kind": "Issuer", "name": "selfsigned-issuer"}
assert one("Issuer", "selfsigned-issuer")["spec"] == {"selfSigned": {}}

for d in core:
    k, m = d["kind"], d["metadata"]
    if k == "Secret":
        assert not d.get("data") and not d.get("stringData"), f"Secret {m['name']} now ships with data"
    if k.endswith("WebhookConfiguration"):
        assert m["annotations"] == {"cert-manager.io/inject-ca-from": "kserve/serving-cert"}, m
        for w in d["webhooks"]:
            assert "caBundle" not in w["clientConfig"], f"{m['name']} now ships a caBundle"
            assert w["clientConfig"]["service"]["name"] == "kserve-webhook-server-service", w["clientConfig"]
    if k in ("ClusterRole", "ClusterRoleBinding", "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration"):
        assert "namespace" not in m, key(d)
    elif k != "ClusterStorageContainer":      # cluster-scoped, though upstream writes a namespace on it
        assert m["namespace"] == "kserve", key(d)
# The pod webhook skips a namespace labelled control-plane, as the Kubeflow
# distribution labels `kubeflow`; a host here must not, or no model served
# there would get its storage initializer. verify.sh checks the namespace.
(pm,) = [w for w in one("MutatingWebhookConfiguration", "inferenceservice.serving.kserve.io")["webhooks"] if w["name"].endswith("pod-mutator")]
assert pm["namespaceSelector"] == {"matchExpressions": [{"key": "control-plane", "operator": "DoesNotExist"}]}, pm["namespaceSelector"]

# --- the runtimes ----------------------------------------------------------------
resources = load("kserve-cluster-resources.yaml")
kinds = {d["kind"] for d in resources}
assert kinds == {"ClusterServingRuntime", "LLMInferenceServiceConfig"}, f"kserve-cluster-resources.yaml ships other kinds now: {kinds}"
runtimes = [d for d in resources if d["kind"] == "ClusterServingRuntime"]
assert len(runtimes) == 15, f"{len(runtimes)} stock runtimes, want 15; review"
# MLServer is Ready when its model is: upstream's runtime has no readiness
# probe, and MLServer opens its port before it has loaded the model, so the
# pod took traffic while every request got 400 "Model ... is not ready yet"
# (seen on the multi-user cluster, 2026-11-20). /v2/health/ready answers 200
# only once its models are loaded.
(mls,) = [d for d in runtimes if d["metadata"]["name"] == "kserve-mlserver"]
mls = mls["spec"]["containers"]
assert len(mls) == 1 and mls[0]["name"] == "kserve-container", [c["name"] for c in mls]
assert not any(p in mls[0] for p in ("readinessProbe", "livenessProbe", "startupProbe")), \
    "kserve-mlserver now ships a probe: compare it with ours below, and drop ours if upstream probes /v2/health/ready"
assert {"name": "MLSERVER_HTTP_PORT", "value": "8080"} in mls[0]["env"], mls[0]["env"]
mls[0]["readinessProbe"] = {"httpGet": {"path": "/v2/health/ready", "port": 8080},
                            "periodSeconds": 2, "failureThreshold": 3, "timeoutSeconds": 2}
# The runtime the default smoke serves on.
(sk,) = [d for d in runtimes if d["metadata"]["name"] == "kserve-sklearnserver"]
assert sk["spec"]["containers"][0]["image"] == f"kserve/sklearnserver:{version}", sk["spec"]["containers"][0]["image"]

ns = {"apiVersion": "v1", "kind": "Namespace",
      "metadata": {"name": "kserve", "labels": {"pod-security.kubernetes.io/enforce": "restricted"}}}
save("01.yaml", [ns]); save("02.yaml", crds); save("03.yaml", core); save("04.yaml", runtimes)
PY

mkdir -p "$here/manifests"
out() {  # out FILE NAME SOURCE
  { hl_rendered_header components/kserve/render.sh "$3"; cat "$tmp/$1"; } > "$tmp/$2"
  mv "$tmp/$2" "$here/manifests/$2"
  ok "rendered manifests/$2 ($(grep -c '^kind:' "$here/manifests/$2") objects)"
}
out 01.yaml 01-namespace.yaml "the kserve namespace @ ${KSERVE_VERSION}"
out 02.yaml 02-crds.yaml "$src kserve-crds.yaml"
out 03.yaml 03-kserve.yaml "$src kserve.yaml (the core only; Standard mode, no ingress)"
out 04.yaml 04-runtimes.yaml "$src kserve-cluster-resources.yaml (the runtimes; MLServer's readiness)"
# shellcheck disable=SC2016   # the literal variable name envsubst replaces
envsubst '${KFP_NAMESPACE}' < "$here/extra/deployers.yaml.tmpl" > "$tmp/05.yaml"
out 05.yaml 05-deployers.yaml "extra/deployers.yaml.tmpl"
