#!/usr/bin/env bash
#
# verify.sh — is the MLflow image in the registry, built from this source,
# and does it hold what the server needs? Runs it locally with no network.
# One `ok` or `FAIL` line per assertion; exit 1 if any failed. `--smoke`
# changes nothing here: the server's own checks are
# components/mlflow-multi-user's.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
case "${1:-}" in --smoke*|"") ;; *) die "Unknown argument: $1" ;; esac

here="$HL_ROOT/images/mlflow-kubeflow"
image="$("$here/build.sh" --print-image)"
label="org.dagship.homelab.source-hash"

built_from_this_source() {
  local have want
  have="$(docker buildx imagetools inspect "$image" --format "{{ index .Image.Config.Labels \"$label\" }}")"
  want="$("$here/build.sh" --print-hash)"
  [[ -n "$have" && "$have" == "$want" ]]
}
platform_amd64() { [[ "$(docker buildx imagetools inspect "$image" --format '{{ .Image.Architecture }}')" == amd64 ]]; }
pulled() { docker pull -q "$image"; }
in_image() { docker run --rm --network none "$image" "$@"; }
# The pins, and the two plugins the server is started with: the workspace
# provider (kubernetes://) and the authorization app (kubernetes-auth).
packages() {
  in_image python -c "
import importlib.metadata as m, boto3, mlflow.server, sqlalchemy, kubernetes
for name, want in (('mlflow', '${MLFLOW_SKINNY_VERSION}'), ('mlflow-skinny', '${MLFLOW_SKINNY_VERSION}'), ('boto3', '${BOTO3_VERSION}'),
                   ('mlflow-kubernetes-plugins', '${MLFLOW_K8S_PLUGINS_VERSION}')):
    assert m.version(name) == want, (name, m.version(name))
eps = m.entry_points()
assert [e.name for e in eps.select(group='mlflow.workspace_provider')] == ['kubernetes'], 'workspace provider'
assert 'kubernetes-auth' in [e.name for e in eps.select(group='mlflow.app')], 'auth app'
from mlflow_kubernetes_plugins.auth.middleware import create_app
from mlflow_kubernetes_plugins.workspace_plugin.provider import create_kubernetes_workspace_store"
}
python312() { [[ "$(in_image python -c 'import sys; print("%d.%d" % sys.version_info[:2])')" == 3.12 ]]; }
not_root() { [[ "$(in_image id -u)" == 1000 ]]; }
has_allowed_hosts() { local out; out="$(in_image mlflow server --help)"; grep -q -- '--allowed-hosts' <<<"$out"; }

hl_check "mlflow-kubeflow: $image in the registry" docker buildx imagetools inspect "$image"
hl_check "mlflow-kubeflow: built from this source (label matches build.sh's hash)" built_from_this_source
hl_check "mlflow-kubeflow: built for linux/amd64" platform_amd64
hl_check "mlflow-kubeflow: pulled for the checks below" pulled
hl_check "mlflow-kubeflow: Python 3.12 (the integration requires it)" python312
hl_check "mlflow-kubeflow: mlflow and mlflow-skinny $MLFLOW_SKINNY_VERSION, boto3 $BOTO3_VERSION and mlflow-kubernetes-plugins $MLFLOW_K8S_PLUGINS_VERSION import; its workspace provider and auth app are registered" packages
hl_check "mlflow-kubeflow: runs as uid 1000, not root" not_root
hl_check "mlflow-kubeflow: its server takes --allowed-hosts (the Host-header allow-list)" has_allowed_hosts

hl_verify_done
