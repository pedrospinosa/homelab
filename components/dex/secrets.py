# secrets.py OAUTH-FILE REDIRECT-URI < oauth2-proxy's Secret (JSON)
#
# Prints, as a JSON List, the two Secrets install.sh keeps in namespace auth.
# Reads every value from stdin or the file, never from the command line, and
# names a bad line of the file without printing it. Shared by install.sh and
# drift.sh, so both build exactly the same thing.
import base64, json, re, sys

oauth_file, redirect = sys.argv[1], sys.argv[2]
src = json.load(sys.stdin)
data = {k: base64.b64decode(v).decode() for k, v in src.get("data", {}).items()}
for k in ("client-id", "client-secret"):
    if not data.get(k):
        sys.exit(f"oauth2-proxy's Secret has no {k}")

oauth = {}
for n, line in enumerate(open(oauth_file), 1):
    line = line.strip()
    if not line or line.startswith("#"):
        continue
    m = re.fullmatch(r"(GITHUB_CLIENT_ID|GITHUB_CLIENT_SECRET)=([\"']?)([^\"'\s]+)\2", line)
    if not m:
        sys.exit(f"{oauth_file}:{n}: expected GITHUB_CLIENT_ID=... or GITHUB_CLIENT_SECRET=...")
    oauth[m.group(1)] = m.group(3)
missing = {"GITHUB_CLIENT_ID", "GITHUB_CLIENT_SECRET"} - set(oauth)
if missing:
    sys.exit(f"{oauth_file}: no {', '.join(sorted(missing))}")

def secret(name, values):
    return {"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
            "metadata": {"name": name, "namespace": "auth"},
            "data": {k: base64.b64encode(v.encode()).decode() for k, v in sorted(values.items())}}

print(json.dumps({"apiVersion": "v1", "kind": "List", "items": [
    secret("dex-oidc-client", {"OIDC_CLIENT_ID": data["client-id"], "OIDC_CLIENT_SECRET": data["client-secret"]}),
    secret("dex-github", dict(oauth, DEX_GITHUB_REDIRECT_URI=redirect)),
]}))
