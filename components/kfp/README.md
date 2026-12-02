# components/kfp

Kubeflow Pipelines standalone, version `KFP_VERSION` in `versions.env`
(2.18.0 when written), in namespace `kubeflow`: API server, UI server,
persistence agent, scheduled-workflow controller, MLMD, cache server and
deployer, the bundled Argo workflow controller, MySQL and seaweedfs. How it is
set up and why: [docs/kubeflow-pipelines.md](../../docs/kubeflow-pipelines.md).

## Why this version

2.18.0 is upstream's current release, and it bundles the Argo workflow
controller at `ARGO_WORKFLOWS_VERSION`: that match is what lets
[`components/argo-workflows`](../argo-workflows/README.md) add `argo-server`
beside it and use the same controller. dagship's nightly CI stays on KFP
2.16.1, which dagship pins its `kfp` SDK to, so between the nightly and this
cluster both are covered. The client `tests/e2e` runs dagship with is that
SDK (`KFP_CLIENT_VERSION`), one minor behind the server: the pair a person
with dagship from PyPI meets here.

It was 2.16.1 until 2026-12-02 (and 2.16.0 before 2026-11-15). What changed
in the rendered manifests at 2.18.0, each handled in `render.sh` or the
kustomization and each asserted, so a later bump that changes it again fails
the render:

- **seaweedfs is upstream's.** 2.18 ships the image this component used to
  overlay on 2.16's 4.00 (`SEAWEEDFS_IMAGE`). The overlay became a check.
- **No default `retryStrategy`.** 2.18 gives every template `{limit: 2,
  retryPolicy: OnError}`, and a step that asks for retries inherits
  `OnError`, so it never retried a non-zero exit. The default is taken out;
  `verify.sh` asserts it is gone.
- **The UI's signing key is made by `install.sh`.** 2.18 ships the Secret
  `ml-pipeline-ui-tensorboard-proxy` empty and a one-off Job that fills it.
  The Job, what it runs as and the empty Secret leave the manifests, and
  `install.sh` creates the Secret with a random key (D5); `drift.sh` and
  `verify.sh` check it.

## Files

| Path | What |
|---|---|
| `kustomize/cluster-scoped/` | The namespace, CRDs and ClusterRoles, from upstream at `KFP_VERSION`. |
| `kustomize/namespaced/` | Everything namespaced, from upstream, plus this cluster's overlays: seaweedfs 4.51 (`SEAWEEDFS_IMAGE`), host-facing NodePort services, a larger artifact PVC, a NetworkPolicy fix for kind, the `workflow-runner` ServiceAccount, and the `object-store` alias. |
| `render.sh` | Fills in `KFP_VERSION` and the seaweedfs image and renders both into `manifests/`, then takes the UI signing key's Job and empty Secret out. Byte-identical when re-run. Fails if upstream's seaweedfs is not `SEAWEEDFS_IMAGE`, if its workflow defaults changed, or if the signing key is made another way. |
| `manifests/` | The exact YAML `install.sh` applies. Never edited by hand. |
| `install.sh` | Server-side apply, cluster-scoped first, then waits for every deployment. Creates the `axl-object-store` Secret if absent. |
| `verify.sh` | Deployments, both host ports, NodePorts, the alias, the Secret, `workflow-runner`'s grants and what it is refused. `--smoke`: an Argo Workflow as `workflow-runner` round-trips an object through the alias. |
| `uninstall.sh` | Removes it all, database and artifacts included. |

## Secrets

**Known exception to D5 (spec C8).** Upstream's manifests ship two Secrets
with public default credentials, and they appear in `manifests/02-kfp.yaml`:

- `mlpipeline-minio-artifact`: the artifact store's access key and secret key;
- `mysql-secret`: the database user.

They are fine for a lab reached only from the LAN, and **must change before
any use beyond one**. `tests/lint.sh` fails if any other Secret is committed.

`axl-object-store` is ours. It is the same store credentials in the env-var
shape S3 clients read through `envFrom`, and `install.sh` creates it from
`mlpipeline-minio-artifact` instead of keeping a copy in git. The name
predates the rename to dagship and is kept for the clients that use it.

## What has gone wrong before

- **`metadata-writer` spins after about three days** (KFP 2.16.0;
  [kubeflow/pipelines#13300](https://github.com/kubeflow/pipelines/pull/13300),
  fixed in 2.16.1). It keeps a list of debug files that outlives its pod
  watch. The watch ends every 30 minutes (`K8S_WATCH_SERVER_SIDE_TIMEOUT`),
  and each restart replays every Argo pod in the namespace, adding their files
  to the list again. Once the list passes 5,000 entries (`DEBUG_FILES_SIZE`),
  trimming it removes a file a duplicate entry already removed, which raises,
  ends the watch, and starts the loop again. The container stays up, so no
  restart shows; its CPU sits at a full core and its log grows by about a
  thousand lines a minute. On the live cluster this was found in P3-5, after
  71 days. Restarting the Deployment clears it for another three days;
  `DEBUG_FILES_SIZE` cannot be raised instead, since 2.16.0 compares it as a
  string and would fail on every event. Fixed by moving `KFP_VERSION` to
  2.16.1 on 2026-11-15 (see Why this version). The
  writer only serves KFP v1 pipelines (it skips v2 pods, which is all dagship
  makes), so nothing is lost while it spins.

- **The UI server, not the API server, is dagship's endpoint.** The adapter
  needs the UI server's `/k8s/pod/logs` and `/artifacts/get` bridges; pointed
  at the API server, everything appears to work and `dship logs` silently
  degrades.
- **kind enforces NetworkPolicy**, and upstream's seaweedfs policy admits only
  same-namespace pods, so the S3 port was unreachable from the host until the
  overlay admitted port 8333 from anywhere.
- **The cluster was first created with client-side `kubectl apply`.** Moving to
  server-side apply hits one field owned by that manager
  (`cache-deployer`'s `NAMESPACE_TO_WATCH`), so adopting a cluster built that
  way takes one `./hl -p <profile> up --force-conflicts`. `hl diff` shows the
  result first.
- **seaweedfs 4.00 broke every Spark write** (P3-2, 2026-11-15). Once
  Hadoop's S3A writes a directory marker `dir/`, 4.00 answers `HEAD dir` with
  200, S3A takes the directory for a file, and the output committer's rename
  fails. The overlay runs 4.51, KFP 2.18.0's image; details and the upgrade
  procedure in [docs/kubeflow-pipelines.md](../../docs/kubeflow-pipelines.md).
- **`axl-object-store` was missing on the live cluster** on 2026-11-14,
  although the manifests of the time declared it. Now `install.sh` recreates
  it on every `up` when it is absent.
- **KFP's API returns node IDs in a field called `pod_name`.** Under the Argo
  version this KFP bundles they are different strings, so pod-log lookups by
  that value return HTTP 500. The details are in
  [docs/kubeflow-pipelines.md](../../docs/kubeflow-pipelines.md).
