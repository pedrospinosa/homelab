#!/usr/bin/env bash
#
# install.sh — the Kubeflow ClusterRoles (P4-2). On a GITOPS=1 profile it
# applies the component's Argo CD Application and waits for Argo CD (C13);
# there is no Secret to create. Elsewhere it applies the file. Server-side
# apply, nothing fetched, safe to re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/kubeflow-roles/manifests"

if hl_gitops; then
  hl_app_install kubeflow-roles
  exit
fi
hl_apply -f "$m/01-cluster-roles.yaml" >/dev/null
ok "kubeflow-roles: kubeflow-admin, -edit and -view, and the Kubernetes roles they aggregate"
