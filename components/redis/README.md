# components/redis

Redis, `REDIS_IMAGE` in `versions.env` (8.10.3 on Alpine when written), in
namespace `redis`: the demo's Feast online store (demo step 4). Spec: P3-3.

One Deployment and a ClusterIP Service, with nothing on disk: no RDB
snapshots and no append-only file. Every restart starts empty, and
`feast materialize` fills it again from the offline store on S3. That is why
there is no PVC, and why the Deployment uses `Recreate`: two Redis pods
behind one Service for a moment would split the writes between them.

What a step's Feast `feature_store.yaml` names:

```yaml
online_store:
  type: redis
  connection_string: redis.redis.svc.cluster.local:6379
```

## Why this version

8.10.3 was the latest GA release when this was pinned (2026-10-26); 8.12 was
at its third release candidate. Feast talks to it through `redis-py` with
plain hashes, so any recent Redis works, and the newest GA line gets fixes
longest. The Alpine variant is pinned by its index digest; Docker rebuilds the
tag on a new Alpine, so the digest moves while the tag stays.

From 8.0 Redis is under RSALv2, SSPLv1 or AGPLv3, the user's choice. This
cluster runs it unmodified for itself, which all three allow. Valkey, the
BSD-licensed fork, would drop in if that ever mattered.

## Files

| Path | What |
|---|---|
| `render.sh` | Fills `REDIS_IMAGE` and `KFP_NAMESPACE` into the template. There is no upstream manifest to fetch. Byte-identical when re-run. |
| `extra/redis.yaml.tmpl` | The Deployment, the Service and the NetworkPolicy. |
| `manifests/01-namespace.yaml`, `02-redis.yaml` | The exact YAML applied. |
| `install.sh` | Applies them and waits for the rollout. No Secret: Redis has no password here. |
| `verify.sh` | Read-only: Available, the pinned image, a ready endpoint, `PING`, every setting below (asked inside the pod), the NetworkPolicy's exact rule, and that no other policy in `redis` admits more. `--smoke` adds a `SET`/`GET`/`DEL` round trip from a pod in `kubeflow`, and a pod in `default` that must be refused. |
| `uninstall.sh` | Removes it; what is lost is what `materialize` can write again. |
| `smoke/pods.yaml.tmpl` | The two smoke pods. |

## Who may connect

Redis has no password, so the NetworkPolicy is the access control: only pods
in the KFP namespace may open 6379. `verify.sh --smoke` proves both halves:
the pod in `kubeflow` gets through first, and only then must a pod in
`default` time out. That pod resolves the Service first, so its failure
cannot be DNS, and it passes only on a timeout, because kind's CNI (kindnet)
drops what a policy refuses, while a Redis that is down or has no endpoint
answers at once. Deleting the policy on the test cluster made that check
fail, so it is the policy that stops it. The probes run `redis-cli` inside
the pod, so the policy never fails them.

P4's multi-user Kubeflow runs steps in each user's namespace, not in
`kubeflow`, and one Redis admitting all of them would let each person read
the others' features. The platform profiles get one Redis per namespace
instead: [`components/redis-multi-user`](../redis-multi-user/README.md).

## Settings, and why

| Setting | Value | Why |
|---|---|---|
| `save` | `""` | No snapshots: nothing to restore, since materialize rebuilds it. |
| `appendonly` | `no` | No write log, for the same reason. |
| `maxmemory`, `maxmemory-policy` | `256mb`, `noeviction` | Under the container's 384 MiB limit, so Redis refuses writes with an error before the kernel kills it, and never drops a feature silently. The demo's features are a few kilobytes. |
| `protected-mode` | `no` | The image's default already; set so that the NetworkPolicy, not a build detail of the image, decides who connects. |

The container runs as the image's `redis` user (999), with a read-only root
filesystem, no capabilities, and an `emptyDir` as its working directory.

## What has gone wrong before

Nothing yet.
