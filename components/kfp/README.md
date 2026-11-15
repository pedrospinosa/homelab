# components/kfp

Kubeflow Pipelines standalone, version `KFP_VERSION` in `versions.env`
(2.16.1 when written), in namespace `kubeflow`: API server, UI server,
persistence agent, scheduled-workflow controller, MLMD, cache server and
deployer, the bundled Argo workflow controller, MySQL and seaweedfs. How it is
set up and why: [docs/kubeflow-pipelines.md](../../docs/kubeflow-pipelines.md).

## Why this version

dagship's nightly CI runs KFP 2.16.1 on kind, and the backend is released in
lockstep with the `kfp` SDK that dagship pins. Matching it means a failure
here is a bug, not an environment difference, with one exception: the
object store runs seaweedfs 4.51, not KFP's 4.00 (see below), so a
difference in how S3 behaves can be ours. Bump `KFP_VERSION` when dagship
does, then `./hl render` and read the diff.

Here, 2.16.1 replaced 2.16.0 on 2026-11-15 (upstream released it on
2026-05-05), together with dagship's nightly and SDK
lock ([dagship#206](https://github.com/dagship-io/dagship/pull/206)), for its
fix to `metadata-writer`, which on 2.16.0 spins a full core after about three
days ([kubeflow/pipelines#13300](https://github.com/kubeflow/pipelines/pull/13300)).
The rendered change was the image tags and two optional API-server settings
for 2.16.1's new switch to block v1 pipelines, which stays off
(`BLOCK_V1_PIPELINES: "false"`).

## Files

| Path | What |
|---|---|
| `kustomize/cluster-scoped/` | The namespace, CRDs and ClusterRoles, from upstream at `KFP_VERSION`. |
| `kustomize/namespaced/` | Everything namespaced, from upstream, plus this cluster's overlays: seaweedfs 4.51 (`SEAWEEDFS_IMAGE`), host-facing NodePort services, a larger artifact PVC, a NetworkPolicy fix for kind, the `workflow-runner` ServiceAccount, and the `object-store` alias. |
| `render.sh` | Fills in `KFP_VERSION` and the seaweedfs images and renders both into `manifests/`. Byte-identical when re-run. Fails if upstream's seaweedfs is not `SEAWEEDFS_REPLACED_IMAGE`. |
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
