#!/usr/bin/env bash
#
# render.sh — regenerate components/kubeflow-roles/manifests/ (spec P4-2),
# from the Kubeflow Community Distribution at KUBEFLOW_DIST_VERSION:
# common/kubeflow-roles/base, the ClusterRoles a Profile binds its owner and
# contributors to in their namespace.
#
#   manifests/01-cluster-roles.yaml  kubeflow-admin, kubeflow-edit and
#                                    kubeflow-view, aggregated from every
#                                    ClusterRole labelled for them, and the
#                                    three kubeflow-kubernetes-* roles that
#                                    give them Kubernetes' own resources
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Our patches, each asserting what it expects upstream
# to ship:
#   - nothing in git that a controller rewrites (C12), so the three
#     aggregated roles carry no `rules`, which the aggregation controller
#     fills in (as components/istio does for its kubeflow-istio-* roles);
#   - kubeflow-kubernetes-edit does not write Endpoints (CVE-2021-25740):
#     with services/proxy, a hand-made Endpoints object reaches another
#     namespace's pod from the API server, past its NetworkPolicies.
#     Kubernetes' own edit role dropped it in 1.22. Reading them stays.
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require git python3-yaml
hl_tool kustomize
kustomize() { "$HL_BIN_DIR/kustomize" "$@"; }

here="$HL_ROOT/components/kubeflow-roles"
dist="$(hl_kubeflow_dist)"
base="common/kubeflow-roles/base"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

kustomize build "$dist/$base" > "$tmp/all.yaml"
python3 -I - "$tmp" <<'PY'
import sys, yaml
tmp = sys.argv[1]
docs = [d for d in yaml.safe_load_all(open(f"{tmp}/all.yaml")) if d]
names = sorted((d["kind"], d["metadata"]["name"]) for d in docs)
assert names == [("ClusterRole", f"kubeflow-{n}") for n in
                 ("admin", "edit", "kubernetes-admin", "kubernetes-edit", "kubernetes-view", "view")], names
# No writing Endpoints (CVE-2021-25740): a selectorless Service whose
# Endpoints name another namespace's pod, reached through services/proxy,
# which kubeflow-edit also grants, is traffic from the API server, past that
# pod's NetworkPolicies. Kubernetes' own edit role dropped it in 1.22.
(kedit,) = [d for d in docs if d["metadata"]["name"] == "kubeflow-kubernetes-edit"]
writes = [r for r in kedit["rules"] if r.get("apiGroups") == [""] and "endpoints" in r["resources"] and "create" in r["verbs"]]
assert len(writes) == 1, f"upstream's Endpoints write changed: {writes}"
writes[0]["resources"].remove("endpoints")
aggregated = sorted(d["metadata"]["name"] for d in docs if "aggregationRule" in d)
assert aggregated == ["kubeflow-admin", "kubeflow-edit", "kubeflow-view"], aggregated
for d in docs:
    if "aggregationRule" in d:
        assert not d.get("rules"), f"aggregated ClusterRole {d['metadata']['name']} now has rules in git"
        d.pop("rules", None)
open(f"{tmp}/roles.yaml", "w").write(yaml.safe_dump_all(docs, sort_keys=False, default_flow_style=False, width=1000))
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/kubeflow-roles/render.sh "kubeflow/manifests @ ${KUBEFLOW_DIST_VERSION} $base (aggregated roles without rules)"; cat "$tmp/roles.yaml"; } > "$tmp/01.yaml"
mv "$tmp/01.yaml" "$here/manifests/01-cluster-roles.yaml"
ok "rendered manifests/01-cluster-roles.yaml ($(grep -c '^kind:' "$here/manifests/01-cluster-roles.yaml") objects)"
