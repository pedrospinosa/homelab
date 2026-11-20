# components/kfp-multi-user

Kubeflow Pipelines in multi-user mode, as the Kubeflow Community
Distribution ships it at `KUBEFLOW_DIST_VERSION`, from
`applications/pipeline/overlays` (KFP `KUBEFLOW_DIST_KFP_VERSION`, 2.18.0
since P4-10; components/kfp keeps `KFP_VERSION`, dagship's nightly's), in
namespace `kubeflow`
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
2. **SeaweedFS is `SEAWEEDFS_IMAGE`** (4.51), checked: KFP 2.18 ships it,
   the image components/kfp overlays on 2.16 (4.00 breaks every Spark write).
3. **The bucket policy on every sync.** SeaweedFS 4.51 checks `ListBucket`
   against the bucket, and the per-namespace policy grants object access
   only (on 2.16.1 the second step of a run failed with AccessDenied listing
   its own input). KFP 2.18's profile controller sets a bucket policy
   (`ensure_bucket_list_policy`), which this backported until P4-10:
   - each namespace may list its own private prefixes and the shared ones;
   - listing another namespace's private prefix is denied;
   - the top level may be browsed.

   Upstream sets it only when it makes a namespace's store user. Here it runs
   on every sync, so the policy comes back if it goes. **It replaces the
   bucket's whole policy**, so no other policy can live on `mlpipeline`: a
   later component that needs one (KServe) puts its own bucket elsewhere.
4. **Argo CD keeps the volumes and the CRDs** (`Delete=false`) when the
   Application is deleted by hand. They hold every person's runs and
   artifacts. `uninstall.sh` deletes them.
5. **Nothing a controller rewrites is in git** (C12): the aggregated
   `kubeflow-pipelines-edit` and `-view` roles' empty rules.
6. **Stable ConfigMap names**, as components/oauth2-proxy.
7. **No v1 pipelines** (`BLOCK_V1_PIPELINES`, new in 2.16.1). dagship
   submits v2 only. v1's cache server keys a step on its template alone,
   cluster-wide, so one person's v1 pod could fill another's v1 cache; with
   no v1 runs there is nobody to fill it for.
8. **Artifacts only through each namespace's own artifact server.**
   Upstream's UI server serves `/pipeline/artifacts/...` with the store
   administrator's key and checks nobody's permission: on `platform-test`,
   one person read another's run output so (the key is in the shared
   MLMD). Here `ARTIFACTS_PROXY_ENABLED` is on, so a request naming a
   namespace goes to that namespace's `ml-pipeline-ui-artifact` (made by the
   Pipelines profile controller, with the namespace's own store user), which
   the namespace's Istio policy opens to its owner and contributors only.
   And the UI server no longer has the administrator's key, so a request
   naming no namespace has nothing to read with. The cost: logs the UI shows
   from Argo's archive (a step whose pod is already gone) no longer load;
   a live pod's logs do, and the UI checks the namespace for those.
9. **Viewers only read Viewers**, checked. A Viewer carries a pod template
   that the viewer controller runs in the namespace: KFP 2.16.1 let
   `kubeflow-view` create them, so a view-only contributor ran a pod of their
   own as the namespace's `default-editor` (seen on `platform-test`; patched
   here until P4-10). KFP 2.18 gives `create`/`delete` to `kubeflow-edit`
   only, which could already make such a pod directly.
10. **Only Kubeflow Pipelines labels a Workflow with a run.** The
    persistence agent reports a Workflow's state to the run its
    `pipeline/runid` label names, wherever the Workflow is: a Workflow made
    in one's own namespace with another person's run id turned that run from
    succeeded to FAILED (seen on `platform-test`). A ValidatingAdmissionPolicy
    (`kfp-run-label`) refuses setting or changing that label to anyone but the
    `kubeflow` namespace's service accounts; a step runs as its namespace's.
11. **The per-namespace user policy on every sync** (`patches/ensure_user_policy.py`,
    asserted equal to upstream's call), not only when the store user is
    made, so a policy that goes is put back. (2.16.1's lacked
    `s3:DeleteObject`; this backported 2.18's until P4-10.)
12. **The gateway serves MLMD's reads only** (`manifests/04-gateway.yaml`,
   an Istio policy refusing every `/ml_metadata` call but `Get*`). The
   Pipelines UI only reads. Through a write, a person could point another
   person's cached step at data of their own (below).
13. **The UI signing key is made by `install.sh`** (Secrets, below), not by
    upstream's one-off Job, which is dropped with its rights.
14. **No `applications.app.k8s.io`.** KFP 2.18 ships kubernetes-sigs'
    Application CRD and one Application describing itself (metadata nothing
    reads). Its plural is Argo CD's, and kubectl resolves `application` to it
    first: installed, it made `kubectl -n argocd get application X` answer
    NotFound, `hl up` included (seen on `platform-test`; every script now
    also names `applications.argoproj.io`).
15. **Cross-namespace cache isolation.** An upstream Kubeflow Pipelines
    weakness in multi-user mode, which upstream defers to KFP 3.0. Closed here
    by two independent walls: `CACHEENABLED=false` on the apiserver and an Istio
    DENY (`ml-pipeline-no-v1-tasks`) on the v1 task API; `verify --smoke` asserts
    the refusal. Exploitation details are withheld here.

## Secrets

Made by `install.sh` when absent, then kept (5.3). Never in git, never
printed, and never on a command line of `install.sh`'s. (Upstream's
cache server and MLMD server take MySQL's password as an argument, which
is visible to the node's processes, not to a Profile's pods: Pod Security
baseline forbids sharing the host's process namespace.)

- `mlpipeline-minio-artifact`: SeaweedFS's administrator (`kubeflow-admin`),
  which the API server, the UI server and the Pipelines profile controller
  use. If it is lost, `up` makes a new one and restarts whatever of them
  started before it (decided from the pods' ages, so a run cut short is
  finished by the next); SeaweedFS takes the new key at start. Three things
  found doing that on `platform-test`, which `up` now handles and `verify`
  asserts:
  - SeaweedFS keeps every key a user was ever given, so the replaced key
    stayed an administrator's. `up` deletes every key of a store user but
    the one its Secret holds; that also removes the extra keys concurrent
    syncs give a namespace's user.
  - SeaweedFS's IAM API, which makes a namespace's store user, keeps the
    keys it read at start, and the new administrator key arrives just after
    (postStart): new Profiles got no store user. `up` restarts SeaweedFS
    until IAM takes the key.
  - The namespaces' own users are unaffected.
- `mysql-secret`: MySQL's root. **MySQL keeps the password it was first
  started with**, so once its volume exists a lost Secret cannot be made
  again: `install.sh` refuses, saying so. Restore the Secret, or delete the
  volume and lose every pipeline and run.

- `ml-pipeline-ui-tensorboard-proxy` (KFP 2.18): the UI server's signing
  key, 32 random bytes in base64url, as upstream's initializer Job would
  write. A lost one is simply made again; it only invalidates open
  TensorBoard links.

`drift.sh` reports a Secret missing, or one without its keys.

## Accepted, as upstream ships it

- **MLMD is shared, and steps write it.** It holds every namespace's
  executions and artifact URIs, and Kubeflow Pipelines has no per-namespace
  MLMD. Through the gateway anyone logged in reads it (the UI's lineage
  views), and the gateway refuses writes (patch 8). But a step writes MLMD
  directly from inside the mesh, as every run's launcher does, so a pod in
  one person's namespace can change another person's records. That is an
  integrity exposure, not only a read: a changed output URI is what a later
  cached step of the other person's would read. Turn caching off
  (`@step(cache=False)` in dagship, KFP's own `enableCache`) for a step
  whose inputs must not be redirected.
- **The API server trusts `kubeflow-userid` from the mesh**, and takes a
  bearer token from a client without it, which it checks with the API
  server (TokenReview and SubjectAccessReview). So a pod can call it with
  its service account's token, which is how dagship submits (P4-9).
- **Deleting a Profile leaves its pipelines, experiments and runs in
  MySQL,** and its objects in SeaweedFS. A namespace of the same name made
  later sees them again (the same person, since a name follows from an
  email).
- **A deleted Profile's store user goes at the next `up`,** with every key
  it was given. Nothing in Kubeflow Pipelines removes it, so until then
  someone who copied the namespace's store credentials keeps using them:
  `verify` fails on it and `hl diff` reports it. Seen on `platform-test`:
  a smoke test's user, deleted before its Profile, was in the store again
  afterwards, and had gathered eight keys, all valid for the next
  namespace of that name. The controller makes a user and a key for any
  namespace without the Secret, which a namespace being deleted is. So the
  user is deleted only once the namespace is gone, and never for one that
  exists: its Secret would keep a key the store no longer knows.
- **Listing the shared prefixes needs no credentials.** KFP 2.18's bucket
  policy allows its listings to any principal, so a pod that reaches the
  store lists the bucket's top level, `artifacts/` and `shared/` without a
  key: names that every logged-in person's pods list anyway. Reading,
  writing, and listing a namespace's prefix are refused (asserted).
- **The images** are upstream's tags, like every distribution image, but
  SeaweedFS's.

### Accepted from 2.18

- **Workflow defaults** (`workflow-controller-configmap`): every Workflow is
  deleted an hour after it ends, and every step retried twice on an Argo
  error (an evicted or deleted pod). The run stays in Pipelines' database;
  its pods, and so their logs, go after the hour, since archived logs are off
  (patch 8). A retried Dispatch Step pod dispatches again, which dagship's
  lifecycle resumes by looking the job up.
- **Argo Workflows v4.1.6** (from v3.7.3) and **metacontroller v4.17.6**
  come with 2.18. Argo's v4 changes (outputs of skipped steps now resolve,
  an output expression evaluating to `nil` fails) concern the templates
  Pipelines generates; dagship's runs and the smoke pass on it.
- **Pipelines' TaskService and v2 cache authorization** stay unauthorized in
  2.18, as upstream's upgrade guide says (deferred to 3.0). No longer accepted
  here: it is a cross-namespace cache-poisoning path, confirmed on
  `platform-test`, and closed — see patch 15 and "what has gone wrong" below.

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

- **The upgrade to KFP 2.18 (P4-10, `KUBEFLOW_DIST_VERSION` 26.10.0), in
  place on `platform-test`:**
  - Upstream ships three of this component's patches (SeaweedFS 4.51, the
    bucket policy, read-only Viewers), so they became checks.
  - Argo CD's sync of the UI was refused (`spec.strategy.rollingUpdate:
    Forbidden`): 2.18 runs it with `Recreate`, and server-side apply leaves
    the rolling-update parameters Kubernetes stored. `install.sh` patches the
    strategy before the sync, as upstream's upgrade note says.
  - The sig-apps Application CRD hid Argo CD's Applications from kubectl
    (patch 14). Deleted by hand there, as pruning is off.
  - The profile controller's image (`alpine/k8s`) has botocore only inside
    the AWS CLI. `install.sh` and `verify.sh` imported botocore alone, failed
    in the pod, and read that as SeaweedFS refusing the administrator's key.
    They now import it as upstream's sync does.
  - 2.18's refusals name the namespace (`hl-smoke-kfp-a`), so the smoke's
    "B gets none of A's artifact" read a correct 403 as a leak: the
    artifact's content is now a token no name contains.
  - 26.10 opens `ml-pipeline` on 8443 from any source, for 2.18's
    PipelineVersion webhook; that webhook runs only with pipelines stored as
    Kubernetes objects, not with MySQL as here, so components/istio strips
    the rule. Accepted from 2.18: the cache image and two init containers are
    pulled from Docker Hub; and the
    profile controller deletes any enabled lifecycle rule on the bucket when
    it makes a store user, as artifact retention is off (none is set here).

- **Cross-namespace cache poisoning (P4-10, confirmed on `platform-test`,
  patch 15).** With a throwaway attacker Profile and victim Profile, a pod in
  the attacker's namespace made the victim's next cached run reuse the
  attacker's executions, hence the attacker's outputs and lineage, across the
  namespace wall. Positive control: the victim's first run, and a control
  Profile's run, were not cached, while two identical runs in one namespace
  do cache-hit. The steps are not written here. Closed by patch 15
  (caching off and the task-path DENY); `verify --smoke` asserts the refusal.
  2.16.1 is the same; upstream defers the authorization to KFP 3.0.
- **The independent review's findings (before merge), each checked on
  `platform-test` first:** the UI's artifact bridge read anyone's artifact
  (patch 8); a Viewer ran a view-only contributor's pod as an editor
  (patch 9); a Workflow labelled with another person's run rewrote its state
  (patch 10); MLMD was writable through the gateway (patch 12); a replaced
  administrator key stayed valid, and IAM refused the new one (Secrets).
  Also: the smoke now asserts the store's other ports, its IAM API through
  S3, requests without credentials, B's refusals by Kubeflow Pipelines with
  B's own namespace as the control, and that A's own delete works (2.16.1's
  policy had none, so "B's object cannot be deleted" proved nothing); its
  run is not cached (a hit wrote nothing under the run's id) and its objects
  are deleted. Not changed: MLMD stays writable by steps (accepted, above).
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
