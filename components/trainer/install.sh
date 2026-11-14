#!/usr/bin/env bash
# Installs JobSet, the Trainer controller, the runtimes and the dagship RBAC, in that order.
# Idempotent. Server-side apply is required: the CRDs exceed the client-side annotation limit.
set -euo pipefail
export PATH="$HOME/.local/bin:$PATH"
cd "$(dirname "$0")"
kubectl config use-context kind-homelab >/dev/null

kubectl apply --server-side -f manifests/01-jobset.yaml
kubectl -n kubeflow-system rollout status deploy/jobset-controller-manager --timeout=300s

kubectl apply --server-side -f manifests/02-trainer.yaml
kubectl -n kubeflow-system rollout status deploy/kubeflow-trainer-controller-manager --timeout=300s

kubectl apply --server-side -f manifests/03-runtimes.yaml
kubectl apply --server-side -f rbac.yaml
