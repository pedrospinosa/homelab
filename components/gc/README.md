# components/gc

A schedule for [`./hl prune --apply`](../../cluster/prune.sh): a systemd timer
of the user's own, on the host. **Optional.** A profile has it only if it
lists `gc` in `COMPONENTS`; without it, `./hl prune` is run by hand when the
disk asks for it.

It is the one component that is not in the cluster. It has no manifests, so
`hl diff` has nothing to compare for it, and `hl down` runs its
`uninstall.sh`, since deleting a cluster does not reach the host's systemd.

## What cleans what

What a cluster leaves behind sits in three places, and only one of them needs
this component:

| Where | What cleans it | When |
|---|---|---|
| Images inside the kind nodes | The kubelet (`cluster/kind.yaml.tmpl`): an image no container has used for `IMAGE_GC_MAX_AGE` is removed, and all unused ones above 85% of the disk. | Always, by itself. |
| The host's Docker: the copies builds leave after their push | `./hl prune` | By hand, or on this component's schedule. |
| The local registry | `./hl prune`, through `registry-gc` | The same. |

`./hl prune` without `--apply` lists and changes nothing. It only ever names
images tagged for the local registry (`localhost:5001/...`), never a
container, a volume, or an image under another name: other projects share the
box's Docker. Docker's build cache carries no project's name, so it is left
alone unless `--build-cache` is passed, and the schedule does not pass it.

## Settings

In `profiles/common.env`:

| Setting | Default | What |
|---|---|---|
| `GC_ON_CALENDAR` | `Sun *-*-* 04:30:00` | When it runs: a systemd `OnCalendar` expression. |
| `GC_OLDER_THAN_DAYS` | `7` | An image younger than this is kept. |

## What to know

- **No root.** The units are the user's (`~/.config/systemd/user`), written
  from `extra/*.tmpl`. A user's timers run while that user has a session;
  `loginctl enable-linger <user>` makes them run always, may ask for root, and
  is not done here. `install.sh` says which it is. A run missed while the box
  was off or the user logged out happens at the next start (`Persistent=true`).
- **It runs the checkout that installed it.** The service's `ExecStart` is
  this checkout's `hl`; move the checkout and `up` rewrites the unit, and
  `verify.sh` fails until it does.
- **What the registry part removes** is `registry-gc`'s: a tag nothing in any
  kind cluster on the box refers to, and that no `images/<name>/build.sh`
  pushes from today's pins. An image a project built and no pod uses any more
  goes; the project's next build pushes it again.

## Files

| Path | What |
|---|---|
| `extra/homelab-gc.service.tmpl`, `extra/homelab-gc.timer.tmpl` | The two units. |
| `install.sh` | Writes them with this checkout's path and the settings, and enables the timer. Refuses where the user has no systemd of its own. |
| `verify.sh` | The timer is enabled and waiting, the units are what `install.sh` would write today, the last run did not fail. `--smoke` runs `hl prune` without `--apply`. |
| `uninstall.sh` | Disables the timer and removes the units. |

## What has gone wrong before

Nothing yet.
