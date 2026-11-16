#!/usr/bin/env bash
#
# render.sh — regenerate components/cert-manager/manifests/ (spec P4-2), from
# the Kubeflow Community Distribution at KUBEFLOW_DIST_VERSION, as its
# example kustomization installs it:
#
#   manifests/01-cert-manager.yaml   common/cert-manager/base: cert-manager
#                                    itself (namespace, CRDs, controller,
#                                    cainjector, webhook)
#   manifests/02-kubeflow.yaml       common/cert-manager/overlays/kubeflow:
#                                    the kubeflow-self-signing-issuer
#                                    ClusterIssuer and two NetworkPolicies
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. One patch, ours: the ClusterIssuer carries an Argo CD
# sync wave after everything else, so on a GitOps profile it is applied once
# cert-manager's webhook, which must admit it, is healthy. Never touches a
# cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require git python3-yaml
hl_tool kustomize
kustomize() { "$HL_BIN_DIR/kustomize" "$@"; }

here="$HL_ROOT/components/cert-manager"
dist="$(hl_kubeflow_dist)"
src="kubeflow/manifests @ ${KUBEFLOW_DIST_VERSION}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

kustomize build "$dist/common/cert-manager/base" > "$tmp/base.yaml"
kustomize build "$dist/common/cert-manager/overlays/kubeflow" > "$tmp/overlay.yaml"
python3 -I - "$tmp/overlay.yaml" <<'PY'
import sys, yaml
p = sys.argv[1]
docs = [d for d in yaml.safe_load_all(open(p)) if d]
for d in docs:
    if d["kind"] == "ClusterIssuer":
        d["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-wave"] = "1"
open(p, "w").write(yaml.safe_dump_all(docs, sort_keys=False, default_flow_style=False, width=1000))
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/cert-manager/render.sh "$src common/cert-manager/base"; cat "$tmp/base.yaml"; } > "$tmp/01-cert-manager.yaml"
{ hl_rendered_header components/cert-manager/render.sh "$src common/cert-manager/overlays/kubeflow (+ sync wave)"; cat "$tmp/overlay.yaml"; } > "$tmp/02-kubeflow.yaml"
for f in 01-cert-manager.yaml 02-kubeflow.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
