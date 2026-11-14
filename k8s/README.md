# k8s/

A kind cluster running Kubeflow Pipelines standalone, for developing
[axl-workflows](https://github.com/axl-platform/axl-workflows) against.
Why it looks the way it does: [docs/10-kind.md](../docs/10-kind.md) and
[docs/11-kubeflow-pipelines.md](../docs/11-kubeflow-pipelines.md).

## What is here

| Path | What |
|---|---|
| `kind/cluster.yaml` | The create-time decisions: nodes, host ports, API port, registry config. Commented per line — read it before changing it. |
| `manifests/cluster-scoped/` | KFP's cluster-scoped half (namespace, CRDs), referenced upstream at a pinned tag. |
| `manifests/` | KFP's namespaced half at the same tag, plus this cluster's overlays: host-facing NodePort services, a bigger artifact PVC, a NetworkPolicy fix for kind, the `workflow-runner` ServiceAccount, and the `object-store` alias + secret. |
| `versions.env` | Pins for the binaries `up.sh` installs. |
| `up.sh` / `down.sh` | Create and tear down. Unprivileged. |

## What deliberately is not

- **Standalone Argo Workflows.** KFP bundles the controller; axl targets that.
  A namespaced `argo-server` can be added later without recreating anything
  (its port is already reserved).
- **k3s, KServe, Model Registry, Prometheus.** All additive later. KServe
  only consumes models after a pipeline finishes and never touches compiled
  output, so installing it later costs nothing.
- **Upstream YAML.** Nothing is vendored; the two kustomizations reference
  `github.com/kubeflow/pipelines` at `ref=2.16.0`.

## Versions, and where to change them

| What | Pinned | Where |
|---|---|---|
| kind | v0.29.0 | `versions.env` |
| Kubernetes (node image) | v1.33.1, by digest | `kind/cluster.yaml` |
| kubectl | v1.33.13 | `versions.env` |
| KFP backend / manifests | 2.16.0 | `manifests/kustomization.yaml` and `manifests/cluster-scoped/kustomization.yaml` (change both) |
| registry | 3.1.1 | `versions.env` |
| Docker Engine | whatever Docker's `resolute` stable suite ships | `apt` |

kind and KFP follow axl's nightly (`scripts/ci/kfp-env.sh` in that repo).
The KFP backend and the `kfp` SDK release in lockstep; bump the manifests
tag when axl bumps its SDK pin.

## Create

Once, as root — Docker, the `docker` group, inotify sysctls:

```bash
bash scripts/05-k8s-host.sh     # then log out and back in
```

Everything else, unprivileged and re-runnable:

```bash
k8s/up.sh
```

That installs `kind` and `kubectl` into `~/.local/bin`, starts the registry,
creates the cluster, wires the registry into every node, applies KFP, waits
for it, and prints the endpoints. First run pulls about ten images.

## Tear down

```bash
k8s/down.sh              # cluster only; KFP's database and artifacts go with it
k8s/down.sh --registry   # also the registry and every image pushed to it
```

Recreating is `up.sh` again. Because the registry survives, images do not
need re-pushing — that is what makes changing `cluster.yaml` affordable.

A **reboot** also stops the cluster, without deleting it: kind's nodes are
`restart=on-failure`, so they stay down while the registry comes back. Either
`docker start homelab-control-plane homelab-worker`, which keeps KFP's
database and artifacts, or re-run `up.sh`. See docs/10-kind.md — it matters
here because the Wi-Fi watchdog can reboot this box on its own.

## Endpoints (from the LAN)

| | |
|---|---|
| KFP UI server, and the axl `--endpoint` | `http://homelab:8080` |
| S3 (seaweedfs), bucket `mlpipeline` | `http://homelab:8333` |
| Registry, plain HTTP, no auth | pull by any name; **push** to `localhost:5001` (no config) or configure `insecure-registries` for `homelab:5001` |
| Kubernetes API | `127.0.0.1:6443` on the box; from the laptop, via SSH `LocalForward` — see docs/10-kind.md |

Working from the laptop — kubeconfig over an SSH forward, and which name to
push images under — is in
[docs/10-kind.md](../docs/10-kind.md#using-the-cluster-from-another-machine).
