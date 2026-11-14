# Study: sharing the homelab, and how much of Kubeflow to bring

| | |
|---|---|
| Date | 2026-11-14 |
| Question | To share this Kubeflow with peers, is Kubeflow's authentication layer needed? What does Kubeflow ship today, and how much of it should the homelab run? |
| Sources | [kubeflow/community-distribution](https://github.com/kubeflow/community-distribution) at tag `26.10.0` (README, release notes, `common/`, `applications/`), tag `26.03.1` for comparison, the READMEs of `kubeflow/hub`, `kubeflow/katib`, `kubeflow/sdk`, `kubeflow/mlflow-integration`, and dagship `master` (`dagship/sdk/providers/kfp.py`, `pyproject.toml`) |
| Status | Findings and a recommendation. Adopted on 2026-11-14 as P4 and P5 of [spec.md](spec.md), without Workspaces, Katib or Hub. |

## Short answer

Yes. What the homelab runs today is **KFP standalone**, which has no login and
no users: anyone who can reach port 8080 can see, run and delete everything,
and the same is true of the S3 port and the registry.

Kubeflow's answer to sharing is not an add-on to that install. It is a
different way of installing Pipelines, called multi-user mode, that only works
on top of five other pieces: cert-manager, Istio, oauth2-proxy, Dex and
Profiles. Together they give each person a login and a namespace of their own.

## What Kubeflow ships today

The official install is the Kubeflow Community Distribution, formerly
`kubeflow/manifests`. Releases are calendar-versioned, about two a year, with
roughly six months of community support each. The current one is **26.10.0**,
released 2026-11-06.

| Piece | Version in 26.10.0 | What it does | On the homelab today |
|---|---|---|---|
| **Common services** | | | |
| cert-manager | 1.21.2 | Issues the certificates webhooks and TLS need | No |
| Istio | 1.31.3 | The one gateway everything is reached through, plus per-namespace access rules | No |
| oauth2-proxy | 7.15.5 | Checks every request at the gateway for a login or a token | No |
| Dex | 2.46.1 | The login page. Ships with one static user; can delegate to GitHub, Google, LDAP | No |
| Kubeflow roles, user namespace | | The ClusterRoles and the `Profile` that give a user a namespace | No |
| Knative Serving, Eventing | 1.24.0 | Request-driven serving. Only KServe needs it | No |
| **Applications** | | | |
| Kubeflow Dashboard | 2.0.1 | The landing page, namespace picker, Profiles and access management, PodDefaults webhook | No |
| Kubeflow Pipelines | 2.18.0 | Pipelines, in multi-user mode | Yes, but **2.16.0 standalone** |
| Trainer | 2.4.0 (JobSet 0.13.0) | Distributed training, TrainJob. OptimizationJob behind an alpha gate | Yes, v2.3.0 |
| Spark Operator | 2.5.2 | SparkApplication | Planned, P3-1 |
| Workspaces (Notebooks 2.0) | 2.0.0 | Jupyter, VS Code and RStudio in the browser, per user. Default since 26.10 | No |
| Notebooks v1 | 1.11.1 | The old notebooks. Removal scheduled for 27.03 | No |
| Kubeflow Hub | 0.3.18 | Model Registry plus a model Catalog. Formerly "Model Registry". Alpha | No |
| KServe, KServe UI | 0.21.0, 1.1.0 | Model serving | No |
| Katib | 0.19.0 | Hyperparameter tuning. **Deprecated**; its README sends users to Trainer's OptimizationJob | No |
| **Outside the distribution** | | | |
| MLflow integration | `mlflow-kubernetes-plugins`, needs MLflow 3.17 | Makes MLflow Kubeflow's experiment tracker: namespaces become MLflow workspaces, Kubernetes RBAC decides access (KEP-897) | Plain MLflow planned, P3-4 |
| Kubeflow SDK | 0.4+ | One Python client for Trainer, Optimizer, Spark and the Model Registry | Client side |
| Ray (KubeRay) | experimental | | No |

The distribution's own measurement of the whole platform: **4.4 CPU, 12.3 GB
of memory, 65 GB of volumes**. The box has 16 CPUs, 62 GB and 359 GB free, and
the live cluster uses 3.6 GB, so the full platform fits beside it with room
left.

## How the authentication layer works

1. Every request enters through one Istio gateway.
2. Istio asks oauth2-proxy whether the request carries a valid session cookie
   or a bearer token.
3. With neither, the browser is sent to Dex to log in. Dex checks its own
   static users or delegates to GitHub and similar.
4. The gateway forwards the request with the user's identity in the
   `kubeflow-userid` header.
5. Pipelines asks Kubernetes whether that identity may act in the requested
   namespace (a SubjectAccessReview). A user gets that right from their
   `Profile`, which creates the namespace and its role bindings.

Three consequences that matter here:

- **Runs move.** In multi-user mode a pipeline runs in the user's own
  namespace as the `default-editor` service account, not in `kubeflow` as
  `pipeline-runner`.
- **HTTPS is required.** The web apps set Secure cookies, so plain HTTP only
  works on `localhost`. Peers need a real certificate on a real name.
- **Scripts need tokens.** A client outside the cluster, such as `dship
  submit`, has to send a token. The distribution has an overlay for this on
  kind (`m2m-dex-and-kind`) that accepts Kubernetes service account tokens at
  the gateway.

## What dagship needs for it

Read from dagship `master`, not tested against a multi-user cluster:

| Area | State |
|---|---|
| Connection options | The KFP adapter already accepts `namespace`, `existing_token` and `cookies`, passed straight to `kfp.Client`. Whether the CLI exposes them as flags was not checked. |
| Endpoint | Through the gateway the API lives under `/pipeline`. The adapter's log and artifact bridges go through the UI server; whether they work behind the gateway is unknown. |
| Service account | dagship's Trainer RBAC (`deploy/kubeflow-trainer/rbac.yaml`) grants `pipeline-runner` in `kubeflow`. In a user namespace the steps run as `default-editor`, so the grant has to exist per namespace, or come from Kubeflow's own aggregated roles. |
| Artifact store | Run Configs point at `seaweedfs.kubeflow:8333` with one shared credential. Whether a step in a user namespace can reach it through Istio's rules, and with which credential, is unknown. |
| KFP version | dagship's nightly pins KFP 2.16.0. 26.10.0 ships 2.18.0, which has its own upgrade guide (roles, artifact endpoints, cache ownership). 26.03.1 ships 2.16.1. |
| Kubernetes version | The homelab runs 1.33.1 on kind v0.29.0. 26.10.0 is tested on 1.35 to 1.37 with kind 0.33.0. |

This is real work in dagship, and it is work worth having: most Kubeflow
installs outside a laptop are multi-user, and dagship's v1.0 promise is one
Host Provider proven end to end.

## Options

| | What peers get | What it costs |
|---|---|---|
| **A. A login door on what exists** | One shared space behind a login: oauth2-proxy and Dex in front of the standalone KFP UI and MLflow. Everyone sees and can delete everything. | Small. But it is not what Kubeflow means by sharing, the S3 port and registry stay open, and dagship learns nothing from it. |
| **B. Multi-user core** | A login, and a namespace each: cert-manager, Istio, oauth2-proxy, Dex, roles, Dashboard, Profiles, Pipelines in multi-user mode. | Large: six new components, HTTPS, and the dagship work above. |
| **C. B plus what the demo uses** | Trainer, Spark Operator and MLflow usable from each user's namespace, MLflow through the Kubeflow integration so it honours the same logins. | Medium, on top of B. |
| **D. The rest** | Workspaces for notebooks; Hub; KServe with Knative. | Medium each. KServe is the heaviest (Knative alone asks for 1.45 CPU). |

## Recommendation

**Build B, then C, as a third cluster next to the live one. Do it after P3 and
before P4.**

- **A separate cluster, not a conversion.** Add a `platform` profile and build
  the multi-user stack there, with its own ports. Turning the live install
  into a multi-user one in place would replace every Pipelines deployment
  under a database that is in use, with no way back. Built beside it, the
  standalone cluster keeps working until the new one is proven, and is then
  retired (decided 2026-11-14; spec P6).
- **Same contract.** Each piece becomes a component rendered from the
  distribution at one pinned tag, with a `verify.sh`. The login flow, a
  refused request without a token, and one user being unable to read another
  user's namespace are all assertions, including the refusals.
- **Start on 26.03.1, then upgrade to 26.10.0.** 26.03.1 carries KFP 2.16.1,
  so the first bring-up has one unknown, multi-user mode, and not two. The
  move to 26.10.0 is then the first real upgrade exercise for the render,
  diff, apply path, and it is where dagship meets KFP 2.18 on purpose. 26.03
  is near the end of its support window, so it is a starting point only.
- **Bring from D only Workspaces,** and only when a peer asks for notebooks.
  Leave Hub out while the demo uses MLflow's registry, since they overlap.
  Leave KServe until serving is on dagship's roadmap.
- **Skip** Katib (deprecated), Notebooks v1 (being removed), Knative Eventing
  and Ray.

Two things are needed for peers whatever the option:

- **A way in from outside the house.** Tailscale, which the host docs already
  describe but which is not installed. Never a port opened on the router.
- **A name and a certificate.** A DNS name under a domain Pedro owns, pointing
  at the box's LAN or Tailscale address, with a certificate from Let's Encrypt
  by DNS challenge. cert-manager does this and nothing has to be reachable
  from the internet.

And one thing no component fixes: the box is on Wi-Fi at about -72 dBm. A
service other people depend on needs the Ethernet adapter first.

## What this changed in the spec

- Section 2 no longer excludes the Kubeflow platform as a whole. It excludes
  Workspaces, Notebooks v1, Katib, Hub, Knative Eventing and Ray.
- Two new phases: P4, the multi-user core with the demo's tools (options B
  and C), and P5, KServe with Knative. The matching dagship work is tracked in
  the dagship repository.
- Argo CD moved into P4, where it applies the multi-user stack from the first
  component.
- A new P6 cuts over to the multi-user cluster and retires the standalone
  one, so the box ends with one Kubeflow. The standalone install survives
  only as a disposable test profile.
- The earlier public-surface phase is now P7.
- Profiles gained `platform`, with a newer kind and Kubernetes than the other
  two.

## Open questions

1. Who are the peers, and what do they need: to look, to submit runs with
   `dship`, or notebooks too? That decides between B, C and Workspaces.
2. Which identities do they log in with? A static list in Dex is simplest;
   GitHub login avoids handing out passwords.
3. Is there a domain to use for the name, and is Tailscale acceptable?
