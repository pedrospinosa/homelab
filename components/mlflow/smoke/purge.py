"""Permanently delete what the MLflow smoke made, and nothing else.

Run by verify.sh --smoke inside the server's pod, after client.py's sweep
soft-deleted every hl-smoke-* experiment and registered model:

    python - < purge.py

`mlflow gc` cannot do this safely. With no --run-ids it also purges every run
anyone soft-deleted; with no --logged-model-ids, every deleted logged model;
with no --experiment-ids, every deleted experiment. A user's soft-deleted
work, still restorable from the UI, would be destroyed by a smoke test. So
this calls gc's own implementation (mlflow.cli._gc_tracking_resources, at
the pinned MLflow) with explicit lists: the deleted hl-smoke-* experiments,
their runs and their logged models. An empty list there means none, and it
is not called at all when there is nothing to purge. Prints HL-SMOKE PURGED.
"""

import os

from mlflow import MlflowClient
from mlflow.cli import _gc_tracking_resources, _get_store
from mlflow.entities import ViewType

# The runs' artifacts are mlflow-artifacts:/ URIs, deleted through the proxy.
os.environ["MLFLOW_TRACKING_URI"] = "http://localhost:5000"
client = MlflowClient()


def paged(search, **kwargs):
    token = None
    while True:
        page = search(page_token=token, **kwargs)
        yield from page
        token = page.token
        if not token:
            return


experiments = [
    e.experiment_id
    for e in paged(client.search_experiments, view_type=ViewType.DELETED_ONLY, filter_string="name LIKE 'hl-smoke-%'")
]
runs = [r.info.run_id for r in paged(client.search_runs, experiment_ids=experiments, run_view_type=ViewType.ALL)] if experiments else []
models = [m.model_id for m in paged(client.search_logged_models, experiment_ids=experiments)] if experiments else []

if experiments:
    _gc_tracking_resources(
        _get_store("sqlite:////mlflow/mlflow.db", "s3://mlpipeline/mlflow"),
        run_ids=runs,
        experiment_ids=experiments,
        logged_model_ids=models,
        older_than=None,
        time_delta=0,
        skip_experiments=False,
        skip_logged_models=False,
    )
print(f"HL-SMOKE PURGED {len(experiments)} experiments, {len(runs)} runs, {len(models)} logged models", flush=True)
