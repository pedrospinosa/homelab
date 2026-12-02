# homelab

The platform layer of the Dagship homelab as code: a kind cluster running
Kubeflow Pipelines standalone, Kubeflow Trainer, the Spark Operator, Redis and
MLflow, rebuilt from this repository with one command and proven with a
second. The plan, the
contracts every file here follows, and what "done" means for each phase are
in [docs/spec.md](docs/spec.md).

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

  (kind's multi-node clusters fail with "too many open files" below about
  524288 and 512; these are the values dagship's nightly runs on. On the
  homelab box the host repository's `scripts/05-k8s-host.sh` does this.)
- Room: the `test` profile's whole standalone stack uses about 2.2 GB of pods
  and 3.5 GB in its two kind nodes at idle (below, "What it costs at idle"),
  more while it builds images and runs workloads: 16 GB of memory and 4 CPUs
  is comfortable. Less will do with the `ci` profile, which runs Kubeflow
  Pipelines plus one component (Tests, below).
- `git`, `curl`, `jq`, `tar`, `envsubst` (`gettext-base`) and `python3` with
  PyYAML (`python3-yaml`), from the distribution. Each script checks for the
  ones it uses before it starts.
- [`uv`](https://docs.astral.sh/uv/), for `e2e` and `render` only.

`kind`, `kubectl`, `kubeconform` and `shellcheck` are fetched by the scripts,
pinned and checksummed, into `~/.local/bin`.

```bash
git clone https://github.com/dagship-io/homelab.git && cd homelab
./hl -p test up         # registry, kind cluster, images, then every component
./hl -p test verify     # every component's assertions; add --smoke to run workloads
./hl -p test e2e        # dagship's iris example on the cluster, compared with a local run
```

A first `up` pulls a few gigabytes of images, builds three (the dagship
runner, Spark and MLflow), and takes a quarter of an hour or more; later ones
are quick. Every verb is safe to run again after an
interruption.

Your box is not called `homelab`: set `LAN_HOST_NAME` in
`profiles/common.env` to its name, which the standalone MLflow admits as a
Host and an Origin (the cluster's registry already uses the machine's own
hostname).

Rendering the Trainer component also needs a checkout of
[dagship](https://github.com/dagship-io/dagship) with its release tags, at
`~/dev/dagship-io/dagship` or wherever `DAGSHIP_SRC` points. Installing does
not: the rendered output is committed.

## Profiles

Every verb that touches a cluster takes a profile, and none has a default.
A profile is a file in `profiles/`: a cluster's name, its host ports, and
what it installs. The repository installs three ways, and each is tested:

| | `homelab` | `test` | `kfp` | `argo` |
|---|---|---|---|---|
| What it is | the server's cluster: both hosts | its disposable twin | Kubeflow Pipelines alone | Argo Workflows alone |
| Cluster | `homelab` | `homelab-test` | `homelab-kfp` | `homelab-argo` |
| `down` | refused without `--yes-destroy-live` | `--yes` | `--yes` | `--yes` |
| KFP UI (dagship's `--endpoint`) | `http://homelab:8080` | `http://homelab:18080` | `http://homelab:28080` | none |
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
runs `./hl -p homelab recover`; see [docs/kind.md](docs/kind.md#after-a-reboot).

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
```

The Makefile forwards to `./hl` (`make up P=test`); `make` itself is not on
the box.

## Layout

| Path | What |
|---|---|
| `hl` | The entry point. |
| `versions.env` | Every version, tag, digest and checksum, and nowhere else. |
| `profiles/` | One file per cluster: its name and host ports. |
| `cluster/` | The kind config template and the scripts that create and delete a cluster. |
| `components/<name>/` | `render.sh`, `install.sh`, `verify.sh`, `uninstall.sh`, a README, and `manifests/`: the exact YAML applied. `components/ORDER` is the install order. |
| `images/<name>/` | A `Dockerfile`, `build.sh` and `verify.sh` per image built on the box. |
| `lib/` | What every script sources, and `hl diff`'s normaliser. |
| `tests/` | `lint.sh` (T0), `e2e/` (T3), `negative.sh` (T5), `reboot.sh` (T7), `idle-resources.sh` (what the stack costs at idle), fixtures. |
| `docs/` | The spec, and how the cluster and KFP are set up and why. |

## How a change is made

Manifests are rendered from upstream at a pinned version and committed (D2):

1. Change a pin in `versions.env`, or an overlay in a component.
2. `./hl render`, then read the diff: that is the change.
3. `./hl -p test up && ./hl -p test verify --smoke && ./hl -p test e2e`.
4. `./hl -p homelab diff` to see what the live cluster would get, then
   `./hl -p homelab up`.

Secrets are never committed (D5): `install.sh` creates them. The one
exception is KFP's own pair with public default credentials, which upstream
ships in its manifests; see [components/kfp/README.md](components/kfp/README.md).

## What runs

A profile lists what it installs (`COMPONENTS`), in any combination that
holds together: a component says what it needs beside it in
`components/<name>/requires`, and `./hl up` refuses a profile that leaves it
out, before it touches anything.

| Component | Namespace | What a workflow uses it for |
|---|---|---|
| [`kfp`](components/kfp/README.md) | `kubeflow` | Runs the pipelines; seaweedfs is the S3 store everything shares |
| [`trainer`](components/trainer/README.md) | `kubeflow-system` | Distributed PyTorch steps (dagship's Dispatch Step, runtime `dagship-torch`) |
| [`spark-operator`](components/spark-operator/README.md) | `spark-operator` | SparkApplications submitted by steps, on [`images/spark`](images/spark/README.md) |
| [`redis`](components/redis/README.md) | `redis` | Feast's online store |
| [`mlflow`](components/mlflow/README.md) | `mlflow` | Tracking, lineage and the model registry, on [`images/mlflow`](images/mlflow/README.md) |
| [`cert-manager`](components/cert-manager/README.md) | `cert-manager` | Issues KServe's webhook certificate |
| [`kserve`](components/kserve/README.md) | `kserve`; models in `kubeflow` | Serves a model a step registered through MLflow, in Standard mode (plain Deployments) |

Argo Workflows is a second host, beside Kubeflow Pipelines or without it:

| Component | Namespace | What it does there |
|---|---|---|
| [`argo-workflows`](components/argo-workflows/README.md) | `kubeflow` | `argo-server`, the API dagship's Argo adapter calls (client auth, plain HTTP). Beside Kubeflow Pipelines it uses KFP's own workflow controller and store. Without, as on the `argo` profile, it brings the same controller, store and `workflow-runner` under the same names, so every other component works beside either host. |

### What it costs at idle

Measured with [`tests/idle-resources.sh`](tests/idle-resources.sh) on
2026-11-15 with no workload running, on `test` two hours after a clean `up`.
The table is the script's output without its container counts:

| Namespace | CPU (millicores) | Memory (MiB) |
|---|---:|---:|
| `kubeflow` (KFP, MySQL, seaweedfs) | 41 | 930 |
| `kube-system` (Kubernetes itself) | 165 | 660 |
| `mlflow` | 7 | 561 |
| `kubeflow-system` (Trainer, JobSet) | 7 | 40 |
| `spark-operator` | 6 | 35 |
| `local-path-storage` | 0 | 9 |
| `redis` | 26 | 6 |
| **all pods** | **251** | **2,242** |

The two kind nodes, which also hold the kubelet and containerd, used
0.8 GiB and 2.7 GiB: about 3.5 GiB, on a box with 16 CPUs and 62 GiB.
Redis's CPU is its probes, which run `redis-cli` every few seconds; the empty
store itself is idle.

The live cluster, 71 days old, measured 1,333 millicores and 3,554 MiB for
all pods the same day (nodes: 1.1 and 3.8 GiB). Its MySQL and seaweedfs hold
real data, which accounts for most of the extra memory. Nearly all the extra
CPU is one container, KFP 2.16.0's `metadata-writer`, which spends a full core
restarting its pod watch in a loop inside the process; the container stays
up, so `kubectl get pods` shows no restarts, only its log growing by about a
thousand lines a minute. It starts after about three days; see
[components/kfp](components/kfp/README.md#what-has-gone-wrong-before). KFP
2.16.1 fixes it, and both clusters moved to 2.16.1 the same day: live
then measured 261 millicores and 2,763 MiB for all pods, its `kubeflow`
namespace down from 1,010 millicores to 79.

## The line with the demo

This repository is the platform: the cluster, what runs on it, and the
addresses and grants a workflow is given. The ML platform demo, and any other
workflow, lives in its own repository and owns everything that describes the
work: the dagship workflow and its steps, the Run Config, the Feast feature
repository (entities, feature views, `feature_store.yaml`), the MLflow helper
and the lineage check, the data under `s3://mlpipeline/raw/`, and the model
code. Nothing here knows about a particular workflow, and nothing there is
applied to the cluster by hand: a step uses only what this table lists.

| A workflow needs | It gets, from here |
|---|---|
| A cluster to submit to | KFP at `http://homelab:8080` (`dship submit --endpoint`) |
| An image to run in | `localhost:5001/dagship-runner:<DAGSHIP_VERSION>`, or one baked from it |
| S3 | `http://seaweedfs.kubeflow:8333` from pods (a Run Config's `in_cluster_endpoint`), bucket `mlpipeline`. Credentials: the Secret `mlpipeline-minio-artifact` in `kubeflow` (keys `accesskey`, `secretkey`), which is what a Run Config's `credentials_secret` and a Spark job's env name; `axl-object-store` holds the same credentials in the `AWS_*` shape, for a plain S3 client's `envFrom` |
| Spark | SparkApplications in `kubeflow`, created as `pipeline-runner`, run as `spark-driver`, on the image `images/spark/build.sh --print-image` names, with the `sparkConf` in [images/spark](images/spark/README.md) |
| Distributed training | `@step(distributed=...)`, on the `dagship-torch` runtime |
| Feast's online store | `redis.redis.svc.cluster.local:6379`, from pods in `kubeflow` only (a NetworkPolicy; Redis has no password), and not from the host |
| MLflow | `http://mlflow.mlflow.svc.cluster.local:5000` from pods (`MLFLOW_TRACKING_URI` in the Run Config); `http://homelab:8888` from the host, by name (the LAN IP is refused), with the two variables in [components/mlflow](components/mlflow/README.md#what-a-client-needs-to-know) |

A change on either side of the line is made there: a new feature view is a
commit to the demo; a new service the demo needs is a component here first.

## Tests

| Level | What | Command |
|---|---|---|
| T0 | Static: shellcheck, kubeconform, pins in one place, no secrets | `./hl lint` (also in CI on every PR) |
| T1 | Rendered output matches the pins | `./hl render && git diff --exit-code` (also weekly in CI) |
| T2 | A clean clone builds everything | `down --yes`, `up`, `verify --smoke` on `test`, from a fresh clone |
| T3 | dagship runs on it, same result as locally | `./hl -p test e2e` |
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
(`HL_CI_COMPONENT`: Trainer, Spark Operator, Redis, MLflow). The same on any
box:

```bash
HL_CI_HOST=argo HL_CI_COMPONENT=mlflow ./hl -p ci up && HL_CI_HOST=argo HL_CI_COMPONENT=mlflow ./hl -p ci verify --smoke
```
