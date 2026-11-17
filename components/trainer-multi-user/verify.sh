#!/usr/bin/env bash
#
# verify.sh — Trainer and JobSet on a platform profile. One `ok` or `FAIL`
# line per assertion; exit 1 if any failed. [wip: the read-only part]

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac

available() { [[ "$(kc -n kubeflow-system get deploy "$1" -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]; }
runtime_count_is() { [[ "$(kc get clustertrainingruntimes --no-headers | wc -l)" -eq "$1" ]]; }
hl_check "JobSet controller Available" available jobset-controller-manager
hl_check "Trainer controller Available" available kubeflow-trainer-controller-manager
hl_check "9 ClusterTrainingRuntimes (8 stock + dagship-torch)" runtime_count_is 9
if hl_gitops; then
  hl_check "Argo CD synced trainer-multi-user at its branch's GitHub commit, and finds it healthy" hl_app_synced trainer-multi-user
fi
(( smoke )) || true
hl_verify_done
