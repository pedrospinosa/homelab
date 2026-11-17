# shellcheck shell=bash
#
# lib.sh — the store's users whose namespace is gone, so install.sh,
# drift.sh, verify.sh and the dashboard's smoke test judge and remove them
# the same way. Sourced after lib/common.sh.
#
# The Pipelines profile controller gives each Profile namespace a SeaweedFS
# user, named after it. Nothing removes that user when the namespace goes:
# its keys keep working, and a namespace made again under the same name
# gets one key more while the old ones stay valid for it (seen on
# platform-test: a smoke test's user with eight keys). A user deleted while
# its namespace is being deleted comes back: the namespace's Secret is gone
# by then, and the controller makes a user and a key for a namespace
# without one.

# kfp_store_orphans: the store users the profile controller made (they hold
# private-artifacts/<their own name>/) for a namespace that no longer
# exists, one name per line. Fails when the cluster or the store cannot be
# asked. The store's configuration, secrets included, is read into memory
# and never printed.
#
# The store is read first and the namespaces after it: a user is only ever
# made for a namespace that exists, so every user in the store's answer
# whose namespace is missing from the later list had it deleted. The other
# order would call a namespace made in between an orphan, and install.sh
# deletes those (its Secret would keep a key the store no longer knows: the
# controller makes a key only for a namespace without the Secret).
kfp_store_orphans() {
  local users have
  users="$(kc -n kubeflow exec deploy/seaweedfs -c seaweedfs -- sh -c 'echo s3.configure | weed shell' 2>/dev/null | python3 -I -c '
import json, sys
t = sys.stdin.read(); c = json.loads(t[t.find("{"):t.rfind("}") + 1])
for i in c.get("identities", []):
    n = i.get("name") or ""
    own = ":mlpipeline/private-artifacts/%s/*" % n
    if n and any(a.endswith(own) for a in i.get("actions", [])):
        print(n)')" || return 1
  have="$(kc get namespaces -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')" || return 1
  # An answer without the store's own namespace is not the cluster's list:
  # with it, every user would look orphaned.
  grep -qxF kubeflow <<<"$have" || return 1
  local n
  while read -r n; do
    [[ -n "$n" ]] || continue
    grep -qxF "$n" <<<"$have" || printf '%s\n' "$n"
  done <<<"$users"
}

# kfp_store_user_delete NAME: the store user and every key it was given.
kfp_store_user_delete() {
  printf 's3.configure -user %s -delete -apply\n' "$1" | kc -n kubeflow exec -i deploy/seaweedfs -c seaweedfs -- weed shell >/dev/null 2>&1
}

# kfp_store_forget NAMESPACE...: for a smoke test's throwaway Profiles, once
# they are deleted: wait for each namespace to go, then delete its store
# user. One deleted earlier comes back (above). Says so when it could not,
# and never fails: it runs in cleanups.
kfp_store_forget() {
  local n gone
  for n in "$@"; do kc wait --for=delete "namespace/$n" --timeout=180s >/dev/null 2>&1 || true; done
  gone="$(kfp_store_orphans)" || { err "smoke cleanup: could not list the store's users"; return 0; }
  for n in "$@"; do
    if kc get namespace "$n" >/dev/null 2>&1; then
      err "smoke cleanup: namespace $n is still being deleted; its store user goes at the next up"
    elif grep -qxF "$n" <<<"$gone"; then
      kfp_store_user_delete "$n" || err "smoke cleanup: could not delete $n's store user"
    fi
  done
}
