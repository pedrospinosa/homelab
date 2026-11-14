# homelab

The platform layer of the Dagship homelab as code: a kind cluster running
Kubeflow Pipelines standalone and Kubeflow Trainer, rebuilt from this
repository with one command and proven with a second. The plan, the
contracts every file here follows, and what "done" means for each phase are
in [docs/spec.md](docs/spec.md).

The host layer (kernel, network, Docker on the MacBook) lives in
[t2-mac-ubuntu-server](https://github.com/pedrospinosa/t2-mac-ubuntu-server).
The line between the two: the host repository installs Docker; everything
after that is here, and nothing here needs root.

## From a clean clone to a verified cluster

On an amd64 Linux host with:

- Docker, this user in the `docker` group, and the inotify limits raised. On
  the homelab box that is
  [`scripts/05-k8s-host.sh`](https://github.com/pedrospinosa/t2-mac-ubuntu-server/blob/master/scripts/05-k8s-host.sh),
  the one step that needs root.
- `git`, `curl`, `jq`, `tar`, `envsubst` (`gettext-base`) and `python3` with
  PyYAML (`python3-yaml`), from the distribution. Each script checks for the
  ones it uses before it starts.
- [`uv`](https://docs.astral.sh/uv/), for `e2e` and `render` only.

`kind`, `kubectl`, `kubeconform` and `shellcheck` are fetched by the scripts,
pinned and checksummed, into `~/.local/bin`.

```bash
git clone https://github.com/dagship-io/homelab.git && cd homelab
./hl -p test up         # registry, kind cluster, runner image, KFP, Trainer
./hl -p test verify     # every component's assertions; add --smoke to run workloads
./hl -p test e2e        # dagship's iris example on the cluster, compared with a local run
```

A first `up` pulls about ten images and takes several minutes;
later ones are quick. Every verb is safe to run again after an
interruption.

Rendering the Trainer component also needs a checkout of
[dagship](https://github.com/dagship-io/dagship) with its release tags, at
`~/dev/dagship-io/dagship` or wherever `DAGSHIP_SRC` points. Installing does
not: the rendered output is committed.

## Profiles

Every verb that touches a cluster takes a profile, and none has a default.

| | `homelab` | `test` |
|---|---|---|
| Cluster | `homelab`, the live one | `homelab-test`, disposable |
| `down` | refused without `--yes-destroy-live` | `--yes` |
| KFP UI (dagship's `--endpoint`) | `http://homelab:8080` | `http://homelab:18080` |
| S3 (seaweedfs, bucket `mlpipeline`) | `:8333` | `:18333` |
| Kubernetes API | `127.0.0.1:6443` | `127.0.0.1:16443` |
| Ports 80 and 443 | bound, nothing behind them | not bound |
| Registry | `localhost:5001`, shared | the same |

After a reboot, `homelab-kind.service` (installed from the host repository)
runs `./hl -p homelab recover`; see [docs/kind.md](docs/kind.md#after-a-reboot).

Everything destructive happens on `test`. The live cluster is never torn down
to prove anything: it is adopted in place and diffed against git.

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
./hl registry-gc [--apply]                  unused registry tags; --apply deletes them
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
| `tests/` | `lint.sh` (T0), `e2e/` (T3), `negative.sh` (T5), fixtures. |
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

## The line with the demo

This repository is the platform: the cluster and what runs on it. Workflows,
helpers and anything a user writes against it, like the ML platform demo's
pipeline, live in their own repositories and point at a profile's endpoints.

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
