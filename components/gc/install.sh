#!/usr/bin/env bash
#
# install.sh — schedule `./hl prune --apply` on this host: a systemd timer of
# the user's own, so nothing here needs root. Optional: a profile has it only
# if it lists `gc` in COMPONENTS; without it `./hl prune` is run by hand.
#
# The units go to the user's systemd directory, from extra/*.tmpl, with this
# checkout's path in them: the timer runs the `hl` of the checkout that
# installed it. Safe to re-run; a changed setting rewrites the units.
#
# A user's timers run while that user has a session, or always if lingering
# is on (`loginctl enable-linger`, which may ask for root and is not done
# here). install.sh says which it is.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
hl_require envsubst systemctl
here="$HL_ROOT/components/gc"
dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

systemctl --user is-system-running >/dev/null 2>&1 || [[ "$(systemctl --user is-system-running 2>/dev/null)" == degraded ]] \
  || die "gc: this user has no systemd of its own running (systemctl --user); run ./hl prune by hand, or take gc out of COMPONENTS"

mkdir -p "$dir"
export HL_ROOT GC_OLDER_THAN_DAYS GC_ON_CALENDAR
# shellcheck disable=SC2016   # the literal variable names envsubst replaces
envsubst '${HL_ROOT} ${GC_OLDER_THAN_DAYS}' < "$here/extra/homelab-gc.service.tmpl" > "$dir/homelab-gc.service"
# shellcheck disable=SC2016
envsubst '${GC_ON_CALENDAR}' < "$here/extra/homelab-gc.timer.tmpl" > "$dir/homelab-gc.timer"
systemctl --user daemon-reload
systemctl --user enable --now homelab-gc.timer >/dev/null 2>&1 || die "gc: could not enable homelab-gc.timer"
next="$(systemctl --user show homelab-gc.timer -p NextElapseUSecRealtime --value 2>/dev/null || true)"
ok "gc: homelab-gc.timer enabled; next run ${next:-unknown} (hl prune --apply --older-than $GC_OLDER_THAN_DAYS)"
if [[ "$(loginctl show-user "$USER" -p Linger --value 2>/dev/null || true)" == yes ]]; then
  ok "gc: lingering is on, so it runs whether or not $USER is logged in"
else
  info "gc: lingering is off, so it runs only while $USER has a session; a missed run happens at the next one. \`loginctl enable-linger $USER\` makes it unconditional."
fi
