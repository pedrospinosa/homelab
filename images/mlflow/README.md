# images/mlflow

`localhost:5001/mlflow:<MLflow>-boto3-<boto3>` (today
`3.17.2-boto3-1.43.127`; `build.sh --print-image` prints it): the image
`components/mlflow` runs (spec P3-4). It is `PYTHON_BASE_IMAGE` (the Python
`dagship-runner` is built on) plus:

- **mlflow** and **mlflow-skinny** at `MLFLOW_SKINNY_VERSION`, the same
  MLflow as the client in `images/spark`. `mlflow` requires mlflow-skinny at
  exactly its own version.
- **boto3** at `BOTO3_VERSION`. `mlflow` does not require it (only its
  `extras`, `gateway` and `genai` extras do), and the server needs it to
  proxy artifacts to S3. The demo proposal had this as an open question
  ("the official image may lack boto3"); it is settled by installing it here.

It runs as uid 1000, not root, and its default command is `mlflow --version`;
the Deployment gives the server's command.

## Files

| Path | What |
|---|---|
| `Dockerfile` | The base and the three wheels. Fetches nothing. |
| `build.sh` | Downloads the wheels from PyPI, each refused unless it matches its SHA-256 in `versions.env` (C2), into the cache under `~/.cache/homelab`. Builds `linux/amd64` on the box and pushes, unless the registry's tag already carries the same source hash (C9). `--print-image` and `--print-hash` need nothing installed. |
| `verify.sh` | The image is ours and amd64; the three packages import at their pins; it runs as uid 1000; its server takes `--allowed-hosts`. |

## The tag

Every part is a version from `versions.env`, so a new MLflow or boto3 is a new
tag, and a new Deployment template that replaces the pod. A Dockerfile change
alone rebuilds under the same tag, which the Deployment pulls at the next pod
start (`imagePullPolicy: Always`).

## Python dependencies are not hashed

The three wheels are checked against `versions.env`; what pip resolves for
them is not, as in `dagship-runner` and `spark`. MLflow publishes no lock to
pin them with. Section 12 of the spec records this exception to C2.
