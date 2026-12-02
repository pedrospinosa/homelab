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
hl_require git curl envsubst python3-yaml
hl_tool kubectl

here="$HL_ROOT/components/kfp"
src="https://github.com/kubeflow/pipelines/manifests/kustomize @ ${KFP_VERSION}"

# envsubst turns an unset name into nothing, which would render `image:` empty.
for v in KFP_VERSION SEAWEEDFS_IMAGE; do
  [[ -n "${!v:-}" ]] || die "kfp render: $v is not set in versions.env"
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cp -r "$here/kustomize/." "$tmp/"
for t in "$tmp"/*/kustomization.yaml.tmpl; do
  # shellcheck disable=SC2016   # the literal variable names envsubst replaces
  envsubst '${KFP_VERSION} ${SEAWEEDFS_IMAGE}' < "$t" > "${t%.tmpl}"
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

# KFP 2.18's UI signing key. Upstream ships the Secret empty and a one-off
# Job, with a ServiceAccount and a Role of its own, that fills it with a
# random key. install.sh makes the Secret with its key instead, as it makes
# axl-object-store: a Job that has run is gone an hour later (its TTL), so
# every later `up` would start it again and `hl diff` would report it
# missing in between; and an empty Secret applied again by the same field
# manager would take the key away. So the Job, what it needs and the empty
# Secret leave the rendered output. Each is asserted first, so a KFP that
# makes the key another way fails the render.
out="$here/manifests/02-kfp.yaml"
python3 -I - "$out" <<'PY'
import sys, yaml
path = sys.argv[1]
# Documents are dropped whole and the rest kept byte for byte, as kustomize
# wrote them.
chunks = open(path).read().split("\n---\n")
docs = [yaml.safe_load(c) for c in chunks]
init = [i for i, d in enumerate(docs) if d["metadata"]["name"].startswith("ml-pipeline-ui-signing-key-init")]
assert sorted(docs[i]["kind"] for i in init) == ["ConfigMap", "Job", "Role", "RoleBinding", "ServiceAccount"], \
    [(docs[i]["kind"], docs[i]["metadata"]["name"]) for i in init]
(job,) = [docs[i] for i in init if docs[i]["kind"] == "Job"]
assert job["spec"]["template"]["spec"]["containers"][0]["command"] == ["node", "dist/initialize-tensorboard-signing-key.js"], job
(key,) = [i for i, d in enumerate(docs) if d["kind"] == "Secret" and d["metadata"]["name"] == "ml-pipeline-ui-tensorboard-proxy"]
assert "data" not in docs[key] and "stringData" not in docs[key], "upstream's signing-key Secret is no longer empty"
assert 0 not in init and key != 0, "the first document carries the rendered-by header"
gone = set(init) | {key}
open(path + ".new", "w").write("\n---\n".join(c for i, c in enumerate(chunks) if i not in gone))
PY
mv "$out.new" "$out"
ok "manifests/02-kfp.yaml without the signing-key Job and its empty Secret ($(grep -c '^kind:' "$out") objects)"
