# 10. A kind cluster

> **Moved here** from t2-mac-ubuntu-server `docs/10-kind.md` on 2026-11-14 (spec P1-1); its history is there.
> It was written before dagship was renamed from axl-workflows: an `axl` command is now `dship`,
> an `axl/` path is now `dagship/`, and `AXL_*` variables are `DAGSHIP_*`. Paths in this repository
> are current: `./hl -p homelab up` replaced `k8s/up.sh`.

Run [`scripts/05-k8s-host.sh`](https://github.com/pedrospinosa/t2-mac-ubuntu-server/blob/master/scripts/05-k8s-host.sh) (root, once), then `./hl -p homelab up` — or follow
along here. This file is about the cluster; the next one is about Kubeflow
Pipelines on it.

## What this is for

The cluster exists to develop and test
[axl-workflows](https://github.com/axl-platform/axl-workflows), a Python DSL
that compiles to Kubeflow Pipelines and Argo Workflows. Its maintainer
answered a detailed questionnaire about what the cluster needs, and those
answers drive the decisions below — where they contradict general advice,
they win.

In scope: kind, KFP 2.x standalone, a local container registry. Out, on
purpose: k3s, KServe, Model Registry, Prometheus. All of them are additive
later. KServe in particular only consumes models after a pipeline finishes
and never touches compiled output, so it loses nothing by being installed
after the fact.

**Why kind and not k3s.** axl's nightly cluster CI stands up KFP standalone
on kind — `scripts/ci/kfp-env.sh` in that repo pins `KIND_VERSION=v0.29.0`
and `KFP_VERSION=2.16.1`. A cluster here that matches the nightly is a
cluster where a failure is a bug and not an environment difference. That
pins kind's version too, and through it Kubernetes: kind v0.29.0 ships node
images for 1.30 through 1.33, and this cluster uses the 1.33.1 image from
that release ([release notes](https://github.com/kubernetes-sigs/kind/releases/tag/v0.29.0)).
KFP 2.16's own CI runs on Kubernetes 1.34.0, with one job on 1.29.2, so
1.33 sits inside the range they test (`.github/workflows/e2e-test.yml` at
tags 2.16.0 and 2.16.1).

## The split: one root step, then no sudo

`sudo` on this box prompts for a password, and passwordless sudo is not on
the table. So the work is split in two and the privileged half is short:

| Step | Needs root | Script |
|---|---|---|
| Docker Engine, `docker` group, inotify sysctls | yes | [`scripts/05-k8s-host.sh`](https://github.com/pedrospinosa/t2-mac-ubuntu-server/blob/master/scripts/05-k8s-host.sh) |
| kind, kubectl, registry, cluster, KFP | no | `./hl -p homelab up` |

The boundary is real, not cosmetic. `kind`, `kubectl` and the registry
container need nothing but a Docker socket the user can reach; the manifests
are applied with the user's kubeconfig. The one thing that does not carry
across the boundary is group membership: after `05-k8s-host.sh` adds the
user to `docker`, a new login is needed before `up.sh` can talk to the
daemon. `up.sh` checks for that and says so rather than failing later.

If logging out is inconvenient — an SSH session mid-task, or an agent
running on the box — `sg` picks up the new membership immediately from
`/etc/group`, with no password and no new login:

```bash
sg docker -c './hl -p homelab up'
```

That is how the cluster was first built here. `newgrp docker` does the same
for an interactive shell.

**Docker Engine, not Ubuntu's `docker.io`.** `axl build-image` shells out to
`docker buildx build` (`axl/build/_docker.py`), and the buildx plugin ships
with `docker-ce`. Docker publishes a `resolute` suite for 26.04
([dists/](https://download.docker.com/linux/ubuntu/dists/)) and the
[install guide](https://docs.docker.com/engine/install/ubuntu/) lists
Resolute as supported, so nothing has to be borrowed from an older release.

## The decisions that cannot be changed later

kind cannot add nodes, ports or API settings to a running cluster
([kind#452](https://github.com/kubernetes-sigs/kind/issues/452), closed).
Every one of those is in `cluster/kind.yaml.tmpl`, with a comment on why,
because "recreate the cluster" also means losing the KFP database and every
artifact in the object store. Cheap to decide now, expensive to revisit.

### Node layout: one control plane, one worker

The maintainer suggested one control plane and two workers, so that the
multi-node question never comes back. The same answer says multi-node buys
the compiler nothing today, and that per-node image caches are the real
disk consumer on a soldered SSD. Those two statements point at different
layouts, and the second one wins:

- **Images are cached per node.** Every node that runs a pod pulls the
  image into its own containerd, and axl's images run 186 MB to 1.14 GB.
  With two workers the scheduler spreads pods across both, so most images
  end up on both — roughly double the cache for the same work. `kind load`
  is worse: it copies into *every* node by default, control plane included
  (`kind load docker-image --help`: "into all or specified nodes").
- **One worker is still multi-node.** kind only removes the control plane's
  `NoSchedule` taint on single-node clusters
  (`pkg/cluster/internal/create/actions/kubeadminit/init.go`, "if we are
  only provisioning one node, remove the control plane taint"). With a
  worker present, workloads land on the worker and the control plane stays a
  control plane. Anything in the compiler that assumes "pods do not run on
  the control plane" or "the API server is not on the node running my step"
  is exercised.
- **What two workers would test** is scheduling across workers: affinity,
  anti-affinity, spreading, node loss. Nothing in axl compiles to any of
  that today.
- **The decision is less permanent than it looks.** Recreating the cluster
  is `./hl -p homelab down --yes-destroy-live && ./hl -p homelab up`: a few minutes for kind, a few more for
  KFP. The registry is a separate container that survives it, so no image
  needs re-pushing. The only thing lost is KFP's run history and artifacts,
  which on a dev cluster is disposable. If a second worker is ever needed,
  adding it costs an afternoon, not a migration.

So: one control plane, one worker. The node images are pinned by digest,
which kind requires to guarantee an image built for the release you run.

### Host ports

All of these are `extraPortMappings` on the control plane. NodePort
services answer on every node, so the mapping can sit on the control plane
regardless of where the pod runs. Every mapping listens on `0.0.0.0`: the
laptop is the client, not just this box, and `kubectl port-forward` has
already proven unreliable for object-store traffic.

| Host port | Node port | Installed | What | Why this port |
|---|---|---|---|---|
| 8080 | 30080 | now | KFP UI server | axl's default endpoint (`AXL_KFP_ENDPOINT=http://localhost:8080`), and the only endpoint that works — see the next doc |
| 8333 | 30333 | now | seaweedfs S3 | seaweedfs's native S3 port; 9000 is only a MinIO-compatibility alias upstream |
| 2746 | 32746 | later | `argo-server` | upstream service port; KFP standalone does not ship the server |
| 52746 (`argo`) | 32746 | now | `argo-server` (`components/argo-workflows`), plain HTTP, client auth | the same NodePort; the `argo` profile is the one that runs it (its S3 is 58333, NodePort 30333; API server 127.0.0.1:56443) |
| 8888 | 30888 | P3-4 | MLflow (`components/mlflow`) | reserved first for KFP API debugging; given to MLflow, whose UI and API the host reaches here |
| 80, 443 | 80, 443 | later | ingress controller | ingress-nginx's [kind manifest](https://github.com/kubernetes/ingress-nginx/blob/main/deploy/static/provider/kind/deploy.yaml) binds `hostPort` 80/443 on the node labelled `ingress-ready=true`, which is why the control plane carries that label |
| 8880, 8443 (`platform`), 18880, 18443 (`platform-test`) | 30008, 30043 | P4-2 | Istio's ingress gateway (`components/istio`) | a NodePort, not a hostPort: see the platform profiles below |

Nothing on the host listens on any of these today; `ss -ltn` shows only
sshd and the stub resolver.

**These are bound the moment the cluster exists, not when something starts
listening behind them.** kind turns each mapping into a Docker publish flag
on the node container — `--publish=0.0.0.0:80:80/tcp`
([provision.go](https://github.com/kubernetes-sigs/kind/blob/v0.29.0/pkg/cluster/internal/providers/docker/provision.go#L400))
— so the host gives up 80 and 443 from `up.sh` onwards, with nothing behind
them until an ingress controller is installed. That is the real cost of the
last row, and it was worth stating before accepting it.

It is accepted, for two reasons. Nothing on this box wants those ports
today. And the thing that would plausibly want them later — a host-level
reverse proxy giving the KFP UI and S3 real names and TLS — is an
*alternative* to a cluster ingress, not a companion: install the ingress and
it becomes the front door, making the host proxy redundant. So holding the
ports does not crowd out something you would run alongside; it picks which
of two mutually exclusive front doors this box gets. KServe and Model
Registry are both on the additive-later list and both want an ingress, so
the cluster one is the likelier winner.

The asymmetry settles it. Striking the ports and wanting an ingress later
costs a full rebuild — the KFP database and every artifact. Keeping them and
wanting a host proxy later costs deleting two lines and rebuilding, at a
point where the cluster is far less likely to hold anything worth keeping.

If that trade ever stops being worth it, the middle path is to remap rather
than strike: `hostPort` 8000 and 8443 against `containerPort` 80 and 443.
The container side has to stay 80/443 because that is what ingress-nginx's
kind manifest binds on the node, but the host side is free. The host keeps
its standard ports, the rebuild-free path to an ingress survives, and the
only cost is a port number in URLs.

The registry's port (5001) is not in this table. The registry is a sibling
Docker container, published by Docker's own `-p`, and can be changed any
time. It is in the next section.

### The API server port

kind picks a random host port for the API server on every creation.
`apiServerPort: 6443` pins it, so a kubeconfig copied to the laptop stays
valid across recreations. The listen address stays at kind's default,
`127.0.0.1`; the kind configuration docs say it is "strongly recommended
that you keep this the default for security reasons", and there is no need
not to: this box is reached over SSH already, so one line in the laptop's
`~/.ssh/config` makes the API reachable there without the admin credential
ever sitting on a LAN port:

```
Host homelab
    LocalForward 6443 127.0.0.1:6443
```

Then `kind get kubeconfig --name homelab` on the box, copied to the laptop,
works as-is while an `ssh homelab` session is open — the server URL is
already `https://127.0.0.1:6443` and the certificate already covers
`127.0.0.1`. Exposing the API on the LAN instead would be a create-time
change (the listen address and the certificate SANs are both fixed at
creation), so it is a deliberate no.

### Registry mirror configuration

The second create-time decision in the brief. It turns out to be less
create-time than it was: kind's
[local registry guide](https://kind.sigs.k8s.io/docs/user/local-registry/)
notes the containerd `config_path` patch "is not necessary with images from
kind v0.27.0+", because the node image already points containerd at
`/etc/containerd/certs.d`. What redirects a registry name is a `hosts.toml`
file under that directory on each node — a file on the node's persistent
filesystem, dropped in after creation and re-appliable at any time. The
patch is still in `cluster.yaml`, because it is the documented form and it
makes the mechanism visible; it just is not the thing that would force a
rebuild.

## The local registry

Wanted now, not later. `kind load` copies an image into every node, and the
images here are up to 1.14 GB. `axl build-image --push` is the production
path and today has no local target; a registry gives it one.

`./hl -p homelab up` does what the kind guide does, with three adjustments:

- **It outlives the cluster.** It is a plain Docker container
  (`kind-registry`, `registry:3.1.1`) on Docker's default bridge, connected
  to the `kind` network after the cluster exists, with its data in a named
  volume. `down.sh` leaves it alone unless told otherwise. Re-pushing
  gigabyte images is the slow part of a rebuild, and not having to is what
  makes the create-time decisions above affordable.
- **It listens on the LAN**, `0.0.0.0:5001`, so the laptop can push too.
  Unauthenticated by design: no axl compiler emits `imagePullSecrets`, and
  this is a home network.
- **Three names resolve to it inside the cluster.** Each node gets a
  `hosts.toml` for `localhost:5001`, `homelab:5001` and `homelab.local:5001`,
  all pointing at `http://kind-registry:5000`. So an image pushed from the
  laptop as `homelab:5001/iris:v1` and compiled into a pipeline under that
  exact name pulls without anyone rewriting the reference — the whole point
  of `--push` being the production path.

### Pulling is configured; pushing is not

Worth being precise about, because the two halves have different rules and
the asymmetry is easy to trip over.

**Pulling always works**, by any of the three names, because containerd on
each node is told where to go by the `hosts.toml` files above. Nothing else
is needed.

**Pushing by hostname does not work out of the box, on any machine —
including this one.** The registry speaks plain HTTP, and Docker refuses
plain HTTP to any registry except `127.0.0.0/8` and `::1/128`. Verified here:

```
$ docker push homelab:5001/busybox:probe
failed to do request: Head "https://homelab:5001/v2/...":
    http: server gave HTTP response to HTTPS client
$ docker push localhost:5001/busybox:probe      # same registry, same daemon
<succeeds>
```

So there are two working paths, and which you want depends on where you build:

1. **Push as `localhost:5001/...`.** No configuration anywhere. Works from
   this box directly, and from any machine with `ssh -L 5001:localhost:5001
   homelab` open. The reference compiled into the pipeline is then
   `localhost:5001/iris:v1`, which the nodes resolve perfectly well — that is
   exactly why `up.sh` writes a `hosts.toml` for `localhost:5001` and not
   only for the hostname.
2. **Push as `homelab:5001/...`**, which needs that daemon configured once:

   ```json
   { "insecure-registries": ["homelab:5001"] }
   ```

   in `/etc/docker/daemon.json` (Docker Desktop: Settings → Docker Engine),
   then restart Docker. Root on this box, so `05-k8s-host.sh` does not do it
   — path 1 makes it unnecessary here.

Path 1 is the better default: it needs no privileged change on any machine,
and the resulting image reference is portable to anyone else with the same
forward open. It is also verified end to end — an image pushed to
`localhost:5001` was pulled by the worker as
`localhost:5001/busybox:probe` in 1.4 s, with no rewriting of the reference.

## Using the cluster from another machine

The UI, the S3 endpoint and the registry are already on the LAN, so from the
laptop `http://homelab:8080` and `http://homelab:8333` need nothing at all.
Two things do need setting up.

### kubectl

The API server listens on `127.0.0.1:6443` only, and its certificate covers
`localhost`, `127.0.0.1`, `172.18.0.2` and `homelab-control-plane` — **not**
`homelab`. So this is not merely a security preference: pointing kubectl at
`https://homelab:6443` would fail to connect *and* fail certificate
validation. Forward the port instead, in `~/.ssh/config` on the laptop:

```
Host homelab
    LocalForward 6443 127.0.0.1:6443
    LocalForward 5001 localhost:5001    # optional, for path 1 above
```

Then copy the kubeconfig across, with an `ssh homelab` session open:

```bash
ssh homelab 'kind get kubeconfig --name homelab' > ~/.kube/config-homelab
KUBECONFIG=~/.kube/config-homelab kubectl get nodes
```

It works unmodified: the server URL is already `https://127.0.0.1:6443`, and
the CA, client certificate and key are all embedded in the file rather than
referenced by path. Merge it into `~/.kube/config` if you prefer a context to
a separate file. Re-copy after any `down.sh && up.sh`, since the client
certificate is regenerated with the cluster.

`kind get kubeconfig` needs Docker access, so run it as a user in the
`docker` group.

### Pushing images

Covered above: either keep `LocalForward 5001` open and push to
`localhost:5001`, or configure `insecure-registries` on the laptop's Docker
and push to `homelab:5001`.

## Disk: where things actually land

PVC sizes on kind are advisory. The default StorageClass is kind's
local-path provisioner, which does not enforce requests; the numbers in the
manifests are documentation, not limits. Where the bytes go:

- kind starts each node container with `/var` as an anonymous Docker volume
  (`pkg/cluster/internal/providers/docker/provision.go`: `"--volume", "/var"`).
  That holds the node's containerd image cache *and* the local-path PVCs
  behind MySQL and seaweedfs.
- Docker's data root on this box is the default, `/var/lib/docker`, on the
  single root filesystem (457 GB, 421 GB free before any of this).

So the whole cluster is under one directory on one disk. Watch it with:

```bash
docker system df                       # images, containers, volumes — the volumes line is the nodes
sudo du -sh /var/lib/docker            # the honest number
docker exec homelab-worker crictl images   # what the worker has cached
```

MySQL keeps the upstream 20Gi claim. seaweedfs is patched to a nominal
200Gi so that, in a Kubernetes that does enforce claims, the artifact store
is never the first thing to fill up. Neither number changes anything here.

**What the first build actually cost**, as a baseline to compare against:
the box went from 13 GB used to 25 GB — about 12 GB for the node image, the
two nodes' containerd caches, KFP's ten-odd images and the registry. Of that,
`docker system df` attributed 9.6 GB to volumes (the nodes' `/var`) and
1.6 GB to images. `up.sh` took roughly ten minutes end to end over Wi-Fi,
almost all of it image pulls; the cluster itself was ready 11 seconds after
kind started it.

## Host sysctls

kind's [known issues](https://kind.sigs.k8s.io/docs/user/known-issues/#pod-errors-due-to-too-many-open-files)
document pods failing with "too many open files" on multi-node clusters,
fixed by raising `fs.inotify.max_user_watches` to at least 524288 and
`fs.inotify.max_user_instances` to at least 512. This box ships 518912 and
128 — both below the floor. [`scripts/05-k8s-host.sh`](https://github.com/pedrospinosa/t2-mac-ubuntu-server/blob/master/scripts/05-k8s-host.sh) sets 1048576 and 8192
in `/etc/sysctl.d/99-kind-inotify.conf`, the values axl's nightly uses, so
the cluster here is never tighter than the one the test suite is proven on.
This is host configuration, so it lives with the other host scripts, not in
`cluster.yaml`.

## Checked, and not a problem

- **The Wi-Fi watchdog's driver reload.** `t2-net-check` and
  `t2-wifi-repair` ([08-network-recovery.md](https://github.com/pedrospinosa/t2-mac-ubuntu-server/blob/master/docs/08-network-recovery.md)) touch
  only `brcmfmac` and `wpa_supplicant`. Docker's bridges and kind's network
  are untouched by a driver reload, and the watchdog has no load or memory
  triggers that a cluster start could trip. Its *reboot* path is a different
  matter — see below.
- **Subnets.** The LAN is a /24 in 192.168.0.0/16. Docker's default bridge is
  172.17.0.0/16, kind's network is 172.18.0.0/16, pods 10.244.0.0/16,
  services 10.96.0.0/16. Nothing overlaps.
- **Memory.** 62 GB with 60 free; KFP's requests total well under 2 GB.
  No limits are set anywhere.

## After a reboot

kind creates its node containers with `--restart=on-failure:1`, and the
registry with `restart=always`. On this box a shutdown ends the nodes with a
non-zero exit code, so **Docker starts all of them again at boot**, by itself,
in whatever order, and before the clock is right (below). Started that way, a
node can land on another node's address. That matters here more than on most boxes, because this one reboots
itself: when `t2-wifi-repair` cannot recover the link, the watchdog reboots
([08-network-recovery.md](https://github.com/pedrospinosa/t2-mac-ubuntu-server/blob/master/docs/08-network-recovery.md)).

**What now happens:** `homelab-kind.service`, installed by
[`scripts/07-kind-autostart.sh`](https://github.com/pedrospinosa/t2-mac-ubuntu-server/blob/master/scripts/07-kind-autostart.sh)
in the host repository, runs after Docker at every boot, as the normal user:

```bash
./hl -p homelab recover          # the same, by hand, at any time
journalctl -u homelab-kind.service   # what it did at this boot
```

`cluster/recover.sh` waits for Docker and for a believable clock, starts
each stopped node on its own address, waits for the kubelets and the API
server, and then until every pod has reported Ready since its node last
started. A watchdog reboot therefore costs the cluster a minute or two once
the network is back, and nothing else: KFP's database and artifacts are on
the nodes' volumes and survive. On a running cluster `recover` changes
nothing. The unit runs beside the rest of boot (it does not hold it up), and
`systemctl status homelab-kind.service` says whether this boot's recovery
succeeded; it fails if any workload is still not Ready after ten minutes,
naming it.

### The clock at boot

This box starts every boot with its clock about three months behind (the
journal shows each boot beginning on 2026-07-27), and chrony puts it right
about a minute later, over the network. With the clock that far back, every
certificate in the cluster is "not yet valid". So `recover` first waits
until the clock is past the moment the nodes last stopped, which Docker
recorded while it was still right. After a watchdog reboot the network is
often what failed, so that wait can be long; it gives up after 30 minutes
and says why.

### Why a plain `docker start` is not enough

A node should come back on the address it was created with. After a reboot
Docker can hand it another, in two ways:

- The registry restarts first and rejoins the `kind` network, taking the
  lowest free address, which is a node's.
- Two clusters share the `kind` network. Nodes started in a different order
  swap addresses.

Both were reproduced on the test cluster on 2026-11-14. kind's entrypoint
repairs a moved node's own certificate and kubelet flags, but the cluster
still broke: after two nodes swapped, both reported the same InternalIP, the
JobSet controller crash-looped and KFP stopped answering, while the API
server itself was fine. Removing dead static-pod sandboxes, the remedy in
earlier notes, does not help with that.

So `up` records each node's address inside the node
(`/kind/homelab-node-ip`), once, and only while its container address, its
kubelet's node-ip and (on a control plane) the API server's advertise address
all agree. `recover` pins that address as a static IP before the node starts,
restarts a node it finds running on another address, and moves the registry
aside if it holds the address (a trap puts it back however recover ends):
nodes reach the registry by name, so its own address does not matter. If a
disposable profile's node (`LONG_LIVED=0`) holds the address while off its
own recorded one, `recover` stops it: it is broken there anyway, and its own
profile's `recover` (or `up`) starts it again on its own address. Every other
holder is refused, with the reason: a long-lived profile's node, which
nothing here would start again; a node of a cluster no profile makes, or one
with no recorded address; one on its own recorded address (two clusters
recorded the same one); anything that is not a kind node. A node without a
record (a cluster made before this) is started on whatever Docker gives, with
a warning.

A new cluster's nodes are pinned by `up` as soon as they are recorded (it
stops them and `recover` starts them pinned), so no node is left unpinned
until its first reboot. A cluster made before that is pinned the next time
`recover` starts a node of it.

The dead-sandbox cleanup is still there, as a last resort: only if the API
server is not ready after two minutes, and only the NotReady sandboxes of
etcd, kube-apiserver, kube-controller-manager and kube-scheduler. The kubelet
removes other dead sandboxes on its own after a restart.

### What the first real reboot did

2026-11-14, `sudo reboot`, nobody logged in. From `journalctl -b -u
homelab-kind.service`:

1. The clock read 2026-07-27, 110 days behind; recover waited.
2. chrony stepped it about 45 seconds into the boot, and recover went on.
3. Docker had already started both nodes. The worker had its own address;
   the control plane was on .4, because the registry had taken its .2.
   recover stopped it, moved the registry off .2, pinned the control plane
   to .2 and started it, and put the registry back (.4).
4. API server ready 75 seconds later, every deployment Available about two
   minutes after that: 2 min 40 s from boot. `verify` 39/39, `diff` clean.

**A limit it showed:** the worker, started by Docker while the clock read
July and on its own address, was left running and is not pinned. Its start
time is from July, so "Ready since its node started" cannot tell fresh pods
from stale on that node. This time it made no difference (`verify` passed);
`recover` pins a node the next time it starts one, or finds it on the wrong
address.

### What the second one did

2026-11-18, with `test` and `platform-test` on the box beside `homelab`.
Docker started every cluster's nodes at boot. `platform-test`, made that
morning, had never been through `recover`, so none of its nodes was pinned,
and they took the lowest free addresses: its second worker took .3, the live
worker's. `recover` stopped the live worker (it was on .2), started the
control plane on .2, and then refused, because `homelab-kf-test-worker2` held
.3: `homelab` was left with its worker NotReady and its pods Pending until
someone stopped the test nodes and ran `recover` for each profile. That
refusal is what `recover` now replaces with stopping the misplaced node
(T7's `neighbour` stage), and `up` now pins a new cluster at once. Only
`homelab` is recovered at boot (`HOMELAB_PROFILES` in
`/etc/default/homelab-kind`): a test cluster's node stopped this way stays
down, and its other nodes may be running unpinned on other addresses, until
its own `recover` or `up`.

`tests/reboot.sh` does all of this on purpose on a disposable profile: a
clean stop, a kill with the cleanup forced, the registry holding the control
plane's address while the worker starts first, another disposable profile's
node holding it (stopped by recover) and one recording it as its own
(refused), a node already running on another address, and nodes started by
hand rather than by recover.

## Tear down and recreate

```bash
./hl -p homelab down --yes-destroy-live              # cluster only
./hl -p homelab down --yes-destroy-live --registry   # and the registry (refused while another cluster uses it)
./hl -p homelab up                                   # back again
```

`down.sh` never prunes Docker's image cache: the node images and every
pulled layer stay, and `docker system prune` is a decision to make on
purpose. Never `netplan apply` anything while doing this — not that the
cluster touches netplan, but the rule stands: this box has one link and it
is Wi-Fi.

## Two toolsets: the platform profiles

The multi-user profiles (`platform`, `platform-test`, spec P4) run the kind
and node image that Kubeflow's Community Distribution is tested on at
`KUBEFLOW_DIST_VERSION`, read from its
`tests/install_KinD_create_KinD_cluster_install_kustomize.sh` at that tag: for
26.03.1, kind v0.32.0 and Kubernetes 1.36.1. Kubeflow's script takes whatever
kubectl is newest; here it is pinned to the newest 1.36 patch, since kubectl
supports one minor version of skew either way and 1.33 against 1.36 is three.
The standalone profiles keep dagship's nightly versions above. A profile
chooses with `TOOLS=platform`, and `lib/common.sh` then takes the
`PLATFORM_*` pins from `versions.env`.

From the same script, two more create-time settings, kept only for the
platform profiles (the `hl:platform` blocks of `cluster/kind.yaml.tmpl`): the
API server issues service-account tokens as `https://kubernetes.default.svc`,
which the distribution's oauth2-proxy and Istio expect of in-cluster tokens,
and there is a second worker. Ours, not the script's: the API server also
runs the `DenyServiceExternalIPs` admission plugin (with kubeadm's
`NodeRestriction`), since a Profile's editors may create Services and a
Service's `externalIPs` could take traffic meant for any address
(CVE-2020-8554; components/kubeflow-roles).

**How the gateway gets 8443 and 8880.** kind maps the host ports to NodePorts
30043 and 30008 on the control-plane node (`GATEWAY_NODE_HTTPS_PORT`,
`GATEWAY_NODE_HTTP_PORT`, set by each platform profile), and the Istio
component makes the gateway's Service a NodePort on those; lint checks the
two agree. The gateway pod runs on that same node and its Service has
`externalTrafficPolicy: Local`, so traffic reaches it unNATed, with its
client's address, and its NetworkPolicy can tell the cluster's own pods
(which it refuses) from everyone else. Both ports sit in the NodePort range's
static band (30000 to 30085 for the default range), which the API server
never assigns on its own, so no Service created earlier can hold them.

P4-1 first planned the ingress-nginx pattern instead, the gateway pod taking
the node's own 80 and 443 as `hostPort`; that cannot work, because
`istio-system` enforces the restricted Pod Security standard, which forbids
a hostPort, and relaxing it would weaken istiod too. The mapping is
create-time, and it changed before any platform cluster depended on it
(`platform-test` was recreated; `platform` did not exist). The standalone
profiles keep the node's 80 and 443, as the live cluster was created (C5).

Two kinds and two kubectls live side by side in `~/.local/bin`, each under its
version (`kind-<version>`, `kubectl-<version>`), and every script calls them
through the `kind()` and `kubectl()` functions in `lib/common.sh`, never
through whatever is first on `PATH`. Those functions never download: `up`,
`down`, `render` and `registry-gc` fetch (`hl_tool`), and `recover`, which runs
at boot when the network may be down, only checks (`hl_need`). A plain `kind`
or `kubectl` from before this change whose checksum is the pin is adopted
under its versioned name, offline. `registry-gc` reads each cluster with the
kubectl of the profile that names it.

To run a profile's kubectl by hand, call it by version with the profile's
context: `~/.local/bin/kubectl-<version> --context kind-<cluster>`; the
versions are in `versions.env`. Plain `kubectl` and `kind` on `PATH` are
whatever you installed yourself.

Checked on `platform-test` when this was set up (2026-11-16): the
`ingress-ready` node label still applies through the same kubeadm patch, and
containerd 2.3 on the 1.36 node image still reads the registry `config_path`,
so pulls from `localhost:5001` work unchanged.
