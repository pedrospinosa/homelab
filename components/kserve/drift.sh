#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: the model
# reader install.sh creates instead of committing it (D5). Exit 0 when it is
# as install.sh would leave it, 1 when it is not, with a line saying what, 2
# when the cluster or the store cannot be asked. Read-only; never prints a key.
#
#   Secret kserve-models-s3     in KFP_NAMESPACE: the two keys, in the shape
#                               install.sh makes, and the annotations KServe's
#                               storage initializer reads
#   store user kserve-models    that key and no other; Read and List on
#                               MLflow's artifacts and nothing else

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
# shellcheck source=components/kserve/lib.sh
source "$(dirname "$0")/lib.sh"

kserve_models_drift
