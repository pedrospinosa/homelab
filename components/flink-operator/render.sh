#!/usr/bin/env bash
#
# render.sh — regenerate components/flink-operator/manifests/.
#
#   manifests/01-namespace.yaml   flink-operator, enforcing the restricted Pod
#                                 Security standard
#   manifests/02-crds.yaml        the operator's four CRDs
#   manifests/03-operator.yaml    the chart: the operator and its webhook in
#                                 one pod, the webhook's certificate from
#                                 cert-manager, and the RBAC in KFP_NAMESPACE,
#                                 the one namespace it watches, with the
#                                 ServiceAccount `flink` a Flink cluster runs as
#   manifests/04-submitter.yaml   extra/flinkdeployment-submitter.yaml.tmpl:
#                                 what a step may do with FlinkDeployments
#
# The chart is Apache's, refused unless it matches FLINK_OPERATOR_CHART_SHA256
# (C2); helm only renders (D2). Our changes, each asserting what upstream
# ships first:
#   - the image by FLINK_OPERATOR_IMAGE's digest, not the chart's bare tag;
#   - both containers meet the restricted standard and have requests and
#     limits (the chart sets neither);
#   - the webhook keystore's password Secret is not committed: upstream ships
#     it with a public default (`password1234`); install.sh makes it with a
#     random one (D5), and the Certificate and the webhook container read it
#     by the same name.
# And nothing in git that a controller rewrites (C12): no caBundle in the
# webhooks; cainjector writes it.
#
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require curl tar envsubst python3-yaml
hl_tool helm
for v in FLINK_OPERATOR_VERSION FLINK_OPERATOR_CHART_SHA256 FLINK_OPERATOR_IMAGE KFP_NAMESPACE; do
  [[ -n "${!v:-}" ]] || die "flink-operator render: $v is not set (versions.env, profiles/common.env)"
done

here="$HL_ROOT/components/flink-operator"
v="$FLINK_OPERATOR_VERSION"
ns="flink-operator"
src="apache/flink-kubernetes-operator chart @ ${v}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
hl_fetch "https://downloads.apache.org/flink/flink-kubernetes-operator-${v}/flink-kubernetes-operator-${v}-helm.tgz" \
  "$FLINK_OPERATOR_CHART_SHA256" "$tmp/chart.tgz"
tar -xzf "$tmp/chart.tgz" -C "$tmp"

# Only what differs from the chart's defaults: the one namespace it watches,
# where KFP steps run and so where a FlinkDeployment is made.
helm template flink-operator "$tmp/flink-kubernetes-operator" --namespace "$ns" --include-crds \
  --set "watchNamespaces={${KFP_NAMESPACE}}" > "$tmp/all.yaml"

python3 -I - "$tmp/all.yaml" "$tmp" "$ns" "$v" "$FLINK_OPERATOR_IMAGE" "$KFP_NAMESPACE" <<'PY'
import base64, collections, sys, yaml
src, out, ns, version, image, runs = sys.argv[1:7]
docs = [d for d in yaml.safe_load_all(open(src)) if d]
kinds = collections.Counter(d["kind"] for d in docs)
want = {"CustomResourceDefinition": 4, "ServiceAccount": 2, "Secret": 1, "ConfigMap": 1, "Role": 3,
        "RoleBinding": 3, "Service": 1, "Deployment": 1, "MutatingWebhookConfiguration": 1,
        "ValidatingWebhookConfiguration": 1, "Certificate": 1, "Issuer": 1}
assert dict(kinds) == want, f"the chart ships other objects now; review: {dict(kinds)}"
CLUSTER_SCOPED = {"CustomResourceDefinition", "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration"}
SECRET = "flink-operator-webhook-secret"
crds, rest = [], []
for d in docs:
    k, m = d["kind"], d["metadata"]
    if k in CLUSTER_SCOPED:
        assert "namespace" not in m, (k, m["name"])
    else:
        m.setdefault("namespace", ns)
        assert m["namespace"] in (ns, runs), (k, m["name"], m["namespace"])
    if k == "CustomResourceDefinition":
        assert [x["name"] for x in d["spec"]["versions"]] == ["v1beta1"] and "conversion" not in d["spec"], m["name"]
        crds.append(d)
        continue
    if k == "Secret":
        # The keystore password, with upstream's public default: install.sh
        # makes it instead (D5).
        assert m["name"] == SECRET and base64.b64decode(d["data"]["password"]) == b"password1234", m
        continue
    if k == "Certificate":
        assert d["spec"]["keystores"]["pkcs12"]["passwordSecretRef"] == {"name": SECRET, "key": "password"}
        assert d["spec"]["issuerRef"] == {"kind": "Issuer", "name": "flink-operator-selfsigned-issuer"}
    if k.endswith("WebhookConfiguration"):
        assert m["annotations"] == {"cert-manager.io/inject-ca-from": f"{ns}/flink-operator-serving-cert"}, m
        for w in d["webhooks"]:
            assert "caBundle" not in w["clientConfig"], f"{m['name']} now ships a caBundle"
            assert w["namespaceSelector"]["matchExpressions"][0]["values"] == [runs], w["namespaceSelector"]
    if k == "Deployment":
        pod = d["spec"]["template"]["spec"]
        assert [c["name"] for c in pod["containers"]] == ["flink-kubernetes-operator", "flink-webhook"]
        assert pod["securityContext"] == {"runAsUser": 9999, "runAsGroup": 9999}, pod["securityContext"]
        pod["securityContext"].update({"runAsNonRoot": True, "seccompProfile": {"type": "RuntimeDefault"}})
        tag = image.split("@")[0].rsplit(":", 1)[1]
        res = {"flink-kubernetes-operator": {"requests": {"cpu": "100m", "memory": "512Mi"}, "limits": {"memory": "1Gi"}},
               "flink-webhook": {"requests": {"cpu": "50m", "memory": "256Mi"}, "limits": {"memory": "512Mi"}}}
        for c in pod["containers"]:
            assert c["image"] == f"ghcr.io/apache/flink-kubernetes-operator:{tag}", f"the chart runs {c['image']}, not the tag FLINK_OPERATOR_IMAGE pins"
            c["image"] = image
            assert c["securityContext"] == {} and c["resources"] == {}, c["name"]
            c["securityContext"] = {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}
            c["resources"] = res[c["name"]]
            if c["name"] == "flink-webhook":
                (pw,) = [e for e in c["env"] if e["name"] == "WEBHOOK_KEYSTORE_PASSWORD"]
                assert pw["valueFrom"] == {"secretKeyRef": {"name": SECRET, "key": "password"}}, pw
        # helm's `null` for an unset JVM_ARGS is an env var with no value; kept as upstream has it.
    rest.append(d)
dump = lambda ds: yaml.safe_dump_all(ds, sort_keys=False, default_flow_style=False, width=1000)
open(f"{out}/crds.yaml", "w").write(dump(crds))
open(f"{out}/operator.yaml", "w").write(dump(rest))
PY

{ hl_rendered_header components/flink-operator/render.sh "the flink-operator namespace @ ${v}"
  cat <<NS
apiVersion: v1
kind: Namespace
metadata:
  name: ${ns}
  labels:
    pod-security.kubernetes.io/enforce: restricted
NS
} > "$tmp/01-namespace.yaml"
{ hl_rendered_header components/flink-operator/render.sh "$src (CRDs)"; cat "$tmp/crds.yaml"; } > "$tmp/02-crds.yaml"
{ hl_rendered_header components/flink-operator/render.sh "$src (image by digest, restricted, no default keystore password)"; cat "$tmp/operator.yaml"; } > "$tmp/03-operator.yaml"
# shellcheck disable=SC2016   # the literal variable name envsubst replaces
{ hl_rendered_header components/flink-operator/render.sh "extra/flinkdeployment-submitter.yaml.tmpl"
  envsubst '${KFP_NAMESPACE}' < "$here/extra/flinkdeployment-submitter.yaml.tmpl"; } > "$tmp/04-submitter.yaml"

mkdir -p "$here/manifests"
for f in 01-namespace.yaml 02-crds.yaml 03-operator.yaml 04-submitter.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
