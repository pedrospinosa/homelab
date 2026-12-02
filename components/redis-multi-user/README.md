# components/redis-multi-user

Feast's online store on the platform profiles (spec P4-7): one Redis in
**every Profile namespace**, `REDIS_IMAGE` in `versions.env` (8.10.3 on
Alpine when written), reached from that namespace as `feast-redis:6379`
and from no other. The standalone profiles' one Redis is
[`components/redis`](../redis/README.md); this is the same server, set the
same way, once per person.

What a step's Feast `feature_store.yaml` names, the same in every namespace:

```yaml
online_store:
  type: redis
  connection_string: feast-redis:6379
```

## A whole feature store in a namespace

Feast's other two parts need nothing installed: the registry and the offline
store go in the namespace's own store prefix, `private/<namespace>/`, with the
store user Kubeflow Pipelines already gives it (its Secret
`mlpipeline-minio-artifact`). A `feature_store.yaml` that works:

```yaml
project: fraud
provider: local
registry: s3://mlpipeline/private/<namespace>/feast/registry.db
online_store:
  type: redis
  connection_string: feast-redis:6379
offline_store:
  type: file
entity_key_serialization_version: 3
```

Each `FileSource` names its parquet under the same prefix and passes
`s3_endpoint_override="http://seaweedfs.kubeflow:8333"`. The client pod needs
`feast[redis,aws]` and `s3fs` (without it, `materialize` and
`get_historical_features` fail with "Install s3fs to access S3"), and these
environment variables:

| Variable | Value |
|---|---|
| `AWS_ACCESS_KEY_ID` | `mlpipeline-minio-artifact`, key `accesskey` |
| `AWS_SECRET_ACCESS_KEY` | `mlpipeline-minio-artifact`, key `secretkey` |
| `AWS_ENDPOINT_URL`, `FEAST_S3_ENDPOINT_URL` | `http://seaweedfs.kubeflow:8333` |
| `AWS_DEFAULT_REGION` | `us-east-1` |

Proven on `platform-test` with Feast 0.68.0 (spec section 12, 2026-12-01).
In a throwaway Profile, a pod outside the mesh did each of these:
- wrote a parquet source;
- ran `apply`, then read the feature view back from the S3 registry;
- materialized into `feast-redis`;
- read the online values;
- ran a point-in-time `get_historical_features`.

The Feast repository itself is the demo's (spec section 2). This
component does not test Feast; the probe is not kept, as it installs Feast
unpinned at run time.

## Why one per namespace

The standalone Redis has no password, and a NetworkPolicy admitting the KFP
namespace is its access control. On the platform, steps run in each
person's own namespace, so one shared Redis would have to admit all of them,
and then any person could read and overwrite any other's features. Redis
ACLs could fence keys by pattern, but Feast puts its project name at the
end of each key, a name each person picks, so a pattern per person would
not separate them. One small Redis per namespace separates them the way
the store users and MLflow's workspaces already do: by namespace.

What that costs: 50m CPU and 64 MiB requested per Profile, 384 MiB at most.
It holds nothing on disk, so a store that restarts is empty until the next
`feast materialize`, as on the standalone cluster.

## How each namespace gets one

A metacontroller `DecoratorController` (`redis-profile-controller`) on the
namespaces labelled `app.kubernetes.io/part-of=kubeflow-profile`, run by the
metacontroller that [`components/kfp-multi-user`](../kfp-multi-user/README.md)
installs, which is why this comes after it in `components/ORDER`. For each
such namespace it calls the hook (`extra/sync.py`, a Python standard library
server on `PYTHON312_BASE_IMAGE` in `kubeflow`), which answers three objects
named `feast-redis`:

| Object | What |
|---|---|
| Deployment | One Redis, `Recreate`, no RDB and no append-only file, `maxmemory 256mb` with `noeviction` under a 384 MiB limit, non-root, read-only root filesystem. Outside the mesh (`sidecar.istio.io/inject: "false"`). |
| Service | ClusterIP, port 6379. |
| NetworkPolicy | Ingress to the store from pods of the same namespace only (an empty `podSelector`, no `namespaceSelector`), on 6379. |

A new Profile gets its store within seconds of its namespace; a changed or
deleted object is put back within `resyncPeriodSeconds` (5 min). The hook
answers from the namespace's name and `REDIS_IMAGE` alone, so a new pin
rolls every store at the next sync.

metacontroller's own ClusterRole covers Deployments and Services; this adds
a ClusterRole and binding for NetworkPolicies, and nothing else.

## Who may connect

Each store's NetworkPolicy is its access control, as in `components/redis`.
The pod is outside the mesh so the policy is the whole wall: a client in its
namespace reaches it in plain TCP, with a sidecar (Istio sends plain TCP to
a pod with none) or without one (a pipeline step, a Spark driver, a
TrainJob rank). Istio's policy in the namespace never applies to it.

It does not lean on [`components/dashboard`](../dashboard/README.md)'s
`outside-the-mesh` wall, which also selects it and admits the same: that
one is put in place by `install.sh`, so a Profile made between two `up`s
has none, while the store's own policy comes with the store. `verify.sh`
asserts, in every Profile namespace, that no policy selecting the store
admits another namespace or an address, since policies add up.

The hook's own NetworkPolicy admits metacontroller alone. What it answers
holds no secret.

## Files

| Path | What |
|---|---|
| `render.sh` | Fills the hook, its SHA-256 and the two pins into the template. Byte-identical when re-run. |
| `extra/controller.yaml.tmpl` | The hook's ConfigMap, Deployment, Service and NetworkPolicy, the ClusterRole and binding, and the DecoratorController. |
| `extra/sync.py` | The hook: what each Profile namespace gets. |
| `manifests/01-controller.yaml` | The exact YAML applied. |
| `install.sh` | The Argo CD Application on a GitOps profile, else the file; then waits for the hook and for `feast-redis` in every Profile namespace. No Secret. |
| `verify.sh` | Read-only: the DecoratorController as rendered, the hook Available and pinned, metacontroller's right to NetworkPolicies; in each Profile namespace the store Available and pinned, `PING` and every setting (asked inside the pod), its policy exact and no policy admitting more. `--smoke`: two throwaway Profiles A and B, without the dashboard's wall; a pod in A outside the mesh and one with a sidecar use A's store at `feast-redis:6379`; a pod in B finds its own store, without A's key, and A's store, by its full name, does not answer it. |
| `uninstall.sh` | The controller first, so nothing makes the stores again, then every namespace's `feast-redis`. What is lost is what `materialize` can write again. |
| `smoke/pods.yaml.tmpl` | The three smoke pods. |

## What has gone wrong before

Nothing yet.
