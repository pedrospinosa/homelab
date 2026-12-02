# shellcheck shell=bash
# lib.sh — the model reader, shared by install.sh, drift.sh, verify.sh and
# uninstall.sh: one store user whose key is in a Secret that the
# ServiceAccount kserve-models carries. KServe's storage initializer
# downloads a model with it; MLflow stays the only writer. Sourced after
# lib/common.sh and hl_load_profile.
#
# What the reader may do is a policy in the store, not the store's simpler
# per-user actions, because of how the storage initializer starts: with a
# HeadBucket, which this store answers only to a user allowed to list the
# whole bucket (found on the test cluster: a user with Read and List on the
# prefix alone got 403 before reading anything). So the policy is
#   - s3:GetObject on MLflow's artifacts only: no object outside that prefix
#     is readable;
#   - s3:ListBucket on the bucket: key names everywhere in it are listable;
#   - nothing else: no write, delete, tagging or multipart upload anywhere.
# Keys travel on weed shell's stdin, never in argv, and are never printed.
#
# shellcheck disable=SC2034   # read by the scripts that source this file

KSERVE_MODELS_SECRET=kserve-models-s3
KSERVE_MODELS_SA=kserve-models
KSERVE_MODELS_USER=kserve-models
KSERVE_MODELS_POLICY=kserve-models
# What the reader reads: MLflow's artifacts destination (components/mlflow:
# s3://mlpipeline/mlflow).
KSERVE_MODELS_BUCKET=mlpipeline
KSERVE_MODELS_PREFIX=mlflow
# The store, by the names both hosts present it under.
KSERVE_STORE_ENDPOINT="seaweedfs.${KFP_NAMESPACE}:8333"

# The policy, written the way the store hands it back (one action and one
# resource per statement, as strings), so the two compare equal.
kserve_models_policy() {
  printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"s3:ListBucket","Resource":"arn:aws:s3:::%s"},{"Effect":"Allow","Action":"s3:GetObject","Resource":"arn:aws:s3:::%s/%s/*"}]}' \
    "$KSERVE_MODELS_BUCKET" "$KSERVE_MODELS_BUCKET" "$KSERVE_MODELS_PREFIX"
}

kserve_store() { kc -n "$KFP_NAMESPACE" exec -i deploy/seaweedfs -c seaweedfs -- "$@"; }
# Commands on stdin, run by the store's own administration shell.
kserve_weed() { kserve_store weed shell >/dev/null 2>&1; }

# Every store user as "name|key...|action...|policy...", each list sorted
# and space-separated. Fails if the
# store cannot be asked or answers something that is not its configuration.
kserve_store_identities() {
  echo s3.configure | kserve_store weed shell 2>/dev/null | python3 -I -c '
import json, sys
t = sys.stdin.read(); c = json.loads(t[t.find("{"):t.rfind("}") + 1])
for i in c["identities"]:
    print("|".join([i["name"], " ".join(sorted(cr["accessKey"] for cr in i.get("credentials", []))),
                    " ".join(sorted(i.get("actions", []))), " ".join(sorted(i.get("policyNames", [])))]))'
}
# The policy as the store holds it, one canonical line; empty when it has none.
kserve_store_policy() {
  local out
  out="$(printf 's3.policy -get -name=%s\n' "$KSERVE_MODELS_POLICY" | kserve_store weed shell 2>/dev/null)" || true
  grep '^{' <<<"$out" | head -n 1 | jq -cS . 2>/dev/null || true
}

# A key of the Secret, decoded; empty when the Secret or the key is absent.
kserve_models_secret_key() {
  kc -n "$KFP_NAMESPACE" get secret "$KSERVE_MODELS_SECRET" -o jsonpath="{.data.$1}" 2>/dev/null | base64 -d 2>/dev/null || true
}
# Only the shape install.sh makes is ever given to weed shell: a key is
# typed into an administrator's shell, so one holding a newline or a flag
# (" -user kubeflow-admin") must never get there.
kserve_models_key_shapes() { [[ "$1" =~ ^[0-9a-f]{32}$ && "$2" =~ ^[0-9a-f]{64}$ ]]; }

# The annotations KServe's storage initializer reads on the Secret.
kserve_models_annotations() {
  printf '{"serving.kserve.io/s3-endpoint":"%s","serving.kserve.io/s3-region":"us-east-1","serving.kserve.io/s3-useanoncredential":"false","serving.kserve.io/s3-usehttps":"0"}' "$KSERVE_STORE_ENDPOINT"
}

kserve_models_user_delete() {
  printf 's3.configure -user %s -delete -apply\ns3.policy -delete -name=%s\n' "$KSERVE_MODELS_USER" "$KSERVE_MODELS_POLICY" | kserve_weed
}

# Is the store's side as it should be? The user holds exactly the key given,
# no action of its own, and the one policy, whose document is ours. Says
# what is not, one line each. 0 as it should be, 1 not, 2 cannot ask.
kserve_models_store_drift() {
  local ak="$1" ids line rc=0
  ids="$(kserve_store_identities)" || { err "kserve: cannot read the store's users"; return 2; }
  line="$(awk -F'|' -v u="$KSERVE_MODELS_USER" '$1 == u' <<<"$ids")"
  if [[ -z "$line" ]]; then
    printf '      store user %s: missing (install.sh creates it)\n' "$KSERVE_MODELS_USER"
    return 1
  fi
  if [[ "$(cut -d'|' -f2 <<<"$line")" != "$ak" ]]; then
    printf '      store user %s: its key is not exactly the one in Secret %s\n' "$KSERVE_MODELS_USER" "$KSERVE_MODELS_SECRET"
    rc=1
  fi
  if [[ "$(cut -d'|' -f3- <<<"$line")" != "|$KSERVE_MODELS_POLICY" ]]; then
    printf '      store user %s: its actions are "%s" and its policies "%s"; wanted no action and the policy %s\n' \
      "$KSERVE_MODELS_USER" "$(cut -d'|' -f3 <<<"$line")" "$(cut -d'|' -f4 <<<"$line")" "$KSERVE_MODELS_POLICY"
    rc=1
  fi
  if [[ "$(kserve_store_policy)" != "$(kserve_models_policy | jq -cS .)" ]]; then
    printf '      store policy %s: missing, or not the one install.sh writes\n' "$KSERVE_MODELS_POLICY"
    rc=1
  fi
  return "$rc"
}

# Say what is wrong with the reader, one line each, and return 1; nothing
# and 0 when it is as install.sh leaves it; 2 when the cluster or the store
# cannot be asked. Read-only, and prints no key.
kserve_models_drift() {
  local ak sk ann rc=0 r=0
  if ! kc -n "$KFP_NAMESPACE" get secret "$KSERVE_MODELS_SECRET" >/dev/null 2>&1; then
    kc get namespace "$KFP_NAMESPACE" >/dev/null 2>&1 || { err "kserve: cannot read namespace $KFP_NAMESPACE"; return 2; }
    printf '      Secret %s/%s: missing (install.sh creates it)\n' "$KFP_NAMESPACE" "$KSERVE_MODELS_SECRET"
    return 1
  fi
  ak="$(kserve_models_secret_key AWS_ACCESS_KEY_ID)" sk="$(kserve_models_secret_key AWS_SECRET_ACCESS_KEY)"
  if ! kserve_models_key_shapes "$ak" "$sk"; then
    printf '      Secret %s/%s: its keys are not the shape install.sh makes\n' "$KFP_NAMESPACE" "$KSERVE_MODELS_SECRET"
    rc=1
  fi
  unset sk
  ann="$(kc -n "$KFP_NAMESPACE" get secret "$KSERVE_MODELS_SECRET" -o json | jq -cS '.metadata.annotations // {} | with_entries(select(.key | startswith("serving.kserve.io/")))')" || return 2
  if [[ "$ann" != "$(kserve_models_annotations | jq -cS .)" ]]; then
    printf '      Secret %s/%s: its serving.kserve.io annotations are %s\n' "$KFP_NAMESPACE" "$KSERVE_MODELS_SECRET" "$ann"
    rc=1
  fi
  kserve_models_store_drift "$ak" || r=$?
  (( r == 2 )) && return 2
  (( r == 0 )) || rc=1
  return "$rc"
}

# Make the reader, or bring it back to what it should be: the Secret (a
# random key, made once and kept), the policy, and the store user with that
# key alone and that policy alone.
kserve_models_reader() {
  local ak sk ids line o
  ak="$(kserve_models_secret_key AWS_ACCESS_KEY_ID)" sk="$(kserve_models_secret_key AWS_SECRET_ACCESS_KEY)"
  if kc -n "$KFP_NAMESPACE" get secret "$KSERVE_MODELS_SECRET" >/dev/null 2>&1 && ! kserve_models_key_shapes "$ak" "$sk"; then
    kc -n "$KFP_NAMESPACE" delete secret "$KSERVE_MODELS_SECRET" >/dev/null || die "kserve: cannot replace $KFP_NAMESPACE/$KSERVE_MODELS_SECRET"
    err "kserve: $KFP_NAMESPACE/$KSERVE_MODELS_SECRET held keys this did not make; replaced by a new one"
  fi
  unset ak sk
  if kc -n "$KFP_NAMESPACE" get secret "$KSERVE_MODELS_SECRET" >/dev/null 2>&1; then
    ok "kserve: Secret $KFP_NAMESPACE/$KSERVE_MODELS_SECRET present, kept"
  else
    HL_AK="$(openssl rand -hex 16)" HL_SK="$(openssl rand -hex 32)" HL_NS="$KFP_NAMESPACE" HL_SECRET="$KSERVE_MODELS_SECRET" \
    HL_ANNOTATIONS="$(kserve_models_annotations)" python3 -I -c '
import base64, json, os
b = lambda v: base64.b64encode(v.encode()).decode()
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
    "metadata": {"name": os.environ["HL_SECRET"], "namespace": os.environ["HL_NS"],
                 "annotations": json.loads(os.environ["HL_ANNOTATIONS"])},
    "data": {"AWS_ACCESS_KEY_ID": b(os.environ["HL_AK"]), "AWS_SECRET_ACCESS_KEY": b(os.environ["HL_SK"])}}))' \
      | kc create -f - >/dev/null || die "kserve: cannot create Secret $KFP_NAMESPACE/$KSERVE_MODELS_SECRET"
    ok "kserve: Secret $KFP_NAMESPACE/$KSERVE_MODELS_SECRET created (a random read-only store key)"
  fi
  # The annotations follow this file on every run; the key is kept.
  kserve_models_annotations | jq -c '{metadata: {annotations: .}}' \
    | kc -n "$KFP_NAMESPACE" patch secret "$KSERVE_MODELS_SECRET" --type=merge --patch-file=/dev/stdin >/dev/null \
    || die "kserve: cannot annotate Secret $KFP_NAMESPACE/$KSERVE_MODELS_SECRET"
  ak="$(kserve_models_secret_key AWS_ACCESS_KEY_ID)" sk="$(kserve_models_secret_key AWS_SECRET_ACCESS_KEY)"
  kserve_models_key_shapes "$ak" "$sk" || die "kserve: $KFP_NAMESPACE/$KSERVE_MODELS_SECRET does not hold the keys it was made with"
  ids="$(kserve_store_identities)" || die "kserve: cannot read the store's users"
  # The key must be nobody else's in the store.
  if awk -F'|' -v u="$KSERVE_MODELS_USER" -v k="$ak" '$1 != u { n = split($2, keys, " "); for (i = 1; i <= n; i++) if (keys[i] == k) f = 1 } END { exit !f }' <<<"$ids"; then
    die "kserve: the model reader's key is another store user's too; not using it"
  fi
  # A user with an action of its own, or another policy, is made again from
  # nothing: configuring a user adds to what it has and takes nothing away.
  line="$(awk -F'|' -v u="$KSERVE_MODELS_USER" '$1 == u' <<<"$ids")"
  if [[ -n "$line" && "$(cut -d'|' -f3- <<<"$line")" != "|$KSERVE_MODELS_POLICY" ]]; then
    printf 's3.configure -user %s -delete -apply\n' "$KSERVE_MODELS_USER" | kserve_weed || die "kserve: cannot remove store user $KSERVE_MODELS_USER to make it again"
    ids="$(kserve_store_identities)" || die "kserve: cannot read the store's users"
    info "kserve: store user $KSERVE_MODELS_USER could do other things; made again"
  fi
  # The policy document is not a secret; weed shell reads it from a file in
  # the store's pod, which is overwritten on every run.
  kserve_models_policy | kserve_store sh -c 'cat > /tmp/kserve-models-policy.json' || die "kserve: cannot hand the store its policy"
  printf 's3.policy -put -name=%s -file=/tmp/kserve-models-policy.json\ns3.configure -user %s -access_key %s -secret_key %s -policies %s -apply\n' \
    "$KSERVE_MODELS_POLICY" "$KSERVE_MODELS_USER" "$ak" "$sk" "$KSERVE_MODELS_POLICY" | kserve_weed \
    || die "kserve: cannot give store user $KSERVE_MODELS_USER its key and policy"
  unset sk
  # One key: the Secret's (the store keeps every key a user was ever given).
  while read -r o; do
    [[ -n "$o" && "$o" != "$ak" ]] || continue
    printf 's3.configure -user %s -access_key %s -delete -apply\n' "$KSERVE_MODELS_USER" "$o" | kserve_weed \
      || die "kserve: cannot delete a stale key of store user $KSERVE_MODELS_USER"
    ok "kserve: a key of store user $KSERVE_MODELS_USER that the Secret does not hold, deleted"
  done < <(awk -F'|' -v u="$KSERVE_MODELS_USER" '$1 == u { n = split($2, keys, " "); for (i = 1; i <= n; i++) print keys[i] }' <<<"$ids")
  # weed shell exits 0 whatever a command answered, so the result is read back.
  kserve_models_store_drift "$ak" || die "kserve: store user $KSERVE_MODELS_USER is not as it was just configured"
  ok "kserve: store user $KSERVE_MODELS_USER reads objects under s3://$KSERVE_MODELS_BUCKET/$KSERVE_MODELS_PREFIX/ only, and writes nothing"
}
