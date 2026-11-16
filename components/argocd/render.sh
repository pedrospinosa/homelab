#!/usr/bin/env bash
#
# render.sh — regenerate components/argocd/manifests/ (spec P4-12).
#
#   manifests/01-namespace.yaml   argocd
#   manifests/02-crds.yaml        Application, ApplicationSet, AppProject
#   manifests/03-argocd.yaml      the rest of upstream's install.yaml
#
# Upstream's manifests/install.yaml at ARGOCD_VERSION, refused unless it
# matches ARGOCD_INSTALL_SHA256 (C2). Nothing is patched: every object gets
# the namespace `argocd`, which upstream leaves to `kubectl -n` and its
# ClusterRoleBindings already name. Never touches a cluster; byte-identical
# when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require curl python3-yaml

here="$HL_ROOT/components/argocd"
src="argoproj/argo-cd manifests/install.yaml @ ${ARGOCD_VERSION}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
hl_fetch "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" \
  "$ARGOCD_INSTALL_SHA256" "$tmp/install.yaml"

python3 -I - "$tmp/install.yaml" "$tmp" <<'PY'
import sys, yaml
src, out = sys.argv[1], sys.argv[2]
CLUSTER_SCOPED = {"Namespace", "CustomResourceDefinition", "ClusterRole", "ClusterRoleBinding"}
crds, rest = [], []
for d in yaml.safe_load_all(open(src)):
    if not d:
        continue
    if d["kind"] not in CLUSTER_SCOPED:
        d["metadata"].setdefault("namespace", "argocd")
    (crds if d["kind"] == "CustomResourceDefinition" else rest).append(d)
dump = lambda docs: yaml.safe_dump_all(docs, sort_keys=False, default_flow_style=False, width=1000)
open(f"{out}/crds.yaml", "w").write(dump(crds))
open(f"{out}/rest.yaml", "w").write(dump(rest))
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/argocd/render.sh "$src"
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: argocd\n'; } > "$tmp/01-namespace.yaml"
{ hl_rendered_header components/argocd/render.sh "$src (CRDs)"; cat "$tmp/crds.yaml"; } > "$tmp/02-crds.yaml"
{ hl_rendered_header components/argocd/render.sh "$src"; cat "$tmp/rest.yaml"; } > "$tmp/03-argocd.yaml"
for f in 01-namespace.yaml 02-crds.yaml 03-argocd.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
