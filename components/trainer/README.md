# Kubeflow Trainer v2 on kind-homelab

The test bed for dagship Phase C2 (Dispatch Step, with Kubeflow Trainer as the first
Delegate Provider). Installed 2026-10-31.

| Component | Version | Where |
|---|---|---|
| Kubeflow Trainer | `v2.3.0` | `kubeflow-system`, deploy `kubeflow-trainer-controller-manager` |
| JobSet | `v0.12.0` (the version Trainer v2.3.0 pins, not the newest) | `kubeflow-system`, deploy `jobset-controller-manager` |
| Cluster | Kubernetes `v1.33.1` | v2.3.0's e2e matrix runs 1.32.3, 1.33.1, 1.34.0 and 1.35.0; the docs ask for >= 1.31 |

Runtimes (`ClusterTrainingRuntime`): `torch-distributed`, `jax-distributed`, `xgboost-distributed`,
`mlx-distributed`, `deepspeed-distributed`, `torchtune-llama3.2-1b`, `torchtune-llama3.2-3b`,
`torchtune-qwen2.5-1.5b`. Only `torch-distributed` has been run here.

TrainJobs run in namespace `kubeflow`, beside KFP, so they get the store Secret and the
`pipeline-runner` ServiceAccount.

## Files

| Path | What |
|---|---|
| `install.sh` | Applies everything in order; idempotent |
| `verify.sh` | Checks the controllers and the `pipeline-runner` grants, both ways |
| `uninstall.sh` | Removes it all; asks first |
| `manifests/` | The exact YAML applied, rendered from the `v2.3.0` tag |
| `render.sh`, `split-manager.py` | Regenerate `manifests/`; only needed for a version change |
| `rbac.yaml` | `pipeline-runner` grants for the Dispatch Step |
| `smoke/` | The smoke tests and failure probes |

Upstream's `overlays/manager` bundles JobSet with Trainer. `render.sh` splits the output so that
JobSet goes first, and vendoring means a Wi-Fi drop can't break an install half way.

## Install order

```bash
./install.sh
```

1. `manifests/01-jobset.yaml`, then wait for the rollout
2. `manifests/02-trainer.yaml`, then wait for the rollout
3. `manifests/03-runtimes.yaml`
4. `rbac.yaml`

`--server-side` is required because the CRDs are too large for client-side apply.

## Verify

```bash
./verify.sh
```

Smoke tests, all in namespace `kubeflow`:

```bash
# (a) 2-node torch job on the stock runtime image (see "Slow first pull")
kubectl create -f smoke/a-torch-2node.yaml
kubectl -n kubeflow wait trainjob/dagship-smoke-a --for=condition=Complete --timeout=600s
kubectl -n kubeflow logs -l jobset.sigs.k8s.io/jobset-name=dagship-smoke-a --prefix --tail=-1

# (b) a TrainJob pod writes, reads and deletes an object in the store
kubectl create -f smoke/b-store.yaml
kubectl -n kubeflow wait trainjob/dagship-smoke-b --for=condition=Complete --timeout=180s
kubectl -n kubeflow logs -l jobset.sigs.k8s.io/jobset-name=dagship-smoke-b --tail=-1

# (c) the whole dispatch lifecycle, run as pipeline-runner; its last line is DISPATCH-LIFECYCLE-OK
kubectl create -f smoke/c-as-pipeline-runner.yaml
kubectl -n kubeflow wait pod/dagship-smoke-c-dispatcher --for=jsonpath='{.status.phase}'=Succeeded --timeout=300s
kubectl -n kubeflow logs dagship-smoke-c-dispatcher

# Clean up
kubectl -n kubeflow delete trainjob dagship-smoke-a dagship-smoke-b --ignore-not-found
kubectl -n kubeflow delete pod dagship-smoke-c-dispatcher --ignore-not-found
```

`smoke/failure-probes.yaml` and `smoke/fail-fast-probe.yaml` fail on purpose. They show how
failure is reported rather than passing or failing themselves. Delete them by name when done:
the `dagship-probe-*` TrainJobs and the `dagship-probe-fail-fast` TrainingRuntime.

## Uninstall

```bash
./uninstall.sh
```

This deletes every TrainJob and JobSet on the cluster, along with the CRDs and `kubeflow-system`.
It leaves KFP alone. The torch image stays cached on `homelab-worker`.

## Cluster notes

### Slow first pull

The default `torch-distributed` image, `pytorch/pytorch:2.13.0-cuda13.0-cudnn9-runtime`, is 3 GB
compressed. All pods land on `homelab-worker` because the control plane is tainted, so a
`numNodes: 2` job is two pods on one host. It was pre-pulled there:

```bash
docker exec homelab-worker crictl pull pytorch/pytorch:2.13.0-cuda13.0-cudnn9-runtime
```

The kubelet pulls one image at a time, so any slow pull holds up every other pod that needs a
pull. A missing tag took 10 minutes to show `ErrImagePull` here because it was queued behind one.
A pod whose image is already on the node is not affected.

### What is cluster-wide

- JobSet's pod webhooks use `failurePolicy: Fail`, but only match pods labelled
  `jobset.sigs.k8s.io/jobset-name`. KFP pods never reach them.
- Trainer and JobSet's other webhooks match only their own CRDs.
- KFP's `cache-webhook-kubeflow` matches only `pipelines.kubeflow.org/cache_enabled=true`, so it
  skips TrainJob pods.
- `kubeflow` enforces Pod Security `baseline` and warns on `restricted`. The torch runtime meets
  `baseline`; the warnings are harmless.
- The `seaweedfs` NetworkPolicy allows `:8333` from any pod.

## Results, 2026-10-31

| Test | Result |
|---|---|
| `verify.sh` | 22/22, including the 7 grants that must be refused |
| (a) 2-node torch, stock image | Complete in 10s; ranks 0 and 1 of 2 rendezvoused over gloo, `all_reduce` correct |
| (b) store from a TrainJob pod | Wrote, read and deleted an object using the runner image; prefix empty afterwards |
| (c) lifecycle as `pipeline-runner` | Created, waited, read JobSet, pods and logs, deleted; 0 pods left |
| KFP afterwards | Same deployment generations and images, same 14 running pods and restart counts, health OK |

## What C2 should know

These were observed on this install, except where marked as not tested.

### Reading status

- Poll `status.conditions`. Nothing appears until the job ends, so an empty list means pending
  *or* running.
- `jobsStatus` lags: a job already `Failed` on its deadline still showed one active, ready pod.
- The TrainJob gets no events of its own; they are on the Job and pods.

| Outcome | Condition | Reason | Time to report | Pods afterwards |
|---|---|---|---|---|
| Success | `Complete` | `AllJobsCompleted` | Immediate | Kept until the TrainJob is deleted |
| Crash, default runtime | `Failed` | `FailedJobs` | 390s | **All deleted**; Job and JobSet kept |
| Crash, fail-fast runtime | `Failed` | `FailedJobs` | 37s | Crashed pod kept, exit code and logs readable |
| Deadline | `Failed` | `DeadlineExceeded` | At the deadline | **All deleted**, JobSet too |
| Unpullable image, no deadline | None | None | **Never**: still none after 60 minutes | `ImagePullBackOff` |
| Unpullable image, with deadline | `Failed` | `DeadlineExceeded` | At the deadline | All deleted, and the message doesn't mention the image |
| Unknown runtime | Refused by the admission webhook | | At create | None |

### Default retries are slow and lose logs

- `torch-distributed` sets neither field, so a job gets `backoffLimit: 6` and
  `restartPolicy: OnFailure`. A crashing rank restarts in place with growing backoff while the
  other ranks keep running, which is the 390s.
- When the limit is hit, the Job controller deletes the pods, which is how Kubernetes treats
  `OnFailure`.
- `TrainJob.runtimePatches` exposes neither field, so the fix has to be a runtime.
  `smoke/fail-fast-probe.yaml` has one with `backoffLimit: 0` and `restartPolicy: Never`. Of its
  37s, about 30s was the surviving rank's SIGTERM grace period, because the test's Python process
  ignored SIGTERM. That runtime is not installed.

### Logs

- Pods carry `jobset.sigs.k8s.io/jobset-name=<trainjob>`, and
  `batch.kubernetes.io/job-completion-index=<rank>`.
- `kubectl logs -l` stops at 10 lines per pod unless given `--tail=-1`.
- Stream logs while the job runs. On the default runtime a crash or a deadline leaves no pod to
  read, and a deadline removes pods on any runtime tested here.
- To name a stuck image in the error, read the pods' `waiting` state while polling. The
  `DeadlineExceeded` message won't say why.

### Dispatch Step

- Always set `activeDeadlineSeconds`; it is the only thing that ends a stuck pull.
- The Dispatch Step must delete the TrainJob itself. Finished jobs stayed until deleted, and the
  spec has no TTL field.
- A TrainJob has no owner reference, so nothing ties it to the KFP pod that made it. A cancelled
  run probably leaves it running (not tested).
- Admission depends on the Trainer controller, with `failurePolicy: Fail`, so creates should fail
  while it is down (not tested). Treat that as an infra error.
- `numNodes: 2` puts both pods on `homelab-worker`, so this cluster can't exercise cross-host
  networking.

### Images

- The runtime image can be replaced per job with `trainer.image`. The dagship runner worked this way
  in (b) and (c).
- The runner image has boto3 but not `torch` or the `kubernetes` client. Each rank does receive
  `PET_NNODES`, `PET_NODE_RANK`, `PET_NPROC_PER_NODE`, `PET_MASTER_ADDR` and `PET_MASTER_PORT`,
  but real distributed training needs an image with torch.
- `PET_MASTER_ADDR` is `<trainjob>-node-0-0.<trainjob>`, and the pods' hostnames are stable.
- Trainer's own docs mark the project as alpha, and the API is `v1alpha1`, so it may change.
