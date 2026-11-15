#!/usr/bin/env bash
#
# verify.sh — is the MLflow image in the registry, built from this source,
# and does it hold what the server needs? Runs it locally with no network.
# One `ok` or `FAIL` line per assertion; exit 1 if any failed. `--smoke`
# changes nothing here: the server's own checks are components/mlflow's.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
case "${1:-}" in --smoke*|"") ;; *) die "Unknown argument: $1" ;; esac

here="$HL_ROOT/images/mlflow"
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
# Spec P3-4 check (c), and the proposal's open risk: boto3 is in the image.
packages() {
  in_image python -c "
import importlib.metadata as m, boto3, mlflow.server, sqlalchemy
for name, want in (('mlflow', '${MLFLOW_SKINNY_VERSION}'), ('mlflow-skinny', '${MLFLOW_SKINNY_VERSION}'), ('boto3', '${BOTO3_VERSION}')):
    assert m.version(name) == want, (name, m.version(name))"
}
not_root() { [[ "$(in_image id -u)" == 1000 ]]; }
has_allowed_hosts() { local out; out="$(in_image mlflow server --help)"; grep -q -- '--allowed-hosts' <<<"$out"; }

hl_check "mlflow: $image in the registry" docker buildx imagetools inspect "$image"
hl_check "mlflow: built from this source (label matches build.sh's hash)" built_from_this_source
hl_check "mlflow: built for linux/amd64" platform_amd64
hl_check "mlflow: pulled for the checks below" pulled
hl_check "mlflow: mlflow and mlflow-skinny $MLFLOW_SKINNY_VERSION and boto3 $BOTO3_VERSION import" packages
hl_check "mlflow: runs as uid 1000, not root" not_root
hl_check "mlflow: its server takes --allowed-hosts (the Host-header allow-list)" has_allowed_hosts

hl_verify_done
