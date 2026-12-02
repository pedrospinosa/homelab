"""Permanently delete what the heavy smoke made in MLflow, and nothing else.
Run by smoke-heavy.sh inside the MLflow server's pod:

    python - < mlflow_purge.py

The smoke registers a model, so it makes, under experiments named
hl-smoke-kserve-*: a registered model, a run, and a LoggedModel (MLflow 3)
with its artifacts in the store. components/mlflow's own purge (its
smoke/purge.py) logs no model and handles none: it passes the active
LoggedModels to MLflow's garbage collector, which refuses them, and does
not find deleted ones. So here, in order: the registered models are
deleted; the experiments' LoggedModels and the experiments are soft-deleted;
and then MLflow's garbage collector (mlflow.cli._gc_tracking_resources, at
the pinned MLflow, with explicit lists, never with none) purges exactly those
experiments, their runs and LoggedModels, artifacts included. Only names
starting hl-smoke-kserve- are touched. Prints HL-SMOKE PURGED.
"""

import os

from mlflow import MlflowClient
from mlflow.cli import _gc_tracking_resources, _get_store
from mlflow.entities import ViewType

# Artifacts are mlflow-artifacts:/ URIs, deleted through the server's proxy.
os.environ["MLFLOW_TRACKING_URI"] = "http://localhost:5000"
client = MlflowClient()
PREFIX = "hl-smoke-kserve-"


def paged(search, **kwargs):
    token = None
    while True:
        page = search(page_token=token, **kwargs)
        yield from page
        token = page.token
        if not token:
            return


registered = [m.name for m in paged(client.search_registered_models, filter_string=f"name LIKE '{PREFIX}%'")]
for name in registered:
    client.delete_registered_model(name)

experiments = {
    e.experiment_id: e.lifecycle_stage
    for e in paged(client.search_experiments, view_type=ViewType.ALL, filter_string=f"name LIKE '{PREFIX}%'")
}
ids = list(experiments)
models = [m.model_id for m in paged(client.search_logged_models, experiment_ids=ids)] if ids else []
for model_id in models:
    client.delete_logged_model(model_id)
for experiment_id, stage in experiments.items():
    if stage == "active":
        client.delete_experiment(experiment_id)
runs = [r.info.run_id for r in paged(client.search_runs, experiment_ids=ids, run_view_type=ViewType.ALL)] if ids else []

if ids:
    _gc_tracking_resources(
        _get_store("sqlite:////mlflow/mlflow.db", "s3://mlpipeline/mlflow"),
        run_ids=runs,
        experiment_ids=ids,
        logged_model_ids=models,
        older_than=None,
        time_delta=0,
        skip_experiments=False,
        skip_logged_models=False,
    )
print(
    f"HL-SMOKE PURGED {len(registered)} registered models, {len(ids)} experiments, "
    f"{len(runs)} runs, {len(models)} logged models",
    flush=True,
)
