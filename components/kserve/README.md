# components/kserve

KServe, `KSERVE_VERSION` in `versions.env` (v0.21.0 when written), in
**Standard** deployment mode (the mode once called RawDeployment): a served
model is a Deployment and a ClusterIP Service, and nothing else. No Knative,
no Istio, no Gateway API, no ingress. One controller in namespace `kserve`,
with its webhooks' certificate from
[`components/cert-manager`](../cert-manager/README.md), six CRDs and the
fifteen stock serving runtimes.

Models are served in `kubeflow`, the namespace runs happen in, by the steps
that train them:

```yaml
apiVersion: serving.kserve.io/v1beta1
kind: InferenceService
metadata:
  name: churn
  namespace: kubeflow
spec:
  predictor:
    serviceAccountName: kserve-models     # reads the model from the store
    model:
      modelFormat: {name: sklearn}
      runtime: kserve-sklearnserver       # name it: see "What a model needs"
      storageUri: s3://mlpipeline/mlflow/<experiment>/models/<model id>/artifacts
      resources:
        requests: {cpu: 100m, memory: 256Mi}
```

## How a client reaches a model

From inside the cluster, at the model's Service, over plain HTTP on port 80:

```
http://<name>-predictor.kubeflow.svc.cluster.local/v1/models/<name>:predict     protocol v1
http://<name>-predictor.kubeflow.svc.cluster.local/v2/models/<name>/infer       protocol v2 (Open Inference)
```

That host is what the InferenceService reports in both `status.url` and
`status.address.url`. Any pod in the cluster can call it: there is no login
in front of a model and no NetworkPolicy around it. Nothing is published on
the host, so from the box or the LAN a model is reached through a
port-forward:

```bash
kubectl --context kind-<cluster> -n kubeflow port-forward svc/<name>-predictor 8081:80
```

## Why this version

v0.21.0 was the latest stable release when this was pinned (2026-09-25;
0.22 was at its first release candidate), and the one that ran here in the
retired multi-user stack, on the same Kubernetes minor (1.36). It is
rendered from KServe's own release assets, each checked by SHA-256, and not
from the Kubeflow distribution, which is gone from this repository.

## Choices, and why

| Choice | Why |
|---|---|
| Standard mode by default (`deploy.defaultDeploymentMode`) | Upstream's default, Serverless, needs Knative Serving, which needs a network layer: in the multi-user stack that was Istio, three patches to Knative and about 1.05 CPU requested, for scale-to-zero on a box with one user. Standard mode needs nothing under KServe but cert-manager. |
| Only KServe's own controller | `kserve.yaml` bundles three: KServe's, the local-model cache (with an agent on every node) and the LLMInferenceService controller, which makes Gateway API routes. The core kept here is exactly what upstream's own Standard-mode installer applies (`kserve-standard-mode-full-install-with-manifests.sh`: 23 objects and six CRDs, compared object by object when this was written). `render.sh` names the 23, and refuses a release that ships anything it neither keeps nor knows to leave out. |
| No ingress for a model (`ingress.disableIngressCreation`) | Otherwise KServe makes a Kubernetes Ingress of class `istio` per model, for a controller that is not here. |
| `status.url` is the Service's address | With no ingress KServe still builds a model's URL from its domain template, and upstream's gives `http://<name>-kubeflow.example.com`, which nothing answers. The template here gives the Service's own name, so a client that reads `status.url`, as most do, gets an address that works. |
| The controller's image is pulled if absent | Upstream sets `imagePullPolicy: Always`, so the controller could not start again without reaching Docker Hub: after a reboot with the link down (the normal case on this box) KServe's webhooks would refuse every model pod. |
| MLServer is Ready only once its model is loaded | Carried over from the multi-user stack: upstream's `kserve-mlserver` runtime has no readiness probe and MLServer opens its port before it loads the model, so a pod took traffic while every request got `400 Model ... is not ready yet`. The runtime gets a probe on `/v2/health/ready`. |
| Namespace `kserve` enforces Pod Security `restricted` | The controller's pod already meets it; `render.sh` checks it still does. |
| Nothing in git that a controller rewrites (C12) | The six webhook configurations carry no `caBundle` (cainjector writes it), and the Secret upstream ships for the webhook stays empty in git; `tests/lint.sh` fails if it ever holds data. |

## Who may deploy

A step that deploys a model runs as `pipeline-runner` (Kubeflow Pipelines)
or `workflow-runner` (Argo Workflows) in `kubeflow`. `manifests/05-deployers.yaml`
gives both one Role, `inferenceservice-deployer`, through one RoleBinding that
names both, as the Spark Operator's grant does: `create`, `get`, `list`,
`watch`, `patch` and `delete` on InferenceServices there. Not `update` (a
client that replaces the whole object with a PUT is refused: use `patch`),
not `deletecollection`, and nothing on
ServingRuntimes, which name any image, on InferenceGraphs or TrainedModels,
or in any other namespace. `verify.sh` asserts each grant and each refusal
for both, and `--smoke` uses them: one creates the model, the other patches
and deletes it.

## How a model is read

KServe's storage initializer, an init container in the model's pod,
downloads `storageUri` before the server starts. For `s3://mlpipeline/...`
it needs a key, and gets a read-only one of its own:

- `install.sh` makes the Secret `kserve-models-s3` in `kubeflow` (D5: a
  random key, created if absent and kept if present), annotated the way
  KServe expects (`serving.kserve.io/s3-endpoint: seaweedfs.kubeflow:8333`,
  plain HTTP);
- the same run gives that key, and no other, to the store user
  `kserve-models`, whose one policy allows `s3:GetObject` under
  `mlpipeline/mlflow/` (where [`components/mlflow`](../mlflow/README.md)
  keeps artifacts) and `s3:ListBucket` on the bucket;
- the ServiceAccount `kserve-models` carries the Secret. An InferenceService
  names it as `serviceAccountName`. It has no permissions in the cluster and
  mounts no token.

Either host brings that store: Kubeflow Pipelines' seaweedfs, or, on a
profile with Argo Workflows alone, the same image, bucket and Secret that
`components/argo-workflows` makes in `kubeflow`. The reader is made the same
way on both; only the first has been run (the `test` profile).

MLflow stays the only writer: the reader can write, overwrite or delete
nothing, anywhere. The key reaches the storage initializer only, not the
container that serves the model, which is the one that unpickles it.

**It can list the whole bucket's key names, not only MLflow's.** The
storage initializer starts with a `HeadBucket`, and this store (SeaweedFS
`SEAWEEDFS_IMAGE`) answers that only to a user allowed to list the bucket.
A user with read and list on the prefix alone, which is what the
multi-user stack's reader had, got `403` before reading anything (found on
`test`, 2026-12-02). Contents outside `mlflow/` stay unreadable;
`verify.sh --smoke` reads the model with the key and is refused an object
outside the prefix and six kinds of write.

What this does not wall off: `pipeline-runner` may read every Secret in
`kubeflow` (Kubeflow Pipelines' own Role), the store's administrator key
among them. The reader is least privilege for a model's pod, not a wall
between steps.

To serve from somewhere else in the bucket, change `KSERVE_MODELS_PREFIX`
in `lib.sh` and run `up`.

## What a model needs

- **`serviceAccountName: kserve-models`** and a `storageUri` under
  `s3://mlpipeline/mlflow/`. MLflow reports a logged model's location as
  `mlflow-artifacts:/X`; that is `s3://mlpipeline/mlflow/X`.
- **Name the runtime.** Left to choose, KServe gives a scikit-learn,
  XGBoost or LightGBM model asked for over protocol v2 to MLServer, whose
  image is 16 GB; `runtime: kserve-sklearnserver` (185 MB to pull) serves
  the same model over both protocols.
- **Set `resources`.** A model that sets none gets KServe's default: 1 CPU
  and 2 GiB, requested and limit.
- **For the MLflow format** (`modelFormat: mlflow`, runtime `kserve-mlserver`):
  log the model with scikit-learn `KSERVE_MLSERVER_SKLEARN_VERSION` and
  `serialization_format="cloudpickle"`. MLServer 1.7.1 carries MLflow
  2.22.1, which cannot read MLflow 3's default scikit-learn format (skops).
  A model without a signature is asked with the request-level parameter
  `"content_type": "np"`.
- **It never scales to zero.** Standard mode keeps one replica. KServe also
  makes a HorizontalPodAutoscaler per model (CPU, one to one replica); with
  no metrics-server on these clusters it reports `<unknown>` and does
  nothing.

## What it costs

Measured on `test` (2026-12-02, three kind nodes, `tests/idle-resources.sh`
over 90 s, nothing served; the range of three runs on three fresh clusters):

| | CPU | Memory |
|---|---|---|
| `kserve` (the controller and its kube-rbac-proxy), idle | 6 to 8 millicores | 34 to 44 MiB |
| `cert-manager` (three pods), idle | 4 to 5 millicores | 88 to 107 MiB |
| Requested | 100 millicores (KServe's controller; cert-manager requests nothing) | 200 MiB |

The multi-user stack's Serverless KServe, with Knative and the cluster-local
gateway, idled at about 56 millicores and 800 MiB and requested 1.05 CPU.
The price of Standard mode is in the other column: every served model keeps
a pod running, whether or not anyone calls it.

A model is Ready 40 s to a minute after it is created when its images are
on the node (the smoke's scikit-learn model, four runs: 42, 42, 51 and
65 s). The first model on a node also pulls the storage initializer (92 MB)
and its runtime: 442 s the first time here.

## Files

| Path | What |
|---|---|
| `render.sh` | Fetches the three release assets (each refused unless its SHA-256 is the pin), takes the core out of the bundle, applies the changes above, each after asserting what upstream ships. Byte-identical when re-run; about 15 s, most of it parsing 10 MB of YAML. |
| `extra/deployers.yaml.tmpl` | The deployers' Role and bindings, and the `kserve-models` ServiceAccount. |
| `manifests/01-namespace.yaml` … `05-deployers.yaml` | The exact YAML applied: the namespace, six CRDs, the 23 objects of the core, fifteen runtimes, and the three objects in `kubeflow`. |
| `lib.sh` | The model reader: its names, its policy, and the functions that make it and check it. |
| `requires` | What a profile must install beside it (`hl up` refuses one that does not): `cert-manager`, and a host, `kfp` or `argo-workflows`. |
| `install.sh` | Applies the manifests in order, waiting for the CRDs, the controller and its webhook, then makes the reader. Needs cert-manager and a host (for `kubeflow` and the store). |
| `drift.sh` | For `hl diff`: the reader's Secret (keys' shape, annotations) and the store user (that key alone, no action of its own, the one policy, its document). Never prints a key. |
| `verify.sh` | 51 read-only assertions; `--smoke` and `--smoke=heavy` below. |
| `smoke-heavy.sh`, `smoke/` | The smoke tests' scripts and templates. `smoke/mlflow_purge.py` removes what the heavy smoke made in MLflow. |
| `uninstall.sh` | Deletes every InferenceService, then the manifests, then the reader's Secret, store user and policy. Asks first. |

## Smoke tests

`verify.sh --smoke` (about 100 s once the images are on a node; they are
277 MB to pull):

1. a pod of the scikit-learn runtime's own image trains `y = 2x + 1` and
   writes it under `s3://mlpipeline/mlflow/hl-smoke-kserve/` with the
   store's administrator key, standing in for MLflow;
2. `pipeline-runner` creates an InferenceService for it on
   `kserve-sklearnserver`, read as `kserve-models`; it becomes Ready; it is
   a Deployment and a ClusterIP Service with no Ingress, and its status
   gives the Service's address;
3. the reader's key is in the storage initializer and not in the serving
   container;
4. a pod in `kubeflow` posts `3` to the Service and must get `7`; with the
   reader's key it reads the model, and is refused seven things: writing
   under its prefix, overwriting the model, deleting it, reading, writing
   and deleting outside its prefix, and starting a multipart upload;
5. `workflow-runner` patches and deletes the InferenceService, and its
   Deployment, Service and pods go with it; what was written in the store
   is removed.

`verify.sh --smoke=heavy` adds the two large runtimes (`smoke-heavy.sh`),
each asked over protocol v2 for the same prediction:

- **(a) MLServer**, for a model registered through MLflow: a pod of the
  MLflow image in `kubeflow` trains, logs and registers a model through the
  tracking server (installing the pinned scikit-learn from PyPI first), and
  an InferenceService of format `mlflow` serves it from where MLflow put
  it. Only on a profile that installs `mlflow`. The image is about 16 GB.
- **(b) Triton**, for ONNX: a 159-byte ONNX model, written out by hand so
  that nothing unpinned is installed to make it (`smoke/onnx_seed.py`),
  served from a Triton model repository under the same prefix.

Afterwards (a) purges what it made in MLflow (`smoke/mlflow_purge.py`:
the registered model, experiment, run and LoggedModel, with the model's
files) and checks the files are gone from the store.

Run on `test` on 2026-12-02: 72 assertions, 0 failed, 210 s with the images
already on the nodes; each large model was Ready 7 to 33 s after it was
created. The images were pulled on the box first (MLServer 16.2 GB in
21 min, Triton 19.9 GB in 18 min) and imported into each worker
(`docker save IMAGE | docker exec -i NODE ctr -n k8s.io images import
--platform linux/amd64 -`, about 9 min per image per node), since a kubelet
pull on this link would take longer than the timeout below, twice over.

`KSERVE_SMOKE_TIMEOUT` (default 900 s) and `KSERVE_SMOKE_HEAVY_TIMEOUT`
(default 3600 s) are how long a model may take to become Ready.

Everything the smoke makes carries `homelab.dagship.io/smoke=true` and is
removed on exit; an interrupted run is cleaned up by the next one.

## What has gone wrong before

- **The storage initializer was refused before it read anything**
  (2026-12-02, on `test`): `S3 error [403]: Forbidden` on `HeadBucket`, with
  a reader allowed to read and list MLflow's prefix only. See "How a model
  is read". The model's pod shows `Init:Error` and the reason is in
  `kubectl logs <pod> -c storage-initializer`.
- **A namespace labelled `control-plane` gets no storage initializer.**
  KServe's pod webhook skips such namespaces, and the Kubeflow distribution
  labels `kubeflow` that way; the standalone hosts here do not. `render.sh`
  asserts the webhook's selector and `verify.sh` the namespace, because the
  symptom is far from the cause: a pod that starts and finds no model.
- **MLServer answered `400 Model ... is not ready yet` while Ready**
  (multi-user stack, 2026-11-20): the readiness probe above.
- **MLflow 3's scikit-learn models were unreadable by MLServer** (multi-user
  stack): "Unrecognized serialization format". Log with cloudpickle and the
  pinned scikit-learn.
- **MLflow 3's LoggedModels outlive their experiment.** Deleting an
  experiment leaves the models logged in it active, and
  `components/mlflow/smoke/purge.py`, written for runs and artifacts, then
  passes them to MLflow's garbage collector, which refuses active ones, or
  misses them once deleted. The heavy smoke has its own purge. MLflow
  deletes a purged model's files and leaves its folders, which this store
  keeps; the smoke removes the emptied experiment folder.
- **Importing Triton into a node failed with `--all-platforms`** (2026-12-02):
  its image is multi-platform and `docker save` writes the index without the
  arm64 layers. `--platform linux/amd64` imports it.
- **`weed shell` exits 0 whatever a command answered.** `install.sh` reads
  the store's configuration back after changing it and fails if it is not
  what it wrote.
