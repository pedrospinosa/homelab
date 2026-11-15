#!/usr/bin/env bash
#
# render.sh — regenerate components/kfp/manifests/ from KFP_VERSION.
#
# Renders the two kustomizations in kustomize/, with KFP_VERSION and the
# seaweedfs images filled in from versions.env, into the exact YAML install.sh applies (D2):
#
#   manifests/01-cluster-scoped.yaml   namespace, CRDs, ClusterRoles
#   manifests/02-kfp.yaml              everything namespaced, with our overlays
#
# Needs git and network (kustomize fetches upstream at the tag). Never touches
# a cluster, and gives byte-identical output when run twice.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require git curl envsubst
hl_tool kubectl

here="$HL_ROOT/components/kfp"
src="https://github.com/kubeflow/pipelines/manifests/kustomize @ ${KFP_VERSION}"

# envsubst turns an unset name into nothing, which would render `image:` empty.
for v in KFP_VERSION SEAWEEDFS_IMAGE SEAWEEDFS_REPLACED_IMAGE; do
  [[ -n "${!v:-}" ]] || die "kfp render: $v is not set in versions.env"
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cp -r "$here/kustomize/." "$tmp/"
for t in "$tmp"/*/kustomization.yaml.tmpl; do
  # shellcheck disable=SC2016   # the literal variable names envsubst replaces
  envsubst '${KFP_VERSION} ${SEAWEEDFS_IMAGE} ${SEAWEEDFS_REPLACED_IMAGE}' < "$t" > "${t%.tmpl}"
  rm "$t"
done

mkdir -p "$here/manifests"
render() {  # kustomization-dir output-file
  local out="$here/manifests/$2"
  { hl_rendered_header "components/kfp/render.sh" "$src + kustomize/$1"
    kubectl kustomize "$tmp/$1"; } > "$out.new"
  mv "$out.new" "$out"
  ok "rendered manifests/$2 ($(grep -c '^kind:' "$out") objects)"
}
render cluster-scoped 01-cluster-scoped.yaml
render namespaced     02-kfp.yaml
