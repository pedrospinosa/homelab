# components/kfp-multi-user

Kubeflow Pipelines in multi-user mode, as the Kubeflow Community
Distribution ships it at `KUBEFLOW_DIST_VERSION`, from
`applications/pipeline/overlays` (KFP `KFP_VERSION`, 2.16.1 when written,
the same as components/kfp and dagship's nightly), in namespace `kubeflow`
(components/istio's), on the platform profiles (spec P4-2, P4-8). It comes
after `dashboard` in `components/ORDER`: runs live in Profile namespaces.

What it brings:

- the API server, UI server, persistence agent, scheduled-workflow and
  viewer controllers, the cache server, MLMD, the visualization server;
- the bundled Argo workflow controller (cluster-wide), MySQL and SeaweedFS;
- **the Pipelines profile controller** (metacontroller): for every Profile
  namespace, a SeaweedFS user of its own, its credentials as the Secret
  `mlpipeline-minio-artifact` in that namespace, and the configuration a run
  there reads (`kfp-launcher`, `artifact-repositories`).

The UI is at `PLATFORM_URL/pipeline/` (the dashboard's menu links it). Runs
run in the owner's namespace as `default-editor`.

## The store (P4-8)

One bucket, `mlpipeline`. Each namespace's own SeaweedFS user may:

| Prefix | |
|---|---|
| `private-artifacts/<namespace>/` | read, write, list. The namespace's pipeline root (`kfp-launcher`): every run's artifacts land here |
| `private/<namespace>/` | read, write, list. For anything else of the namespace's own: **dagship's artifact store goes here** (P4-9) |
| `artifacts/`, `shared/` | read, write, list, for everyone (upstream's policy; not asserted): shared on purpose, never for anyone's private data |
| anything else, another namespace's prefixes included | refused: read, write, delete and list. Creating a bucket, too |

Listing is decided by a bucket policy (below). It lets a namespace list the
bucket's top level, which names the prefixes but none of what is under a
namespace's own.

`verify --smoke` asserts the private rows from inside a namespace, with that
namespace's own credentials, and that a run's artifact lands under its
prefix.

## Our patches (render.sh)

Each asserts what it expects upstream to ship, so a change there fails the
render rather than the cluster.

1. **No Secret in git** (D5). Upstream ships `mlpipeline-minio-artifact`
   (the store's administrator, `minio`/`minio123`) and `mysql-secret` (root,
   no password). `install.sh` makes both with random values instead, and
   MySQL takes its root password from `mysql-secret` in place of upstream's
   `MYSQL_ALLOW_EMPTY_PASSWORD`.
2. **SeaweedFS runs `SEAWEEDFS_IMAGE`** (4.51), as components/kfp does:
   upstream's 4.00 breaks every Spark write, which P4-7 needs.
3. **The bucket policy from KFP 2.18, backported** into the Pipelines
   profile controller (`patches/ensure_bucket_list_policy.py`, verbatim).
   SeaweedFS 4.51 checks `ListBucket` against the bucket, and upstream's
   per-namespace policy grants listing on its object prefixes only. On
   `platform-test`, the second step of a run failed with AccessDenied
   listing its own input. KFP 2.18, which moved to that SeaweedFS, added a
   bucket policy:
   - each namespace may list its own private prefixes and the shared ones;
   - listing another namespace's private prefix is denied;
   - the top level may be browsed.

   It runs on every sync here, not only when a namespace's user is made, so
   the policy comes back if it goes. Drop the backport when
   `KUBEFLOW_DIST_VERSION` brings KFP 2.18 (render fails until then).
4. **Argo CD keeps the volumes and the CRDs** (`Delete=false`) when the
   Application is deleted by hand. They hold every person's runs and
   artifacts. `uninstall.sh` deletes them.
5. **Nothing a controller rewrites is in git** (C12): the aggregated
   `kubeflow-pipelines-edit` and `-view` roles' empty rules.
6. **Stable ConfigMap names**, as components/oauth2-proxy.

## Secrets

Made by `install.sh` when absent, then kept (5.3). Never in git, never
printed or put on a command line.

- `mlpipeline-minio-artifact`: SeaweedFS's administrator (`kubeflow-admin`),
  which the API server, the UI server and the Pipelines profile controller
  use. If it is lost, `up` makes a new one and restarts them; SeaweedFS
  takes the new key at start. The namespaces' own users are unaffected.
- `mysql-secret`: MySQL's root. **MySQL keeps the password it was first
  started with**, so once its volume exists a lost Secret cannot be made
  again: `install.sh` refuses, saying so. Restore the Secret, or delete the
  volume and lose every pipeline and run.

`drift.sh` reports either Secret missing, or one without its keys.

## Accepted, as upstream ships it

- **MLMD is shared.** Its API (`/ml_metadata` on the gateway, which the
  Pipelines UI uses) admits any logged-in person, and holds every
  namespace's executions and artifact URIs. A person can read another
  person's run metadata there. The artifacts themselves stay behind the
  store's walls above. Kubeflow Pipelines has no per-namespace MLMD.
- **The API server trusts `kubeflow-userid` from the mesh**, and takes a
  bearer token from a client without it, which it checks with the API
  server (TokenReview and SubjectAccessReview). So a pod can call it with
  its service account's token, which is how dagship submits (P4-9).
- **Deleting a Profile leaves its pipelines, experiments and runs in
  MySQL.** A namespace of the same name made later sees them again (the
  same person, since a name follows from an email).
- **The images** are upstream's tags, like every distribution image, but
  SeaweedFS's.

## Install, verify, uninstall

- `install.sh` refuses without the dashboard's Profiles. It makes the
  Secrets, applies (Argo CD on a GitOps profile, the files in order
  elsewhere), waits for every workload, and then for each listed person's
  namespace to have its store user and configuration.
- `verify.sh`:
  - every workload rolled out;
  - the two Secrets are not upstream's values, and MySQL refuses root
    without the password;
  - each listed person's namespace has a store user of its own and its
    pipeline root under `private-artifacts/<namespace>/`;
  - through the gateway, a token reaches the UI and the API, and is refused
    another person's runs.
  - `--smoke` makes two Profiles, A and B, each owned by a throwaway service
    account, whose token is then that person's login:
    - the store rows above, from a pod in A with A's credentials;
    - A's owner runs a two-step pipeline (`smoke/`) through the gateway to
      success, with its artifact under A's prefix;
    - B's owner can neither read nor list A's runs.

    The run and its experiment are deleted on exit, since the database
    outlives the namespace.
- `uninstall.sh` removes everything: **every pipeline, run and artifact**.
  That includes the volumes and CRDs Argo CD keeps, the Secrets (the cache
  webhook's certificate too), the workflow controller's Lease, and what the
  Pipelines profile controller put in each namespace. It is refused while a
  later component's Application exists.

## What has gone wrong before

- **A step could not list its own input** with SeaweedFS 4.51 (patch 3).
  My first smoke checks did not see it: they asserted that listing another
  namespace's prefix was refused, which held only because all listing was
  refused. `verify` now also lists A's own prefix.
- **A new namespace's first call was refused** (403) for a moment: its
  bindings reach the API server's authorizer a little after they are made.
  The smoke test retries; a person sees it only in the first seconds after
  their Profile is made.
- **The smoke test's experiment outlived its namespace** in MySQL, so the
  next run's experiment of the same name was refused (409). Each run now
  names its own and deletes it.
