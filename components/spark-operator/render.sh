#!/usr/bin/env bash
#
# render.sh — regenerate components/spark-operator/manifests/ (spec P3-1).
#
#   manifests/01-namespace.yaml   the operator's namespace
#   manifests/02-crds.yaml        SparkApplication and ScheduledSparkApplication
#   manifests/03-operator.yaml    the chart: controller, webhook, their RBAC, and
#                                 the spark-driver ServiceAccount in kubeflow
#   manifests/04-submitter.yaml   extra/pipeline-runner-rbac.yaml.tmpl: what a KFP
#                                 step may do with SparkApplications
#
# The chart is fetched from the release and must match
# SPARK_OPERATOR_CHART_SHA256 before helm sees it; helm only renders (D2).
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require curl tar envsubst python3-yaml
hl_tool helm

here="$HL_ROOT/components/spark-operator"
v="$SPARK_OPERATOR_VERSION"
url="https://github.com/kubeflow/spark-operator/releases/download/v${v}/spark-operator-${v}.tgz"
ns="spark-operator"
src="kubeflow/spark-operator chart @ ${v}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsSL --retry 3 -o "$tmp/chart.tgz" "$url"
echo "$SPARK_OPERATOR_CHART_SHA256  $tmp/chart.tgz" | sha256sum -c --quiet - >/dev/null 2>&1 \
  || die "spark-operator: chart does not match SPARK_OPERATOR_CHART_SHA256 ($url)"
tar -xzf "$tmp/chart.tgz" -C "$tmp"

# Only what differs from the chart's defaults, each for a reason:
#   jobNamespaces   KFP steps run in kubeflow, so that is where SparkApplications are
#   serviceAccount  the drivers' account, named as the spec says (P3-1)
values=(
  --set "spark.jobNamespaces={${KFP_NAMESPACE}}"
  --set "spark.serviceAccount.name=spark-driver"
)
helm template spark-operator "$tmp/spark-operator" --namespace "$ns" --no-hooks --include-crds "${values[@]}" > "$tmp/all.yaml"

# CRDs first (they must be established before anything uses them), then the
# rest. `helm template` leaves metadata.namespace off some of the chart's
# objects (at the pinned version: the webhook Service and both Deployments), since
# `helm install` fills it in; applied by kubectl they would land in whatever
# namespace is the default, so every object of a namespaced kind without one
# gets the operator's.
python3 -I - "$tmp/all.yaml" "$tmp" "$ns" <<'PY'
import sys, yaml
src, out, ns = sys.argv[1], sys.argv[2], sys.argv[3]
CLUSTER_SCOPED = {"Namespace", "CustomResourceDefinition", "ClusterRole", "ClusterRoleBinding",
                  "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration", "PriorityClass"}
crds, rest = [], []
for d in yaml.safe_load_all(open(src)):
    if not d:
        continue
    if d["kind"] not in CLUSTER_SCOPED:
        d["metadata"].setdefault("namespace", ns)
    (crds if d["kind"] == "CustomResourceDefinition" else rest).append(d)
dump = lambda docs: yaml.safe_dump_all(docs, sort_keys=False, default_flow_style=False, width=1000)
open(f"{out}/crds.yaml", "w").write(dump(crds))
open(f"{out}/operator.yaml", "w").write(dump(rest))
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/spark-operator/render.sh "$src"
  cat <<NS
apiVersion: v1
kind: Namespace
metadata:
  name: ${ns}
NS
} > "$tmp/01-namespace.yaml"
{ hl_rendered_header components/spark-operator/render.sh "$src (CRDs)"; cat "$tmp/crds.yaml"; } > "$tmp/02-crds.yaml"
{ hl_rendered_header components/spark-operator/render.sh "$src"; cat "$tmp/operator.yaml"; } > "$tmp/03-operator.yaml"
# shellcheck disable=SC2016   # the literal variable name envsubst replaces
{ hl_rendered_header components/spark-operator/render.sh "extra/pipeline-runner-rbac.yaml.tmpl"
  envsubst '${KFP_NAMESPACE}' < "$here/extra/pipeline-runner-rbac.yaml.tmpl"; } > "$tmp/04-submitter.yaml"
for f in 01-namespace.yaml 02-crds.yaml 03-operator.yaml 04-submitter.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
