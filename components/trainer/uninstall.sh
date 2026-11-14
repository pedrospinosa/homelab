#!/usr/bin/env bash
# Removes everything install.sh added, newest first. Deleting the CRDs deletes every TrainJob
# and JobSet on the cluster, so this asks first. KFP and its CRDs are not touched.
set -euo pipefail
export PATH="$HOME/.local/bin:$PATH"
cd "$(dirname "$0")"
kubectl config use-context kind-homelab >/dev/null

echo "TrainJobs that will be deleted:"
kubectl get trainjobs -A --ignore-not-found
read -r -p "Uninstall Kubeflow Trainer and JobSet from kind-homelab? [y/N] " answer
[[ "$answer" == "y" ]] || exit 1

# TrainJobs go first, while the controllers that own their children are still running.
kubectl delete trainjobs --all -A --wait=true --ignore-not-found
kubectl delete -f rbac.yaml --ignore-not-found
kubectl delete -f manifests/03-runtimes.yaml --ignore-not-found
kubectl delete -f manifests/02-trainer.yaml --ignore-not-found
kubectl delete -f manifests/01-jobset.yaml --ignore-not-found
