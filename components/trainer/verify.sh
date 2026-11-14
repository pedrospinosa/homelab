#!/usr/bin/env bash
# Checks the install and the pipeline-runner grants (dagship deploy/kubeflow-trainer/rbac.yaml). Exits non-zero on any mismatch.
set -uo pipefail
export PATH="$HOME/.local/bin:$PATH"
SA=system:serviceaccount:kubeflow:pipeline-runner
fail=0

check() { # expected verb resource [extra can-i args]
  local want=$1; shift
  local got; got=$(kubectl auth can-i "$@" --as="$SA" 2>/dev/null)
  if [[ "$got" == "$want" ]]; then echo "ok    $want: $*"; else echo "FAIL  want $want, got $got: $*"; fail=1; fi
}

for v in create get list watch patch delete; do check yes "$v" trainjobs.trainer.kubeflow.org -n kubeflow; done
for v in get list watch; do check yes "$v" pods -n kubeflow; done
check yes get pods --subresource=log -n kubeflow

# Least privilege: none of these may be granted.
check no update trainjobs.trainer.kubeflow.org -n kubeflow
check no create jobsets.jobset.x-k8s.io -n kubeflow
check no delete jobsets.jobset.x-k8s.io -n kubeflow
check no create clustertrainingruntimes.trainer.kubeflow.org
check no delete clustertrainingruntimes.trainer.kubeflow.org
check no create trainjobs.trainer.kubeflow.org -n default

kubectl -n kubeflow-system get deploy jobset-controller-manager kubeflow-trainer-controller-manager
kubectl get clustertrainingruntime torch-distributed
exit $fail
