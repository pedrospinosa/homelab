#!/usr/bin/env bash
# Regenerates manifests/ from the pinned upstream tag. Only needed to change version.
set -euo pipefail
export PATH="$HOME/.local/bin:$PATH"
cd "$(dirname "$0")"
TRAINER_VERSION=v2.3.0
URL=https://github.com/kubeflow/trainer.git/manifests/overlays

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
kubectl kustomize "$URL/manager?ref=$TRAINER_VERSION" > "$tmp/manager.yaml"
python3 -I split-manager.py "$tmp/manager.yaml" manifests
{ echo "# Rendered by render.sh from kubeflow/trainer overlays/runtimes @ $TRAINER_VERSION. Do not edit by hand."
  kubectl kustomize "$URL/runtimes?ref=$TRAINER_VERSION"; } > manifests/03-runtimes.yaml
