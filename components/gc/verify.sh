#!/usr/bin/env bash
#
# verify.sh — is the prune scheduled, by this checkout, as the settings say?
# One `ok` or `FAIL` line per assertion; exit 1 if any failed.
#
#   verify.sh           read-only: the timer is enabled and waiting, and the
#                       two units are what install.sh would write today
#   verify.sh --smoke   also runs `hl prune` as the service would, without
#                       --apply: it lists and changes nothing

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
smoke=0
case "${1:-}" in --smoke*) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/gc"
dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
export HL_ROOT GC_OLDER_THAN_DAYS GC_ON_CALENDAR

unit_current() {  # NAME VARS: the installed unit is the template filled in today
  # shellcheck disable=SC2016
  [[ -r "$dir/$1" ]] && [[ "$(envsubst "$2" < "$here/extra/$1.tmpl")" == "$(cat "$dir/$1")" ]]
}
hl_check "homelab-gc.timer is enabled" test "$(systemctl --user is-enabled homelab-gc.timer 2>/dev/null)" = enabled
hl_check "homelab-gc.timer is waiting for its next run" test "$(systemctl --user is-active homelab-gc.timer 2>/dev/null)" = active
# shellcheck disable=SC2016
hl_check "homelab-gc.service runs this checkout's hl prune --apply --older-than $GC_OLDER_THAN_DAYS" unit_current homelab-gc.service '${HL_ROOT} ${GC_OLDER_THAN_DAYS}'
# shellcheck disable=SC2016
hl_check "homelab-gc.timer fires on '$GC_ON_CALENDAR'" unit_current homelab-gc.timer '${GC_ON_CALENDAR}'
hl_check "the last run, if there was one, did not fail" test "$(systemctl --user is-failed homelab-gc.service 2>/dev/null)" != failed

if (( smoke )); then
  hl_check "smoke: hl prune lists what it would remove, and changes nothing" "$HL_ROOT/hl" prune --older-than "$GC_OLDER_THAN_DAYS"
fi

hl_verify_done
