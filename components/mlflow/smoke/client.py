"""The MLflow smoke client, run by verify.sh --smoke with MLFLOW_TRACKING_URI set.

    client.py write TAG          a run (param, metric, artifact, an input
                                 dataset with an s3:// source) and a
                                 registered model version from it; prints
                                 HL-SMOKE RUN <run id>
    client.py read TAG RUN_ID    reads all of it back; prints HL-SMOKE OK
    client.py both TAG           write then read, in one process
    client.py sweep              soft-deletes every hl-smoke-* experiment and
                                 registered model (smoke/purge.py, run in the
                                 server, then purges exactly those)

Spec P3-4: the host runs `write`, the server restarts, the host runs `read`
(checks a and b); a pod in the KFP namespace runs `both` through the Service
name (check d). Everything is named hl-smoke-TAG, and `sweep` also removes
what an interrupted run left.
"""

import os
import sys
import tempfile

import mlflow
from mlflow import MlflowClient
from mlflow.entities import ViewType
from mlflow.data.dataset_source_registry import resolve_dataset_source
from mlflow.data.meta_dataset import MetaDataset


class SmokeFailed(Exception):
    pass


def check(ok, message):
    # Not assert: python -O would strip it and print a pass with nothing checked.
    if not ok:
        raise SmokeFailed(message)


def names(tag):
    return f"hl-smoke-{tag}", f"s3://mlpipeline/raw/hl-smoke-{tag}", f"hl-smoke {tag}\n"


def write(tag):
    name, source_uri, content = names(tag)
    mlflow.set_experiment(name)
    with mlflow.start_run() as run:
        mlflow.log_param("tag", tag)
        mlflow.log_metric("answer", 42.5)
        path = os.path.join(tempfile.mkdtemp(), "hello.txt")
        with open(path, "w") as f:
            f.write(content)
        mlflow.log_artifact(path, "hl")
        dataset = MetaDataset(source=resolve_dataset_source(source_uri), name=name, digest=f"d-{tag}")
        mlflow.log_input(dataset, context="training")
    client = MlflowClient()
    client.create_registered_model(name)
    version = client.create_model_version(name, source=f"runs:/{run.info.run_id}/hl", run_id=run.info.run_id)
    check(version.status == "READY", f"model version {version.version} is {version.status}")
    print(f"HL-SMOKE RUN {run.info.run_id}", flush=True)
    return run.info.run_id


def read(tag, run_id):
    name, source_uri, content = names(tag)
    client = MlflowClient()
    run = client.get_run(run_id)
    check(run.info.status == "FINISHED", f"run {run_id} is {run.info.status}")
    check(run.data.params.get("tag") == tag, f"param tag is {run.data.params.get('tag')!r}")
    check(run.data.metrics.get("answer") == 42.5, f"metric answer is {run.data.metrics.get('answer')!r}")
    check(run.info.artifact_uri.startswith("mlflow-artifacts:/"), f"artifacts not proxied: {run.info.artifact_uri}")
    got = open(mlflow.artifacts.download_artifacts(run_id=run_id, artifact_path="hl/hello.txt")).read()
    check(got == content, f"artifact reads {got!r}")
    inputs = [(d.dataset.name, d.dataset.source_type, d.dataset.source) for d in run.inputs.dataset_inputs]
    check(
        any(n == name and t == "s3" and source_uri in s for n, t, s in inputs),
        f"no s3 dataset input {source_uri} in {inputs}",
    )
    versions = client.search_model_versions(f"name='{name}'")
    check(
        [(v.run_id, v.status) for v in versions] == [(run_id, "READY")],
        f"registered model {name}: {[(v.version, v.run_id, v.status) for v in versions]}",
    )
    print(
        f"HL-SMOKE OK: run {run_id} (param, metric, artifact via the proxy), "
        f"dataset {source_uri}, model {name} v1 READY",
        flush=True,
    )


def paged(search, **kwargs):
    token = None
    while True:
        page = search(page_token=token, **kwargs)
        yield from page
        token = page.token
        if not token:
            return


def sweep():
    """Soft-delete every hl-smoke-* registered model and experiment, every
    page of them. smoke/purge.py, in the server, then purges exactly those."""
    client = MlflowClient()
    models = [m.name for m in paged(client.search_registered_models, filter_string="name LIKE 'hl-smoke-%'")]
    for name in models:
        client.delete_registered_model(name)
    experiments = [
        e.experiment_id
        for e in paged(client.search_experiments, view_type=ViewType.ACTIVE_ONLY, filter_string="name LIKE 'hl-smoke-%'")
    ]
    for experiment_id in experiments:
        client.delete_experiment(experiment_id)
    print(f"HL-SMOKE SWEPT {len(models)} models, {len(experiments)} experiments", flush=True)


if __name__ == "__main__":
    verb, args = sys.argv[1], sys.argv[2:]
    if verb == "write":
        write(*args)
    elif verb == "read":
        read(*args)
    elif verb == "both":
        read(args[0], write(args[0]))
    elif verb == "sweep":
        sweep()
    else:
        sys.exit(f"unknown verb {verb}")
