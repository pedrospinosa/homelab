# components/trainer

Kubeflow Trainer v2 and JobSet, in `kubeflow-system`, plus dagship's
dispatcher RBAC and `dagship-torch` runtime: the test bed for dagship's
Dispatch Step, with Trainer as the first Step Provider. First installed
by hand on 2026-10-31; a component since spec P1.

| | Version (`versions.env`) | Why that version |
|---|---|---|
| Kubeflow Trainer | `TRAINER_VERSION`, v2.3.0 when written | The release dagship's C2 work was built against. Its e2e matrix runs Kubernetes 1.32 to 1.35. |
| JobSet | `JOBSET_VERSION`, v0.12.0 | Not chosen here: Trainer's overlay pins it. `render.sh` refuses if they disagree. |
| dagship's files | tag `v$DAGSHIP_VERSION` | dagship is their source of truth (spec section 4). |

Runtimes (`ClusterTrainingRuntime`): the eight stock ones (`torch-distributed`,
`jax-distributed`, `xgboost-distributed`, `mlx-distributed`,
`deepspeed-distributed`, three `torchtune-*`) and `dagship-torch`. Only
`torch-distributed` and `dagship-torch` have been run here.

Where TrainJobs run, and who dispatches them, follow the profile:

| Profile | Namespace | Dispatch Step's ServiceAccount | Its RBAC | Store |
|---|---|---|---|---|
| with `kfp` (`homelab`, `test`, `ci`) | `kubeflow`, beside KFP | `pipeline-runner` | `manifests/05-dagship-rbac.kfp.yaml` | `seaweedfs.kubeflow:8333`, bucket `mlpipeline` |
| `argo` (no KFP) | `dagship` (`ARGO_RUNS_NAMESPACE`) | `workflow-runner` | `components/argo-workflows/extra/runs.yaml.tmpl`, the same rules | `seaweedfs.argo.svc.cluster.local:8333`, bucket `dagship` |

Either way a TrainJob's pods run as the namespace's `default` ServiceAccount
and read the store with its `mlpipeline-minio-artifact` Secret. A file named
`*.kfp.yaml` is applied, and diffed, only on a profile that installs `kfp`
(`hl_manifests` in `lib/common.sh`).

## Files

| Path | What |
|---|---|
| `render.sh`, `split-manager.py` | Regenerate `manifests/` from the pins. Needs a dagship checkout with tags (`DAGSHIP_SRC`). |
| `manifests/01-jobset.yaml`, `02-trainer.yaml` | Trainer's `overlays/manager`, split so JobSet goes first. |
| `manifests/03-runtimes.yaml` | Trainer's `overlays/runtimes`. |
| `manifests/04-dagship.yaml` | dagship's `deploy/kubeflow-trainer/dagship-torch.yaml`: the `dagship-torch` runtime. |
| `manifests/05-dagship-rbac.kfp.yaml` | dagship's `deploy/kubeflow-trainer/rbac.yaml`: the `dagship-trainjob-dispatcher` Role and RoleBinding for `pipeline-runner` in `kubeflow`. Only with `kfp`. |
| `install.sh` | Applies them in that order (`05` only with `kfp`), waiting for each controller. Server-side apply is required: the CRDs are too large for client-side. |
| `verify.sh` | Controllers, runtimes, and the dispatching ServiceAccount's grants both ways: 10 that must be allowed, 6 that must be refused. `--smoke` runs (b) and (c) below, `--smoke=heavy` adds (a). |
| `uninstall.sh` | Removes it all. Deleting the CRDs deletes every TrainJob, so it asks first. |
| `smoke/*.yaml.tmpl` | The smoke tests, rendered with the pinned images by `verify.sh`. |
| `smoke/probes/` | Failure probes. They fail on purpose, to show how each failure is reported; run by hand, see below. |

## Smoke tests

- **(a)** Two torch ranks on the stock runtime image rendezvous over gloo and
  check an `all_reduce`. The image is 3 GB, so only with `--smoke=heavy`.
- **(b)** A TrainJob pod, on the dagship runner image, writes, reads back and
  deletes an object in the store.
- **(c)** The Dispatch Step's whole lifecycle, run as the dispatching
  ServiceAccount (`pipeline-runner`, or `workflow-runner` on `argo`) from an
  ordinary pod: read the runtime, create a TrainJob, wait on its condition,
  read the JobSet, pods and logs, delete it, and check nothing is left.

The probes are templates too. To run one by hand:

```bash
source lib/common.sh && HL_PROFILE=test hl_load_profile
export RUNNER_IMAGE="localhost:${REGISTRY_PORT}/dagship-runner:${DAGSHIP_VERSION}"
envsubst < components/trainer/smoke/probes/failure-probes.yaml.tmpl | kc create -f -
```

Then delete the `dagship-probe-*` TrainJobs, and the
`dagship-probe-fail-fast` TrainingRuntime, by name.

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
| `verify.sh` | 22/22, including the 7 grants that must be refused (the kit's verify.sh of that day; the one imported on 2026-11-14 made 16 assertions, and today's makes 21) |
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
