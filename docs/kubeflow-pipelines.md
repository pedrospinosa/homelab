# 11. Kubeflow Pipelines standalone

> **Moved here** from t2-mac-ubuntu-server `docs/11-kubeflow-pipelines.md` on 2026-11-14 (spec P1-1); its history is there.
> It was written before dagship was renamed from axl-workflows: an `axl` command is now `dship`,
> an `axl/` path is now `dagship/`, and `AXL_*` variables are `DAGSHIP_*`. Paths in this repository
> are current: `./hl -p homelab up` replaced `k8s/up.sh`.

Applied by `./hl -p homelab up`, or by hand:

```bash
kubectl --context kind-homelab apply --server-side -f components/kfp/manifests/01-cluster-scoped.yaml
kubectl wait --for=condition=established --timeout=120s crd/applications.app.k8s.io
kubectl --context kind-homelab apply --server-side -f components/kfp/manifests/02-kfp.yaml
kubectl -n kubeflow wait deploy --all --for=condition=Available --timeout=900s
```

Two applies because the second contains an `Application` custom resource
whose CRD the first creates — the order upstream's own README and axl's
nightly script use. Both kustomizations reference
`github.com/kubeflow/pipelines` at `ref=2.16.1`; kubectl's built-in
kustomize fetches that with `git`, which is installed, and the KFP manifests
themselves reference Argo's manifests the same way, so the apply needs
network. Nothing upstream is vendored.

## What is installed

KFP 2.16.1 standalone, `env/platform-agnostic`, namespace `kubeflow`. That
brings the API server, the UI server, the persistence agent, the
scheduled-workflow controller, MLMD, the visualization server,
`cache-server` and `cache-deployer`, the bundled Argo workflow controller
(v3.7.3, referenced remotely by the KFP manifests), MySQL 8.4, and seaweedfs
as the object store: 4.51 here, overlaid on KFP 2.16's 4.00 (see below).

**Why 2.16.1.** dagship locks `kfp==2.16.1` and the backend is tagged in
lockstep with the SDK — `scripts/ci/kfp-env.sh` in dagship says exactly that.
It was 2.16.0 ([published](https://github.com/kubeflow/pipelines/releases/tag/2.16.0)
2026-02-25) until 2026-11-15, when both moved to the
[2.16.1](https://github.com/kubeflow/pipelines/releases/tag/2.16.1) patch
release for its `metadata-writer` fix (see `components/kfp/README.md`). If
dagship bumps its SDK, bump `KFP_VERSION` in `versions.env` and run
`./hl render`.

**seaweedfs, not MinIO.** 2.16.0 finished removing MinIO
(`chore: Remove minio`, kubeflow/pipelines#12613). The object store is the
`seaweedfs` deployment; the bucket is still `mlpipeline` and the credential
secret is still called `mlpipeline-minio-artifact`
(`third-party/seaweedfs/base/seaweedfs/mlpipeline-minio-artifact-secret.yaml`
notes the name is load-bearing for CI). Its service exposes the S3 API on
8333 and, for configs that expect MinIO, the same thing on 9000; the
workflow controller is pointed at `seaweedfs.kubeflow:9000`.

**Namespace `kubeflow`.** Fixed by the upstream manifests, and what the axl
adapter assumes: it creates its experiment there and defaults pod-log
lookups to it (`DEFAULT_LOG_NAMESPACE = "kubeflow"` in
`axl/sdk/providers/kfp.py`).

## The overlays, and why each exists

Everything this repo adds is in `components/kfp/kustomize/namespaced/`; upstream is untouched.

### NodePort services for the UI server and S3

Two extra Services, `ml-pipeline-ui-nodeport` (30080) and
`seaweedfs-s3-nodeport` (30333), matching the `extraPortMappings` in
`cluster.yaml`. Separate objects rather than patches on upstream's ClusterIP
services, so `ml-pipeline-ui` and `seaweedfs` keep behaving exactly as
everything upstream expects. Change a NodePort here and in `cluster.yaml`
together, or not at all.

### The endpoint is the UI server, not the API server

`http://homelab:8080` is the UI server. This is not a convenience: the axl
adapter reads step logs through two bridges that only the UI server has,
`GET /k8s/pod/logs` and `GET /artifacts/get` (the routes are in
`frontend/server/app.ts` at tag 2.16.0, and the adapter's docstring names
them). The UI server proxies the v2beta1 run API through to `ml-pipeline`,
so submit and status work either way — which is exactly why pointing at the
API server is a trap: everything appears to work and `axl logs` silently
degrades. Host port 8888 (NodePort 30888) was once reserved for reaching the
API server directly; it is MLflow's since P3-4 (`components/mlflow`).

### The seaweedfs NetworkPolicy

kind enforces NetworkPolicy — since v0.24.0 it ships
[kube-network-policies](https://github.com/kubernetes-sigs/kube-network-policies)
— and upstream's `seaweedfs` policy only admits pods in the same namespace
and a couple of Kubeflow-platform namespaces. Traffic arriving through a
NodePort is SNATed from the node, which no `podSelector` matches, so the S3
port would answer in-cluster and be silently unreachable from the host. The
overlay adds an ingress rule admitting any source on 8333 — the same fix
upstream's own `env/dev-kind` overlay applies. The UI server has no policy.

### seaweedfs 4.51 instead of KFP 2.16's 4.00

KFP 2.16.0 and 2.16.1 ship `chrislusf/seaweedfs:4.00`, and 4.00 breaks Hadoop's S3A
client, so every Spark write to the store failed (P3-2). Once S3A has
written a directory marker `dir/` (it does on every `mkdirs`), 4.00 answers
`HEAD dir`, without the slash, with 200 and `Content-Type:
httpd/unix-directory`. S3A reads that as a file, so the output committer's
rename into `_temporary/0/` returns false; deleting such a tree also gets
500s. The same S3A probe against a local seaweedfs 4.00 fails and against
4.51 passes, so it is the server, not Spark or its jars.

The overlay replaces the image with `SEAWEEDFS_IMAGE`, the one KFP 2.18.0
pins (`ghcr.io/chrislusf/seaweedfs:4.51@sha256:f7a4…`), and takes 2.18's
larger requests with it (64m CPU, 256Mi). That is all of the difference: a
`diff -u` of `third-party/seaweedfs/base/seaweedfs/` at tags 2.16.0 and 2.18.0
shows only the image and the requests in the Deployment (the same args, and
the same postStart that creates the S3 identity from
`mlpipeline-minio-artifact`), plus a NetworkPolicy rule for the multi-user
profile controller that standalone has no use for. The patch first tests that
upstream's image is `SEAWEEDFS_REPLACED_IMAGE`, so when a KFP bump brings a
different seaweedfs, render fails and someone decides: drop the overlay if
upstream is at 4.51 or later, or update the expected image.

**Upgrading a store in place.** It keeps the data: on the test cluster every
object read back with the same SHA-256 afterwards. But the Deployment is
`Recreate`, so the store is down from the moment the old pod stops until the
new one is ready, and longer if the node first has to pull 4.51 over the
Wi-Fi. On the live cluster:

1. Wait until no pipeline run is active; one that is gets S3 errors.
2. Back up the data directory (185 MB on 2026-11-15):
   `kubectl -n kubeflow exec deploy/seaweedfs -- tar -C /data -czf - . > seaweedfs-data.tgz`
3. Pull the image onto each node first, so the gap is only the restart:
   `docker exec <node> crictl pull <SEAWEEDFS_IMAGE>`.
4. `./hl -p homelab up`, then compare a listing of every object (key, size,
   SHA-256) with one taken before.

Done on the live cluster on 2026-11-15: with the image pre-pulled, S3
answered nothing for 26 seconds, and all 3,920 objects read back with the
same key, size and SHA-256. Compare the listings as sorted sets: 4.51 lists
keys in a different order from 4.00.

There is no tested way back: a `git revert` would run 4.00 on a data
directory 4.51 has written. To go back, restore the backup into a 4.00 pod.

### Bumping KFP on the live cluster

How 2.16.0 became 2.16.1 on 2026-11-15, and how the next patch bump goes.
The API server, UI, persistence agent, scheduled-workflow controller, cache,
metadata writer and envoy restart; MySQL, seaweedfs, the MLMD gRPC server
and Argo do not, as long as their images do not change (`hl diff` says).

1. dagship moves first: its nightly and SDK lock (`scripts/ci/kfp-env.sh`,
   `uv.lock`), proven by a nightly dispatched on its branch. This cluster
   follows; it never runs a KFP that dagship's nightly does not.
2. No run active, and no recurring run due: the API server and the
   persistence agent restart, so a submit in the gap fails.
3. Back up MySQL, all of it (`mlpipeline`, `metadb`, `cachedb`):
   `kubectl -n kubeflow exec deploy/mysql -- mysqldump -u root --all-databases --single-transaction --routines --events > mysql.sql`,
   and note a row count or two to compare (`mlpipeline.run_details`,
   `mlpipeline.pipelines`, `metadb.Execution`).
4. Pull every new `kfp-*` image onto each node first
   (`docker exec <node> crictl pull <image>`), including `kfp-driver` and
   `kfp-launcher`, which nothing pulls until the first run after the bump.
5. `./hl -p homelab diff`: only image tags and what the release notes name.
6. `./hl -p homelab up`. `install.sh` waits for every rollout, so a pull
   that fails stops it; `verify` asserts each Deployment is updated, not
   only Available, and that the UI and API servers report `KFP_VERSION`.
7. `./hl -p homelab verify --smoke`, `./hl -p homelab e2e`, the row counts
   again, and `diff` clean.

Runs submitted before the bump keep the driver and launcher images their
Argo Workflow was created with, so retrying an old run uses the old ones.
The way back is `git revert`, `./hl render`, `up`, as long as the release
changed no database schema (2.16.1 changed none); otherwise, restore the
dump.

### The artifact PVC

`seaweedfs-pvc` is patched from 20Gi to a nominal 200Gi. On kind this
changes nothing (the previous doc explains where the bytes really go); it is
there so that on a Kubernetes that does enforce claims, the artifact store
is not the first thing to fill. MySQL's claim is left at upstream's 20Gi.

### `cache-server` and `cache-deployer` stay

Cached-rerun behaviour is an assertion in axl's test suite
(`TestCachedRunHonesty` in `tests/test_kfp_cluster_e2e.py`: a resubmitted
run must complete as a cache hit, map to `SUCCEEDED`, and refuse `outputs`
loudly). Removing the cache would make those tests meaningless here. They
are part of `base/installs/generic` and the overlay does not touch them.

### The `workflow-runner` ServiceAccount

Standalone Argo Workflows is deliberately not installed — the roadmap
targets the controller KFP bundles, and KFP's `namespace` install of Argo
explicitly omits `argo-server`. What axl asked for instead is a
ServiceAccount of its own in `kubeflow`: `workflow-runner`, bound to
upstream's `pipeline-runner` Role. Binding rather than copying, because that
Role is precisely what a step pod needs (`workflowtaskresults` for the Argo
executor, `secrets`/`configmaps` for the KFP launcher) and a copy would
drift. Having its own account means axl's permissions can later diverge from
KFP's default without editing upstream objects. A namespaced `argo-server`
can be added on top of all this without recreating anything; port 2746 is
already reserved for it. dagship's Argo adapter, which needs `argo-server`, is
tested on a cluster of its own instead: the `argo` profile
(`components/argo-workflows`).

### The object store: a stable name and a secret

How step pods get object-store credentials is an unresolved design question
upstream in axl. Whatever lands needs two things, both set up now:

- **`object-store.kubeflow.svc.cluster.local`**, an `ExternalName` Service
  aliasing `seaweedfs.kubeflow.svc.cluster.local`. KFP has already renamed
  its store once (MinIO to seaweedfs) while keeping the secret name; this
  alias means only `object-store.yaml` has to change if it happens again.
  Port 8333.
- **Secret `axl-object-store`**, readable by `workflow-runner` (the
  `pipeline-runner` Role grants `secrets get`), holding the same credentials
  as `mlpipeline-minio-artifact` — fixed upstream as `minio` / `minio123` —
  in the env-var shape S3 clients pick up unchanged via `envFrom`:
  `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_ENDPOINT_URL`,
  `AWS_REGION`, `S3_BUCKET`. If upstream ever changes its default
  credentials, this secret has to follow; it is a copy, not a reference.

From outside the cluster the same store is `http://homelab:8333`, with the
same credentials and path-style addressing.

## Using it from axl

```bash
# On whichever machine builds the image. `localhost:5001` needs no Docker
# configuration anywhere; from the laptop, keep `ssh -L 5001:localhost:5001
# homelab` open. Pushing as homelab:5001 instead requires insecure-registries
# on that daemon — docs/kind.md, "Pulling is configured; pushing is not".
axl build-image examples/iris_example.py:IrisKNN \
    --tag localhost:5001/iris:v1 --push

axl compile examples/iris_example.py:IrisKNN \
    --target kfp --image-mode baked --image-tag localhost:5001/iris:v1 \
    --out iris.kfp.yaml

axl submit iris.kfp.yaml --target kfp --endpoint http://homelab:8080
axl status <run-id>
axl logs <run-id>
```

The reference is pulled by the worker as-is: every node has a `hosts.toml`
for `localhost:5001`, `homelab:5001` and `homelab.local:5001`, all pointing
at the registry container, so whichever name you push under is the name the
cluster resolves. The UI is `http://homelab:8080` in a browser.

`axl logs` works here, but through its fallback route rather than its fast
path — see "The KFP API reports node IDs, not pod names" below.

## Verifying

```bash
kubectl -n kubeflow get pods                               # 14 deployments, everything Running
curl -s http://homelab:8080/apis/v2beta1/healthz            # the UI server, proxying the API
curl -s http://homelab:8333/status                          # seaweedfs
kubectl -n kubeflow get sa workflow-runner secret axl-object-store svc object-store
```

`./hl -p homelab up` runs the two `curl` checks itself and complains if either is
silent, which is the symptom of a wrong NodePort or the NetworkPolicy patch
not having applied.

Two of those commands look like failures and are not:

- **`/status` on seaweedfs returns HTTP 200 with a zero-byte body.** It is a
  liveness signal, not a status document — it is what upstream's own
  readiness and liveness probes hit. To see the S3 API actually answer, do an
  unsigned `curl http://homelab:8333/` and expect a proper `AccessDenied` XML
  document with HTTP 403.
- **`curl http://homelab:8888/...` answers with MLflow, not KFP.** Correct:
  since P3-4 host port 8888 (NodePort 30888) is MLflow's
  (`components/mlflow`). KFP's API is reached through the UI server on 8080.

## What a first run actually looks like

This cluster was proven end to end with a hello-world pipeline — a container
component with an explicit image/command/args, which is the shape axl
compiles to, rather than a lightweight Python component that would
pip-install `kfp` inside the step pod and prove something else. It reached
`SUCCEEDED`, and the step's stdout came back through the log surface. Three
things about that run are worth knowing before you see them yourself.

### Several components crashloop for the first few minutes

On a first install, expect restart counts like `metadata-grpc` 6,
`scheduledworkflow` 3, `ml-pipeline` 2, `metadata-writer` 2,
`persistenceagent` 1, and a `FailedMount` on `cache-server` for a secret
called `webhook-server-tls`. Nothing is wrong. Those components start before
MySQL and MLMD accept connections and crashloop until their dependency is
up, and `cache-server` waits for `cache-deployer` to create its webhook
certificate. They settle on their own within about seven minutes.

The way to tell "settled" from "still cycling" is not the restart count,
which never decreases — it is whether the count is *stable* while the
"last restart" age keeps growing. Sample twice, a minute apart.

### The KFP API reports node IDs, not pod names

This one costs real time if you meet it cold. KFP's v2beta1 run detail has a
field called `pod_name` on each child task. It does not contain the pod name.
It contains the **Argo node ID**, which is also visible on the pod itself as
the `workflows.argoproj.io/node-id` annotation:

```
API says:      hello-homelab-lbvpf-1217900086
actual pod:    hello-homelab-lbvpf-system-container-impl-1217900086
```

The two are equal only under Argo's *v1* pod naming. Argo 3.7.3 — the version
KFP 2.16 bundles — defaults to v2 naming, which inserts the template name.
So feeding the API's `pod_name` straight into the UI server's
`/k8s/pod/logs?podname=…` bridge returns **HTTP 500 every time**, and the
bridge's own archive fallback then builds a path containing `undefined`
segments and fails too.

The bridge itself is fine. Given a real pod name it returns exactly what
`kubectl logs` returns.

**What this means for axl:** its adapter passes node IDs to that bridge, so
its fast path will always miss here — but it documents a fallback to the API
server's `GET /apis/v2beta1/runs/{run}/nodes/{node}/artifacts/main-logs:read`,
and *that* takes the node ID and works. `axl logs` therefore works on this
cluster, at the cost of one failed request per step. Driver tasks return 404
from the fallback because they have no step log; axl filters them out anyway.

This is deliberately **not** worked around here. Setting `POD_NAMES=v1` on
the workflow controller would make the fast path work, but this cluster earns
its keep by matching axl's nightly exactly, and hand-tuning the controller
away from KFP 2.16's shipped configuration would trade that away for a
latency nicety. Same reasoning for the UI server's `ARGO_ARCHIVE_*`
configuration, which is what produces the `undefined` path: axl does not use
that route.

### Checking a run yourself

```bash
RUN=<run-id>; NODE=<the API's pod_name for the task>
# what axl's fallback does, and what works:
curl -s "http://homelab:8080/apis/v2beta1/runs/$RUN/nodes/$NODE/artifacts/main-logs:read" \
  | python3 -c 'import json,sys,base64; print(base64.b64decode(json.load(sys.stdin)["data"]).decode())'

# the live pod route needs the REAL pod name:
kubectl -n kubeflow get pods -l workflows.argoproj.io/workflow=<workflow> \
  -o custom-columns='POD:.metadata.name,NODEID:.metadata.annotations.workflows\.argoproj\.io/node-id'
```

## Deliberately not installed, and what adding each would take

| | Why not now | Adding later |
|---|---|---|
| Standalone Argo Workflows | axl targets KFP's bundled controller | namespaced `argo-server` in `kubeflow`; port 2746 reserved. For dagship's Argo adapter it runs on a cluster of its own instead: the `argo` profile, `components/argo-workflows` |
| KServe | consumes models after a run; never touches compiled output | its own namespaces plus an ingress; ports 80/443 reserved |
| Model Registry | not needed by the compiler | additive; would front through the same ingress |
| Prometheus | nothing to measure yet | additive |
| k3s | the nightly is kind; parity matters more than a second distribution | not planned |

## Sources

- [kubeflow/pipelines 2.16.1](https://github.com/kubeflow/pipelines/releases/tag/2.16.1) (and [2.16.0](https://github.com/kubeflow/pipelines/releases/tag/2.16.0) before it) — release, and the `manifests/kustomize` tree at that tag: `env/platform-agnostic`, `cluster-scoped-resources`, `third-party/seaweedfs`, `third-party/argo/installs/namespace`, `base/pipeline/pipeline-runner-role.yaml`
- [KFP standalone install docs](https://www.kubeflow.org/docs/components/pipelines/operator-guides/installation/)
- [axl-workflows](https://github.com/axl-platform/axl-workflows) — `scripts/ci/kfp-env.sh`, `scripts/ci/kfp-standalone-up.sh`, `axl/sdk/providers/kfp.py`, `tests/test_kfp_cluster_e2e.py`, `docs/compilers/kfp/axl-to-kfp.md`
- [kind v0.24.0 release notes](https://github.com/kubernetes-sigs/kind/releases/tag/v0.24.0) — NetworkPolicy support
