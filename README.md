# homelab

The Kubeflow ecosystem on one machine, as code: one kind cluster with two
workflow hosts, Kubeflow Pipelines and Argo Workflows, over one set of
components (Kubeflow Trainer, the Spark Operator, MLflow, Redis for Feast,
KServe, Kafka and the Flink operator), rebuilt from this repository with
one command and proven with a second. Any client that speaks Kubeflow Pipelines' or Argo's API can use it:
the KFP SDK, the `argo` CLI, or a tool built on them such as
[dagship](https://pypi.org/project/dagship/), which is what the examples
below use. It is one person's test area: no logins, no multi-tenancy (that
stack is at the git tag `multi-user-final`). The contracts every file here follows
and every decision, with its date and reason, are in
[docs/spec.md](docs/spec.md).

The host layer (kernel, network, Docker on the MacBook) lives in
[t2-mac-ubuntu-server](https://github.com/pedrospinosa/t2-mac-ubuntu-server).
The line between the two: the host repository installs Docker; everything
after that is here, and nothing here needs root.

## From a clean clone to a verified cluster

On an amd64 Linux host with:

- Docker, this user in the `docker` group, and the inotify limits raised:
  the one step that needs root. On any box:

  ```bash
  sudo usermod -aG docker "$USER"     # then log in again
  printf 'fs.inotify.max_user_watches = 1048576\nfs.inotify.max_user_instances = 8192\n' \
    | sudo tee /etc/sysctl.d/99-kind-inotify.conf && sudo sysctl --system
  ```

  (kind fails with "too many open files" below about 524288 and 512. On the
  homelab box the host repository's `scripts/05-k8s-host.sh` does this.)
- `git`, `curl`, `jq`, `tar`, `envsubst` (`gettext-base`) and `python3` with
  PyYAML (`python3-yaml`), from the distribution.
- [`uv`](https://docs.astral.sh/uv/), for `e2e` and `render` only.
- Room: about 20 GB of disk and 6 GB of memory for the smallest cluster (the
  `ci` profile); 16 GB of memory and 4 CPUs is comfortable for the whole of
  `homelab`.

`kind`, `kubectl`, `kubeconform` and `shellcheck` are fetched by the scripts,
pinned and checksummed, into `~/.local/bin`. Nothing else is needed: every
password and key is made by the install, on the cluster, and none is kept
outside it.

Those four names in `~/.local/bin` are the scripts' own: `up` replaces a
`kind` or `kubectl` there whose checksum is not the pin, and every other verb
refuses to run with one. The scripts call the two by that path, so a `kubectl`
earlier on PATH is never the one they run. With `~/.local/bin` on your PATH,
`kubectl` and `kind` are also yours to type; `hl` passes the profile's context,
where a bare `kubectl` follows the current one, which no script sets:

```bash
./hl -p homelab kubectl get pods -A       # --context kind-homelab, whatever the current context
./hl kind get clusters
kubectl config use-context kind-homelab   # once, by you
kubectl get pods -A                       # the same binary, on the current context
```

Clone anywhere, with one exception: a box that runs `homelab-kind.service`
(the homelab box; After a reboot, below) starts the cluster from the checkout
named in `/etc/default/homelab-kind`, which there is
`~/dev/dagship-io/homelab`. Clone to that path on such a box.

```bash
git clone https://github.com/pedrospinosa/homelab.git && cd homelab
./hl -p homelab doctor          # is this host ready? says what is missing, changes nothing
./hl -p homelab up              # registry, kind cluster, images, then every component
./hl -p homelab verify --smoke  # every component's assertions, and real workloads
./hl -p homelab e2e             # dagship's iris example on the cluster, compared with a local run
```

A first `up` pulls several gigabytes of images over the network, builds three
(Spark, MLflow and Flink), and takes half an hour or more on a
slow link; later ones are quick. Every verb is safe to run again after an
interruption: if `up` stops halfway, run it again.

Measured on 2026-12-03 on the homelab box (16 CPUs, 62 GiB, Wi-Fi), from
nothing: no cluster, no registry, no image or build cache, no tool, and this
README as the only guide. Each verb passed on its first run:

| Verb | Time |
|---|---|
| `doctor` | under a second |
| `up` | 23 min |
| `verify --smoke` | 7 min |
| `e2e` | 4 min |

It took 26 GB of disk: 17 GB in the two nodes' volumes, 6.5 GB of images and
6 GB of build cache in the host's Docker.

`homelab` is the long-lived profile, and `./hl -p homelab down` refuses
without `--yes-destroy-live`. To try things, use a disposable profile instead:
`test` is the same cluster on other ports, and `kfp` and `argo` are one host
each (below).

Your box is not called `homelab`: set `LAN_HOST_NAME` in
`profiles/common.env` to its name, which MLflow admits as a Host and an
Origin (the cluster's registry already uses the machine's own hostname).

### Using it from a client

What a client needs to reach each host. The commands are dagship's, the
client this repository's `e2e` uses; the KFP SDK's `kfp.Client(host=...)` and
`argo submit --argo-server` take the same endpoints.

| | Kubeflow Pipelines | Argo Workflows |
|---|---|---|
| `dship submit --target` | `kfp` | `argo` |
| `--endpoint` | `http://homelab:8080` | `http://homelab:2746` (`argo-server`, plain HTTP) |
| Token | none | `./hl -p homelab kubectl -n kubeflow create token workflow-submitter --duration=8h`, kept by `dship ctl context set ... --token-file` |
| Namespace | `kubeflow` | `kubeflow` |
| A step runs as | `pipeline-runner` | `workflow-runner` |
| A step's image | the workflow's own, pushed to `localhost:5001` (below) | the same |

Both hosts share one store, so a Run Config is the same for either:

```yaml
config_version: "1.0"
artifact_store:
  type: minio                              # `s3` from the dagship release after 0.3.2
  bucket: mlpipeline
  prefix: my-project
  endpoint: http://homelab:8333            # from this machine
  in_cluster_endpoint: http://seaweedfs.kubeflow:8333
  credentials_secret: mlpipeline-minio-artifact
```

The homelab builds no dagship image: a workflow brings its own, with dagship
in its lock like any other dependency, on any public Python that has `uv`.
`WORKFLOW_BASE_IMAGE` in `versions.env` is the one `e2e` uses:

```bash
# pyproject.toml: dependencies = ["dagship[s3]==0.3.2", ...], with its uv.lock
dship build-image flow.py:Flow --tag localhost:5001/my-flow:1 --push \
  --from ghcr.io/astral-sh/uv:0.12.17-python3.11-trixie-slim
dship compile flow.py:Flow --target kfp --config run-config.yaml \
  --image-mode baked --image-tag localhost:5001/my-flow:1 --out flow.yaml
```

MLflow is `http://homelab:8888` from the host and
`http://mlflow.mlflow.svc.cluster.local:5000` from a step; Feast's online
store is `redis.redis.svc.cluster.local:6379`; Kafka is
`homelab-kafka-bootstrap.kafka.svc.cluster.local:9092` from a step, and a
Flink job is a `FlinkDeployment` in `kubeflow` on an image built from
[`images/flink`](images/flink/README.md).

## Profiles

Every verb that touches a cluster takes a profile, and none has a default.
A profile is a file in `profiles/`: a cluster's name, its host ports, and
what it installs. The repository installs three ways, and each is tested:

| | `homelab` | `test` | `kfp` | `argo` |
|---|---|---|---|---|
| What it is | the server's cluster: both hosts | its disposable twin | Kubeflow Pipelines alone | Argo Workflows alone |
| Cluster | `homelab` | `homelab-test` | `homelab-kfp` | `homelab-argo` |
| `down` | refused without `--yes-destroy-live` | `--yes` | `--yes` | `--yes` |
| KFP UI server (a client's endpoint) | `http://homelab:8080` | `http://homelab:18080` | `http://homelab:28080` | none |
| argo-server | `http://homelab:2746` | `http://homelab:12746` | none | `http://homelab:52746` |
| S3 (seaweedfs, bucket `mlpipeline`) | `:8333` | `:18333` | `:28333` | `:58333` |
| MLflow (UI and API) | `http://homelab:8888` | `http://homelab:18888` | `http://homelab:28888` | `http://homelab:58888` |
| Kubernetes API | `127.0.0.1:6443` | `127.0.0.1:16443` | `127.0.0.1:26443` | `127.0.0.1:56443` |

All of them run the same kind and Kubernetes (`KIND_VERSION`,
`KIND_NODE_IMAGE` in `versions.env`: what Kubeflow Pipelines 2.18 and Argo
Workflows 4.1 are tested on), a control plane and one worker, and share the
registry at `localhost:5001`. A fifth profile, `ci`, is what a hosted runner
can hold: one host or both, plus at most one component (Tests, below).

To install something else, copy a profile and change `COMPONENTS`: Kubeflow
Pipelines and nothing more is `COMPONENTS="kfp"`. A component says what it
needs beside it, and `./hl up` refuses a profile that leaves that out.

After a reboot, `homelab-kind.service` (installed from the host repository)
runs `./hl -p homelab recover` from the checkout `/etc/default/homelab-kind`
names (`HOMELAB_CHECKOUT`; changing it needs root); see
[docs/kind.md](docs/kind.md#after-a-reboot).

Everything destructive happens on the disposable profiles. The server's
cluster is never torn down to prove anything.

No script changes kubectl's current context. kind writes a new cluster's
credentials to a temporary file, and only that cluster's entries are merged
into your kubeconfig.

## Verbs

```
./hl -p <profile> up [--force-conflicts]    build or update everything
./hl -p <profile> verify [--smoke[=heavy]]  assertions; exit 1 on any FAIL
./hl -p <profile> e2e                       T3, end to end
./hl -p <profile> diff                      what up would change: exit 0 none, 1 drift
./hl -p <profile> status                    nodes, unready deployments, endpoints
./hl -p <profile> recover                   bring a stopped cluster back (a reboot)
./hl -p <profile> down --yes                delete the cluster (registry kept)
./hl render                                 regenerate every rendered file
./hl lint                                   T0, the static checks
./hl registry-gc [--apply] [--keep REPO]    unused registry tags; --apply deletes them
./hl prune [--apply] [--older-than DAYS]    what clusters left in Docker and the registry; --apply removes it
./hl [-p <profile>] doctor                  is this host, and that profile, ready for up?
./hl -p <profile> kubectl ARGS...           the pinned kubectl, on that profile's cluster
./hl kind ARGS...                           the pinned kind
```

The Makefile forwards to `./hl` (`make up P=test`); `make` itself is not on
the box.

## Layout

| Path | What |
|---|---|
| `hl` | The entry point. |
| `versions.env` | Every version, tag, digest and checksum, and nowhere else. |
| `profiles/` | One file per cluster: its name, its host ports, and what it installs (`COMPONENTS`). |
| `cluster/` | The kind config template; the scripts that create, recover and delete a cluster; `prune.sh`, `registry-gc.sh` and `doctor.sh`. |
| `components/<name>/` | `render.sh`, `install.sh`, `verify.sh`, `uninstall.sh`, a README, and `manifests/`: the exact YAML applied. `components/ORDER` is the install order. |
| `images/<name>/` | A `Dockerfile`, `build.sh` and `verify.sh` per image built on the box. |
| `lib/` | What every script sources, and `hl diff`'s normaliser. |
| `tests/` | `lint.sh` (T0), `e2e/` (T3), `negative.sh` (T5), `reboot.sh` (T7), `idle-resources.sh` (what the stack costs at idle), fixtures. |
| `docs/` | The spec, and how the cluster and KFP are set up and why. |

## How a change is made

Manifests are rendered from upstream at a pinned version and committed (D2):

1. Change a pin in `versions.env`, or an overlay in a component.
2. `./hl render`, then read the diff: that is the change.
3. `./hl -p test up && ./hl -p test verify --smoke && ./hl -p test e2e`, and
   the same on `kfp` and `argo` if the change touches a host.
4. `./hl -p homelab diff` to see what the server's cluster would get, then
   `./hl -p homelab up`. A change to `cluster/kind.yaml.tmpl` reaches a cluster
   only when it is made again.

Secrets are never committed (D5): `install.sh` creates them. The one
exception is KFP's own pair with public default credentials, which upstream
ships in its manifests; see [components/kfp/README.md](components/kfp/README.md).

What clusters leave behind on the host is `./hl prune`'s to list and, with
`--apply`, remove; the optional component [`gc`](components/gc/README.md)
schedules it. Inside a cluster, the kubelet removes images nothing has used
for a week by itself.

## What runs

A profile lists what it installs (`COMPONENTS`), in any combination that
holds together: a component says what it needs beside it in
`components/<name>/requires`, and `./hl up` refuses a profile that leaves it
out, before it touches anything.

| Component | Namespace | What a workflow uses it for |
|---|---|---|
| [`kfp`](components/kfp/README.md) | `kubeflow` | Runs the pipelines; seaweedfs is the S3 store everything shares |
| [`trainer`](components/trainer/README.md) | `kubeflow-system` | Distributed training: TrainJobs that a pipeline step runs, on the stock runtimes |
| [`spark-operator`](components/spark-operator/README.md) | `spark-operator` | SparkApplications submitted by steps, on [`images/spark`](images/spark/README.md) |
| [`redis`](components/redis/README.md) | `redis` | Feast's online store |
| [`mlflow`](components/mlflow/README.md) | `mlflow` | Tracking, lineage and the model registry, on [`images/mlflow`](images/mlflow/README.md) |
| [`cert-manager`](components/cert-manager/README.md) | `cert-manager` | Issues KServe's and the Flink operator's webhook certificates |
| [`kserve`](components/kserve/README.md) | `kserve`; models in `kubeflow` | Serves a model a step registered through MLflow, in Standard mode (plain Deployments) |
| [`kafka`](components/kafka/README.md) | `kafka` | One Kafka broker (Strimzi, KRaft) a step publishes events to and a Flink job reads |
| [`flink-operator`](components/flink-operator/README.md) | `flink-operator`; jobs in `kubeflow` | FlinkDeployments created by steps, in application mode, on [`images/flink`](images/flink/README.md) (PyFlink and the Kafka connector) |
| [`gc`](components/gc/README.md) | (the host) | Optional: a timer that runs `./hl prune --apply` |

Argo Workflows is a second host, beside Kubeflow Pipelines or without it:

| Component | Namespace | What it does there |
|---|---|---|
| [`argo-workflows`](components/argo-workflows/README.md) | `kubeflow` | `argo-server`, the API a client submits through, such as the `argo` CLI or dagship's Argo adapter (client auth, plain HTTP). Beside Kubeflow Pipelines it uses KFP's own workflow controller and store. Without, as on the `argo` profile, it brings the same controller, store and `workflow-runner` under the same names, so every other component works beside either host. |

### What it costs at idle

Measured with [`tests/idle-resources.sh`](tests/idle-resources.sh) on
2026-11-15 with no workload running, on the standalone Kubeflow Pipelines
stack of then (Pipelines 2.16, Trainer, Spark Operator, Redis, MLflow), two
hours after a clean `up`: 0.25 CPU and 2.2 GiB of pods, and 3.5 GiB in the two
kind nodes, on a box with 16 CPUs and 62 GiB. Kubeflow Pipelines with MySQL
and seaweedfs was 930 MiB of it and MLflow 561 MiB. Not measured again since
Pipelines 2.18, Kubernetes 1.36 and `argo-server`.

## The line with a workflow

This repository is the platform: the cluster, what runs on it, and the
addresses and grants a workflow is given. A workflow, such as the ML platform
demo, lives in its own repository and owns everything that describes the
work: its pipeline and steps, its run configuration, the Feast feature
repository (entities, feature views, `feature_store.yaml`), the MLflow helper
and the lineage check, the data under `s3://mlpipeline/raw/`, and the model
code. Nothing here knows about a particular workflow, and nothing there is
applied to the cluster by hand: a step uses only what this table lists.

| A workflow needs | It gets, from here |
|---|---|
| A cluster to submit to | KFP at `http://homelab:8080`, or `argo-server` at `http://homelab:2746` |
| An image to run in | Its own, pushed to the registry at `localhost:5001`; with dagship, `dship build-image --from` a public Python with `uv` (`WORKFLOW_BASE_IMAGE`) |
| S3 | `http://seaweedfs.kubeflow:8333` from pods (a Run Config's `in_cluster_endpoint`), bucket `mlpipeline`. Credentials: the Secret `mlpipeline-minio-artifact` in `kubeflow` (keys `accesskey`, `secretkey`), which is what a Run Config's `credentials_secret` and a Spark job's env name |
| Spark | SparkApplications in `kubeflow`, created as `pipeline-runner`, run as `spark-driver`, on the image `images/spark/build.sh --print-image` names, with the `sparkConf` in [images/spark](images/spark/README.md) |
| Distributed training | TrainJobs on Kubeflow Trainer's stock runtimes, or on one the workflow's tool installs (dagship installs `dagship-torch`); the grants to run a TrainJob are the `trainer` component's |
| Feast's online store | `redis.redis.svc.cluster.local:6379`, from pods in `kubeflow` only (a NetworkPolicy; Redis has no password), and not from the host |
| Kafka | `homelab-kafka-bootstrap.kafka.svc.cluster.local:9092` (plain, no authentication), from pods in `kubeflow` only (a NetworkPolicy), and not from the host. Topics are the workflow's: its client creates them, or producing to one creates it |
| Flink | FlinkDeployments in `kubeflow`, created as `pipeline-runner`, run as `flink`, on an image `FROM` the one `images/flink/build.sh --print-image` names, with the `FlinkDeployment` in [images/flink](images/flink/README.md) |
| MLflow | `http://mlflow.mlflow.svc.cluster.local:5000` from pods (`MLFLOW_TRACKING_URI` in the Run Config); `http://homelab:8888` from the host, by name (the LAN IP is refused), with the two variables in [components/mlflow](components/mlflow/README.md#what-a-client-needs-to-know) |

A change on either side of the line is made there: a new feature view is a
commit to the workflow's repository; a new service a workflow needs is a
component here first.

## Tests

| Level | What | Command |
|---|---|---|
| T0 | Static: shellcheck, kubeconform, pins in one place, no secrets | `./hl lint` (also in CI on every PR) |
| T1 | Rendered output matches the pins | `./hl render && git diff --exit-code` (also weekly in CI) |
| T2 | A clean clone builds everything | `down --yes`, `up`, `verify --smoke` on `test`, from a fresh clone |
| T3 | A real workflow (dagship's iris example) runs on it, same result as locally | `./hl -p test e2e` |
| T4 | A second `up` changes nothing | `./hl -p test up && ./hl -p test diff` |
| T5 | `verify` fails when things are broken | `HL_PROFILE=test tests/negative.sh` |
| T6 | The live cluster matches git | `./hl -p homelab diff`, then `up`, `verify`, `e2e` |
| T7 | The cluster comes back after a reboot | `HL_PROFILE=test tests/reboot.sh`; then a real reboot of the box |

**The stranger's clean clone (P7-3)** is `.github/workflows/stack.yml`:
`up`, `verify --smoke` and `e2e` with the `ci` profile on a GitHub-hosted
runner, weekly, on demand, and on a pull request that changes `cluster/`,
`lib/`, `profiles/` or `hl`; a failed weekly run opens an issue. A hosted
runner cannot hold a whole cluster, so each job is one host or both
(`HL_CI_HOST`: `kfp`, `argo` or `both`) plus at most one component
(`HL_CI_COMPONENT`: Trainer, Spark Operator, Redis, MLflow, KServe, Kafka,
Flink). The same on any box:

```bash
HL_CI_HOST=argo HL_CI_COMPONENT=mlflow ./hl -p ci up && HL_CI_HOST=argo HL_CI_COMPONENT=mlflow ./hl -p ci verify --smoke
```
