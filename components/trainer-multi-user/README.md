# components/trainer-multi-user

Kubeflow Trainer v2 and JobSet for the platform profiles, in
`kubeflow-system`: a Profile's people run TrainJobs in their own namespace,
and dagship's Dispatch Step dispatches to Trainer from a pipeline step there.
Spec: P4-7. The standalone profiles' Trainer is `components/trainer`.

| | Version | Why that version |
|---|---|---|
| Kubeflow Trainer | `KUBEFLOW_DIST_TRAINER_VERSION`, v2.2.0 when written | Not chosen here: what the Kubeflow distribution at `KUBEFLOW_DIST_VERSION` installs (D15, P4-2). `render.sh` refuses if a distribution bump moves it. |
| JobSet | `KUBEFLOW_DIST_JOBSET_VERSION`, v0.11.0 | The same. |
| dagship's runtime | tag `v$DAGSHIP_VERSION` | dagship is its source of truth (spec section 4). |

This is one minor version behind `components/trainer` (`TRAINER_VERSION`),
which dagship's Dispatch Step was built against. The Dispatch Step's calls
are checked here on this version (`verify.sh --smoke`).

Runtimes (`ClusterTrainingRuntime`): the distribution's eight and
`dagship-torch`. Only `torch-distributed` and `dagship-torch` have been run
here.

## Who may do what

Nothing of this component names a person. The distribution's
`kubeflow-trainer-edit` and `kubeflow-trainer-view` aggregate into
`kubeflow-edit` and `kubeflow-view` (`components/kubeflow-roles`), which a
Profile binds its owner, its contributors and its `default-editor` service
account to, in that Profile's namespace only.

| Who | In their namespace | Anywhere else |
|---|---|---|
| Owner, edit contributor, `default-editor` (what a pipeline step runs as) | create, patch, watch and delete TrainJobs; read their pods and logs; read runtimes | nothing |
| View contributor | read TrainJobs and runtimes | nothing |
| Anyone | not: JobSets, updating a TrainJob, creating a runtime | not: a `ClusterTrainingRuntime` |

dagship's dispatcher Role (`deploy/kubeflow-trainer/rbac.yaml`) is not
installed: `kubeflow-trainer-edit` grants all of it, and `render.sh` fails if
that stops being true.

## TrainJob pods are outside the mesh

A Profile namespace injects Istio's sidecar into every pod. Through it, the
ranks of a TrainJob do not reach each other:

- they connect pod to pod, on ports no Service declares (the rendezvous
  port, then the backend's own);
- a sidecar sends such traffic in plain text, so the receiving sidecar
  cannot tell which namespace it came from;
- the namespace's Istio policy admits its own namespace by identity, and
  refuses it.

Seen on `platform-test`: rank 1 of a two-node TrainJob connected and read
nothing, until the job timed out.

So `render.sh` labels every pod a runtime makes
`sidecar.istio.io/inject: "false"`. A one-node job did work with the
sidecar (it is a native sidecar, and ends with the job), but one rule for
every job is easier to reason about than one that depends on `numNodes`.

What that costs, and what replaces it:

- **Without a sidecar, Istio's policy no longer walls the pod.** Seen on
  `platform-test`: a pod in another person's namespace read a rank's port.
  `components/dashboard` now puts the NetworkPolicy `outside-the-mesh` in
  every Profile namespace: a pod labelled out of the mesh answers its own
  namespace only. `verify.sh --smoke` asks a rank from another namespace
  (refused) and from its own (answered).
- **A TrainJob pod has no mesh identity.** It reaches the store's S3 port,
  which admits any pod and then asks for the namespace's own credentials
  (`verify.sh --smoke`). A service that admits by mesh identity would
  refuse it; none was tried.
- A person can label their own TrainJob's pods back into the mesh. That
  breaks their own multi-node job and nothing else.

## Files

| Path | What |
|---|---|
| `render.sh` | Regenerates `manifests/` from the distribution and dagship's tag. Needs a dagship checkout with tags (`DAGSHIP_SRC`). Each patch asserts what upstream ships. |
| `manifests/01-crds.yaml` | Trainer's and JobSet's CRDs. Argo CD keeps them when the Application is deleted by hand. |
| `manifests/02-cluster.yaml` | ClusterRoles, bindings, webhook configurations. |
| `manifests/03-trainer.yaml` | The two controllers, in `kubeflow-system` (`components/istio`'s namespace). |
| `manifests/04-runtimes.yaml` | The distribution's runtimes, pods outside the mesh. |
| `manifests/05-dagship.yaml` | `dagship-torch`, pods outside the mesh. |
| `install.sh` | On a GitOps profile, the Application, then waits for both controllers. Elsewhere applies the files in order. |
| `verify.sh` | Below. |
| `uninstall.sh` | Deletes every TrainJob, then the component, CRDs included. Lists the TrainJobs and asks first. |
| `smoke/*.yaml.tmpl` | The smoke tests, rendered with the pinned image by `verify.sh`. |

## verify.sh

Read-only:

- both controllers Available; nine runtimes; every runtime's pods outside
  the mesh;
- for each listed person's namespace, what its `default-editor` must be
  allowed and must be refused, including TrainJobs in every other listed
  person's namespace;
- on a GitOps profile, Argo CD synced and healthy.

`--smoke`, with two throwaway Profiles A and B, walled as `install.sh` walls
a listed person's:

- A's `default-editor` runs a TrainJob that writes, reads back and deletes
  an object under `private/A/` with A's own store credentials; its pod had
  no sidecar;
- two ranks of one TrainJob reach each other on the rendezvous port;
- a pod in B is refused that rank; a pod in A is answered;
- the Dispatch Step's whole lifecycle as A's `default-editor`, from a pod in
  A, on `dagship-torch`;
- B's `default-editor` and owner are refused A's TrainJobs and pod logs; a
  view-only contributor of A reads and cannot create or delete.

`--smoke=heavy` also runs two torch ranks on the stock runtime image
(about 3 GB).

## Not done

- GPU, and any runtime but the two named above.
- dagship's own Dispatch Step end to end from a pipeline (P4-9, which needs
  a dagship release).
