# images/mlflow-kubeflow

`localhost:5001/mlflow-kubeflow:<MLflow>-boto3-<boto3>-k8s-<integration>`
(today `3.17.2-boto3-1.43.127-k8s-2.1.1`; `build.sh --print-image` prints
it): the image `components/mlflow-multi-user` runs on the platform profiles
(spec P4-7). It is `PYTHON312_BASE_IMAGE` plus:

- **mlflow** and **mlflow-skinny** at `MLFLOW_SKINNY_VERSION`, and **boto3**
  at `BOTO3_VERSION`: the same as `images/mlflow` (the standalone profiles'
  server) and the client in `images/spark`. Its README says why each.
- **mlflow-kubernetes-plugins** at `MLFLOW_K8S_PLUGINS_VERSION`, Kubeflow's
  MLflow integration: a workspace provider (an MLflow workspace is a
  Kubernetes namespace) and an authorization app (`kubernetes-auth`: every
  request is asked of Kubernetes RBAC). It requires MLflow `>=3.17,<3.18`
  and Python `>=3.12`, which is why this image has its own base and is not
  `images/mlflow` with one wheel more: that one stays on the Python
  `dagship-runner` uses, and runs the live standalone profile.

Upstream publishes an image for the integration
(`ghcr.io/kubeflow/mlflow-integration`), built from `python:3.12-slim` with
an unpinned `mlflow[extras,db,gateway,genai]`, as root. This one pins every
wheel and checks it (C2), and runs as uid 1000.

## Files

| Path | What |
|---|---|
| `Dockerfile` | The base and the four wheels. Fetches nothing. |
| `build.sh` | Downloads the wheels from PyPI, each refused unless it matches its SHA-256 in `versions.env` (C2). Builds `linux/amd64` on the box and pushes, unless the registry's tag already carries the same source hash (C9). |
| `verify.sh` | The image is ours and amd64; Python 3.12; the four packages import at their pins, and the integration's workspace provider and auth app are registered; it runs as uid 1000; its server takes `--allowed-hosts`. |
