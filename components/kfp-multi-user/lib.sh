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
# platform-test: a smoke test's user with eight keys).

# kfp_store_orphans: the store users the profile controller made (they hold
# private-artifacts/<their own name>/) for a namespace that no longer
# exists, one name per line. Fails when the cluster or the store cannot be
# asked. The store's configuration, secrets included, is read into memory
# and never printed.
kfp_store_orphans() {
  local have
  have="$(kc get namespaces -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')" || return 1
  # An answer without the store's own namespace is not the cluster's list:
  # with it, every user would look orphaned, and install.sh deletes those.
  grep -qxF kubeflow <<<"$have" || return 1
  kc -n kubeflow exec deploy/seaweedfs -c seaweedfs -- sh -c 'echo s3.configure | weed shell' 2>/dev/null | HL_NAMESPACES="$have" python3 -I -c '
import json, os, sys
t = sys.stdin.read(); c = json.loads(t[t.find("{"):t.rfind("}") + 1])
have = set(os.environ["HL_NAMESPACES"].split())
for i in c.get("identities", []):
    n = i.get("name") or ""
    own = ":mlpipeline/private-artifacts/%s/*" % n
    if n and n not in have and any(a.endswith(own) for a in i.get("actions", [])):
        print(n)'
}

# kfp_store_user_delete NAME: the store user and every key it was given.
kfp_store_user_delete() {
  printf 's3.configure -user %s -delete -apply\n' "$1" | kc -n kubeflow exec -i deploy/seaweedfs -c seaweedfs -- weed shell >/dev/null 2>&1
}
