# components/argocd

Argo CD, `ARGOCD_VERSION` in `versions.env` (v3.6.1 when written), in
namespace `argocd`: it applies every other component of a `GITOPS=1`
profile, `platform` and `platform-test` (spec P4-12 to P4-16, D19, C13). It
is the one component there that a script applies directly, and it never
gets an Application of its own, so it does not manage itself.

## Why this version

3.6 is the release that tests both Kubernetes 1.36, the platform profiles'
today (Kubeflow 26.03.1's kind), and 1.37, theirs after the upgrade to
26.10.0 (P4-10), so that upgrade does not force an Argo CD bump. 3.5 tests
1.36 and not 1.37. v3.6.0 had been out two weeks when this was pinned.

## How a component gets to the cluster

1. A component lists its manifests in `components/<name>/manifests/`, as
   every component does; nothing about it changes for GitOps (C13).
2. On a `GITOPS=1` profile its `install.sh` creates whatever Secrets it needs
   (D5), then `hl_app_install` (`lib/common.sh`) applies an Application,
   generated, never committed:
   - source: `GITOPS_REPO_URL`, path `components/<name>/manifests`, at the
     profile's revision;
   - its sync wave is its place in `components/ORDER`, so the install order
     still has one source (C6);
   - server-side apply, pruning off (P4-13);
   - a finalizer, so deleting the Application deletes what it applied: that
     is the component's uninstall. Argo CD keeps what is marked to survive
     its Application (`helm.sh/resource-policy: keep`, which upstream charts
     put on their CRDs, and `Delete=false`), so a hand-deleted Application
     cannot take every custom resource or a shared namespace with it;
     `hl_app_uninstall` deletes those afterwards, from the component's
     manifests.
3. Argo CD reads **GitHub**, not this disk. So `hl_app_install` first checks
   that the revision is on GitHub at exactly this checkout's commit, with no
   uncommitted change under `components/`, and refuses otherwise: push first.
4. It waits until Argo CD has synced that commit and finds the component
   healthy, or stops early and says why: a sync of that commit that failed
   after its retries (five, with backoff), or objects git no longer has.
   A sync of this commit that already failed is started again: Argo CD does
   not retry a failed commit on its own.

GitHub is asked through `GITOPS_REPO_URL` in its HTTPS form, with this box's
git login, never prompting and for at most 30 s: an unreachable GitHub is an
error, never "not pushed" or drift. `verify` and `hl diff` also check each
Application against what the profile would generate (repository, branch,
path, sync mode, no pruning), so a change made in Argo CD's UI is drift. The
sync-wave annotation is each component's place in `ORDER`; Argo CD reads waves
only inside an Application, so the order comes from `hl up` installing in
`ORDER` and waiting for each.

A component whose Secrets live in its own namespace applies its namespace
file itself before creating them: Argo CD would create the namespace only
when it syncs.

| Profile | Follows | Syncs |
|---|---|---|
| `platform-test` | the branch this checkout is on (the branch under test); `HL_GITOPS_REVISION` overrides | automatically, with self-heal: a hand edit is reverted |
| `platform` | `master` | only on request, after the diff Argo CD shows has been read (P4-15): `install.sh` applies the Application and reports it is not synced; `hl up` ends by saying so; a person syncs each, in `ORDER`'s order |

`hl diff` on a GitOps profile reports each Application: drift unless it is
synced, at the commit its branch is on GitHub, and healthy. For Argo CD
itself it is the usual `kubectl diff` of its manifests.

**Pruning is off.** An object removed from git stays on the cluster and keeps
its Application OutOfSync, flagged "requires pruning". `hl_app_install` then
names it and stops; delete it on purpose. That is the point of having
pruning off at first: nothing disappears because a line went missing.

## What Argo CD does not count as drift

Nothing: Argo CD is told to ignore no field. It compares only the fields git
sets, so where a controller rewrites a field on purpose, the component's
`render.sh` leaves that field out of git, or sets it to the value the
controller writes (`components/istio`: istiod's webhook `failurePolicy`, an
aggregated ClusterRole's `rules`). The same holds for `hl diff` on a profile
without Argo CD (C12), and a person's edit of any field git sets is still
drift and still reverted. A first version ignored fields by their field
manager, cluster-wide; anyone could have hidden a change by applying under
that manager's name, so it was dropped before merge.

## The repository credential

`argocd-server` admits only the `argocd` namespace (render patches upstream's
policy, which admits everything), so no workload can reach Argo CD's API and
try its admin login; `verify --smoke` proves it both ways.

The repository is private (D7). Argo CD reads it with a **read-only deploy
key** on `dagship-io/homelab` alone (title `argocd-homelab`), whose private
half lives outside the repository at `HL_DEPLOY_KEY`
(`~/.config/homelab/argocd-deploy-key`, mode 600). `install.sh` stores it as
the repository Secret `repo-homelab`, giving it to kubectl as a file, never
as an argument, and keeps it if present; `drift.sh` compares the Secret's key
with the file's by checksum, never printing either.

To rotate it (both platform clusters use the same key file, so both move):

```bash
mkdir -p -m 700 ~/.config/homelab
ssh-keygen -t ed25519 -N '' -C 'argocd@homelab (read-only deploy key)' -f ~/.config/homelab/argocd-deploy-key.new
gh repo deploy-key add ~/.config/homelab/argocd-deploy-key.new.pub --repo dagship-io/homelab --title argocd-homelab-new
mv ~/.config/homelab/argocd-deploy-key.new ~/.config/homelab/argocd-deploy-key
mv ~/.config/homelab/argocd-deploy-key.new.pub ~/.config/homelab/argocd-deploy-key.pub
```

then, for each platform cluster that exists, replace its Secret and let
`up` recreate it from the new key:

```bash
~/.local/bin/kubectl-<platform kubectl version> --context kind-homelab-kf-test -n argocd delete secret repo-homelab
./hl -p platform-test up
```

(and `kind-homelab-kf` with `-p platform`), and only then delete the old key
on GitHub. `gh` adds a key read-only unless told `--allow-write`. Deploy keys must be allowed for the `dagship-io`
organization (Settings → Member privileges → Deploy keys); they are, since
2026-11-16. The key was checked: it clones, and it is refused a push.

## The UI

Not published (P4-16): `argocd-server` is a ClusterIP Service, and `verify.sh`
asserts it. From the laptop, through SSH:

```bash
ssh -L 8081:localhost:8081 homelab \
  "~/.local/bin/kubectl-v1.36.6 --context kind-homelab-kf-test -n argocd port-forward svc/argocd-server 8081:443"
```

then `https://localhost:8081`, user `admin`, password from (on the box)
`~/.local/bin/kubectl-v1.36.6 --context kind-homelab-kf-test -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d`.
Use `kind-homelab-kf` for `platform`; the kubectl version is the platform
profiles' in `versions.env`. The admin account stays, behind the
NetworkPolicy above and only reachable by someone who can port-forward,
that is, who already administers the cluster.

## Files

| Path | What |
|---|---|
| `render.sh` | Fetches upstream's `manifests/install.yaml`, checks `ARGOCD_INSTALL_SHA256`, and splits it into namespace, CRDs and the rest, each object in `argocd`. Nothing is patched. |
| `manifests/` | The exact YAML applied. Upstream ships `argocd-secret` and `argocd-notifications-secret` empty, for Argo CD to fill; lint allows exactly those two, empty. |
| `install.sh` | Applies them, waits for every rollout, creates `repo-homelab`. |
| `drift.sh` | The repository Secret is present, labelled, for `GITOPS_REPO_URL`, with the key file's key. |
| `verify.sh` | CRDs, rollouts, the Secret, that Argo CD reads the repository (no Application has a ComparisonError), that it has no Application for itself, one Application per component and no other, and that its server is not published. |
| `uninstall.sh` | Refuses while any Application exists (deleting one deletes its component); remove those first, or `hl down`. |

## What has gone wrong before

- **Deploy keys were disabled for the organization.** Adding the key failed
  with "Deploy keys are disabled for this repository"; the setting is
  organization-wide, and was turned on.
- **An install waited 15 minutes for nothing.** In T8, an object left behind
  by a reverted branch kept its Application OutOfSync (pruning off), and the
  wait could never end. It now names such objects and stops.
- **The review's findings (before merge).** A failed automated sync is not
  retried by Argo CD for the same commit, and the wait would not have seen
  it; any pod could reach Argo CD's API; a change made in the UI was
  invisible; errors reaching GitHub or the cluster read as drift. All fixed
  as described above.
- **A finalizer warning.** Kubernetes 1.36 warns on a finalizer without a
  path; the Applications use `resources-finalizer.argocd.argoproj.io/foreground`,
  the same cascade as the bare name.
