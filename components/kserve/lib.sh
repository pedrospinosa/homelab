# shellcheck shell=bash
# lib.sh — the model readers (spec D18, P5-3), shared by install.sh,
# uninstall.sh and verify.sh. A store user per Profile namespace, named
# models_<namespace> (an underscore: no namespace can have that name, so no
# Pipelines store user either), allowed to read and list that namespace's
# MLflow artifacts and nothing else. Keys travel on weed shell's stdin,
# never in argv, and are never printed.

KSERVE_MODELS_SECRET=kserve-models-s3
KSERVE_MODELS_SA=kserve-models
kserve_models_user() { printf 'models_%s\n' "$1"; }
kserve_models_prefix() { printf 'mlpipeline/mlflow-multi-user/workspaces/%s\n' "$1"; }

kserve_weed() { kc -n kubeflow exec -i deploy/seaweedfs -c seaweedfs -- weed shell >/dev/null 2>&1; }

# The store's users named models_*, with their access keys: "name key" lines.
kserve_models_identities() {
  kc -n kubeflow exec deploy/seaweedfs -c seaweedfs -- sh -c 'echo s3.configure | weed shell' 2>/dev/null | python3 -I -c '
import json, sys
t = sys.stdin.read(); c = json.loads(t[t.find("{"):t.rfind("}") + 1])
for i in c.get("identities", []):
    n = i.get("name") or ""
    if n.startswith("models_"):
        print(n, " ".join(cr["accessKey"] for cr in i.get("credentials", [])), "|", " ".join(i.get("actions", [])))'
}

# kserve_models_user_delete NAMESPACE: its reader and every key it was given.
kserve_models_user_delete() {
  printf 's3.configure -user %s -delete -apply\n' "$(kserve_models_user "$1")" | kserve_weed
}

# kserve_models_reader NAMESPACE IDENTITIES: give the namespace its reader:
# the Secret (a random key, made once and kept), the store user with that
# key alone, and the ServiceAccount carrying the Secret. IDENTITIES is
# kserve_models_identities' answer, read once by the caller.
kserve_models_reader() {
  local n="$1" ids="$2" ak sk u o
  # The Secret is in a person's namespace, and its people may edit it: its
  # keys reach an administrator's weed shell, so only the exact shape this
  # makes (hex, 32 and 64) is used. Anything else (a newline, a flag such as
  # " -user mlflow_multi_user") is discarded and a new key made.
  if kc -n "$n" get secret "$KSERVE_MODELS_SECRET" >/dev/null 2>&1; then
    ak="$(kc -n "$n" get secret "$KSERVE_MODELS_SECRET" -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)"
    sk="$(kc -n "$n" get secret "$KSERVE_MODELS_SECRET" -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)"
    if ! [[ "$ak" =~ ^[0-9a-f]{32}$ && "$sk" =~ ^[0-9a-f]{64}$ ]]; then
      kc -n "$n" delete secret "$KSERVE_MODELS_SECRET" >/dev/null || die "kserve: cannot replace $n/$KSERVE_MODELS_SECRET"
      err "kserve: $n/$KSERVE_MODELS_SECRET held keys this did not make; replaced by a new one"
    fi
    unset ak sk
  fi
  if ! kc -n "$n" get secret "$KSERVE_MODELS_SECRET" >/dev/null 2>&1; then
    HL_AK="$(openssl rand -hex 16)" HL_SK="$(openssl rand -hex 32)" HL_NS="$n" HL_SECRET="$KSERVE_MODELS_SECRET" python3 -I -c '
import base64, json, os
b = lambda v: base64.b64encode(v.encode()).decode()
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
    "metadata": {"name": os.environ["HL_SECRET"], "namespace": os.environ["HL_NS"],
                 "labels": {"app.kubernetes.io/part-of": "homelab"},
                 "annotations": {"serving.kserve.io/s3-endpoint": "seaweedfs.kubeflow:8333", "serving.kserve.io/s3-usehttps": "0",
                                 "serving.kserve.io/s3-region": "us-east-1", "serving.kserve.io/s3-useanoncredential": "false"}},
    "data": {"AWS_ACCESS_KEY_ID": b(os.environ["HL_AK"]), "AWS_SECRET_ACCESS_KEY": b(os.environ["HL_SK"])}}))' | hl_apply -f - >/dev/null
    ok "kserve: $n: Secret $KSERVE_MODELS_SECRET made (a random read-only store key)"
  fi
  ak="$(kc -n "$n" get secret "$KSERVE_MODELS_SECRET" -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)"
  sk="$(kc -n "$n" get secret "$KSERVE_MODELS_SECRET" -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)"
  [[ "$ak" =~ ^[0-9a-f]{32}$ && "$sk" =~ ^[0-9a-f]{64}$ ]] || die "kserve: $n/$KSERVE_MODELS_SECRET does not hold the keys it was made with"
  u="$(kserve_models_user "$n")"
  # And the key is nobody else's in the store.
  if awk -v u="$u" -v k="$ak" '$1 != u { for (i = 2; i <= NF && $i != "|"; i++) if ($i == k) f = 1 } END { exit !f }' <<<"$ids"; then
    die "kserve: $n's model key is another store user's too; not using it"
  fi
  # Read and List, on that namespace's MLflow artifacts only.
  printf 's3.configure -user %s -access_key %s -secret_key %s -actions Read,List -buckets %s/* -apply\n' \
    "$u" "$ak" "$sk" "$(kserve_models_prefix "$n")" | kserve_weed || die "kserve: cannot give $u its key"
  unset sk
  # One key: the Secret's (the store keeps every key it was ever given).
  while read -r o; do
    [[ -n "$o" && "$o" != "$ak" ]] || continue
    printf 's3.configure -user %s -access_key %s -delete -apply\n' "$u" "$o" | kserve_weed || die "kserve: cannot delete a stale key of $u"
    ok "kserve: a key of store user $u that no Secret holds deleted"
  done < <(awk -v u="$u" '$1 == u { for (i = 2; i <= NF && $i != "|"; i++) print $i }' <<<"$ids")
  printf '{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"%s","namespace":"%s","labels":{"app.kubernetes.io/part-of":"homelab"}},"secrets":[{"name":"%s"}]}' \
    "$KSERVE_MODELS_SA" "$n" "$KSERVE_MODELS_SECRET" | hl_apply -f - >/dev/null
}
