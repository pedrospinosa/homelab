#!/usr/bin/env bash
#
# render.sh — regenerate components/trainer/manifests/ from the pins.
#
#   manifests/01-jobset.yaml    Trainer's overlays/manager, the JobSet half
#   manifests/02-trainer.yaml   overlays/manager, the Trainer half
#   manifests/03-runtimes.yaml  overlays/runtimes: the stock ClusterTrainingRuntimes
#   manifests/04-dispatcher-rbac.yaml
#                               this repository's own: the Role a pipeline step
#                               needs to run a TrainJob, in KFP_NAMESPACE, bound
#                               to both hosts' ServiceAccounts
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

# --- who may run a TrainJob -----------------------------------------------------

# A pipeline step that runs a TrainJob creates it, waits on its conditions,
# reads its pods and logs, and deletes it. Both hosts run their steps in
# KFP_NAMESPACE: Kubeflow Pipelines as pipeline-runner, Argo Workflows as
# workflow-runner (components/argo-workflows), so both get the same Role.
{ hl_rendered_header components/trainer/render.sh "its own dispatcher Role, in namespace ${KFP_NAMESPACE}"
  cat <<RBAC
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: trainjob-dispatcher
  namespace: ${KFP_NAMESPACE}
rules:
- apiGroups:
  - trainer.kubeflow.org
  resources:
  - trainjobs
  verbs:
  - create
  - get
  - list
  - watch
  - patch
  - delete
- apiGroups:
  - ""
  resources:
  - pods
  - pods/log
  verbs:
  - get
  - list
  - watch
RBAC
  for sa in pipeline-runner workflow-runner; do
    cat <<RBAC
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: trainjob-dispatcher-${sa}
  namespace: ${KFP_NAMESPACE}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: trainjob-dispatcher
subjects:
- kind: ServiceAccount
  name: ${sa}
RBAC
  done
} > "$tmp/04-dispatcher-rbac.yaml"

for f in 01-jobset.yaml 02-trainer.yaml 03-runtimes.yaml 04-dispatcher-rbac.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
