# argo-workflows

Argo Workflows as a host for dagship: `argo-server`, the API dagship's Argo
adapter calls (`dship submit/status/logs/outputs --target argo`), at
`ARGO_WORKFLOWS_VERSION` in `versions.env` (v4.1.6 when written).

It installs beside Kubeflow Pipelines or without it, and presents the same
thing either way: runs in the namespace `kubeflow`, as the ServiceAccount
`workflow-runner`, with the store at `seaweedfs.kubeflow:8333`, its Secret
`mlpipeline-minio-artifact` and the bucket `mlpipeline`. So a component that
works beside one host works beside the other, and a dagship Run Config for
Argo is the same with or without Kubeflow Pipelines.

## What it installs

Kubeflow Pipelines standalone already runs Argo's workflow controller, at
this same version, namespaced to `kubeflow`, with a store. What it lacks is
`argo-server`. So what this component applies depends on the profile:

| The profile | What is applied |
|---|---|
| installs `kfp` too | `argo-server` and `workflow-submitter`, in `kubeflow`. The controller, the store, `workflow-runner` and both Secrets are Kubeflow Pipelines' own. |
| does not install `kfp` | the same, and the Argo half of Kubeflow Pipelines: the namespace `kubeflow`, Argo's CRDs, the workflow controller, seaweedfs, the Service `object-store`, the S3 NodePort and `workflow-runner`. |

That half is taken from `components/kfp/manifests` as rendered, not written
again here: the same controller with the same settings (artifact repository,
executor, Workflows deleted an hour after they end, no default
`retryStrategy`) and the same store. `render.sh` refuses if Kubeflow
Pipelines' controller is not `ARGO_WORKFLOWS_VERSION`, since `argo-server`
has to match the controller it sits beside.

A file named `*.no-kfp.yaml` in `manifests/` is applied, and diffed, only on
a profile that does not install `kfp` (`hl_manifests` in `lib/common.sh`).

## Using it

On the `argo` profile (cluster `homelab-argo`); on another profile the host
ports are that profile's `ARGO_PORT` and `S3_PORT`.

| | |
|---|---|
| kube context | `kind-homelab-argo` |
| argo-server | `http://localhost:52746`: plain HTTP, no certificate to trust |
| runs namespace | `kubeflow` |
| a step's ServiceAccount | `workflow-runner` |
| a token to submit with | `kubectl --context kind-homelab-argo -n kubeflow create token workflow-submitter --duration=24h` |
| S3, from the host | `http://localhost:58333`, bucket `mlpipeline` |
| S3, from a pod | `http://seaweedfs.kubeflow:8333` |
| S3 credentials | Secret `mlpipeline-minio-artifact` in `kubeflow`, keys `accesskey` and `secretkey`; `axl-object-store` holds the same in env-var shape |

## Choices, and why

- **The namespace and names are Kubeflow Pipelines'.** KFP standalone fixes
  them (it installs itself and runs its steps in `kubeflow`), so the way to
  give both hosts one interface is for Argo to take them. The earlier layout
  (the controller and a store of its own in `argo`, runs in `dagship`, a
  bucket `dagship`) made every other component choose by host.
- **Argo's namespace install.** `argo-server` comes from the release asset
  `namespace-install.yaml` (checked against
  `ARGO_WORKFLOWS_NAMESPACE_INSTALL_SHA256`): `--namespaced`, with a Role
  where the cluster-wide install has a ClusterRole. It serves `kubeflow`
  and no other namespace, the same reach as the controller.
- **Client auth only** (`--auth-mode=client`): each API call is made with
  the bearer token the caller presents, so Kubernetes RBAC decides, and
  argo-server's own ServiceAccount is not what a request runs as.
- **Plain HTTP** (`--secure=false`). Upstream's HTTPS is a self-signed
  certificate it generates on every start, which no client can pin, so it
  buys nothing over HTTP but `verify_ssl=False`. It is for the box and the
  LAN: a token sent to it crosses the LAN in the clear, so mint short ones.
- **`workflow-runner`.** Beside Kubeflow Pipelines it is bound to KFP's
  `pipeline-runner` Role, as `components/kfp` sets it up. Without, it gets
  the Argo executor's minimum, `workflowtaskresults` create and patch, and
  nothing else: no Secrets, no Workflows. What a Dispatch Step needs on top
  (TrainJobs, SparkApplications) is granted by the component that brings the
  operator, to both hosts' ServiceAccounts.
- **`workflow-submitter`** may create, get, list, watch, delete and
  terminate Workflows and read pods and their logs in `kubeflow`, and
  nothing in any other namespace. Terminate (`PUT .../{name}/terminate`) is
  argo-server merge-patching `spec.shutdown`, so the verb is `patch`, and
  any other API call argo-server makes as a patch is open to the token too;
  only terminate and delete are tested. It has no `update` and no
  `deletecollection`: Workflows are deleted one at a time, by name.
- **The store's key.** Without Kubeflow Pipelines, `install.sh` makes
  `mlpipeline-minio-artifact` with a random key (D5) and `axl-object-store`
  from it. Beside Kubeflow Pipelines both are `components/kfp`'s, and the key
  is upstream's published default.
- **Workflows are deleted an hour after they end** (Kubeflow Pipelines'
  `workflowDefaults`, the same in both modes), and their logs are archived
  to the store (`archiveLogs: true`). A client that asks for a run older
  than that finds no Workflow.

## Files

| Path | What |
|---|---|
| `render.sh` | Takes `argo-server` from Argo's `namespace-install.yaml` and patches it, and takes the controller, the CRDs, the namespace and the store from `components/kfp/manifests`. Each list of what upstream ships is asserted. Run after `components/kfp/render.sh`. Byte-identical when re-run. |
| `manifests/01-cluster-scoped.no-kfp.yaml` | The namespace `kubeflow` and Argo's eight CRDs. |
| `manifests/02-controller.no-kfp.yaml` | The workflow controller, its ServiceAccount, Role, ConfigMap and PriorityClass. |
| `manifests/03-store.no-kfp.yaml` | seaweedfs, its NetworkPolicy, `object-store` and the S3 NodePort (30333). |
| `manifests/04-runs.no-kfp.yaml` | `workflow-runner` and its Role. |
| `manifests/05-server.yaml` | `argo-server`, its Role, its Service and the NodePort (32746). |
| `manifests/06-submitter.yaml` | `workflow-submitter` and its Role. |
| `install.sh` | Applies what the profile calls for, makes the two Secrets where Kubeflow Pipelines does not, and waits for each rollout. Refuses beside a Kubeflow Pipelines whose controller is another version. |
| `verify.sh` | The Deployments at their pins, argo-server's flags, RBAC both ways (C7), and from the host: no token and a forged one are refused, the submitter's token lists `kubeflow` and is refused another namespace. `--smoke` submits a two-step Workflow through the REST API, with an artifact written to the store and read back, reads its logs through the API, and terminates a second one. |
| `drift.sh` | The two Secrets `install.sh` makes. |
| `uninstall.sh` | Removes what this profile applied: beside Kubeflow Pipelines, `argo-server` and the submitter only. |
| `smoke/` | The two Workflows `verify.sh --smoke` submits. |

## What has gone wrong before

Nothing yet.
