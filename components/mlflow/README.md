# components/mlflow

MLflow's tracking server, model registry and artifact proxy, in namespace
`mlflow`: the demo's lineage and registry layer (demo step 5). Spec: P3-4.
It runs `images/mlflow` (MLflow `MLFLOW_SKINNY_VERSION` and boto3
`BOTO3_VERSION` from `versions.env`: 3.17.2 and 1.43.127 when written).

| Who | Address | How |
|---|---|---|
| KFP steps, any pod | `http://mlflow.mlflow.svc.cluster.local:5000` | the ClusterIP Service `mlflow`; set `MLFLOW_TRACKING_URI` to it in the Run Config's `defaults.env` |
| The host, the browser, the lineage check | `http://homelab:8888` (`18888` on `test`) | the NodePort Service `mlflow-nodeport`, 30888 |

- **Runs, metrics, parameters and the registry** are in SQLite on the PVC
  `mlflow-db` (5 GiB, `standard`, so on one node's disk). One replica,
  `Recreate`, so one process tree ever has the file open.
- **Artifacts** go through the server to `s3://mlpipeline/mlflow/` on KFP's
  seaweedfs. Only this pod has S3 credentials: the Secret `mlflow-s3`, which
  `install.sh` copies from KFP's `mlpipeline-minio-artifact` and keeps if
  present, and `drift.sh` checks still matches.

## Why this version

The server is the same MLflow as the client in `images/spark`
(mlflow-skinny 3.17.2), the latest 3.17 patch when it was pinned (3.18.0 was
12 days old). `mlflow` requires mlflow-skinny at exactly its own version, so
the two move together. boto3 is the last 1.43 release; it is in the image
because `mlflow` does not require it (only its extras do), and the server
needs it to reach S3. That was one of the demo proposal's open questions.

## Files

| Path | What |
|---|---|
| `render.sh` | Fills the image (named by `images/mlflow/build.sh --print-image`) and `KFP_NAMESPACE` into the template. Byte-identical when re-run. |
| `extra/mlflow.yaml.tmpl` | The PVC, the Deployment and the two Services. |
| `manifests/01-namespace.yaml`, `02-mlflow.yaml` | The exact YAML applied. |
| `install.sh` | The namespace, the Secret (copied, kept if present), then the rest, waited for. Needs `kfp` and the image in the registry. |
| `drift.sh` | `hl diff`'s check of the Secret: present, both keys, equal to KFP's. Never prints a value. |
| `verify.sh` | Read-only: Available, the image, `Recreate`, the PVC, the Secret, both Services, `/health` and `/version` from the host, the SQL store, the Host allow-list both ways, boto3 and S3 from inside the server, and three refusals for pipeline-runner (C7). `--smoke` adds the proposal's checks a, b and d, then deletes and purges what they made. |
| `uninstall.sh` | Removes it, the PVC included: the database is lost; the artifacts stay in S3. |
| `smoke/client.py`, `smoke/pod.yaml.tmpl` | The smoke client, and the pod that runs it in `kubeflow`. |

## The smoke checks

`verify.sh --smoke` is the demo proposal's step 5 check, a to d:

- **a.** From the host (a container on the host network, through
  `http://homelab:<port>`), it logs a run with a parameter, a metric and an
  artifact, and registers a model version from it. It checks the artifact's
  bytes are under `s3://mlpipeline/mlflow/`, **restarts the server** (a
  rollout, so MLflow is down for a few seconds), and reads everything back.
- **b.** The same run logs an input dataset whose source is `s3://...`; it
  reads back from `run.inputs.dataset_inputs` with source type `s3`.
- **c.** boto3 imports in the running server. This one is in plain `verify.sh`, since
  it changes nothing.
- **d.** A pod in `kubeflow` does all of a and b through the Service name,
  with nothing set but the tracking URI.

Everything is named `hl-smoke-*`. At the start and at the end, every
`hl-smoke-*` experiment and model is deleted and `mlflow gc` purges the runs
and their artifacts in S3, so an interrupted smoke is cleaned by the next one.

## What a client needs to know

- **The `Host` header is checked.** MLflow 3 answers 403 to any `Host` not on
  its allow-list, as DNS-rebinding protection, and `--allowed-hosts`
  *replaces* its default list (localhost and private IPs) rather than adding
  to it. The list here is the Service's three names, `homelab` and
  `homelab.local` at any port, and localhost. So the box's LAN address
  (`http://192.168.15.15:8888`) is refused: use the name. `/health` is exempt.
  This was the proposal's open question about the `Host` header.
- **A client outside the cluster sets two variables.** The server advertises
  presigned transfers, because its store is S3. So a 3.17 client downloads
  every artifact, and uploads large ones, straight from S3 through a URL the
  server signs. That URL names seaweedfs's in-cluster address. A pod
  reaches it, and needs no credentials for it (the URL is signed). A client
  on the host cannot, and hangs retrying. MLflow has no server-side switch for
  this, so a host client turns it off on its side:

  ```bash
  export MLFLOW_TRACKING_URI=http://homelab:8888
  export MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD=false
  export MLFLOW_ENABLE_PROXY_MULTIPART_UPLOAD=false
  ```

  Steps need only `MLFLOW_TRACKING_URI`. The browser UI downloads through the
  proxy and needs nothing.

## Who may connect

MLflow has no login here, like KFP's UI on 8080: anyone who can reach
`homelab:8888` on the LAN can read and write runs and models. It holds no
credentials a client could take: the S3 keys stay in the pod, and
`pipeline-runner` may neither read Secrets in `mlflow` nor create or exec into
pods there (`verify.sh` asserts all three). There is no NetworkPolicy: the
NodePort already opens it to the host network, and steps must reach it.
Accounts come with the multi-user platform (P4).

## Resources

About 580 MB of memory at idle with two workers. MLflow 3 also starts a job
runner, eight more Python processes for its GenAI features (scorers,
evaluations, trace archival), which took the idle footprint to 1.95 GB. It is
off (`MLFLOW_SERVER_ENABLE_JOB_EXECUTION=false`); nothing here uses those
features. The 2 GiB limit leaves room for uploads passing through and for
`mlflow gc` run beside the server.

## Not covered

- **Backups.** The database is one file on one node's disk. Losing the node's
  volume loses every run and the registry; the artifacts in S3 survive but
  nothing points at them. P4 replaces this with Postgres.
- **A rebuilt image under the same tag** (a Dockerfile change) is pulled at
  the next pod start (`imagePullPolicy: Always`); `hl up` does not restart
  the pod for it.

## What has gone wrong before

- **The job runner exhausted memory.** With MLflow 3.17's defaults the idle
  server sat at 1.95 GB of a 2 GiB limit, and the first `mlflow gc` run beside
  it was OOM-killed along with the server. That was the job runner above.
- **Host-side downloads hung** on the presigned URLs above, until the client
  turned them off.
- **`mlflow gc` refuses to run without a tracking URI** when the runs'
  artifacts are `mlflow-artifacts:/` URIs. `verify.sh` passes
  `--tracking-uri http://localhost:5000`.
