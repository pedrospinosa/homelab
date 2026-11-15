#!/usr/bin/env bash
#
# uninstall.sh — remove what install.sh added, the PVC included: every run,
# metric, parameter and registered model in MLflow's database is lost. The
# artifacts stay in s3://mlpipeline/mlflow, unreferenced. Asks first unless
# told otherwise.
#
#   uninstall.sh --yes                  on a disposable profile
#   uninstall.sh --yes-destroy-live     on a long-lived one (D11)

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/mlflow/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove MLflow and its database from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall MLflow from '$CLUSTER_NAME'? Its database (runs, registry) is deleted. [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi

kc delete --ignore-not-found -f "$m/02-mlflow.yaml" >/dev/null
kc -n mlflow delete secret mlflow-s3 --ignore-not-found >/dev/null
kc delete --ignore-not-found -f "$m/01-namespace.yaml" >/dev/null
ok "mlflow removed from $CLUSTER_NAME (artifacts left in s3://mlpipeline/mlflow)"
