#!/usr/bin/env bash
#
# lint.sh — T0, the static checks (spec section 6). No cluster, no profile,
# nothing written outside a temporary directory. One `ok` or `FAIL` line per
# check; exit 1 if any failed. Runs on the box and in GitHub Actions.
#
#   1. bash -n and shellcheck on every shell script
#   2. kubeconform on every rendered manifest, CRDs included where a schema
#      exists (the rest are counted and reported, not passed silently)
#   3. C3: no pinned version string in a hand-written file other than
#      versions.env (Markdown explains versions and is exempt, as are rendered
#      and recorded files)
#   4. no Secret in git outside the C8 allowlist, and the allowlisted
#      webhook-certificate placeholders really are empty
#   5. C5: the kind template rendered for `homelab` parses to the fixture
#   6. no two profiles share a host port

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_versions
cd "$HL_ROOT"

hl_require git curl envsubst python3-yaml
hl_tool shellcheck
hl_tool kubeconform

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Files git knows about, so a stray local file never fails or passes lint.
git ls-files > "$tmp/files"
shell_files() {
  while read -r f; do
    [[ -f "$f" ]] || continue
    case "$f" in
      *.sh|hl) printf '%s\n' "$f" ;;
      *) if head -1 "$f" | grep -qE '^#!.*\bbash\b'; then printf '%s\n' "$f"; fi ;;
    esac
  done < "$tmp/files" | sort -u
}
shell_files > "$tmp/shell"

# --- 1. shell -----------------------------------------------------------------

syntax() { local f rc=0; while read -r f; do bash -n "$f" || rc=1; done < "$tmp/shell"; return "$rc"; }
hl_check "bash -n on $(wc -l < "$tmp/shell") scripts" syntax
# -x follows `source`; the directives in each file point it at the right one.
shellcheck_all() { xargs -a "$tmp/shell" shellcheck -x -P SCRIPTDIR -P "$HL_ROOT" >"$tmp/sc.out" 2>&1; }
hl_check "shellcheck $SHELLCHECK_VERSION on every script" shellcheck_all
(( HL_LAST_OK )) || sed 's/^/      /' "$tmp/sc.out" | head -60

# --- 2. kubeconform ----------------------------------------------------------

# Each component against the Kubernetes its profiles run: the platform
# profiles' (TOOLS=platform) for the components they list, the standalone
# profiles' for the rest.
k8s_of() { local v="${1#*:v}"; printf '%s\n' "${v%%@*}"; }
k8s_version="$(k8s_of "$KIND_NODE_IMAGE")"
platform_k8s="$(k8s_of "$PLATFORM_KIND_NODE_IMAGE")"
platform_components=" $(for p in $(hl_profiles); do
  if grep -q '^TOOLS=platform' "profiles/$p.env"; then sed -n 's/^COMPONENTS="\(.*\)"$/\1/p' "profiles/$p.env"; fi
done | tr ' ' '\n' | sort -u | tr '\n' ' ')"
grep -E '^components/[^/]+/manifests/.*\.yaml$' "$tmp/files" > "$tmp/manifests" || true
: > "$tmp/manifests-standalone"; : > "$tmp/manifests-platform"
standalone_components=" $(for p in $(hl_profiles); do
  if ! grep -q '^TOOLS=platform' "profiles/$p.env"; then sed -n 's/^COMPONENTS="\(.*\)"$/\1/p' "profiles/$p.env"; fi
done | tr ' ' '\n' | sort -u | tr '\n' ' ')"
# A component on both kinds of profile is validated against both; one on
# neither (not installed yet) against the standalone version.
while read -r f; do
  c="${f#components/}"; c="${c%%/*}"
  [[ "$platform_components" == *" $c "* ]] && echo "$f" >> "$tmp/manifests-platform"
  if [[ "$standalone_components" == *" $c "* || "$platform_components" != *" $c "* ]]; then echo "$f" >> "$tmp/manifests-standalone"; fi
done < "$tmp/manifests"
kubeconform_set() {  # list version: validate the manifests in list against that Kubernetes
  [[ -s "$1" ]] || { echo "Summary: no manifests" > "$1.out"; return 0; }
  xargs -a "$1" kubeconform -strict -summary -output text \
    -kubernetes-version "$2" \
    -schema-location default \
    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
    -ignore-missing-schemas >"$1.out" 2>&1
}
for set in standalone:"$k8s_version" platform:"$platform_k8s"; do
  list="$tmp/manifests-${set%%:*}"
  hl_check "kubeconform on $(wc -l < "$list") ${set%%:*} manifests (Kubernetes ${set#*:})" kubeconform_set "$list" "${set#*:}"
  if (( HL_LAST_OK )); then
    printf '      %s\n' "$(tail -1 "$list.out")"
  else
    grep -vE ' is valid$' "$list.out" | sed 's/^/      /' | head -40
  fi
done

# --- 3. C3: pins live in versions.env only -------------------------------------
#
# Every value in versions.env, plus the tag and the digest of each image
# reference in it, and each version without its leading v. Matched as a
# whole token, so a pin 1.2.3 does not match inside 11.2.3.4.

python3 -I - versions.env > "$tmp/needles" <<'PY'
import re, sys
out = set()
for line in open(sys.argv[1]):
    m = re.match(r'^([A-Z0-9_]+)="([^"]*)"', line)
    if not m or not m.group(2):
        continue
    v = m.group(2)
    if not re.search(r"\d", v):
        continue                       # a name, not a version
    out.add(v)
    if "@sha256:" in v:
        out.add(v.split("@sha256:")[1])
        v = v.split("@")[0]
    if ":" in v:
        out.add(v.rsplit(":", 1)[1])   # the tag
    for x in list(out):
        if re.fullmatch(r"v\d+(\.\d+)+", x):
            out.add(x[1:])
for n in sorted(out):
    print(n)
PY
c3_exempt() {
  case "$1" in
    versions.env|*.md) return 0 ;;
    components/*/manifests/*) return 0 ;;   # rendered: says which pin made it
    tests/fixtures/*) return 0 ;;           # recorded: what the live cluster was made from
    tests/e2e/iris/iris_example.py|tests/e2e/iris/pyproject.toml|tests/e2e/iris/uv.lock)
      return 0 ;;                           # rendered by tests/e2e/render.sh
  esac
  return 1
}
pins_in_one_place() {
  local f n hit=0
  while read -r f; do
    [[ -f "$f" ]] || continue
    c3_exempt "$f" && continue
    while read -r n; do
      if grep -nP "(?<![\w.])\Q${n}\E(?![\w])" "$f" >/dev/null 2>&1; then
        printf '      %s: contains pin %s\n' "$f" "$n" >> "$tmp/c3.out"
        hit=1
      fi
    done < "$tmp/needles"
  done < "$tmp/files"
  return "$hit"
}
: > "$tmp/c3.out"
hl_check "C3: no pin outside versions.env ($(wc -l < "$tmp/needles") pinned strings)" pins_in_one_place
(( HL_LAST_OK )) || cat "$tmp/c3.out"

# --- 4. Secrets (D5, C8) -----------------------------------------------------

python3 -I - "$tmp/files" > "$tmp/secrets.out" <<'PY'
import sys, yaml
# C8: upstream KFP ships these with public default credentials. Trainer and
# JobSet ship their webhook-certificate Secrets empty, for the controllers to
# fill in, as do Knative Serving's webhooks, and Argo CD its server and
# notifications Secrets, which it fills itself; they must stay empty.
CREDENTIAL_ALLOWLIST = {"mlpipeline-minio-artifact", "mysql-secret"}
TRAINER = ("components/trainer/manifests/", "components/trainer-multi-user/manifests/")
EMPTY_ALLOWLIST = {"jobset-webhook-server-cert": TRAINER,
                   "kubeflow-trainer-webhook-cert": TRAINER,
                   "webhook-certs": "components/knative-serving/manifests/",
                   "net-istio-webhook-certs": "components/knative-serving/manifests/",
                   "kserve-webhook-server-secret": "components/kserve/manifests/",
                   "argocd-secret": "components/argocd/manifests/",
                   "argocd-notifications-secret": "components/argocd/manifests/"}
bad = []
for path in open(sys.argv[1]).read().split():
    if not path.endswith((".yaml", ".yml", ".tmpl")):
        continue
    try:
        docs = list(yaml.safe_load_all(open(path)))
    except Exception:
        continue        # templates with placeholders may not parse; shellcheck and review cover them
    for d in docs:
        if not isinstance(d, dict) or d.get("kind") != "Secret":
            continue
        name = (d.get("metadata") or {}).get("name")
        if name in CREDENTIAL_ALLOWLIST and "/manifests/" in path:
            continue
        if name in EMPTY_ALLOWLIST and path.startswith(EMPTY_ALLOWLIST[name]) and not d.get("data") and not d.get("stringData"):
            continue
        bad.append(f"{path}: Secret {name}")
if bad:
    print("\n".join(bad))
PY
no_secrets() { [[ ! -s "$tmp/secrets.out" ]]; }
hl_check "no Secret in git outside the C8 allowlist" no_secrets
(( HL_LAST_OK )) || sed 's/^/      /' "$tmp/secrets.out"

# --- 4b. every namespaced object names its namespace --------------------------
#
# An object applied without one lands in whatever namespace is the default,
# not where it belongs: `helm template` leaves it off, and the Spark Operator's
# controller once landed in `default` that way.

python3 -I - "$tmp/manifests" > "$tmp/nons.out" <<'PY'
import sys, yaml
CLUSTER_SCOPED = {"Namespace", "CustomResourceDefinition", "ClusterRole", "ClusterRoleBinding",
                  "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration", "PriorityClass",
                  "ValidatingAdmissionPolicy", "ValidatingAdmissionPolicyBinding",
                  "MutatingAdmissionPolicy", "MutatingAdmissionPolicyBinding",
                  "StorageClass", "PersistentVolume", "APIService", "ClusterTrainingRuntime",
                  "ClusterServingRuntime", "ClusterStorageContainer", "ClusterDomainClaim",
                  "ClusterWorkflowTemplate", "ClusterIssuer", "DecoratorController", "CompositeController"}
bad = []
for path in open(sys.argv[1]).read().split():
    for d in yaml.safe_load_all(open(path)):
        if isinstance(d, dict) and d.get("kind") not in CLUSTER_SCOPED and not (d.get("metadata") or {}).get("namespace"):
            bad.append(f"{path}: {d.get('kind')} {(d.get('metadata') or {}).get('name')}")
if bad:
    print("\n".join(bad))
PY
namespaced() { [[ ! -s "$tmp/nons.out" ]]; }
hl_check "every namespaced object in the rendered manifests names its namespace" namespaced
(( HL_LAST_OK )) || sed 's/^/      /' "$tmp/nons.out" | head -20

# --- 5. C5 -------------------------------------------------------------------

c5() {
  HL_PROFILE=homelab "$HL_ROOT/cluster/render-kind.sh" > "$tmp/kind-homelab.yaml"
  python3 -I -c 'import sys, yaml; sys.exit(0 if yaml.safe_load(open(sys.argv[1])) == yaml.safe_load(open(sys.argv[2])) else 1)' \
    "$tmp/kind-homelab.yaml" tests/fixtures/kind-homelab.yaml
}
hl_check "C5: kind template for homelab parses to tests/fixtures/kind-homelab.yaml" c5

# Every profile renders, with exactly one mapping per port it publishes (the
# gateway counts two), and the platform blocks only where TOOLS=platform.
profiles_render() {
  local p
  for p in $(hl_profiles); do
    HL_PROFILE="$p" "$HL_ROOT/cluster/render-kind.sh" > "$tmp/kind-$p.yaml" || { echo "$p: does not render"; return 1; }
    # shellcheck source=/dev/null
    ( set -a; source profiles/common.env; source "profiles/$p.env"
      python3 -I - "$tmp/kind-$p.yaml" "${TOOLS:-}" "${KFP_UI_PORT:-}" "${S3_PORT:-}" "${PORT_30888:-}" "${ARGO_PORT:-}" "${GATEWAY_HTTP_PORT:-}" "${GATEWAY_HTTPS_PORT:-}" <<'PY'
import sys, yaml
c = yaml.safe_load(open(sys.argv[1])); tools = sys.argv[2]; want = sorted(int(x) for x in sys.argv[3:] if x)
have = sorted(m["hostPort"] for n in c["nodes"] for m in n.get("extraPortMappings", []))
plat = ("kubeadmConfigPatches" in c, len(c["nodes"]))
sys.exit(0 if have == want and plat == ((True, 3) if tools == "platform" else (False, 2)) else 1)
PY
    ) || { echo "$p: mappings or platform blocks differ from its profile"; return 1; }
  done
}
hl_check "every profile renders its kind config, one mapping per published port" profiles_render

# The gateway's node ports live in two places, the profiles that install
# istio (kind's containerPort, fixed at creation) and the Istio Service's
# nodePorts (components/istio/render.sh): they must agree, or the host's
# gateway ports lead nowhere and the fix is a new cluster. Keyed on istio,
# not TOOLS=platform: the `argo` profile runs the platform tools and no
# gateway; the same for Dex below.
gateway_nodeports() {
  local p want
  want="$(python3 -I -c '
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d["kind"] == "Service" and d["metadata"]["name"] == "istio-ingressgateway":
        ports = {p["name"]: p.get("nodePort") for p in d["spec"]["ports"]}
        print(ports["http2"], ports["https"])' components/istio/manifests/03-istio.yaml)"
  [[ -n "$want" ]] || { echo "no istio-ingressgateway Service in components/istio/manifests/03-istio.yaml"; return 1; }
  for p in $(hl_profiles); do
    # shellcheck source=/dev/null
    ( set -a; source profiles/common.env; source "profiles/$p.env"
      [[ " $COMPONENTS " != *" istio "* || "$GATEWAY_NODE_HTTP_PORT $GATEWAY_NODE_HTTPS_PORT" == "$want" ]] ) \
      || { echo "$p: GATEWAY_NODE_*_PORT differ from the gateway's nodePorts ($want)"; return 1; }
  done
}
hl_check "the platform profiles' gateway node ports are the Istio gateway's nodePorts" gateway_nodeports

# Dex's issuer is each platform profile's PLATFORM_URL/dex (components/dex),
# and the gateway's dex-jwt RequestAuthentication, rendered by
# components/oauth2-proxy/render.sh, has one rule per issuer: they must
# agree, or every Dex token on that cluster is refused.
dex_issuers() {
  local have want p
  have="$(python3 -I -c '
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d["kind"] == "RequestAuthentication" and d["metadata"]["name"] == "dex-jwt":
        print("\n".join(sorted(r["issuer"] for r in d["spec"]["jwtRules"])))' components/oauth2-proxy/manifests/04-gateway-auth.yaml)"
  want="$(for p in $(hl_profiles); do
    # shellcheck source=/dev/null
    ( set -a; source profiles/common.env; source "profiles/$p.env"
      [[ " $COMPONENTS " == *" dex "* ]] && printf '%s/dex\n' "${PLATFORM_URL:?$p sets no PLATFORM_URL}" ) || true
  done | LC_ALL=C sort -u)"
  [[ -n "$want" && "$have" == "$want" ]] || { echo "dex-jwt issuers: ${have//$'\n'/ }; profiles: ${want//$'\n'/ }"; return 1; }
}
hl_check "the gateway's Dex issuers are the platform profiles' PLATFORM_URL/dex" dex_issuers

# --- 6. profiles don't collide -----------------------------------------------

no_shared_ports() {
  local p
  for p in $(hl_profiles); do
    # shellcheck source=/dev/null
    ( set -a; source profiles/common.env; source "profiles/$p.env"
      # Unquoted on purpose: a profile without gateway ports leaves them out.
      # An empty port (a platform profile publishes few) is not a collision.
      # shellcheck disable=SC2086
      printf '%s\n' "${API_PORT:-}" "${KFP_UI_PORT:-}" "${S3_PORT:-}" "${PORT_30888:-}" "${ARGO_PORT:-}" ${GATEWAY_HTTP_PORT:-} ${GATEWAY_HTTPS_PORT:-} )
  done | sed '/^$/d' | sort | uniq -d | grep -q . && return 1
  return 0
}
hl_check "no host port shared by two profiles" no_shared_ports

hl_verify_done
