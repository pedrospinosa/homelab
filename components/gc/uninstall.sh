#!/usr/bin/env bash
#
# uninstall.sh — stop scheduling the prune: disable the timer and remove the
# two units. Nothing else is on the host from this component. Safe to re-run.
# `hl down` runs this for a profile that lists gc, since deleting the cluster
# does not reach the host's systemd.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
systemctl --user disable --now homelab-gc.timer >/dev/null 2>&1 || true
rm -f "$dir/homelab-gc.timer" "$dir/homelab-gc.service"
systemctl --user daemon-reload >/dev/null 2>&1 || true
ok "gc: homelab-gc.timer removed"
