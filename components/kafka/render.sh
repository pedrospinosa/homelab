#!/usr/bin/env bash
#
# render.sh — regenerate components/kafka/manifests/.
#
#   manifests/01-namespace.yaml   kafka, enforcing the restricted Pod Security
#                                 standard
#   manifests/02-crds.yaml        Strimzi's ten CRDs
#   manifests/03-operator.yaml    the chart: the cluster operator, watching its
#                                 own namespace, and its RBAC
#   manifests/04-cluster.yaml     extra/kafka.yaml.tmpl: one Kafka of one node
#                                 (KRaft, controller and broker in one pod)
#
# The chart is Strimzi's release asset, refused unless it matches
# STRIMZI_CHART_SHA256 (C2); helm only renders (D2). Checked first, so a
# release that changes what this relies on stops the render: the operator's
# image is at STRIMZI_VERSION, it knows KAFKA_VERSION, its container meets
# the restricted standard, and no Secret is shipped.
#
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require curl tar envsubst python3-yaml
hl_tool helm
for v in STRIMZI_VERSION STRIMZI_CHART_SHA256 KAFKA_VERSION KFP_NAMESPACE; do
  [[ -n "${!v:-}" ]] || die "kafka render: $v is not set (versions.env, profiles/common.env)"
done

here="$HL_ROOT/components/kafka"
v="$STRIMZI_VERSION"
ns="kafka"
src="strimzi/strimzi-kafka-operator chart @ ${v}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
hl_fetch "https://github.com/strimzi/strimzi-kafka-operator/releases/download/${v}/strimzi-kafka-operator-helm-3-chart-${v}.tgz" \
  "$STRIMZI_CHART_SHA256" "$tmp/chart.tgz"
tar -xzf "$tmp/chart.tgz" -C "$tmp"

# Only what differs from the chart's defaults, each for a reason:
#   STRIMZI_POD_SECURITY_PROVIDER_CLASS  the pods the operator makes (the
#       broker) meet the restricted standard the namespace enforces; the
#       operator's own pod already does
#   resources  the chart's own requests, which are also its limits, kept;
#       stated here so a release that changes them is seen in the diff
values=(
  --set "extraEnvs[0].name=STRIMZI_POD_SECURITY_PROVIDER_CLASS"
  --set "extraEnvs[0].value=restricted"
)
helm template strimzi "$tmp/strimzi-kafka-operator" --namespace "$ns" --include-crds "${values[@]}" > "$tmp/all.yaml"

python3 -I - "$tmp/all.yaml" "$tmp" "$ns" "$v" "$KAFKA_VERSION" <<'PY'
import collections, sys, yaml
src, out, ns, version, kafka = sys.argv[1:6]
docs = [d for d in yaml.safe_load_all(open(src)) if d]
kinds = collections.Counter(d["kind"] for d in docs)
want = {"CustomResourceDefinition": 10, "ServiceAccount": 1, "ConfigMap": 1, "ClusterRole": 7,
        "ClusterRoleBinding": 3, "RoleBinding": 4, "Deployment": 1}
assert dict(kinds) == want, f"Strimzi's chart ships other objects now; review: {dict(kinds)}"
CLUSTER_SCOPED = {"CustomResourceDefinition", "ClusterRole", "ClusterRoleBinding"}
crds, rest = [], []
for d in docs:
    k, m = d["kind"], d["metadata"]
    if k in CLUSTER_SCOPED:
        assert "namespace" not in m, (k, m["name"])
    else:
        # helm template leaves the namespace off what helm install fills in.
        m.setdefault("namespace", ns)
        assert m["namespace"] == ns, (k, m["name"], m["namespace"])
    if k == "CustomResourceDefinition":
        assert "conversion" not in d["spec"] or d["spec"]["conversion"].get("strategy") == "None", f"{m['name']} has a conversion webhook"
        assert [x["name"] for x in d["spec"]["versions"] if x.get("served")] == ["v1"], f"{m['name']} serves more than v1"
        crds.append(d)
        continue
    if k == "Deployment":
        assert m["name"] == "strimzi-cluster-operator" and d["spec"]["replicas"] == 1
        (c,) = d["spec"]["template"]["spec"]["containers"]
        assert c["image"] == f"quay.io/strimzi/operator:{version}", c["image"]
        sc = c["securityContext"]
        assert sc["allowPrivilegeEscalation"] is False and sc["capabilities"] == {"drop": ["ALL"]} \
            and sc["runAsNonRoot"] is True and sc["seccompProfile"] == {"type": "RuntimeDefault"}, "the operator no longer meets restricted"
        env = {e["name"]: e.get("value") for e in c["env"]}
        # It watches the namespace it runs in, and nothing else.
        assert "STRIMZI_NAMESPACE" in env and env["STRIMZI_NAMESPACE"] is None, env.get("STRIMZI_NAMESPACE")
        images = dict(line.split("=", 1) for line in env["STRIMZI_KAFKA_IMAGES"].split())
        assert images.get(kafka) == f"quay.io/strimzi/kafka:{version}-kafka-{kafka}", f"Strimzi {version} does not run Kafka {kafka}: {sorted(images)}"
        assert env["STRIMZI_POD_SECURITY_PROVIDER_CLASS"] == "restricted"
    rest.append(d)
dump = lambda ds: yaml.safe_dump_all(ds, sort_keys=False, default_flow_style=False, width=1000)
open(f"{out}/crds.yaml", "w").write(dump(crds))
open(f"{out}/operator.yaml", "w").write(dump(rest))
PY

{ hl_rendered_header components/kafka/render.sh "the kafka namespace @ ${v}"
  cat <<NS
apiVersion: v1
kind: Namespace
metadata:
  name: ${ns}
  labels:
    pod-security.kubernetes.io/enforce: restricted
NS
} > "$tmp/01-namespace.yaml"
{ hl_rendered_header components/kafka/render.sh "$src (CRDs)"; cat "$tmp/crds.yaml"; } > "$tmp/02-crds.yaml"
{ hl_rendered_header components/kafka/render.sh "$src (pods restricted)"; cat "$tmp/operator.yaml"; } > "$tmp/03-operator.yaml"
# shellcheck disable=SC2016   # the literal variable names envsubst replaces
{ hl_rendered_header components/kafka/render.sh "extra/kafka.yaml.tmpl @ Kafka ${KAFKA_VERSION}"
  envsubst '${KAFKA_VERSION} ${KFP_NAMESPACE}' < "$here/extra/kafka.yaml.tmpl"; } > "$tmp/04-cluster.yaml"

mkdir -p "$here/manifests"
for f in 01-namespace.yaml 02-crds.yaml 03-operator.yaml 04-cluster.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
