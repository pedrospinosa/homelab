#!/usr/bin/env bash
#
# render.sh — regenerate components/trainer/manifests/ from the pins.
#
#   manifests/01-jobset.yaml    Trainer's overlays/manager, the JobSet half
#   manifests/02-trainer.yaml   overlays/manager, the Trainer half
#   manifests/03-runtimes.yaml  overlays/runtimes: the stock ClusterTrainingRuntimes
#   manifests/04-dagship.yaml   dagship's deploy/kubeflow-trainer/ at v$DAGSHIP_VERSION:
#                               the dagship-torch runtime
#   manifests/05-dagship-rbac.kfp.yaml
#                               the same directory's dispatcher RBAC, in
#                               KFP_NAMESPACE for pipeline-runner: applied only
#                               on a profile that installs kfp (hl_manifests)
#
# dagship stays the source of truth for its two files (spec section 4). They
# are read from the git tag in a dagship checkout ($DAGSHIP_SRC), never from
# its working tree, and the render refuses if that tag is missing. The output
# is committed, so installing never needs the private repository.
#
# Refuses, too, if the JobSet Trainer's overlay renders is not JOBSET_VERSION:
# that pin is upstream's choice, recorded in versions.env, and a bump must not
# change it silently.
#
# Needs git and network. Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require git curl python3
hl_tool kubectl

here="$HL_ROOT/components/trainer"
url="https://github.com/kubeflow/trainer.git/manifests/overlays"
tag="v${DAGSHIP_VERSION}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$here/manifests"

# --- Trainer and JobSet --------------------------------------------------------

kubectl kustomize "$url/manager?ref=$TRAINER_VERSION" > "$tmp/manager.yaml"
python3 -I "$here/split-manager.py" "$tmp/manager.yaml" "$tmp" \
  "$(hl_rendered_header components/trainer/render.sh "kubeflow/trainer overlays/manager @ $TRAINER_VERSION")"
want="registry.k8s.io/jobset/jobset:${JOBSET_VERSION}"
grep -q "image: ${want}$" "$tmp/01-jobset.yaml" \
  || die "Trainer $TRAINER_VERSION renders a JobSet other than $JOBSET_VERSION: $(grep -o 'jobset/jobset:[^ ]*' "$tmp/01-jobset.yaml" | sort -u). Update JOBSET_VERSION in versions.env if that is intended."
{ hl_rendered_header components/trainer/render.sh "kubeflow/trainer overlays/runtimes @ $TRAINER_VERSION"
  kubectl kustomize "$url/runtimes?ref=$TRAINER_VERSION"; } > "$tmp/03-runtimes.yaml"

# --- dagship's RBAC and runtime --------------------------------------------------

[[ -d "$DAGSHIP_SRC/.git" ]] || die "No dagship checkout at $DAGSHIP_SRC (set DAGSHIP_SRC)."
git -C "$DAGSHIP_SRC" rev-parse -q --verify "refs/tags/$tag" >/dev/null \
  || die "dagship checkout at $DAGSHIP_SRC has no tag $tag (DAGSHIP_VERSION). Fetch tags, or fix the pin."
mkdir -p "$tmp/dagship"
git -C "$DAGSHIP_SRC" show "$tag:deploy/kubeflow-trainer/rbac.yaml" > "$tmp/dagship/rbac.yaml"
git -C "$DAGSHIP_SRC" show "$tag:deploy/kubeflow-trainer/dagship-torch.yaml" > "$tmp/dagship/dagship-torch.yaml"
# The RBAC is namespaced and dagship's file leaves the namespace to the
# installer; this cluster's steps run in the KFP namespace. Only the objects'
# own namespace is set. The binding's subject stays as dagship wrote it, with
# no namespace: a RoleBinding's ServiceAccount subject defaults to the
# binding's namespace, and the live cluster runs it that way.
cat > "$tmp/dagship/kustomization.yaml" <<KUST
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
- rbac.yaml
patches:
- target:
    kind: (Role|RoleBinding)
  patch: |-
    - op: add
      path: /metadata/namespace
      value: ${KFP_NAMESPACE}
KUST
# dagship's file binds pipeline-runner, the ServiceAccount a Kubeflow Pipelines
# step runs as. A step of an Argo Workflow runs as workflow-runner
# (components/argo-workflows), so a second binding gives it the same Role:
# with either host, or both, whoever dispatches a TrainJob may.
{ hl_rendered_header components/trainer/render.sh "dagship-io/dagship deploy/kubeflow-trainer/rbac.yaml @ $tag, and the same Role for workflow-runner"
  kubectl kustomize "$tmp/dagship"
  cat <<RBAC
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: dagship-trainjob-dispatcher-workflow-runner
  namespace: ${KFP_NAMESPACE}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: dagship-trainjob-dispatcher
subjects:
- kind: ServiceAccount
  name: workflow-runner
RBAC
} > "$tmp/05-dagship-rbac.yaml"
{ hl_rendered_header components/trainer/render.sh "dagship-io/dagship deploy/kubeflow-trainer/dagship-torch.yaml @ $tag"
  cat "$tmp/dagship/dagship-torch.yaml"; } > "$tmp/04-dagship.yaml"

rm -f "$here/manifests/05-dagship-rbac.kfp.yaml"
for f in 01-jobset.yaml 02-trainer.yaml 03-runtimes.yaml 04-dagship.yaml 05-dagship-rbac.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
