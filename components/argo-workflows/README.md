# argo-workflows

Standalone [Argo Workflows](https://argo-workflows.readthedocs.io/) with
`argo-server`, an S3 store, and a namespace to run in: what dagship's Argo
adapter (`dship submit/status/logs/outputs --target argo`) is tested against.
It is the one component of the `argo` profile (cluster `homelab-argo`).

dagship's adapter uses the `argo-workflows` Python SDK, which talks to the
Argo Server API, not to the Kubernetes API. None of the Kubeflow clusters has
`argo-server`: Kubeflow Pipelines bundles only the workflow controller, and
`components/kfp` keeps it that way (docs/kubeflow-pipelines.md). Hence a
cluster of its own, rather than a server added beside a controller that
Pipelines owns.

## What it installs

| Namespace | What |
|---|---|
| `argo` | `workflow-controller` and `argo-server` (upstream's cluster-wide `install.yaml`), the Services `argo-server` (2746) and `argo-server-nodeport` (NodePort 32746), SeaweedFS (`seaweedfs`, 8333; `seaweedfs-s3-nodeport`, NodePort 30333), the Secret `mlpipeline-minio-artifact` |
| `dagship` (`ARGO_RUNS_NAMESPACE`) | the ServiceAccounts `workflow-runner` and `workflow-submitter` and their Roles, a copy of `mlpipeline-minio-artifact` |

## Using it

From the box (or the LAN, with `homelab` for `localhost`):

| | |
|---|---|
| kube context | `kind-homelab-argo` |
| argo-server | `http://localhost:52746`: plain HTTP, no certificate to trust |
| runs namespace | `dagship` |
| a token to submit with | `kubectl --context kind-homelab-argo -n dagship create token workflow-submitter --duration=24h` |
| S3, from the host | `http://localhost:58333`, bucket `dagship` |
| S3, from a pod | `http://seaweedfs.argo.svc.cluster.local:8333` |
| S3 credentials | Secret `mlpipeline-minio-artifact` in `dagship`, keys `accesskey` and `secretkey` |

```bash
TOKEN="$(kubectl --context kind-homelab-argo -n dagship create token workflow-submitter --duration=1h)"
curl -s -H "Authorization: Bearer $TOKEN" http://localhost:52746/api/v1/workflows/dagship
```

The SDK's `Configuration(host="http://localhost:52746")` with the header
`Authorization: Bearer <token>` (argo-server wants the word `Bearer`).

## Choices, and why

- **Argo Workflows v4.1.6.** The latest release on 2026-11-25, and the
  controller Kubeflow Pipelines 2.18 bundles, which `platform-test` runs, so
  the adapter is tested against the Argo the platform profiles have. The live
  standalone cluster runs v3.7.3 (KFP 2.16); v4 changed outputs of skipped
  steps and `nil` expressions, which a dagship-compiled Workflow should be
  checked against on both.
- **Kubernetes 1.36.1** (`TOOLS=platform`): v4.1.6 is tested on 1.34 and 1.36,
  and the standalone profiles' 1.33 is neither. The platform tools also bring
  a second worker and the API server's issuer setting; harmless here.
- **`--auth-mode=client`, and nothing else.** argo-server makes each
  Kubernetes call with the caller's bearer token, so what a token may do is
  what its ServiceAccount's RBAC says, and `verify` checks that both ways.
  `server` mode (every caller acts as argo-server's own account) is not
  enabled, nor `sso`.
- **Plain HTTP** (`--secure=false`). Upstream's HTTPS is a self-signed
  certificate it generates on every start, which no client can pin, so it
  buys nothing over HTTP but `verify_ssl=False`. Like every other endpoint
  of the standalone profiles, it is for the box and the LAN: a token sent to
  it crosses the LAN in the clear, so mint short ones.
- **Its own SeaweedFS**, at `SEAWEEDFS_IMAGE` (the one `components/kfp`
  runs), with the args and admin setup of KFP's deployment. Reusing
  `components/kfp` would bring Pipelines and its second workflow controller.
  One identity, the admin, whose random key `install.sh` makes (D5); the
  bucket `dagship` is made at start.
- **The Secret is `mlpipeline-minio-artifact`**, with `accesskey` and
  `secretkey`: Kubeflow's name and keys, which dagship's store credentials
  follow, so a Run Config's `credentials_secret` is the same name on every
  cluster. It is also what the controller's **default artifact repository**
  reads (bucket `dagship` in the store), which dagship's Argo artifacts rely
  on: they declare only a name and a path.
- **`workflow-runner`** gets the Argo executor's minimum,
  `workflowtaskresults` create and patch, and, through the Role
  `dagship-trainjob-dispatcher`, what a dagship Dispatch Step needs:
  `trainjobs` create, get, list, watch, patch and delete, and pods and their
  logs read, in `dagship` (dagship's `deploy/kubeflow-trainer/rbac.yaml`, as
  `components/trainer` grants KFP's `pipeline-runner`). Nothing else: no
  Secrets, no Workflows. `components/trainer/verify.sh` asserts it both ways
  on this profile, and its smoke runs TrainJobs here. **`workflow-submitter`** may create, get, list, watch, delete
  and terminate Workflows and read pods and their logs in `dagship`, and
  nothing in any other namespace. Terminate (`PUT .../{name}/terminate`) is
  argo-server merge-patching `spec.shutdown`, so the verb is `patch`, and
  any other API call argo-server makes as a patch is open to the token too;
  only terminate and delete are tested. It has no `update` and no
  `deletecollection`:
  Workflows are deleted one at a time, by name. Add verbs in
  `extra/runs.yaml.tmpl` when the adapter needs them.
- No NetworkPolicy. argo-server checks every token; the store needs its
  key; and NodePort traffic from the host arrives SNATed from a node, which
  no policy can tell apart from a pod on it.
- Not done: log archiving (`archiveLogs: false`, upstream's default). A
  step's log is read from its pod, so it is there as long as the pod is; no
  pod GC is configured, so that is until the Workflow is deleted.

## Files

- `render.sh` fetches the release's `install.yaml` at `ARGO_WORKFLOWS_VERSION`
  (checked against `ARGO_WORKFLOWS_INSTALL_SHA256`) and patches it; each patch
  first checks what upstream ships, so a release that changes it stops the
  render. `extra/` holds the store and the runs namespace's RBAC.
- `verify.sh` is read-only; `--smoke` submits `smoke/workflow.yaml.tmpl`
  through the REST API with a `workflow-submitter` token, waits for
  `Succeeded` through the API and reads the log through it. The Workflow
  writes an artifact to the store and reads it back, as `workflow-runner`.
  It then submits `smoke/terminate.yaml.tmpl`, terminates it through the API
  once it is Running, and deletes both Workflows through the API.
- `drift.sh` checks the two Secrets; `tests/negative.sh` has five cases.

## What has gone wrong before

Nothing yet.
