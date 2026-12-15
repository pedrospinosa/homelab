# Homelab as Code: spec

| | |
|---|---|
| Status | Approved in PR #1. P0 done; P1 in progress. Section 12 records where the work changed this spec. |
| Date | 2026-11-14 |
| Sources | `kubeflow-platform-study.md` (what sharing needs; at the tag `multi-user-final`), [Homelab as Code](https://claude.ai/artifact/BNtsKvXWG3QrVs9xFbaX22) (inventory and roadmap), [Dagship ML Platform Demo](https://claude.ai/artifact/FHveowfNhKok6Pv56iHLW2) (the proposal whose infrastructure this builds) |
| Facts read from the box | 2026-11-14 |

> **Changed on 2026-12-02: standalone only.** The homelab is one person's test
> area, so the multi-user Kubeflow of P4 and P5 (Profiles, Dex, the Istio
> gateway, Argo CD, KServe on Knative), the cut-over of P6 and decisions D14 to
> D20 no longer describe what this repository builds. Their code is at the git
> tag `multi-user-final`; their requirements and section 12's rows stay below
> as the record of what was built and found. What replaces them is the last
> row of section 12: Kubeflow Pipelines and Argo Workflows as two hosts over
> one set of components, applied by script, with no input outside git.

This document says what "done" means for each phase, P0 to P7, in a form a
reviewer can check line by line. Every requirement has an ID (`P1-5`). A phase
is finished when its requirements are met, its tests pass, and a code review
has compared the change against those IDs (section 7).

## 1. Goal

Rebuild the homelab from git.

- **Host layer:** every setting on the MacBook comes from a script in
  `t2-mac-ubuntu-server`, or is a documented manual step where a script is
  impossible (firmware, OS install, router).
- **Platform layer:** from a clean clone of this repository, one command
  builds the kind cluster and everything on it, a second command proves it
  works, and the same two commands work on any Linux host with Docker.
- **Demo pieces:** Spark Operator, the Spark image, Redis and MLflow from the
  demo proposal arrive as components of the platform layer, never applied by
  hand first.
- **Sharing:** peers can log in and work in a namespace of their own, on a
  multi-user Kubeflow built the same way, and later serve models from it.
- **One platform at the end.** The multi-user Kubeflow is built beside today's
  standalone one, proven, and then replaces it. Today's cluster is retired in
  P6. Two Kubeflows run side by side only in between.

## 2. Not in scope

- The demo's workflow, MLflow helper, Feast repository and lineage check
  (demo steps 1, 6, 7, 8). Those are user code and live with the demo.
- The `spark-operator` delegate in dagship (demo steps 9 and 10).
- From Kubeflow: Workspaces and Notebooks v1, Katib (deprecated upstream),
  Kubeflow Hub (it overlaps MLflow's registry, which the demo uses), Knative
  Eventing and Ray. The reasons are in the study.
- GPUs. The box has none. A step that needs one leaves through a dagship
  Delegate Provider, such as Vertex, which is dagship work. Serving here is
  CPU only.
- Terraform or OpenTofu, host autoinstall, Ansible.
- megafllex's containers on the same box.

## 3. Decisions

Agreed on 2026-11-14:

| # | Decision |
|---|---|
| D1 | Two repositories, split by layer. `t2-mac-ubuntu-server` keeps the host. A new `dagship-io/homelab` takes `k8s/`, the Trainer kit and every new component. |
| D2 | Render, commit, apply. Upstream YAML or a chart is rendered at a pinned version and committed. Clusters only ever receive committed files. Helm renders; it is never installed in a cluster. |
| D3 | One contract per component: `render.sh`, `install.sh`, `verify.sh`, `uninstall.sh`. |
| D4 | Scripts apply the standalone clusters (P0 to P3), and drift there is caught by a `diff` command. From P4, Argo CD applies the multi-user stack (D19). |
| D5 | No secrets in git. `install.sh` creates them. |
| D6 | The host stays bash. |
| D7 | Both repositories are private for now. Visibility is Pedro's to change. |
| D14 | Sharing means Kubeflow's multi-user stack: cert-manager, Istio, oauth2-proxy, Dex, Profiles, the Dashboard, and Pipelines in multi-user mode. A login in front of the standalone install is not enough. |
| D15 | From Kubeflow, bring the multi-user core, Trainer, Spark Operator, MLflow through the Kubeflow integration, and then KServe with Knative. Not Workspaces, Notebooks v1, Katib or Hub. |

New in this spec, open to objection in review:

| # | Decision | Why |
|---|---|---|
| D8 | The entry point is a bash script, `./hl`, not a Makefile. A thin Makefile forwards to it. | `make` is not installed on the box, and installing it needs root. The platform layer's rule is that nothing after `scripts/05-k8s-host.sh` needs root. |
| D9 | Profiles. Every script takes a profile that names the cluster and its host ports. `homelab` is the live cluster. `test` is a second kind cluster on the same box with shifted ports. | This is what makes the work testable without tearing down the live cluster (section 6). |
| D10 | No script changes kubectl's current context. Each one passes `--context kind-$CLUSTER_NAME`. | With two clusters on one box, a script that relies on the current context will eventually act on the wrong one. The Trainer kit does this today (`kubectl config use-context kind-homelab`). |
| D11 | Destroying a long-lived cluster needs a flag that no default supplies: `--yes-destroy-live`. This protects `homelab` until P6 and `platform` from P4 on. | `down` on such a profile discards a KFP database and an artifact store that people use. |
| D12 | Tools the platform layer needs (kind, kubectl, helm, kubeconform, shellcheck) are fetched pinned and checksummed into `~/.local/bin`, the way `k8s/up.sh` already does for kind and kubectl. | Same rule as D8: no root. |
| D13 | One phase is one or more pull requests against `master`. Pedro merges. | Matches how dagship and the host repository are run, and gives each phase its review point. |
| D16 | The multi-user stack is built as a separate cluster, the `platform` profile, not by converting the live one. | Converting in place replaces every Pipelines deployment under a database in use, with no way back. Built beside it, the old cluster keeps working until the new one is proven (D20). |
| D17 | The multi-user stack is rendered from the Kubeflow Community Distribution at one pinned tag. First 26.03.1, then an upgrade to 26.10.0 inside the same phase. | 26.03.1 carries KFP 2.16.1, the version dagship pins, so the first build has one unknown and not two. The upgrade is then the first real test of render, diff, apply, and it is where dagship meets KFP 2.18. 26.03 is near the end of its support window, so it is a starting point only. |
| D18 | Models are written through MLflow and read by KServe straight from the store. | MLflow's proxied artifacts keep write credentials in one pod. KServe has no MLflow URI; it reads `s3://`. So each user namespace gets a read-only credential for the model prefix, and nothing else changes in the MLflow design. |
| D19 | Argo CD applies the `platform` clusters, starting in P4. It was the last phase and optional; it moved forward on 2026-11-14. | The multi-user stack is about ten components with strict ordering and an upgrade inside the phase, and it becomes the one cluster other people depend on. That is the job a GitOps controller exists for, and the homemade part of this plan is exactly that job. What is in git does not change: the same rendered manifests, the same `verify.sh`. Only who applies them does. |
| D20 | One long-lived cluster at the end. Once the multi-user cluster is proven (P6-1), clients move to it and the standalone cluster is deleted. Agreed 2026-11-14. | Keeping two Kubeflows means two of everything to patch, back up and explain, and the robust one is the one being built. The standalone install survives only as the disposable `test` profile, because that is the shape dagship's nightly CI runs. |

## 4. Repositories and the boundary

```
dagship-io/homelab                      t2-mac-ubuntu-server (host only)
  hl                 entry point          scripts/01-t2-kernel.sh
  Makefile           forwards to hl       scripts/02-network.sh
  versions.env       every pin            scripts/03-cleanup.sh
  profiles/                               scripts/04-network-recovery.sh
    homelab.env  test.env  platform.env   scripts/05-k8s-host.sh
    argo.env
  cluster/                                scripts/06-wifi-tuning.sh
    kind.yaml.tmpl                        scripts/07-kind-autostart.sh   (P2)
    up.sh  down.sh  recover.sh            scripts/check.sh               (P0)
  components/
    ORDER            install order
    kfp/  trainer/
    spark-operator/  redis/  mlflow/      (P3)
    cert-manager/  istio/  oauth2-proxy/  scripts/09-tailscale.sh        (P4)
    dex/  kubeflow-roles/  dashboard/
    kfp-multi-user/  trainer-multi-user/  (P4)
    spark-operator-multi-user/  mlflow-multi-user/  (P4)
    redis-multi-user/                     (P4)
    knative-serving/  kserve/             (P5)
    argocd/                               (P4)
    argo-workflows/                       (the argo profile)
  images/
    spark/  mlflow/                       (P3)
    mlflow-kubeflow/                      (P4)
  lib/               what every script sources; hl diff's normaliser
  tests/
    lint.sh  e2e/  negative.sh  fixtures/
  docs/
    spec.md  kind.md  kubeflow-pipelines.md
```

**The boundary is one line.** The host repository installs Docker and a
systemd unit. The unit runs `cluster/recover.sh` from a checkout of the
platform repository, whose path is set in `/etc/default/homelab-kind`. The host
repository knows nothing about Kubeflow.

**The Trainer component renders from upstream alone.** dagship's
`dagship-torch` runtime is dagship's to install; the Role that lets a pipeline
step run a TrainJob is the component's own (decided 2026-12-08).

## 5. Contracts

These are normative. A component or script that does not follow them fails
review.

### 5.1 `versions.env`

- **C1.** Every version, tag, digest and checksum is defined here and nowhere
  else. Each has a comment with its upstream URL.
- **C2.** Downloaded binaries carry a SHA-256, and the download is refused on
  mismatch.
- **C3.** `tests/lint.sh` fails if a pinned version string appears in any
  hand-written file other than `versions.env`. Rendered and recorded files are
  exempt (`manifests/`, `tests/fixtures/`, the e2e workflow rendered from
  dagship's sdist), and so is Markdown: a component README must say which
  version it runs and why (5.3).

### 5.2 Profiles

A profile is a file of variables. Scripts read the one named by `-p` or
`HL_PROFILE`. There is no default for destructive verbs.

| | `homelab` (live) | `test` | `platform` (P4) | `argo` |
|---|---|---|---|---|
| `CLUSTER_NAME` | `homelab` | `homelab-test` | `homelab-kf` | `homelab-argo` |
| What runs | KFP standalone, the demo | the same, disposable | multi-user Kubeflow | standalone Argo Workflows with argo-server, disposable |
| API server | 127.0.0.1:6443 | 127.0.0.1:16443 | 127.0.0.1:26443 | 127.0.0.1:56443 |
| KFP UI | 8080 | 18080 | through the gateway | none |
| seaweedfs S3 | 8333 | 18333 | not published | 58333 (its own) |
| NodePort 30888 (MLflow in P3) | 8888 | 18888 | through the gateway | none |
| NodePort 32746 (reserved, argo-server) | 2746 | 12746 | not reserved | 52746, argo-server (plain HTTP, client auth) |
| Gateway, HTTPS and HTTP | 443 and 80 bound, nothing behind them | not bound | 8443 and 8880, see Q4 | not bound |
| Gateway on the node (kind's `containerPort`) | the node's own 443 and 80 | none | NodePorts 30043 and 30008, the Istio gateway's (P4-2) | none |
| Kubernetes, kind | 1.33.1, v0.29.0 | same | what the pinned distribution tag is tested on: 1.36.1, v0.32.0 for 26.03.1 (`TOOLS=platform`); kept for 26.10.0, which tests 1.35 to 1.37 (a deviation: spec 12, P4-10) | the platform tools (`TOOLS=platform`): Argo v4.1 tests 1.34 and 1.36 |
| Registry | shared `kind-registry` on :5001 | same | same | same |

The `platform` profile is tested on a fourth, disposable cluster with the same
settings and shifted ports (`platform-test`), exactly as `test` stands in for
`homelab`.

The `argo` profile is outside the phases: a disposable cluster with standalone
Argo Workflows and `argo-server` (`components/argo-workflows`), and nothing
else, for dagship's Argo adapter, which talks to the Argo Server API and so
cannot be tested on a cluster where Kubeflow Pipelines bundles only the
controller. Its ports are the next band up from `ci`'s (4xxxx).

After P6 the `homelab` column is gone: its cluster is deleted and its profile
file removed. `platform` is the one long-lived profile, `platform-test` its
disposable twin, and `test` stays as a disposable standalone KFP for checking
dagship against the same setup its nightly CI uses.

- **C4.** `cluster/kind.yaml.tmpl` is today's `k8s/kind/cluster.yaml` with only
  the name, the node image, the host ports and the gateway's node ports
  templated (the node side of the gateway's mappings: the node's own 80 and
  443 for the standalone profiles, the Istio gateway's NodePorts for the
  platform ones, which lint checks against its Service). Comments are kept,
  except that those naming a version point at `versions.env` (C3). The 80/443
  mappings sit between `hl:gateway` markers and are dropped for a profile with
  no gateway ports, as `test` has none. Any other mapping whose host port the
  profile sets empty is dropped, and a port the profile does not set at all is
  an error. The blocks between `hl:platform` markers (the API server's
  service-account issuer and a second worker, as Kubeflow tests its
  distribution) are kept only for `TOOLS=platform`.
- **C5.** Rendering the template with the `homelab` profile gives a file whose
  parsed YAML equals today's `cluster.yaml`.

### 5.3 Components

Each `components/<name>/` has:

| File | Must | Must not |
|---|---|---|
| `render.sh` | Regenerate `manifests/` from the pinned upstream. Write a "Rendered by ... @ version. Do not edit." header on each file. Give byte-identical output when run twice. | Touch a cluster. |
| `manifests/` | Hold the exact YAML that is applied, numbered in apply order. Include our own patches, already merged in. | Be edited by hand. Contain a Secret we generate. |
| `install.sh` | Apply `manifests/` with server-side apply, wait for each rollout, exit non-zero on failure. Be safe to run again. Create any Secret it needs if absent, and keep it if present; one copied from a source outside the repository (a file, another component's Secret) may instead follow that source on every run. | Fetch manifests from the network. Prompt. |
| `verify.sh` | Print one `ok` or `FAIL` line per assertion and exit 1 if any failed. Be read-only unless given `--smoke`. | Leave anything behind. Smoke resources are labelled `homelab.dagship.io/smoke=true` and removed on exit. |
| `uninstall.sh` | Remove what `install.sh` added. Ask first unless `--yes`. | Run against the live profile without `--yes-destroy-live`. |
| `README.md` | Say what it is, which version, why that version, and what has gone wrong before. | |
| `drift.sh` (optional) | Check the objects `install.sh` creates instead of committing (Secrets, D5): exit 0 as install would leave them, 1 if not, with a line saying which. `hl diff` runs it. | Change anything. |

- **C6.** `components/ORDER` lists every component in install order. A
  profile names the ones it installs. `hl up` installs those in that order,
  and `hl down` is the only thing that removes them all.
- **C7.** Verification includes refusals. Where a component grants
  permissions, `verify.sh` also asserts what must be refused, as the Trainer
  kit's does today.
- **C8.** Known exception to D5: KFP's upstream manifests ship
  `mlpipeline-minio-artifact` and `mysql-secret` with public default
  credentials, and those appear in the rendered YAML. `components/kfp/README.md`
  says so and says they must change before any use beyond a lab.

### 5.4 Images

Each `images/<name>/` has a `Dockerfile`, a `build.sh` and a `verify.sh`.

- **C9.** `build.sh` builds for `linux/amd64` on the box (never emulated),
  tags `localhost:5001/<name>:<version from versions.env>`, pushes to the
  local registry, and skips the build when that tag already carries the same
  source hash label.
- **C10.** No image build needs a private repository: `spark` takes dagship
  from the PyPI wheel at `DAGSHIP_VERSION`, and a workflow's image is baked
  on a public base (`WORKFLOW_BASE_IMAGE`).

### 5.5 The entry point

```
./hl -p <profile> <verb>

render        run every component's render.sh
lint          tests/lint.sh (no cluster)
up            registry, cluster, images, components in ORDER
down          delete the cluster (registry kept)
verify        every verify.sh; --smoke also runs workloads
e2e           tests/e2e (section 6, T3)
diff          committed manifests vs the cluster; exit 0 none, 1 drift
status        nodes, deployments, endpoints
recover       cluster/recover.sh (P2)
registry-gc   list unreferenced images; --apply deletes them (P2)
```

- **C11.** Every verb is safe to run again after an interruption. The link to
  the box drops often, so a half-finished run is the normal case.
- **C12.** `diff` uses `kubectl diff --server-side` and treats a documented
  list of fields that controllers rewrite as not drift.
- **C13.** On a profile with `GITOPS=1`, three things change and nothing else.
  `install.sh` creates the component's Secrets if absent, applies its Argo CD
  Application, and waits until it is synced and healthy. `diff` reports each
  Application's sync status. `uninstall.sh` deletes the Application. A
  component's `manifests/`, `render.sh` and `verify.sh` are the same files on
  every profile.

## 6. How this is tested

The question was how to test it at all, given one box with a live cluster on
it. The answer is a second cluster. The live cluster uses about 3.6 GB of
62 GB, and the disk is 18% full, so a `homelab-test` cluster with shifted
ports runs beside it. Everything destructive happens there. The live cluster
is only ever adopted in place.

| Level | What it proves | How | Where |
|---|---|---|---|
| **T0** Static | Scripts parse, YAML is valid Kubernetes, pins are in one place, no secret is committed | `./hl lint`: `shellcheck`, `bash -n`, `kubeconform` with CRD schemas on `manifests/`, the C3 pin check, a scan for `kind: Secret` outside the C8 allowlist | Laptop, box, GitHub Actions on every PR |
| **T1** Render reproducibility | What is committed is what the pins produce | `./hl render && git diff --exit-code` | Box; GitHub Actions weekly and on demand |
| **T2** Clean-room rebuild | A clean clone builds everything | `./hl -p test down --yes && ./hl -p test up && ./hl -p test verify --smoke`, from a fresh clone in a temporary directory | Box, test cluster |
| **T3** End to end | A real dagship workflow runs on what was built | `./hl -p test e2e`: bake the iris image, compile with the pinned `dship` (via `uvx`, checked working on the box), submit to the profile's KFP endpoint, wait, fetch outputs, compare with a local run | Box, test cluster |
| **T4** Idempotency | A second `up` changes nothing | `./hl -p test up` again, then `./hl -p test diff` exits 0 | Box, test cluster |
| **T5** Negative | `verify.sh` actually fails when things are broken | `tests/negative.sh`: for each component, break one thing (scale a deployment to 0, delete a RoleBinding, delete a NodePort Service), assert `verify` fails, then restore with `up` | Box, test cluster |
| **T6** Live adoption | The live cluster matches git, without a rebuild | `./hl -p homelab diff`, review the output in the PR, `./hl -p homelab up`, `verify`, `e2e` | Box, live cluster. Never `down`. |
| **T7** Reboot (P2) | The cluster returns unattended | Four stages, section 8 P2 | Box, test then live |
| **T8** GitOps (P4) | A commit reaches the cluster, and only through git | Bootstrap from nothing; a commit that changes one ConfigMap reaches the cluster and `verify` still passes; a manual `kubectl edit` is reported as out of sync and reverted on the next sync; reverting the commit restores the old value | Box, `platform-test` |
| **T9** Isolation (P4, P5) | Logins and namespaces actually separate people | As two test users: no session redirects to the login page; no token is refused; a valid token for user A cannot list, submit to or read from user B's namespace; the upstream default user cannot log in | Box, `platform-test` then `platform` |

**What is not testable here, and what stands in for it:**

- **A host reinstall.** There is no second MacBook. The host scripts get
  shellcheck and `scripts/check.sh`, a read-only report of whether the box
  matches what the scripts would produce.
- **A stranger's machine.** Until P7, "clean clone" means a fresh clone on
  the same box. P7 adds a GitHub Actions run on a hosted runner, which is the
  first machine that has never seen this setup.
- **Real peers.** T9 uses two test users created for the test. A real peer
  logging in from outside the house is checked once, by hand, at the end of P4.
- **A GPU.** None on the box, so GPU serving and GPU training are never
  exercised here.
- **Heavy pulls.** The 3 GB torch image is not pulled into the test cluster
  by default. Trainer's 2-node torch smoke runs only with `--smoke=heavy`.
- **Cross-host networking.** One worker node, so never exercised.

**Evidence.** Each phase PR's description carries, for every test level the
phase lists: the command, pass or fail, duration, and the output in a
collapsed block. A test that could not run is listed as not run, with the
reason.

## 7. Phase gate

Every phase goes through the same five steps.

1. **Build** on a branch `p<n>-<slug>`.
2. **Test.** Run the levels the phase lists. Put the evidence in the PR.
3. **Review.** A reviewer that has seen only the diff and this spec checks
   two things and writes its findings into the PR:
   - **Spec:** each requirement ID of the phase is met, not met, or deviated.
   - **Standards:** the contracts in section 5, plus the house style of the
     existing scripts (a header that says what and why, `set -euo pipefail`,
     the `err`/`info`/`ok` helpers, comments that give the reason).
4. **Fix or record.** Findings are fixed, or listed in the PR as accepted
   deviations. If reality differs from this spec, the spec changes in the same
   PR and section 12 gets a line.
5. **Merge.** Pedro merges. The next phase starts from merged `master`.

**Only Pedro can:** run `sudo` on the box, merge, change router settings,
reboot the box, add a deploy key, change repository visibility. Each phase
lists what it needs from him.

## 8. Phases

Effort uses the proposal's scale: S is about one evening, M two or three, L
five or six.

### P0. Freeze what exists (S)

| ID | Requirement |
|---|---|
| P0-1 | `t2-mac-ubuntu-server` PR #11 is merged. The watchdog and Wi-Fi settings running on the box are on `master`. |
| P0-2 | `dagship-io/homelab` exists and is private. The Trainer kit is committed as `components/trainer/`, **unchanged**, in one import commit, so history records exactly what was running on 2026-11-14. The directory on the box becomes a checkout of the repository. |
| P0-3 | The box uses `/etc/netplan/90-t2-server.yaml`, written by the current `scripts/02-network.sh` and applied with `netplan try`. `00-network.yaml` is removed after the new file is confirmed. |
| P0-4 | The cause of avahi being absent is found (a bug in `scripts/03-cleanup.sh`, or the script was not re-run) and fixed in the script if it is a bug. `avahi-daemon` runs and `homelab.local` resolves from the laptop. |
| P0-5 | `scripts/check.sh` in the host repository reports, per script, `ok` or `DRIFT`, and exits 1 on drift. It changes nothing. Without root it reports what it could not read as `unknown`. |
| P0-6 | The `ufw` rules and the sshd drop-in are read once and written into the host docs, without secrets. |

- **Tests:** T0 on both repositories. `check.sh` exits 0 on the box. The
  imported `verify.sh` passes from the new checkout. `ping homelab.local` from
  the laptop. SSH still works after P0-3.
- **Needs Pedro:** merge PR #11. Run `scripts/01` (the t2 apt key had
  drifted), `scripts/02` (it asks for the Wi-Fi password) and `scripts/03`
  with sudo. Three read-only sudo commands for P0-6.
- **Risk:** P0-3 changes the network config on a Wi-Fi-only box. `netplan try`
  reverts by itself after 120 s without confirmation, and the watchdog is a
  second net. Do it when someone can reach the keyboard.

### P1. One repository builds the cluster (M)

| ID | Requirement |
|---|---|
| P1-1 | The layout in section 4 exists. `k8s/` moves from the host repository with its history (`git subtree split`). The host repository drops `k8s/`, and docs 10 and 11 move here or link here. |
| P1-2 | `versions.env` meets C1 to C3 and holds kind, kubectl, the node image digest, KFP, Trainer, JobSet, the registry image, `DAGSHIP_VERSION`, and the tool pins of D12. |
| P1-3 | The two profiles exist and meet C4 and C5. |
| P1-4 | `cluster/up.sh` and `down.sh` are profile-aware and meet D10 and D11. Registry wiring applies to every node of the profile's cluster. |
| P1-5 | `components/kfp/` renders the two KFP kustomizations, with today's overlays, into committed manifests. **`./hl -p homelab diff` against the live cluster shows no drift**, which proves the move changed nothing. |
| P1-6 | `components/trainer/` follows section 5: explicit context, profile-aware, `rbac.yaml` and `dagship-torch.yaml` taken from dagship at the pinned tag, the three smoke tests behind `--smoke`. |
| P1-7 | `images/dagship-runner/` meets C9 and C10. (Removed 2026-12-03: section 12.) |
| P1-8 | `./hl` implements `render`, `lint`, `up`, `down`, `verify`, `e2e`, `diff`, `status`. The Makefile forwards. |
| P1-9 | A GitHub Actions workflow runs T0 on every PR, and T1 weekly and on demand. |
| P1-10 | `tests/e2e/` implements T3 with the iris example. |
| P1-11 | `tests/negative.sh` implements T5 for `kfp` and `trainer`. |
| P1-12 | The README takes a reader from a clean clone to a verified cluster. |

- **Tests:** T0, T1, T2, T3, T4, T5 on the test cluster. Then T6 on the live
  cluster.
- **Done when:** a fresh clone rebuilds the *test* cluster and passes `verify
  --smoke` and `e2e`, and the live cluster passes `diff`, `verify` and `e2e`
  untouched. This is also the demo's step 0.
- **Changed from the roadmap page:** it said `make down && make up` on the
  cluster. That now happens on the test cluster. Rebuilding the live cluster
  from scratch is optional and Pedro's call, because it discards the KFP
  database and artifacts.
- **Needs Pedro:** merges in both repositories.
- **Risk:** the live cluster was created with client-side `kubectl apply -k`.
  The first server-side apply over it can report field-manager conflicts.
  The adoption run uses `--force-conflicts` once, and the PR shows the diff
  before and after.

### P2. Survive a reboot unattended (M)

| ID | Requirement |
|---|---|
| P2-1 | `cluster/recover.sh` brings a stopped cluster back: wait for Docker, start the nodes, wait for the kubelet, and only if the API server is still not ready after a set time, remove the dead sandboxes of the four static control-plane pods, then wait for `/readyz` and for every deployment. On a healthy cluster it changes nothing. It never removes a sandbox of any other pod. |
| P2-2 | `scripts/07-kind-autostart.sh` in the host repository installs `homelab-kind.service`: oneshot, after `docker.service`, runs `recover.sh` as the normal user, with a timeout. Like `scripts/04`, it does not enable the unit without asking. |
| P2-3 | The registry container runs with delete enabled, with its volume kept. `./hl registry-gc` lists every image tag that no pod spec in any profile's cluster and no line of `versions.env` refers to. It deletes only with `--apply`. |
| P2-4 | The "cluster does not survive a reboot" section of the docs is replaced by what now happens, including what the watchdog's reboot does to the cluster. |

- **Tests, T7 in four stages:**
  1. Test cluster: `docker stop` both nodes, run `recover`, expect ready.
  2. Test cluster: `docker kill` both nodes to leave dead sandboxes, run
     `recover`, expect ready and expect only control-plane sandboxes removed.
  3. Live cluster: `systemctl start homelab-kind.service` on a healthy
     cluster, expect no change.
  4. One real reboot at a time Pedro picks. From the laptop, with no SSH
     session, `http://homelab:8080/apis/v2beta1/healthz` returns 200. Then
     `./hl -p homelab verify`.
- **Needs Pedro:** sudo for `scripts/07`. The reboot. A yes before
  `registry-gc --apply` removes the 18 old `axl-*` repositories, which cannot
  be undone.
- **Risk:** stage 4 takes down megafllex's containers too. They come back on
  their own only if their restart policy says so.

### P3. Demo components as code (S, on top of the demo's own steps)

Each row is the infrastructure half of a demo step. The step's check becomes
the component's `verify.sh`.

| ID | Demo step | Requirement | `verify.sh` asserts |
|---|---|---|---|
| P3-1 | 2 | `components/spark-operator/`: the chart rendered with pinned `helm template`, operator watching `kubeflow`, a `spark-driver` ServiceAccount, a Role letting `pipeline-runner` manage SparkApplications and read pod logs. | `pipeline-runner` can create SparkApplications and cannot do what C7 lists. With `--smoke`: spark-pi reaches `COMPLETED`. |
| P3-2 | 3 | `images/spark/`: `apache/spark` (`apache/spark-py` ended at 3.4) plus the `hadoop-aws` and AWS bundle versions that match its Hadoop, dagship and `mlflow-skinny`. | With `--smoke`: a SparkApplication reads CSV from `s3a://mlpipeline/raw/` and writes parquet, path-style, microsecond timestamps. |
| P3-3 | 4 | `components/redis/`: one Deployment and Service, no persistence, since `materialize` rebuilds it. | Ready, and a set then get round trip from a pod in `kubeflow`. The Feast read stays in the demo. |
| P3-4 | 5 | `images/mlflow/` (MLflow plus boto3) and `components/mlflow/`: namespace `mlflow`, one Deployment with `Recreate`, SQLite on a PVC, artifacts proxied to `s3://mlpipeline/mlflow`, a ClusterIP Service, NodePort 30888. `install.sh` creates the S3 credentials Secret by copying KFP's. | The proposal's four checks: a run, artifact and registered model survive a pod restart; a dataset with an `s3://` source reads back; `boto3` imports in the image; a pod in `kubeflow` logs a run through the Service DNS name. |
| P3-5 | | `components/ORDER` and both profiles include the new components. `tests/negative.sh` covers them. The idle memory and CPU of the full stack are measured and written into the README. | |
| P3-6 | | The README states the line between this repository and the demo: platform here, workflow there. | |

- **Tests:** T0 to T5 on the test cluster with every component. Then T6 on the
  live cluster.
- **Done when:** `./hl -p homelab up && ./hl -p homelab verify --smoke` gives
  the demo everything its step 7 needs, and nothing was applied by hand.
- **Inherited risks,** from the proposal's "still to verify": recent MLflow
  may reject requests whose `Host` is the Service DNS name or `homelab:8888`;
  the official MLflow image may lack `boto3`; the s3a jars must match the
  image's Hadoop exactly. Each is settled inside the row that owns it, and the
  finding goes into that component's README.
- **Order:** P3 runs inside the demo's steps 2 to 5, one PR per component, so
  it can start as soon as P1 is merged.

### P4. Multi-user Kubeflow, applied by Argo CD (L, plus M for Argo CD, plus dagship work)

The background, the component list and the reasons are in
`kubeflow-platform-study.md` (at the tag `multi-user-final`).

| ID | Requirement |
|---|---|
| P4-1 | The `platform` and `platform-test` profiles exist. Their kind config reserves the gateway's ports at creation, since kind cannot add them later. |
| P4-2 | One component each, rendered from the Community Distribution at `KUBEFLOW_DIST_VERSION`: `cert-manager`, `istio` (the distribution's default mode, with the oauth2-proxy overlay), `oauth2-proxy` (the overlay that accepts Kubernetes service account tokens on kind), `dex`, `kubeflow-roles`, `dashboard` (with Profiles), `kfp-multi-user`. |
| P4-3 | The upstream default user and password never exist on the cluster. Users come from a file that is not in git, or from GitHub login. `verify.sh` asserts the default login fails. |
| P4-4 | One `Profile` per peer, created from the same untracked list. The list holds email addresses, so only an example file is committed. |
| P4-5 | The gateway serves HTTPS on a DNS name under a domain Pedro owns, with a **wildcard** certificate that cert-manager gets from Let's Encrypt by DNS challenge. The private key and the DNS API token never enter git. HTTP redirects to HTTPS. |
| P4-6 | Peers reach the box over Tailscale. `scripts/09-tailscale.sh` in the host repository installs it. No port is opened on the router. |
| P4-7 | From a user's namespace, the demo's tools work: Trainer, Spark Operator, and MLflow installed with the Kubeflow integration (`mlflow-kubernetes-plugins`), so that an MLflow workspace is a namespace and Kubernetes RBAC decides who reads it. |
| P4-8 | How a step in a user namespace reaches the artifact store is decided, written down, and asserted: it can read and write its own prefix and cannot read another user's. |
| P4-9 | **dagship is proven on it.** With a token and a namespace, `dship submit`, `status`, `logs` and `outputs` work through the gateway for the iris workflow, as each of two users. Whatever dagship needs for this is tracked as an issue in `dagship-io/dagship`, and this phase is not done until a pinned dagship release passes. |
| P4-10 | **The upgrade.** `KUBEFLOW_DIST_VERSION` moves from 26.03.1 to 26.10.0 by render, reviewed diff, apply, following upstream's upgrade notes. `verify`, `e2e` and T9 pass afterwards. What broke is written into the component READMEs. |
| P4-11 | The idle memory and CPU of the stack are measured and written into the README. |
| P4-12 | `components/argocd/`: Argo CD pinned and rendered like any other component. It is the one component on a `GITOPS=1` profile that a script applies directly; it does not manage itself. |
| P4-13 | One Application per component, pointing at `components/<name>/manifests`, using server-side apply, with pruning off at first. The Applications and their sync waves are **generated** from `components/ORDER` and the profile, so the install order still has one source (C6). |
| P4-14 | Argo CD reads the private repository with a read-only deploy key that `install.sh` stores as a Secret. The key never enters git. |
| P4-15 | `platform-test` follows the branch under test and syncs automatically. `platform` follows `master` and syncs only on request, after the diff Argo CD shows has been read. That is how P4-10's "reviewed diff, apply" is carried out. |
| P4-16 | The Argo CD UI is reached by port-forward over SSH. It is not published through the gateway in this phase. |

**Order inside the phase.** P4-12 to P4-14 come first, on `platform-test`,
with cert-manager as the first component Argo CD applies. Every later
component of P4 and P5 arrives as an Application. Nothing in the multi-user
stack is ever applied with `kubectl apply` by hand or by `install.sh`
directly.

- **Tests:** T0 to T5 and T8 on `platform-test`. T9. `e2e` as two users. Then
  the same on `platform`, and one login by a real peer from outside the house.
- **Done when:** two people can log in over HTTPS, each sees only their own
  namespace, each can run the iris workflow with `dship`, the stack has been
  upgraded once, and every one of those changes reached the cluster from a
  merged commit through Argo CD.
- **Needs Pedro:** the list of peers (Q5: GitHub login). The domain and a
  Cloudflare API token (Q6). The Tailscale login. A GitHub OAuth app for Dex.
  A read-only deploy key added to the repository on GitHub. Merges, here and
  in dagship. The box stays on Wi-Fi: an Ethernet adapter was ruled out on
  2026-11-15, so the link's quality is a standing risk for peers.
- **Risks:**
  - Argo CD is new here, and it arrives in the largest phase. It is brought
    up first and alone, with one small component, before anything depends on
    it. If it turns out to cost more than it saves, C13 means falling back is
    a profile setting: with `GITOPS=0` the same components install by script.
  - The dagship side is read from code, not tested. The open points are the
    service account steps run as (`default-editor`, not `pipeline-runner`),
    the store from a user namespace, and the log and artifact bridges behind
    the gateway.
  - Spark and Trainer pods in a namespace with Istio injection can hang on the
    sidecar. Settled in P4-7, per component.
  - P4-10 depends on dagship supporting KFP 2.18. If it does not yet, the
    phase can merge on 26.03.1 with P4-10 recorded as an accepted deviation
    and reopened later.

### P5. Model serving: KServe and Knative (M)

Everything KServe needs underneath is already there after P4: certificates,
the gateway, logins, namespaces and the wildcard name.

| ID | Requirement |
|---|---|
| P5-1 | Components `knative-serving`, the cluster-local gateway inside `istio`, and `kserve` with its web UI, rendered from the same distribution tag as P4 and applied as Argo CD Applications. |
| P5-2 | A model's hostname works with no DNS or certificate change, because of the wildcard from P4-5. Asserted. |
| P5-3 | D18 is implemented: a read-only store credential for the model prefix in each user namespace, created by `install.sh` and attached to a ServiceAccount. The MLflow server stays the only writer. |
| P5-4 | With `--smoke`: an InferenceService in a user namespace serves a model that was **registered through MLflow**, using KServe's `mlflow` model format. A prediction through the gateway with a token returns the expected value. The same request without a token is refused. The service scales to zero and back. |
| P5-5 | The README says serving is CPU only, and names the limits measured: cold-start time and idle cost. |

- **Tests:** T0 to T5 and T9 on `platform-test`, then `platform`.
- **Done when:** a peer can serve a model they registered, and nobody else can
  call it without a token.
- **Needs Pedro:** merges.
- **Risk:** Knative asks for about 1.45 CPU on its own. Fine on this box,
  too much for the hosted runner in P7-3, which already allows a reduced
  profile.

### P6. Cut over, and retire the standalone cluster (M)

Two Kubeflows are a transition, not a result (D20). This phase ends it. It
starts when P6-1 holds, which may be before or after P5: the two are
independent.

| ID | Requirement |
|---|---|
| P6-1 | **Proven** means all of: P4 is merged; the demo's workflow runs green on `platform` as an ordinary user; dagship's own cluster tests (the nightly's conformance and parity suite) pass against `platform`; the cluster has come back by itself from one real reboot; and it has run for 14 days with no repair by hand. |
| P6-2 | **What is kept is decided per data set and written down before anything moves:** KFP run history, pipeline artifacts, MLflow experiments and registered models. The default is that MLflow's registered models and their artifacts move, and KFP run history does not, since runs can be re-run and the host docs already call that data disposable. Pedro signs the list. |
| P6-3 | A final backup of the standalone cluster is taken and kept on disk for 30 days: a MySQL dump, MLflow's database, and a copy of the `mlpipeline` bucket. **Restoring it is tested once**, into a disposable `test` cluster, before P6-5. |
| P6-4 | Every client points at the new cluster: dagship Run Configs and endpoints, model-sandbox, the demo, the docs in both repositories. Nothing refers to `homelab:8080` or `:8333` any more. For 7 days the old cluster stays up but unused, as the way back. |
| P6-5 | The standalone cluster is deleted with `./hl -p homelab down --yes-destroy-live`, on Pedro's explicit yes. Its volumes and unused node images are removed. The `homelab` profile file is removed. |
| P6-6 | The boot unit from P2-2 starts `platform`. The host docs and the watchdog docs describe one cluster. |
| P6-7 | Host ports 80 and 443 are free again. The gateway is reached on them, so peers use a plain `https://name/` (Q4). |
| P6-8 | The `test` profile still builds a standalone KFP from nothing and passes `verify` and `e2e`, so the setup dagship's nightly uses can be reproduced on demand. |

- **Tests:** the P6-3 restore. T2 to T4 on `test` after the removal (P6-8).
  `verify`, `e2e` and T9 on `platform` after P6-4 and again after P6-5. A
  search of both repositories and of dagship's and model-sandbox's configs for
  the old endpoints returns nothing.
- **Done when:** one Kubeflow runs on the box, everything uses it, and the old
  one could still be rebuilt from the backup for 30 days.
- **Needs Pedro:** the signed list in P6-2. The explicit yes for P6-5, which
  cannot be undone once the backup expires. Sudo for the boot unit and for
  P6-7.
- **Way back:** until P6-5, moving back is repointing clients. After it, the
  way back is rebuilding a standalone cluster with the `test` profile's
  settings and restoring the backup, which P6-3 has already rehearsed.
- **Risks:**
  - The long-lived cluster no longer matches dagship's nightly (KFP 2.16
    standalone). A failure on it can now be an environment difference and not
    a bug. P6-8 keeps the matching setup one command away.
  - The demo is built on the standalone cluster first. It has to run on the
    multi-user one before P6-1 can hold, so that move belongs in the demo's
    own plan.

### P7. Public surface (S)

| ID | Requirement |
|---|---|
| P7-1 | The demo's decision D: whether this repository goes public, or stays private and the demo repository carries what a reader needs. The recommendation is that it goes public and the demo pins it by tag. |
| P7-2 | Public-readiness: a secret scan of the whole history is clean; no LAN address or hostname is hard-coded outside a profile; a LICENSE exists and the notices of rendered upstream manifests are kept; the README works for someone who has never seen the box. |
| P7-3 | A GitHub Actions job runs `up`, `verify` and `e2e` on a hosted runner with a `ci` profile. This is the stranger's clean clone. If the full stack does not fit a hosted runner, the job runs KFP plus one component at a time, and the README says so. |

- **Tests:** the secret scan, and the P7-3 job green.
- **Needs Pedro:** the decision in P7-1, and the visibility change itself.

## 9. Order with the demo plan

| Demo step | Waits for | Then |
|---|---|---|
| 0 Baseline | P1 | P1's `e2e` is this step |
| 1 Feast spike | nothing | host-side, runs any time |
| 2 Spark Operator | P1 | P3-1 |
| 3 Spark image | P1 | P3-2 |
| 4 Redis and Feast repo | P1 | P3-3, then the demo's Feast repo |
| 5 MLflow | P1 | P3-4 |
| 6 to 8 Workflow, run, lineage check | P3 | demo work, not here |
| D Public surface | P3 | P7 |

P2 is independent and fits anywhere after P1. P4 and P5 are not demo steps;
the demo starts on the standalone cluster and does not wait for them. It must
run on the multi-user cluster before the standalone one is retired (P6-1).

## 10. Risks and open questions

| | Risk or question | Handling |
|---|---|---|
| R1 | The laptop-to-box link drops often. | C11: every verb can be re-run. Rendered manifests mean an apply needs no network, though image pulls still do. |
| R2 | The watchdog reboots the box during a test. | Until P2 lands, the cluster must be restarted by hand afterwards. P2 fixes it. |
| R3 | First `up` of the test cluster pulls about ten KFP images over weak Wi-Fi. | Slow once. Images stay in Docker's cache for later rebuilds. |
| R4 | Two clusters share one Docker network and one registry. | Intended. Node names differ by cluster name, and registry wiring is per node. |
| R5 | A hosted runner for a private repository is small. | P7-3 allows the reduced `ci` profile. |
| Q1 | Should the default branch be `master` (as in dagship, atlas and the host repository) or `main` (as in model-sandbox)? | Created as `master`. Cheap to change before P0. |
| Q2 | Should P0-2 keep `~/dev/dagship-io/homelab` as the checkout path on the box? | Assumed yes, since nothing else refers to it. |
| R6 | Four clusters on one box at the worst moment (live, test, platform, platform-test). | About 3.6 GB for a standalone cluster and about 12 GB for the multi-user stack, against 62 GB. The disposable two are deleted after each run, and the live one goes in P6. |
| R7 | 26.03 leaves community support around the end of 2026. | D17: it is where P4 starts, not where it stays. |
| R8 | KFP 2.16's seaweedfs (4.00) makes S3A take a directory for a file, so Spark cannot write to it (found in P3-2). Kubeflow 26.03.1, where P4 starts, carries KFP 2.16.1 and so most likely the same seaweedfs. | `components/kfp` overlays 4.51, KFP 2.18.0's image. The multi-user stack needs the same overlay, or a Kubeflow whose KFP ships 4.51 or later, before the demo runs there. |
| R9 | KFP 2.16.0's `metadata-writer` spins a full core after about three days (found in P3-5; kubeflow/pipelines#13300). The live cluster had been doing so. | Closed on 2026-11-15: `KFP_VERSION` is 2.16.1, which fixes it and is the KFP that Kubeflow 26.03.1, where P4 starts, carries. dagship's nightly and SDK lock moved with it (dagship#206). |
| Q3 | Is 14 days without a manual repair the right bar for "proven" (P6-1), and 30 days the right time to keep the backup? | Assumed yes. |
| Q4 | The live cluster holds host ports 80 and 443, and kind cannot move a port to another cluster. How does the multi-user cluster get them at cutover? | Assumed: it is created on 8443 and 8880, and after P6-5 a redirect on the host sends 443 and 80 to them. The alternative is to rebuild it once on the real ports before peers have data on it. **Answered 2026-11-15:** as assumed, 8443 and 8880 now and a host redirect after P6-5. |
| Q5 | Who are the peers, and do they log in with a fixed list of users or with GitHub? | Needed before P4-3. **Answered 2026-11-15:** GitHub login, through Dex's GitHub connector; an untracked list names who may log in and gets a Profile. |
| Q6 | Which domain carries the name, and is Tailscale acceptable? | Needed before P4-5 and P4-6. **Answered 2026-11-15:** Cloudflare DNS (the DNS-01 token is a scoped Cloudflare API token), and Tailscale is acceptable. The domain itself is still to name, before P4-5. |

## 11. What each phase needs from Pedro

| Phase | Needed |
|---|---|
| Spec | Review and merge PR #1. Answer Q1 and Q2 now; Q3 to Q6 before P4. |
| P0 | Merge host PR #11. Run `scripts/02` and `scripts/03` with sudo. Two read-only sudo commands. |
| P1 | Merges in both repositories. For CI's weekly render to cover Trainer, a read-only token for `dagship-io/dagship` in the `DAGSHIP_READ_TOKEN` secret. |
| P2 | Sudo for `scripts/07`. One reboot. A yes before the registry cleanup. |
| P3 | Merges. |
| P4 | The peers (GitHub login) and a GitHub OAuth app. The domain and a Cloudflare API token. Tailscale login. A read-only deploy key on GitHub. Merges here and in dagship. |
| P5 | Merges. |
| P6 | The signed list of what data is kept. The explicit yes to delete the old cluster. Sudo for the boot unit and the port redirect. |
| P7 | The public-or-private decision. The visibility change. |

## 12. Changes to this spec

| Date | Change |
|---|---|
| 2026-11-14 | First draft. |
| 2026-11-14 | Sharing with peers added before implementation. New P4 (multi-user Kubeflow) and P5 (KServe and Knative). The old P4 (public surface) is now P6 and the old P5 (GitOps) is now P7. Decisions D14 to D18, a `platform` profile, test level T9, questions Q4 to Q6. |
| 2026-11-14 | Argo CD moved from the last phase into P4 (D19, C13, P4-12 to P4-16). It applies the multi-user stack from its first component. P7 shrinks to moving the live standalone cluster onto it, still optional. |
| 2026-11-14 | One platform at the end (D20). New P6: cut over and retire the standalone cluster once the multi-user one is proven. Public surface moved from P6 to P7. The optional phase that put the live standalone cluster on Argo CD was removed, since that cluster is retired. Q3 and Q4 rewritten. |
| 2026-11-14 | P0 done: `scripts/01` added to what P0 needs from Pedro, since `check.sh` found the t2 apt key in its old place. |
| 2026-11-14 | P1: `lib/`, `tests/fixtures/` and the two moved docs added to the layout. C3 exempts Markdown and recorded files. C4 allows the gateway block to be dropped per profile. P1 needs a read token for CI's Trainer render. |
| 2026-11-14 | P1 review: `hl diff` now also reports the replicas `up` restores and, through a component's optional `drift.sh` (5.3), the objects `install.sh` creates. KFP's `axl-object-store` Secret moved out of the overlays into `install.sh` (D5); the live cluster lacked it. D10 is met by kind writing to a temporary kubeconfig and merging, not by switching the context and back. |
| 2026-11-14 | P2: a reboot's real failure here is a node coming back on another address (the registry restarts first, and two clusters' nodes can swap): kind repairs a moved node's own certificate, but the cluster still broke. `up` records each node's address in the node and `recover` pins it before starting it; the sandbox cleanup of P2-1 stays as the last resort it describes. `recover` also waits for a believable clock (the box boots months behind until NTP sets it), and `up` runs it with `--cluster-only` so a broken component does not stop `up` repairing it. The unit is `Type=exec` with `RuntimeMaxSec`, not oneshot with a start timeout, so it does not hold up boot. The registry already had deletes enabled (`registry:3`'s default config); `up` sets it explicitly. `tests/reboot.sh` automates T7 stages 1 and 2. |
| 2026-11-15 | The host repository's `scripts/08` is now the clock fix (`08-clock.sh`, its RTC loses the time across reboots), so the P4 Tailscale script becomes `scripts/09-tailscale.sh`. `registry-gc` gained `--keep REPO` and deletes the untagged manifests of repositories left with no tag. |
| 2026-11-15 | P3-1: the Spark Operator is 2.5.2 (Kubeflow 26.10's). "Manage SparkApplications" is create, get, list, watch, patch and delete, not update or status writes. KFP's own pipeline-runner Role already grants pod creation, so a step can run as any ServiceAccount in `kubeflow`; recorded in the component README as KFP's trade-off. Lint now fails on a rendered namespaced object without a namespace; `hl diff` treats a namespace that does not exist yet as drift, not an error. |
| 2026-11-15 | P3-2: the Spark image is built on `apache/spark` (4.0.4, the same digest as `SPARK_IMAGE`), since `apache/spark-py` ended at 3.4. Its tag is the Spark, dagship and MLflow versions together, so a pin bump is a new tag, and `registry-gc` keeps the tag each `images/*/build.sh --print-image` prints today. Its smoke job is baked into the image. Exception to C2, as for `dagship-runner`: the wheels and jars are checked, but what pip resolves for the wheels is not, since neither project publishes a lock. KFP's seaweedfs is overlaid from 4.00 to 4.51, the image KFP 2.18.0 ships: 4.00 makes S3A see a directory with a marker as a file, so no Spark write could commit (R8). `hl verify` passes its flags to each image's `verify.sh`. |
| 2026-11-15 | P3-3: Redis is 8.10.3 (Alpine), in its own namespace `redis`, reached at `redis.redis.svc.cluster.local:6379`. It has no password, so a NetworkPolicy admitting only the KFP namespace is its access control, and `verify.sh --smoke` asserts a pod in `default` is refused (C7). The set and get round trip runs under `--smoke`, since plain `verify.sh` is read-only (5.3); without it, `PING` and the no-persistence settings are asked inside the Redis pod. |
| 2026-11-15 | P3-4: the MLflow server is 3.17.2, the client's version, on `PYTHON_BASE_IMAGE` with boto3 1.43.127, which `mlflow` does not require (risk settled). The image tag carries both versions. Recent MLflow does check `Host` (risk settled): `--allowed-hosts` lists the Service's names, `homelab` and `homelab.local` at any port, and localhost, so the LAN IP is refused; `verify.sh` asserts both directions. Found: an MLflow 3.17 server with an S3 destination makes clients download (and upload large files) through presigned S3 URLs naming the in-cluster endpoint, so a client on the host must set `MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD=false` and `..._UPLOAD=false`; steps need only the tracking URI. MLflow's job runner (GenAI features) is turned off: it took idle memory from 0.58 to 1.95 GB. No NetworkPolicy: the NodePort already exposes it, and pipeline-runner's refusals in `mlflow` stand for C7. MLflow 3 also refuses state-changing API requests from a non-localhost `Origin`, which includes the UI's own, so `--cors-allowed-origins` lists `homelab` and `homelab.local`. `--smoke` restarts the server for check a. Its MLflow objects (named `hl-smoke-*`) are removed when it ends and on exit, best effort, and before the next smoke in any case; they are purged by `smoke/purge.py` with explicit ids, because `mlflow gc` with an id list left empty purges every soft-deleted run, logged model or experiment in the store. The pod template carries the image's source hash, so a rebuild under the same tag rolls out. The S3 Secret is copied and kept, with a `drift.sh`. The 30888 comment in `cluster/kind.yaml.tmpl` (and `docs/kind.md`) now names MLflow; C4 keeps comments, and this one was wrong once the port was given away. New helper `hl_cannot`: a refusal is `no`, not a failed request. Exception to C2 as for the other images: the wheels are checked, their dependencies are not. |
| 2026-11-15 | P3-5 and P3-6: confirmed that every P3 component is in `components/ORDER`, both profiles and `tests/negative.sh` (each landed with its own PR). Idle resources are measured by the new read-only `tests/idle-resources.sh` (containerd's own stats, since there is no metrics-server) and written into the README: 0.25 CPU and 2.2 GiB of pods on a fresh `test`. Found on live: KFP 2.16.0's `metadata-writer` spends a full core restarting its watch in a loop after about three days (kubeflow/pipelines#13300, fixed in 2.16.1): risk R9 and the kfp README; not fixed here, since the fix is a KFP version bump with its own tests. The README now lists the components and states the line with the demo as the addresses and grants a workflow is given. |
| 2026-11-15 | KFP 2.16.0 to 2.16.1, closing R9, together with dagship's nightly and SDK lock (dagship#206), so this cluster still matches what dagship tests. `install.sh` now waits for each KFP rollout and `verify` asserts every Deployment is updated and that the UI and API servers report `KFP_VERSION`: an upgrade whose new pod cannot start used to pass, because the old one stays Available. The e2e runs dagship with the nightly's KFP client (new pins `KFP_SERVER_API_VERSION`, `KFP_PIPELINE_SPEC_VERSION`), not whatever its ranges resolve to. `docs/kubeflow-pipelines.md` has the procedure for a KFP bump on the live cluster. |
| 2026-11-16 | P4-1: the `platform` and `platform-test` profiles. They run the kind and node image Kubeflow tests `KUBEFLOW_DIST_VERSION` on (kind v0.32.0, Kubernetes 1.36.1) and kubectl 1.36.6 (`TOOLS=platform`, `PLATFORM_*` pins), while `homelab` and `test` keep dagship's nightly versions. kind and kubectl live side by side under their versions; every call goes through `kind()` and `kubectl()` in `lib/common.sh`, which never fetch (so `recover` at boot never downloads), and `hl_need` checks up front, adopting a matching plain binary offline. `registry-gc` reads each cluster with its profile's kubectl. C4 amended: a mapping whose host port a profile sets empty is dropped (the platform profiles publish only the API server and the gateway: 8443 and 8880, 18443 and 18880 on `platform-test`), an unset port is an error, and `hl:platform` blocks add Kubeflow's service-account issuer and a second worker. Decided at creation: the gateway takes the control-plane node's 80 and 443 as `hostPort` (docs/kind.md). Q4, Q5 and Q6 answered (8443 and 8880 with a redirect; GitHub login; Cloudflare; Tailscale). P4's needs: a GitHub OAuth app for Dex added, the Ethernet adapter removed (ruled out); section 11 likewise. |
| 2026-11-16 | P4-12 to P4-14, and P4-15's two sync modes. `components/argocd` (v3.6.1, the release that tests both Kubernetes 1.36 and 1.37) is applied by script and never manages itself; render restricts `argocd-server`'s NetworkPolicy to the `argocd` namespace (upstream admits everything). Every other component of a `GITOPS=1` profile arrives as an Application generated in `lib/common.sh` (path `components/<name>/manifests`, server-side apply, pruning off, sync retries with backoff, a finalizer so deleting it uninstalls). `hl_app_install` refuses unless the followed branch is on GitHub (asked through `GITOPS_REPO_URL`, never prompting, 30 s at most) at this checkout's commit; on `platform-test` (follows its branch, auto-sync with self-heal) it waits for Synced and Healthy at that commit, and stops early, saying why, on a sync of that commit that failed after its retries or on objects git no longer has. `verify` and `hl diff` also check each Application against what the profile generates, so a change in Argo CD's UI is drift. **C13 amended:** on a manual-sync profile (`platform`, which follows `master`), `install.sh` applies the Application and does not wait; `hl up` ends by saying the Applications are not synced, and a person syncs them in `ORDER`'s order after reading each diff. The sync-wave annotation records the order but orders nothing by itself (Argo CD reads waves only inside an Application). A component whose Secrets live in its own namespace applies that namespace's file itself first. The repository credential is a read-only deploy key on `dagship-io/homelab` alone, stored outside the repository; deploy keys had to be allowed for the organization. `components/cert-manager` is the first component Argo CD applies, rendered from 26.03.1 with kustomize v5.8.1 (new pin) from a checkout verified by commit and cleanliness; its ClusterIssuer gets a later sync wave. **Deviation from T5:** cert-manager has no negative case of its own, since Argo CD's self-heal undoes a break in what it applies within seconds; the negative cases at this layer are Argo CD's (repository Secret, repo server, application controller). **T8 as run** on `platform-test`, on a throwaway branch deleted afterwards: commit A added a ConfigMap `hl-t8` (value `one`) to cert-manager's manifests, since they ship none, and it reached the cluster; commit B changed it to `two`, it reached the cluster and `verify` passed; a `kubectl patch` to `tampered` was reverted by Argo CD in 2 s (too fast for `hl diff` to report it out of sync in between); reverting commit B restored `one`. Returning to the real branch left `hl-t8` in place (pruning off), which is how the early stop for objects git no longer has was found. Lint validates each component against its profiles' Kubernetes, and both where it is on both. |
| 2026-11-16 | P4-2, Istio: `components/istio`, Istio 1.30.1 as 26.03.1 ships it (sidecar mode, the oauth2-proxy overlay, Istio CNI), with the `kubeflow` and `kubeflow-system` namespaces and `kubeflow-gateway`. **The P4-1 gateway decision is reversed:** `istio-system` enforces the restricted Pod Security standard, which forbids a pod's hostPort, so the gateway is a NodePort Service (30008 HTTP, 30043 HTTPS, in the static band) and the platform profiles' kind config maps the host's gateway ports to those NodePorts; C4 amended (the node ports are templated, `GATEWAY_NODE_*_PORT`, set by every profile; 80 and 443 stay for the standalone profiles, C5), and 5.2 has their row. `platform-test` was recreated for it; `platform` did not exist. The gateway runs on the control plane with `externalTrafficPolicy: Local`, so it sees client addresses, and a NetworkPolicy admits its listeners from everywhere but the cluster's pods (the distribution's policies isolate the gateway pods, which dropped NodePort traffic). **The gateway authorizes every request until oauth2-proxy lands:** the distribution's `istio-ingressgateway` AuthorizationPolicy is ALLOW-all and this overlay only declares oauth2-proxy as an extension provider; the CUSTOM policy comes with the oauth2-proxy component, which goes right after `istio` in `ORDER`, and nothing is routed through the gateway before it (Envoy answers 404). No HorizontalPodAutoscalers (kind has no metrics API; Argo CD reported them Degraded and the sync failed): istiod and the gateway set `replicas: 1` instead, so a scaled-down Deployment is drift and self-heal restores it. Fields their controllers rewrite are kept out of git rather than ignored (C12 unchanged, Argo CD ignores nothing): the validating webhook's `failurePolicy` is `Fail`, the value istiod writes, and aggregated ClusterRoles carry no `rules`. The two kubeflow namespaces survive their Application's deletion (`Delete=false`), and `uninstall.sh` refuses while a later component, a pod in them or a VirtualService exists. Found re-testing: the GitOps uninstall left Istio's CRDs, as it did cert-manager's, because upstream marks them `helm.sh/resource-policy: keep` and Argo CD honours it; `hl_app_uninstall` now deletes what Argo CD keeps (that mark, `Delete=false`) after the Application. Negative cases: Argo CD's self-heal undoes a break of what git sets (checked for the replicas), lint refuses node ports that differ between a platform profile and the gateway's Service, and uninstall refuses while the mesh is in use. |
| 2026-11-16 | P4-2, oauth2-proxy: `components/oauth2-proxy`, right after `istio` in `ORDER`, from 26.03.1's `common/oauth2-proxy/overlays/m2m-dex-and-kind` (oauth2-proxy v7.15.2): the gateway now authenticates. A request without an `Authorization` header is sent to oauth2-proxy (CUSTOM), a bearer token is verified against Dex's issuer or the cluster's service account issuer (whose keys `cluster-jwks-proxy` serves to Istio), and anything without a verified token is refused (DENY); a service account token gets through, which P4-9 needs. **Envoy runs the external check only on a routed path**, so an unrouted one is refused by the DENY policy (403) without asking oauth2-proxy; `verify --smoke` adds a throwaway route to see the sign-in page. Nobody can log in until Dex. Patches: upstream's generated Secret, with a published client and cookie secret, is dropped, and `install.sh` creates `oauth2-proxy` with random ones (D5; Dex's install will copy the client secret from it); generated ConfigMaps lose kustomize's hash suffix, which with pruning off (P4-13) would have left the old one behind and stopped the next install, and a pod-template annotation carries the hash instead; `cluster-jwks-proxy` runs `CLUSTER_JWKS_PROXY_IMAGE` (Kubernetes' own kubectl image, by digest, as user 65532, with a path filter of exactly the two discovery paths) in place of the unpinned `bitnamisecure/kubectl:latest`; both RequestAuthentications get audiences (Dex: oauth2-proxy's client; service accounts: the API server or `pipelines.kubeflow.org`), which upstream leaves open; the `istio-system` objects are sync wave 1, after oauth2-proxy is healthy. Accepted: the gateway checks a service account token's signature, expiry and audience, not revocation (Kubeflow Pipelines' own TokenReview does); oauth2-proxy's image is upstream's tag, like every distribution image. The `/dex/` and `/oauth2/` exemptions are safe only while nothing else answers under them: the dashboard routes `/`, so Dex precedes it in `ORDER` and must refuse to uninstall while it exists, and `verify` asserts nothing but Dex and oauth2-proxy answers under them. Found in T2: a first `up` from nothing failed in Argo CD's install, because `kubectl wait --for=condition=established` (kubectl 1.36) can fail at once on a CRD created a moment earlier; every component now waits with `hl_crds_established` in `lib/common.sh`, which polls. Left for P4-5: `FORCE_HTTPS=false`, so the session cookie is not `Secure` while the gateway is plain HTTP. `uninstall.sh` is refused while the gateway routes anything but `/oauth2/` or a later component's Application exists (`hl_apps_after`, now shared with istio's). Negative cases: no credentials, a Basic header, a forged service account token, one for another audience and a `..` path past `/oauth2/` are refused; a hand-deleted policy comes back (self-heal) and a deleted Secret is drift; pods reach neither oauth2-proxy nor `cluster-jwks-proxy`. |
| 2026-11-16 | P4-2 and P4-3, Dex: `components/dex`, after `oauth2-proxy` in `ORDER` and before anything that routes `/`, from 26.03.1's `common/dex/overlays/oauth2-proxy` (Dex v2.45.1). **Login is GitHub only** (Q5): the password database and upstream's `user@example.com` (published hash) are gone, and `verify` asserts that login does not exist (P4-3). **Only listed people get in:** Dex's GitHub connector can restrict only to organizations, so oauth2-proxy (the one client that can redeem a Dex login) now reads `authenticated_emails_file` instead of upstream's `email_domains = ["*"]`, from a Secret its `install.sh` sets from the untracked list `HL_USERS` (`profiles/users.example` committed, P4-4's list too). **Dex's issuer is each cluster's `PLATFORM_URL/dex`** (new per-profile setting, `http://homelab:8880` and `:18880` until P4-5), not upstream's in-cluster URL: Dex insists GitHub's callback is under its issuer, and the browser must reach it. Dex expands `$VARS` only in connectors, so its configuration is a template its image's entrypoint renders (gomplate); oauth2-proxy takes the issuer from an install-made ConfigMap; Istio's `dex-jwt` has one rule per platform profile's issuer, read from `profiles/*.env` by oauth2-proxy's render, each with the in-cluster Dex's `jwksUri`. One GitHub OAuth app per cluster, its credentials in `~/.config/homelab/github-oauth-<cluster>.env` (D5). Dex keeps creating its own storage CRDs (upstream), which uninstall deletes. Dex runs only the authorization code flow (no implicit tokens, device flow or token exchange), so oauth2-proxy, which checks the list at login and on every request with its cookie, is the only way to a Dex token. **Accepted:** a Dex token presented as a bearer skips oauth2-proxy, so someone taken off the list who copied their token keeps API access until it expires (24 h); Profiles (P4-4) are the second line. The list keeps each email's case, since a Profile names its owner as the token does; lint checks the gateway's Dex issuers equal the platform profiles' `PLATFORM_URL/dex`. 5.3 amended: a Secret copied from a source outside the repository may follow that source on every run (the list, the OAuth app, oauth2-proxy's client) rather than be kept. **Not automated:** a real GitHub login needs a person; checked by hand per OAuth app. **Open, for T9:** with GitHub-only login, T9's two test users must be GitHub accounts. |
| 2026-11-16 | P4-2, kubeflow-roles: `components/kubeflow-roles`, after `dex` in `ORDER`, from 26.03.1's `common/kubeflow-roles/base`: `kubeflow-admin`, `-edit` and `-view`, aggregated from the roles labelled for them, and the three `kubeflow-kubernetes-*` roles. One patch: the aggregated roles carry no `rules` in git (C12), as components/istio does for `kubeflow-istio-*`. Found: 26.03.1's `kubeflow-istio-edit` is read-only, so no role, `kubeflow-admin` included, writes Istio routes, gateways or policies; `verify` asserts it, since a user's own VirtualService could otherwise answer `/dex/` or `/oauth2/`, which skip authentication. `uninstall.sh` is refused while anything binds the three roles. From the review, three ways out of a namespace the roles allowed, now closed: an Ingress of class `istio`, which Istio's default would serve on the gateway (components/istio: mesh `ingressControllerMode: OFF`); writing Endpoints (CVE-2021-25740: dropped from `kubeflow-kubernetes-edit`, as Kubernetes' own `edit` did in 1.22); a Service's `externalIPs` (CVE-2020-8554: the platform profiles' API server runs `DenyServiceExternalIPs`, a create-time kind setting, so `platform-test` was recreated). **A requirement on the Profiles component:** every Profile's namespace enforces Pod Security at least `baseline`, without which an editor's privileged pod owns the node; `verify --smoke` asserts the refusal in a namespace labelled so. |
| 2026-11-16 | P4-2 and P4-4, dashboard: `components/dashboard`, after `kubeflow-roles` in `ORDER`, from 26.03.1's `applications/dashboard/overlays/istio` (dashboard v2.0.0): the central dashboard at the gateway's `/`, the Profile controller with KFAM, and the PodDefaults webhook. **One Profile per listed person** (P4-4), from the same untracked list as the login (`HL_USERS`), made by `install.sh` through `profiles.py`: named `kubeflow-` and the email in lower case with every run of other characters made one `-` (the distribution's own example's form), owned by the email as listed, labelled `homelab.dagship.io/users-list`; `up` takes back a field changed by hand and puts Pod Security `baseline` back on a Profile namespace that lost it (the controller never does). **Deviation from "nothing applied by `install.sh` directly":** the Profiles name people by email, so they cannot be in git, and are applied by `install.sh` like the list's Secret; on `platform` they are made on the first `up` after the Application is synced. A Profile whose person left the list is reported by `install.sh` and `hl diff` and never deleted automatically, since that deletes its namespace and everything in it. **Taking someone off the list stops their browser logins only**: their namespace, its workloads, service account tokens they minted, contributor bindings elsewhere and a copied Dex token (24 h) remain until the Profile is deleted. **Found and closed:** the dashboard's `/api/workgroup/create` makes a Profile with the owner and name from the request body, and upstream leaves it open with the registration page off: on `platform-test` a pod's service account token made a namespace owned by someone else. The dashboard's API is now an allow list at its route (the calls its pages make), every other `/api` path answered 403 by the route, matched without case as Express matches; that also closes `/api/namespaces` and `get-all-namespaces` (every owner's email, to anyone), `nuke-self` and `/api/metrics`. No `/kfam/` route on the gateway. The PodDefaults webhook admits no pod (it authenticates no client and its answer carries a namespace's PodDefaults). The CRDs are `Delete=false`, so deleting the Application by hand does not delete every Profile and with them every namespace; `uninstall.sh` deletes them, refused while any Profile exists. Other patches: the menu lists Pipelines only; the webhook's `caBundle` and the aggregated PodDefault roles' rules out of git (C12); stable ConfigMap names. **Accepted, as upstream:** the Profile controller and KFAM run as `cluster-admin` (KFAM is reachable only from the dashboard's service account, and refuses a contributor added or removed by a non-owner, asserted by `verify --smoke`); any logged-in person can read another namespace's contributors; PodDefaults are read-only to owners. `verify --smoke` proves the wall between two identities end to end: a Profile owned by a throwaway service account, whose token reaches a backend in its namespace through the gateway while another identity gets `RBAC: access denied`, and the dashboard lists it for its owner alone. T5: `tests/negative.sh` cases `dashboard-owner` and `dashboard-pss`. A Profile's name is close to its owner's email, so evidence from `platform` is redacted. Two earlier checks assumed nothing routes `/`: kubeflow-roles' Ingress check now compares a token's answer before and after, and oauth2-proxy's identity check waits for its own backend. |
| 2026-11-17 | P4-2 and P4-8, kfp-multi-user: `components/kfp-multi-user`, after `dashboard` in `ORDER`, from 26.03.1's `applications/pipeline/overlays` (KFP 2.16.1, as components/kfp and dagship's nightly). **P4-8 decided:** one bucket, and each Profile namespace a SeaweedFS user of its own, made by the Pipelines profile controller, whose credentials are the namespace's Secret `mlpipeline-minio-artifact`; it reads, writes and lists `private-artifacts/<namespace>/` (its pipeline root) and `private/<namespace>/` (where dagship's artifact store goes), and is refused another namespace's prefixes (read, write, delete, list) and creating buckets, which `verify --smoke` asserts from inside a namespace with its own credentials; `artifacts/` and `shared/` are shared by upstream's policy. Patches: upstream's two Secrets (`minio`/`minio123`, MySQL root without a password) are dropped and `install.sh` makes them random (D5), MySQL taking a root password; SeaweedFS runs `SEAWEEDFS_IMAGE` (4.51) as components/kfp, for Spark; **found on `platform-test`:** 4.51 checks `ListBucket` against the bucket, so with upstream's per-namespace policy a run's second step could not list its own input, so the Pipelines profile controller gets KFP 2.18's bucket policy, backported verbatim (`patches/`), run on every sync, which also denies listing another namespace's prefix; the volumes and CRDs are `Delete=false`, so deleting the Application by hand keeps every run and artifact; aggregated roles' rules out of git (C12); stable ConfigMap names. `mysql-secret` cannot be made again once MySQL's volume exists (MySQL keeps its first password): `install.sh` refuses rather than guess. **Accepted, as upstream:** MLMD is shared, so a logged-in person can read another's run metadata (not artifacts) through `/ml_metadata`; deleting a Profile leaves its runs in MySQL. `verify --smoke`: two throwaway Profiles; A's owner runs a two-step pipeline through the gateway to success, its artifact under A's prefix, and B's owner is refused A's runs (403). **From the independent review, each confirmed on `platform-test` and closed:** the UI's artifact bridge served anyone's artifact with the administrator's key (now `ARTIFACTS_PROXY_ENABLED`, each namespace's own artifact server behind its Istio policy, and the UI server without the key; archived logs of deleted pods no longer load in the UI); a Viewer's pod template ran a view-only contributor's pod as an editor (people only read Viewers); a Workflow labelled with another person's run id rewrote that run's state (a ValidatingAdmissionPolicy lets only the `kubeflow` namespace's service accounts set `pipeline/runid`); MLMD was writable through the gateway (an Istio policy serves only its `Get*` calls; steps still write it directly, accepted as an integrity exposure); a replaced administrator key stayed valid and SeaweedFS's IAM API refused the new one (`up` deletes every key a Secret does not hold and restarts SeaweedFS until IAM takes the key); 2.16.1's per-namespace policy had no delete (KFP 2.18's, backported); v1 pipelines blocked. Accepted: the shared prefixes can be listed without credentials (2.18's bucket policy). T5: `tests/negative.sh` cases `kfp-store-admin` and `kfp-store-admin-key`. |
| 2026-11-17 | P4-8, kfp-multi-user, a deleted Profile's store user: **found on `platform-test` after the component merged.** Nothing removes the SeaweedFS user the Pipelines profile controller makes for a namespace, and the smoke tests deleted theirs before the Profile, after which it was in the store again (the controller makes a user and a key for a namespace without the Secret, which one being deleted is): the smoke users were still in the store, one with eight keys, each valid for the next namespace of that name. Now `up` deletes every store user the controller made whose namespace is gone (with its keys), `verify` asserts there is none, `hl diff` reports one, and the smoke tests (kfp-multi-user's and the dashboard's) delete theirs after the namespace is gone. The store is read before the namespaces, so a namespace made in between is never judged orphaned (from the independent review: its Secret would have kept a dead key). Between a Profile's deletion and the next `up`, its store keys still work: accepted, and reported. T5: `kfp-store-orphan`. |
| 2026-11-17 | P4-7, Trainer: `components/trainer-multi-user`, after `kfp-multi-user` in `ORDER`, from 26.03.1's `applications/trainer/overlays`. **Versions are the distribution's** (Trainer v2.2.0, JobSet v0.11.0, recorded as `KUBEFLOW_DIST_TRAINER_VERSION` and `KUBEFLOW_DIST_JOBSET_VERSION` so a distribution bump that moves them fails the render): one minor behind the standalone profiles' v2.3.0, which dagship's Dispatch Step was built against; its calls are checked on this version by `verify --smoke`. A Profile's owner, contributors and `default-editor` get TrainJobs in their own namespace through `kubeflow-edit` (upstream's `kubeflow-trainer-edit`); dagship's dispatcher Role is not installed, because that role grants all of it (the render checks). **The open point about Istio's sidecar, settled for Trainer: TrainJob pods are outside the mesh.** Through Istio's sidecar the ranks of a TrainJob did not reach each other (found on `platform-test`: pod to pod, on ports no Service declares, so sent in plain text and refused by the namespace's Istio policy), so every runtime's pods carry `sidecar.istio.io/inject: "false"`, dagship's `dagship-torch` too. **Found with it:** such a pod answered a pod in any other namespace. `components/dashboard` now puts a NetworkPolicy, `outside-the-mesh`, in every Profile namespace (pods labelled out of the mesh answer their own namespace only; by label, which is all a NetworkPolicy selects by, so not a pod a person takes out of the mesh by annotation); it is applied by `install.sh`, not git, since it lives in namespaces named after people, as the Profiles do. `verify --smoke`, with two throwaway Profiles: a TrainJob round-trips an object with its namespace's store credentials, two ranks meet, a pod in the other namespace is refused the rank and one in its own is answered, the Dispatch Step's lifecycle in outline runs as `default-editor` (with kubectl; dagship's adapter itself is P4-9), and the other namespace's people are refused. From the independent review: `up` no longer fails on a profile a person syncs; uninstall deletes TrainJobs and runtimes while the controller that removes their finalizer runs, with the Application's automated sync off; the wall is replaced whole when changed; the refusal of another namespace's pod is checked against a control before and after. T5: `dashboard-wall`. Accepted: a person can remove the NetworkPolicy in their own namespace (reported by `hl diff`, put back by `up`); a TrainJob pod has no mesh identity. |
| 2026-11-17 | P4-7, Spark Operator: `components/spark-operator-multi-user`, after `trainer-multi-user` in `ORDER`, from 26.03.1's `applications/spark/spark-operator/overlays/kubeflow`. **Version is the distribution's** (Spark Operator 2.5.0, recorded as `KUBEFLOW_DIST_SPARK_OPERATOR_VERSION`); one Deployment in `kubeflow` watches every namespace. A Profile's people get SparkApplications in their own namespace through `kubeflow-spark-edit`/`-view` (into `kubeflow-edit`/`-view`), the driver running as `default-editor`. **The operator runs `spark-submit` inside its own pod, as a cluster-wide identity, from the person's settings** (read from the operator's source and Spark's): without a guard a SparkApplication can put its driver in another namespace (`spark.kubernetes.namespace`, or a pod template that names one), copy a file of the operator's (its token) into a Secret (`…driver.oauthTokenFile`, `spark.kerberos.keytab`), run in client mode, or make `spark-submit` fetch packages or open a path itself. So `render.sh` generates two `ValidatingAdmissionPolicy` objects (one per kind) that allow a known-safe set of `mode`, `mainApplicationFile`, `deps`, `sparkConf` and pod-template fields and refuse the rest, failing closed; `guard-cases.yaml` is the table of what they allow and refuse, and `verify.sh` runs every case as a server-side dry run against the real API server. Pods are outside the mesh (`sidecar.istio.io/inject: "false"`, the guard requires it) behind `components/dashboard`'s `outside-the-mesh` wall, as Trainer's are. `verify --smoke`: `spark-pi` to `COMPLETED` as `default-editor` with no sidecar, a SparkApplication whose driver would start in another namespace refused by the guard (nothing made there), and the other namespace's people refused. Accepted: the live-cluster proof of the escape with the guard removed is not in `verify.sh` (it would need the policy bindings deleted on a running cluster); the guard is covered by the dry-run case table instead. From the independent review: a `mainClass` of Spark's own shells or servers made the launcher read `arguments` as spark-submit options (refused now, by package); the driver's JVM keys (`spark.driver.extraClassPath`, `defaultExtraClassPath`, `extraLibraryPath`, `extraJavaOptions`, `defaultJavaOptions`) are read by spark-submit's own JVM and are refused; `render.sh` also pins the `driver` and `executor` fields, both Deployments' arguments, and the roles without wildcards; uninstall waits for the driver and executor pods and stops the operator before the guard goes; `verify.sh` checks the exact number of cases. Left to `components/dashboard`: host paths, privileged containers and the host network in a pod template are refused by Pod Security `baseline`. |
| 2026-11-17 | P4-7, MLflow: `components/mlflow-multi-user`, after `spark-operator-multi-user` in `ORDER`, from the integration's own chart (`oci://ghcr.io/kubeflow/charts/mlflow` 2.1.1, checked against `MLFLOW_K8S_CHART_SHA256`): the Kubeflow distribution has no MLflow. **The image is ours** (`images/mlflow-kubeflow`: MLflow 3.17.2 and boto3 as everywhere else, plus `mlflow-kubernetes-plugins` 2.1.1, every wheel checksummed), not upstream's (unpinned MLflow with every extra, as root); it needs Python 3.12, so it has its own base (`PYTHON312_BASE_IMAGE`) and `images/mlflow` stays as it is. A workspace is a Profile namespace; the server is reached only through the gateway (AuthorizationPolicy by mesh identity), runs in trusted-proxy mode on the gateway's `kubeflow-userid`/`kubeflow-groups`, and asks Kubernetes about `mlflow.kubeflow.org` experiments, registered models and datasets in that namespace; `kubeflow-mlflow-edit`/`-view` (ours) aggregate into `kubeflow-edit`/`-view`; MLflow's AI gateway, assistants, skills and MCP servers are given to nobody. Artifacts go to `mlflow-multi-user/` of the bucket with a store user of MLflow's own, allowed that prefix alone (not `artifacts/` or `shared/`, which every namespace's store user reads). The server's ClusterRole is trimmed of the cluster-wide read of `mlflow-artifact-connection` Secrets, which serve the MLflowConfig CRD this does not install. Database: SQLite on a PVC, one replica, as `components/mlflow`. T5: `mlflow-store-user`. From the independent review: a model version's source must be MLflow's own (`models:`/`runs:`/`mlflow-artifacts:`; MLflow 3.17 accepted `s3://` and read it with the server's key, reaching every namespace's artifacts); `/tmp`, where every proxied artifact is staged, is 4 GiB (the chart's 128 MiB evicted the server); the route drops `kubeflow-groups`; the chart's impersonation role is dropped; the NetworkPolicy admits only the gateway's pods to MLflow's port; the store user is `mlflow_multi_user`, a name no namespace can have; uninstall deletes the artifacts with the database. Accepted: revocation takes up to 300 s (MLflow's decision cache); a namespace made again under a deleted one's name gets its MLflow data; Profile names can be learned from 404 against 403. **Deviation, found on `platform-test`:** the distribution walls the gateway's listeners from the pod network, so no pipeline step could reach MLflow; MLflow's integration cannot also check a step's own token (one mode per server, and the browser needs the trusted-header one), so `allow-profile-pods-to-gateway` in `istio-system` lets pods of Profile namespaces alone reach the gateway's HTTP listener, where they are authenticated like anyone else. |
| 2026-11-19 | P4-10: `KUBEFLOW_DIST_VERSION` 26.10.0 (Pipelines 2.18.0, new pin `KUBEFLOW_DIST_KFP_VERSION` for kfp-multi-user while components/kfp keeps dagship's nightly's `KFP_VERSION`; Trainer v2.4.0, JobSet v0.13.0, Spark Operator 2.5.2; Istio 1.31.3, cert-manager 1.21.2, Dex 2.46.1, oauth2-proxy 7.15.5, dashboard 2.0.1), in place on `platform-test`: render, the rendered diff read object by object, then `up`. **Deviation from 5.2: Kubernetes stays 1.36.1** (kind v0.32.0), inside 26.10.0's tested range (1.35 to 1.37, kind v0.33.0) but not its default: kind cannot change a cluster's Kubernetes in place, and this upgrade is in place. Pipelines 2.18 also brings Argo Workflows v4.1.6 (from v3.7.3; its v4 changes, outputs of skipped steps and `nil` expressions, concern templates Pipelines generates) and metacontroller v4.17.6; and Workflow defaults (each Workflow deleted an hour after it ends, each step retried twice on an Argo error), kept and recorded in kfp-multi-user's README. ml-pipeline's new 8443 rule is stripped: its webhook does not run with pipelines kept in MySQL. Followed upstream's notes: the UI's `Recreate` strategy patched before the sync; Notebooks v1, KServe and the Training Operator are not installed here, so their notes do not apply; objects the release dropped (cert-manager's token-request Role and RoleBinding, three `kubeflow` NetworkPolicies) deleted by hand, as pruning is off. Upstream now ships three of kfp-multi-user's patches (SeaweedFS 4.51, the bucket policy, read-only Viewers), which became checks. **Deviation:** 26.10 grants SparkConnects through `kubeflow-spark-edit`/`-view`, which the Spark guard does not check, so that grant is taken out again. Dropped: Pipelines' signing-key Job (install.sh makes the Secret) and kubernetes-sigs' Application CRD, whose plural hid Argo CD's from kubectl (every script now names `applications.argoproj.io`). What broke and how is in each component's README. dagship 0.3.1 (KFP client 2.16.1) against the 2.18 server, through the gateway as two people: `compile`, `submit`, `status` and `outputs` work, and the other person's namespace is refused (submit, read, list: 403); `logs` gets no step stdout, because 2.18 changed the run details' task layout (dagship-io/dagship#264, tracked under P4-9). Afterwards on `platform-test`: `verify --smoke` for every component, and `verify` 146 passed; T9's checks (above, and the components' smokes) passed. Pipelines' TaskService and cache authorization, which upstream defers to 3.0, are recorded as accepted (kfp-multi-user's README), not widened by this. |
| 2026-11-19 | P2, found at a real reboot on 2026-11-18: Docker restarts every cluster's kind nodes at boot (kind's `on-failure` policy, and a shutdown exits them non-zero), and a node is pinned only once `recover` has started it, so `platform-test`'s nodes, made that morning, took the lowest free addresses, one of them the live worker's; `recover` refused, leaving `homelab` half down. Now `up` pins a new cluster's nodes at once (stop, then `recover`), and `recover` stops a disposable profile's node that holds one of its addresses while off its own recorded one (its own `recover` or `up` puts it back). It still refuses every other holder: a long-lived profile's node, a cluster no profile makes, a node with no record or on its own recorded address, anything not a kind node. T7 gains the `neighbour` and `refused` stages. Not done: changing kind's restart policy, which would also stop Docker repairing a crashed node; and recovering the test profiles at boot. |
| 2026-11-19 | P4-10, kfp-multi-user: cross-namespace KFP v2 cache poisoning found and closed (patch 15). Upstream leaves the v2 step cache cross-namespace in multi-user mode and defers the fix to KFP 3.0. Closed by `CACHEENABLED=false` on the apiserver and an Istio DENY on the v1 task API; `verify --smoke` asserts the refusal. Exploitation details are withheld here. |
| 2026-11-19 | P5-1, P5-3 to P5-5: `components/knative-serving` and `components/kserve` (after `mlflow-multi-user` in `ORDER`) and the cluster-local gateway in `components/istio`, all from 26.10.0 (Knative 1.24, KServe 0.21.0, Models web application 1.1.0). **Found on `platform-test`:** a person's model was refused even to its owner, for three reasons, each patched in knative-serving: the distribution's mesh-wide `Sidecar` hid Profile namespaces' services from Knative's activator, whose calls then left without mTLS (a `Sidecar` for the activator alone, as the distribution does for the Pipelines UI); the activator dialed pod IPs (`mesh-compatibility-mode: enabled`); and a Profile namespace's Istio policies admit `kubeflow-userid` only from the Kubeflow gateway's identity (a MutatingAdmissionPolicy adds the cluster-local gateway's and the activator's to each rule that admits the gateway, under the same conditions). Upstream's own test opens the predictor to everyone instead. KServe 0.21 routes `<name>.<namespace>.SERVING_DOMAIN` (Knative's template): the namespace after a dot, so no name in one namespace spells another's host; its path route on the bare domain is off. People get no LLMInferenceServices (CPU only). D18: a store user `models_<namespace>` per listed namespace, Read and List on that namespace's MLflow artifacts only, its key in `kserve-models-s3` on ServiceAccount `kserve-models`. MLServer 1.7.1 (16.2 GB) carries MLflow 2.22.1, which cannot read MLflow 3's default scikit-learn format: models are logged with cloudpickle and `KSERVE_MLSERVER_SKLEARN_VERSION`. Measured: idle about 56 millicores and 800 MiB, about 1.05 CPU requested, a 21 to 23 s cold start. **Open, for P4-5 (P5-2):** a single wildcard does not cover `<name>.<namespace>.<domain>`; either a wildcard per namespace, or a flat template with a guard against names spelling another namespace's host. `SERVING_DOMAIN` is a placeholder until then. From the independent review: the model reader's keys are read back from a Secret people may edit and reach an administrator's weed shell, so only the hex shape install.sh makes is used (anything else is replaced: a crafted key could have attached itself to MLflow's store user); policies made before the MutatingAdmissionPolicy are touched by install.sh, and verify checks every gateway rule carries the hops; the cluster-local gateway takes Dex logins and the Kubeflow gateway's audiences; the mutation also admits the namespace's own service accounts through the hops (a pipeline step) and never copies a source with other conditions; the activator's NetworkPolicy and Knative's way to the gateways are pinned. Accepted: a Dex login's path is asserted, not smoke-tested (Dex here has the GitHub connector only); callers' tokens reach the model's container; a Profile's pods reach models through the Kubeflow gateway, not the cluster-local one. |
| 2026-11-20 | P7-1: decided by Pedro, **private for now**. Patch 15's README, `render.sh` and `verify.sh` comments, and this section's P4-10 row no longer spell out how the cache-poisoning path is used, since upstream leaves it open until KFP 3.0; the walls and their smoke test are unchanged. What has to happen before the visibility changes is listed (git history, author addresses, a secret scan on every commit); P7-2's LICENSE (#30) waits for that. |
| 2026-11-21 | P4-9 done, on dagship 0.3.2 (dagship-io/dagship#220 and #264, `--context` and `logs` on KFP 2.18), now `DAGSHIP_VERSION` (from 0.1.2). On `platform-test`, dagship 0.3.2 installed from PyPI with `dagship-ctl` 0.1.0 for the contexts, iris through the gateway as the owners of two throwaway Profiles, with `--context` alone: `compile`, `submit`, `status`, `logs` (every step's own stdout) and `outputs` (all four) for each; the other's namespace refused (submit, read, list: 403), no token refused (401), no token written to the run ledger. **Deviation:** the runner was rebuilt here as dagship's release job builds it (the tag's tree and the PyPI wheel, sha256 as pinned), because `ghcr.io/dagship-io/dagship/runner` refuses anonymous pulls; the homelab builds its own runner from that wheel anyway (5.4). The bump changes no rendered object: dagship's `deploy/kubeflow-trainer/` and `examples/iris_example.py` are the same at v0.3.2 apart from a comment, so only headers moved; the runner and Spark images are rebuilt at the new tag. On `test`: `up`, `verify --smoke` (130 checks, Trainer's Dispatch Step among them), `e2e` (iris identical locally and on KFP) and `diff` passed. |
| 2026-11-22 | P4-7, Feast's online store, which P4-7's "the demo's tools work" had left out: `components/redis-multi-user`, after `mlflow-multi-user` in `ORDER`. **One Redis per Profile namespace**, not one shared: Redis has no password here and a NetworkPolicy is its access control, so one store admitting every person's namespace would let each read and overwrite the others' features, and ACL key patterns cannot separate Feast's keys, which end in a project name each person picks. A metacontroller DecoratorController (kfp-multi-user's metacontroller) gives each Profile namespace `feast-redis` (Deployment, Service, NetworkPolicy admitting that namespace's pods only), outside the mesh, reached as `feast-redis:6379` from every namespace's same `feature_store.yaml`. Costs 50m CPU and 64 MiB requested per Profile. **Proven on `platform-test`:** `verify.sh --smoke` with two throwaway Profiles and no dashboard wall: a pod in A outside the mesh and one with a sidecar used A's store; a pod in B found its own store without A's key and got no answer from A's. |
| 2026-11-25 | The `argo` profile (`homelab-argo`), outside the phases, for dagship's Argo adapter: `components/argo-workflows`, Argo Workflows v4.1.6 (the latest release, and the controller KFP 2.18 bundles) from the release's `install.yaml`, checked by SHA-256. `argo-server` in client auth mode only, over plain HTTP (upstream's TLS is a certificate made up at every start), on host port 52746 (NodePort 32746, the reserved one); its own SeaweedFS at `SEAWEEDFS_IMAGE` on 58333 (NodePort 30333), with a random admin key in the Secret `mlpipeline-minio-artifact`, copied into the runs namespace `dagship` and read by the controller's default artifact repository. ServiceAccounts `workflow-runner` (the executor's `workflowtaskresults`) and `workflow-submitter` (create, get, list, watch, delete and patch Workflows, `patch` being how argo-server terminates; pods and their logs; no `update` or `deletecollection`), with refusals in `verify`, and terminate and delete through the REST API in `verify --smoke`. `TOOLS=platform`, since v4.1.6 is tested on Kubernetes 1.34 and 1.36; so lint's gateway and Dex checks now key on a profile installing `istio` or `dex`, not on `TOOLS=platform`. T5: five cases in `tests/negative.sh`. |
| 2026-11-26 | The `argo` profile also installs `trainer` (Kubeflow Trainer `TRAINER_VERSION`, v2.3.0, and JobSet v0.12.0, the standalone profiles' component, no KFP), for dagship's Dispatch Step on Argo; and `IMAGES="dagship-runner"`. Trainer v2.3.0's e2e matrix stops at Kubernetes 1.35 and this profile runs 1.36.1: verify and the smoke pass on it. The component's dispatcher RBAC for `pipeline-runner` moves to `manifests/05-dagship-rbac.kfp.yaml`, and a `*.kfp.yaml` manifest is applied and diffed only on a profile installing `kfp` (`hl_manifests`; the objects on the kfp profiles are unchanged, `kubectl diff` against `homelab` empty). On `argo` the Dispatch Step runs as `workflow-runner`, granted the same rules by argo-workflows' Role `dagship-trainjob-dispatcher` in `dagship`, where TrainJobs run as `default` with the namespace's `mlpipeline-minio-artifact`; `trainer/verify.sh` picks the ServiceAccount, namespace and store by profile, and its smoke (b) and (c) pass there. No NetworkPolicy on the profile. T5: `trainer-rolebinding` follows the profile. |
| 2026-11-27 | P4-2, kfp-multi-user patch 16: **a step's retries retry its failures**. KFP 2.18's Argo configuration gives every template the default `retryStrategy` `{limit: '2', retryPolicy: OnError}`, and KFP's retry template sets no `retryPolicy`, so a step's own retries (`set_retry`, dagship's `retries`) inherited `OnError` and never retried a non-zero exit. Seen on `platform-test` with dagship's fraud demo: `register` with three retries failed once ("Node not set to be retried … policy=OnError"). `render.sh` drops the default and keeps the rest of `workflowDefaults`, which is what KFP 2.16 (`components/kfp`) has. **Deviation:** Argo no longer retries its own errors on templates that set no `retryStrategy`. `verify --smoke` gains a step (`flaky`, kfp-kubernetes at `KFP_VERSION` for its node name) that fails on its first attempt and passes on its retry. On `platform-test` before the patch, the smoke's run failed there as expected; `smoke/pipeline.py` also gets back the artifact content `pipeline.yaml` and `verify.sh` have used since P4-10. |
| 2026-12-01 | P4-7, the rest of Feast on the platform: **nothing to install.** The registry and offline store live in the namespace's own store prefix, `private/<namespace>/feast/`, read and written with the store user Kubeflow Pipelines gives the namespace (`mlpipeline-minio-artifact`), and the online store is its `feast-redis`. **Proven on `platform-test`** with Feast 0.68.0 from a pod outside the mesh in a throwaway Profile: a parquet source written, `apply` to an S3 registry and read back, `materialize` into `feast-redis`, online values read, and a point-in-time `get_historical_features`; the Profile and its store user were removed afterwards. The client needs `s3fs` beside `feast[redis,aws]`. The whole `feature_store.yaml` and the variables are in redis-multi-user's README. The probe is not a `verify` check: it installs Feast unpinned at run time (C2), and the Feast repository is the demo's (section 2). |
| 2026-12-02 | P7-3, the first `up` of a machine: **it had been failing since 2026-11-19**, when `up` began pinning a new cluster's nodes at once. Pinning is a static address, and the hosted runner's Docker gives one only on a network whose IPv4 subnet was declared at creation; kind makes `kind` with a derived IPv6 subnet and lets Docker pick the IPv4 one. The box never saw it: its Docker (29.8) has no such limit. The weekly `stack` run of 2026-11-25 failed in all four jobs and nobody was told. Now `up` makes the `kind` network before kind does, the way kind makes it, with the IPv4 subnet Docker would have picked declared (`hl_kind_network`), and `recover` starts a node it cannot pin, saying so, where the network was made without one. `stack` also runs, one job (redis), on a pull request that changes `cluster/`, `lib/`, `profiles/` or `hl`, and a failed weekly run opens an issue. |
| 2026-12-02 | **Standalone only; the multi-user stack is retired.** Decided by Pedro: the homelab is a personal test area, and the multi-user stack cost more to keep than it gave (14 components, three inputs outside git of which two had been lost from the box, no way to prove a rebuild on a hosted runner). Removed, and kept at the tag `multi-user-final`: `argocd`, `cert-manager`, `istio`, `oauth2-proxy`, `dex`, `kubeflow-roles`, `dashboard`, `kfp-multi-user`, `trainer-multi-user`, `spark-operator-multi-user`, `mlflow-multi-user`, `redis-multi-user`, `knative-serving`, `kserve`, `images/mlflow-kubeflow`, the `platform` and `platform-test` profiles, the GitOps path in `hl` and `lib/common.sh`, and their lint and negative-test cases. The direction that replaces P4 to P6: Kubeflow Pipelines standalone and Argo Workflows as two hosts of one cluster, sharing one Trainer, Spark Operator, MLflow, Redis, KServe and store; three install paths (Pipelines alone, Argo alone, both), each tested; every Secret made at install, so a clean clone rebuilds everything. What is given up: dagship is no longer exercised behind a gateway with a login, a token and a namespace per person, which is where dagship-io/dagship#220 and #264 were found. `cert-manager` and `kserve` come back as standalone components. |
| 2026-12-02 | Kubeflow Pipelines standalone is **2.18.0** (from 2.16.1), on Kubernetes 1.36.1 for the `ci` and `test` profiles (`TOOLS=platform`). It bundles the Argo workflow controller at `ARGO_WORKFLOWS_VERSION`, which lets components/argo-workflows add `argo-server` beside it; dagship's nightly keeps 2.16.1, and `tests/e2e` runs dagship with the SDK dagship locks (new pin `KFP_CLIENT_VERSION`, 2.16.1) against the newer server. What 2.18 changed, each asserted in the render: seaweedfs is upstream's own (the overlay became a check; `SEAWEEDFS_REPLACED_IMAGE` is gone); the default `retryStrategy` that kept a step's retries from retrying a failure is taken out (the multi-user stack's patch 16, ported); the UI's signing-key Job and empty Secret leave the manifests and `install.sh` makes the key. **Proven on the box** with the `ci` profile from nothing: `up`, `verify --smoke`, and `e2e` with every output identical to the local run. The `homelab` profile still describes the live cluster as it was made (Kubernetes 1.33.1); it is redefined with the profiles, and nothing here is run against the live cluster. |
| 2026-12-02 | **Argo Workflows is a host beside Kubeflow Pipelines or without it, presenting the same interface.** components/argo-workflows moved into `KFP_NAMESPACE` and took Kubeflow Pipelines' names: runs in `kubeflow` as `workflow-runner`, the store at `seaweedfs.kubeflow:8333` with `mlpipeline-minio-artifact` and the bucket `mlpipeline` (before: a controller and a store of its own in `argo`, runs in `dagship`, a bucket `dagship`, and every other component choosing by host). On a profile with `kfp` it applies only `argo-server` (Argo's `namespace-install.yaml`, pinned by `ARGO_WORKFLOWS_NAMESPACE_INSTALL_SHA256`) and `workflow-submitter`, and Workflows run on the controller Kubeflow Pipelines brings, which is the same Argo release. On a profile without, it also applies the Argo half of Kubeflow Pipelines, taken from components/kfp/manifests as rendered (the namespace, the CRDs, the controller with its settings, seaweedfs, `object-store`), so nothing is written twice; `install.sh` makes the store's key, random, and `axl-object-store`. `hl_manifests` now reads `*.no-<component>.yaml` as well as `*.<component>.yaml`. components/trainer binds `dagship-trainjob-dispatcher` to both `pipeline-runner` and `workflow-runner` in `kubeflow` (`05-dagship-rbac.yaml`, no longer `.kfp.yaml`). `ARGO_RUNS_NAMESPACE` and `ARGO_BUCKET` are gone. `ci` gains `HL_CI_COMPONENT=argo-workflows` (both hosts), and `stack` runs it. |
| 2026-12-02 | **A component says what it needs, and the shared components work beside either host.** `components/<name>/requires` lists what must be in the profile beside it (`kfp \| argo-workflows`: a host, for Trainer, the Spark Operator and MLflow), and `hl up` refuses a profile that leaves it out before it touches anything (`hl_requires`). The Spark Operator's grant names `workflow-runner` beside `pipeline-runner`, and its `verify` and the negative tests follow the host. The `argo` profile now installs everything a run uses without Kubeflow Pipelines (`argo-workflows trainer spark-operator redis mlflow`), with MLflow on host port 58888. **Proven on the box** from nothing: `up`, `verify --smoke` of the five components, `diff`, and 18 negative cases. The smokes of Kubeflow Pipelines and Trainer no longer use the dagship runner image: an S3 round trip runs on `SMOKE_KUBECTL_IMAGE` (it carries the AWS CLI) and a rank that prints where it is on `PYTHON_BASE_IMAGE`. **Not done, and why:** `images/dagship-runner` stays, for `e2e` alone. The plan was for `e2e` to bake on the runner dagship publishes (`ghcr.io/dagship-io/dagship/runner`), but that package is private (an anonymous pull is refused, and neither the box nor a hosted runner holds a login), so a clean machine could not pull it. It goes when the package is public; making it so is Pedro's. |
| 2026-12-02 | **Three install paths, one toolset, and nodes that collect their images.** Profiles: `homelab` (the server: both hosts over `trainer spark-operator redis mlflow`), `test` (its disposable twin), `kfp` (Kubeflow Pipelines alone, cluster `homelab-kfp`, the 2xxxx ports) and `argo` (Argo Workflows alone). `ci` takes `HL_CI_HOST` (`kfp`, `argo`, `both`) beside `HL_CI_COMPONENT`, and `stack` runs the three paths on a pull request and every host and component weekly; `e2e` runs where Kubeflow Pipelines is, until the pinned dagship has the Argo adapter. **One toolset** for every profile: kind v0.32.0, Kubernetes 1.36.1, kubectl 1.36.6. `TOOLS`, the `PLATFORM_*` pins, the `hl:platform` blocks of the kind template (the service-account issuer and the second worker, both there for the multi-user stack) and the gateway's 80/443 mappings with their four variables are gone; a cluster is a control plane and one worker. **The kubelet collects images again:** kind sets `imageGCHighThresholdPercent: 100`, so a node kept every image it ever pulled (230 GB in four clusters by this date, about 85% unused); the template now sets `imageMaximumGCAge` to `IMAGE_GC_MAX_AGE` (a week) and collects from 85% of the disk down to 75%. C5's fixture is now what `render-kind.sh` prints for `homelab`, recorded, since the cluster it described is to be rebuilt. The `homelab` profile describes that rebuilt cluster; the one running today was made from `master`, and nothing on this branch is run against it. |
| 2026-12-02 | **Cleaning up after itself: `hl prune`, the optional `gc` component, and `hl doctor`.** What a cluster leaves sits in three places. Images inside the nodes are the kubelet's to collect (the row above). `./hl prune` (`cluster/prune.sh`) lists, and with `--apply` removes, the copies builds leave in the host's Docker (only images tagged for the local registry, older than `--older-than`, default 7 days, not today's pins, and never one Docker says a container uses) and runs `registry-gc` with the same flags; `--no-registry` leaves the registry alone, and the build cache, which carries no project's name, goes only with `--build-cache`. `components/gc`, optional and last in `ORDER`, schedules `hl prune --apply` with a systemd timer of the user's own (`GC_ON_CALENDAR`, `GC_OLDER_THAN_DAYS`): no root; it runs while the user has a session unless lingering is on, which is not turned on here. It is the one component on the host and not in a cluster: no manifests, and `hl down` runs its `uninstall.sh`. `./hl doctor` says whether a host is ready for `up` (Docker without sudo, the tools the scripts call, kind's inotify limits, 20 GB of disk and 6 GB of memory, the least that has worked), and with `-p` whether that profile's needs are met and its host ports free. **Proven on the box:** an unused image left a node 263 s after it was pulled, on a cluster made with a three-minute `IMAGE_GC_MAX_AGE`; `prune --apply --no-registry` removed two throwaway images and nothing else; the timer installed, verified and uninstalled without root. The registry part of `--apply` was not run: the registry is shared with work in progress until the rebuild. |
| 2026-12-02 | **Model serving, standalone:** `components/cert-manager` and `components/kserve`, after the hosts and `mlflow` in `ORDER`, on the `test` profile. cert-manager v1.21.3 from its own release manifest, here for KServe's webhook certificate and nothing else (no ClusterIssuer). KServe v0.21.0 from its own release assets, in **Standard** mode: one controller, six CRDs and the fifteen stock runtimes, which is exactly what upstream's Standard-mode installer applies; the local-model cache, the kernel cache and the LLMInferenceService controller that `kserve.yaml` bundles are left out, and no ingress is made for a model. A model is a Deployment and a ClusterIP Service in `kubeflow`, at `http://<name>-predictor.kubeflow.svc.cluster.local`, which is also what its `status.url` says (upstream's template gave a host under `example.com`). `pipeline-runner` and `workflow-runner` may create, get, list, watch, patch and delete InferenceServices there and nothing else of KServe's (one RoleBinding naming both, as the Spark Operator's grant), asserted both ways. `components/kserve/requires`: `cert-manager`, and a host. D18 is kept: models are written through MLflow and read by KServe from the store, with a read-only store user of its own (`kserve-models`, a random key in `kserve-models-s3`, on the ServiceAccount `kserve-models`). **Found on `test`:** KServe's storage initializer starts with a `HeadBucket`, which seaweedfs answers only to a user allowed to list the whole bucket, so the multi-user stack's shape (read and list on the prefix alone) got `403` before reading anything. The reader is therefore a store policy, not per-user actions: `s3:GetObject` under `mlpipeline/mlflow/` and `s3:ListBucket` on the bucket. **Deviation from "the MLflow prefix only":** it reads no object outside the prefix and writes nothing anywhere, but can list key names in the whole bucket. Measured idle (three runs): KServe 6 to 8 millicores and 34 to 44 MiB, cert-manager 4 to 5 millicores and 88 to 107 MiB, 100 millicores and 200 MiB requested, against about 56 millicores, 800 MiB and 1.05 CPU requested for the Serverless stack; the price is that a served model never scales to zero. `verify --smoke` serves a scikit-learn model on the lightest stock runtime (185 MB) and gets a prediction from a pod; MLServer for a model registered through MLflow and Triton for ONNX are behind `--smoke=heavy`, which also passed on `test`, with the 16 and 20 GB images imported into the nodes beforehand; its clean-up of MLflow is its own, since an MLflow 3 LoggedModel outlives its experiment and `components/mlflow`'s purge does not handle one. T5: seven cases in `tests/negative.sh`. |
| 2026-12-03 | **The homelab builds no dagship image.** `images/dagship-runner` is removed. A step's image is the workflow's own: `dship build-image --from WORKFLOW_BASE_IMAGE` (uv's public image: Python and uv, pinned by digest, at `UV_VERSION`) runs `uv sync` with the workflow's lock, and dagship is in that lock like scikit-learn is (`tests/e2e/iris`: `dagship[s3]==DAGSHIP_VERSION`; `render.sh` refuses a lock whose dagship wheel is not `DAGSHIP_WHEEL_SHA256`). The command a step runs comes from the compiled workflow, so the image needs nothing else of dagship's. Reasons: which dagship a workflow runs on is the workflow's to say, not the cluster's (two workflows can differ on one cluster); and the alternative on the plan, baking on the runner dagship publishes, cannot work from a clean machine while `ghcr.io/dagship-io/dagship/runner` is private. The client, the local run and the steps are now one dagship from one lock. `images/spark` still carries the dagship wheel for the driver, and `PYTHON_BASE_IMAGE` stays as the base of `images/mlflow` and of the smokes. The `ci` profile builds no image for a host alone. The Dockerfiles of `spark` and `mlflow` still name `dagship-runner` in a comment: changing them changes their source hash and rebuilds, under the same tags, images a cluster in use pulls; the comments go with their next pin. |
| 2026-12-03 | **The final test (the plan's phase 8) passed, and what it found.** Everything of the homelab on the box was deleted: the cluster in use since September, the registry and its volume, its images, Docker's build cache, the fetched tools, `~/.cache/homelab` and every checkout. A session with no history then cloned `standalone/integration` @ 0ae250c and followed the README alone: `doctor`, `up` (23 min 8 s), `verify --smoke` (6 min 36 s) and `e2e` (3 min 44 s) each passed on the first run, with no change to the repository; 26 GB of disk. Two gaps, neither blocking, fixed here. (1) kind and kubectl are installed as `kind-<version>` and `kubectl-<version>`, so the README's `kubectl ...` commands did not exist on a clean machine: `./hl -p <profile> kubectl ...` (the pinned kubectl, with the profile's context) and `./hl kind ...` are new verbs, and the README and the component docs use them. (2) The README did not say that a box with `homelab-kind.service` must hold the checkout at the path `/etc/default/homelab-kind` names. The measured times and disk are in the README. |
| 2026-12-03 | **kind and kubectl go back to their plain names.** They were kept as `kind-<version>` and `kubectl-<version>` since P4-1, when the multi-user profiles ran another kind and Kubernetes than `homelab` and `test`, and the two sets had to sit side by side. Every profile has run one set since the standalone redesign, so the names bought nothing and cost a machine without a `kubectl` command. Now they are `~/.local/bin/kind` and `~/.local/bin/kubectl`. What the versioned names guaranteed is kept another way: `kind()` and `kubectl()` call that path, never PATH; `hl_tool` (`up`, `down`, `render`, `registry-gc`) replaces a binary whose SHA-256 is not the pin; and `hl_need` (every other verb, and `recover` at boot, without the network) refuses one, where it used to check only that the versioned file existed. Given up: two versions on one machine, and a `kubectl` of one's own in `~/.local/bin`, which `up` now replaces. `hl_tool_adopt` is removed. `./hl -p <profile> kubectl` and `./hl kind` stay, since `hl` passes the profile's context and a bare `kubectl` follows the current one. |
| 2026-12-04 | **No `axl-object-store`.** The Secret held `mlpipeline-minio-artifact`'s key again, in the `AWS_*` shape for `envFrom`, under a name from before the rename to dagship. Nothing read it but this repository's own checks: dagship's Run Config names `mlpipeline-minio-artifact` (`credentials_secret`), and so do Spark, MLflow and KServe. components/kfp and components/argo-workflows no longer make it, their `drift.sh` and `verify.sh` no longer look for it, and the KFP smoke test reads the store with `mlpipeline-minio-artifact` through `secretKeyRef`, as a step does. tests/negative.sh's `kfp-secret` breaks the UI's signing key instead, and `argo-store-secret` is gone: deleting the store's key would leave SeaweedFS on the old one. A cluster made before keeps the Secret until `kubectl -n kubeflow delete secret axl-object-store`. |
| 2026-12-08 | **Trainer without dagship.** `components/trainer` renders from Kubeflow Trainer's manifests alone and reads nothing from dagship: `manifests/04-dagship.yaml` (the `dagship-torch` runtime) is gone, since only dagship's Step Provider runs on it and dagship installs it; the dispatcher RBAC is the component's own, `manifests/04-dispatcher-rbac.yaml`, written by `render.sh` with the same rules as before, renamed `trainjob-dispatcher` (Role) and `trainjob-dispatcher-<sa>` (RoleBindings for `pipeline-runner` and `workflow-runner`). `DAGSHIP_SRC` and CI's `DAGSHIP_READ_TOKEN` are gone, so the weekly render covers Trainer with no token. `verify` counts the 8 stock runtimes; the negative test deletes `torch-distributed`; smoke objects are `trainer-smoke-*`. A cluster installed before keeps the old objects until they are deleted by hand. |
| 2026-12-15 | **Streaming: `components/kafka`, `components/flink-operator` and `images/flink`**, after `kserve` in `ORDER`, on every profile but `ci` (where `HL_CI_COMPONENT` is `kafka` or `flink`), for a workflow that publishes events and runs a Flink job on them. **Kafka**: Strimzi 1.3.1 (1.4.0 was one day old) from its Helm chart, running Kafka 4.3.2 in KRaft on one node that is both controller and broker, in namespace `kafka`, every replication factor 1, a 10 Gi volume kept across restarts, a week's retention. Reached at `homelab-kafka-bootstrap.kafka.svc.cluster.local:9092`, plain and without authentication: as for Redis, the NetworkPolicy Strimzi makes from the listener's peers admits `kubeflow` alone, and `verify.sh --smoke` asserts a pod in `default` is refused. Any admitted client may create a topic (admin API, or auto-creation); no entity operator, since topics are the workflow's. **Flink operator**: 1.16.1 from Apache's chart, in namespace `flink-operator`, watching `kubeflow` only, its image by digest. Its webhook is kept, so a bad `FlinkDeployment` is refused at create, and its certificate comes from cert-manager, now a need of this component too (`requires`). The keystore password upstream ships with a public default is left out and made by `install.sh` with a random one (D5, `drift.sh`). `pipeline-runner` and `workflow-runner` may create, get, list, watch, patch and delete `FlinkDeployment`s in `kubeflow` and nothing else of the operator's, asserted both ways; a Flink cluster runs as the chart's ServiceAccount `flink`. **Image**: `localhost:5001/flink:<Flink>-kafka<connector>`, the official Flink 2.3.1 (Java 17, Ubuntu 24.04) with PyFlink 2.3.1 in a venv on Python 3.12 and the Kafka SQL connector 5.1.0-2.3 in `lib/`; a workflow's job image starts `FROM` it. As for `images/spark`, the wheels and the jar are checked against their SHA-256 and what pip resolves for PyFlink is not (exception to C2). Its `--smoke` is the path a stream step takes: three messages into a topic, a PyFlink job with a Python function as a `FlinkDeployment` created as `pipeline-runner`, run to `FINISHED`, and the three read back from the topic it wrote. Both namespaces enforce the restricted Pod Security standard. |
