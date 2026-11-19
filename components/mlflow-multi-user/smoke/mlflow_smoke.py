"""MLflow through the gateway, as service accounts of two Profiles, A and B.

verify.sh --smoke runs one step at a time; each prints what is wrong and
exits 1, and keeps what later steps need in STATE (a JSON file in verify's
private temporary directory). Tokens are read from files and sent only as
headers to the gateway; nothing here prints one.

    mlflow_smoke.py STATE GATEWAY STEP

Steps:
    own        A's default-editor, in workspace A: makes an experiment and a
               run, logs a parameter, uploads an artifact through MLflow,
               reads both back
    others     B's default-editor is refused A's experiment, run and
               artifact: asking in workspace A (Kubernetes refuses it there)
               and in workspace B, also after B made an experiment of the
               same name in B (so a name B may read stands for A's id)
    viewer     A's view-only contributor reads A's run and artifact, and is
               refused making an experiment
    unscoped   a request without a workspace is refused, not given one
    list       A lists its run's artifacts through MLflow; B is refused
    model      B cannot register a model version that reads A's artifacts
               (an s3:// source, A's run's artifact root, a runs: URI of A's
               run); A registers its own run's artifacts and reads one back
    big        A uploads 200 MiB through MLflow and reads it back
    cleanup    deletes what the steps made
"""

import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

STATE, GATEWAY, STEP = sys.argv[1:4]
API = GATEWAY.rstrip("/") + "/mlflow"


def state():
    try:
        with open(STATE) as f:
            return json.load(f)
    except FileNotFoundError:
        return {}


def save(s):
    with open(STATE, "w") as f:
        json.dump(s, f)


def token(who):
    with open(os.path.join(os.path.dirname(STATE), f"token.{who}")) as f:
        return f.read().strip()


def call(who, method, path, workspace=None, body=None, raw=None, query=None):
    """(status, parsed JSON or bytes) for one request through the gateway."""
    url = API + path
    if query:
        url += "?" + urllib.parse.urlencode(query)
    headers = {"Authorization": "Bearer " + token(who)}
    if workspace is not None:
        headers["X-MLFLOW-WORKSPACE"] = workspace
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    elif raw is not None:
        data = raw
        headers["Content-Type"] = "application/octet-stream"
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            payload = r.read()
            status = r.status
    except urllib.error.HTTPError as e:
        payload = e.read()
        status = e.code
    # MLflow's API answers JSON; its artifact proxy answers the file's bytes.
    if path.startswith("/api/2.0/mlflow/"):
        try:
            return status, json.loads(payload or b"{}")
        except ValueError:
            return status, payload
    return status, payload


problems = []


def expect(cond, what):
    if not cond:
        problems.append(what)


def refused(status, answer=b""):
    # 401/403: not allowed; 404: not found in that workspace; 400 only as
    # MLflow's refusal of a path into another workspace. Anything in the 2xx
    # range is an answer, which is what must not happen.
    text = answer if isinstance(answer, (bytes, str)) else json.dumps(answer)
    text = text.decode(errors="replace") if isinstance(text, bytes) else text
    return status in (401, 403, 404) or (status == 400 and "workspace" in text.lower())


def artifact_path(uri):
    assert uri.startswith("mlflow-artifacts:/"), uri
    return uri[len("mlflow-artifacts:/"):].lstrip("/")


s = state()
A, B = s.get("A") or os.environ["HL_A"], s.get("B") or os.environ["HL_B"]
s["A"], s["B"] = A, B
tag = s.setdefault("tag", str(int(time.time())))
name = f"hl-smoke-{tag}"

if STEP == "own":
    st, r = call("a", "POST", "/api/2.0/mlflow/experiments/create", A, {"name": name})
    expect(st == 200 and r.get("experiment_id"), f"A could not make an experiment in A: {st} {str(r)[:200]}")
    if not problems:
        s["exp_a"] = r["experiment_id"]
        st, r = call("a", "POST", "/api/2.0/mlflow/runs/create", A, {"experiment_id": s["exp_a"]})
        expect(st == 200, f"A could not start a run: {st} {str(r)[:200]}")
    if not problems:
        run = r["run"]["info"]
        s["run_a"], s["art_a"] = run["run_id"], artifact_path(run["artifact_uri"])
        st, r = call("a", "POST", "/api/2.0/mlflow/runs/log-parameter", A, {"run_id": s["run_a"], "key": "smoke", "value": tag})
        expect(st == 200, f"A could not log a parameter: {st} {str(r)[:200]}")
        body = f"hello from {A} {tag}\n".encode()
        st, r = call("a", "PUT", f"/api/2.0/mlflow-artifacts/artifacts/{s['art_a']}/hello.txt", A, raw=body)
        expect(st == 200, f"A could not upload an artifact: {st} {str(r)[:200]}")
        st, r = call("a", "GET", f"/api/2.0/mlflow-artifacts/artifacts/{s['art_a']}/hello.txt", A)
        expect(st == 200 and r == body, f"A did not read back its artifact: {st} {str(r)[:120]}")
        st, r = call("a", "GET", "/api/2.0/mlflow/runs/get", A, query={"run_id": s["run_a"]})
        params = {p["key"]: p["value"] for p in (r.get("run", {}).get("data", {}).get("params") or [])} if st == 200 else {}
        expect(params.get("smoke") == tag, f"A did not read back its parameter: {st} {params}")
        s["body_a"] = body.decode()
    save(s)

elif STEP == "others":
    if "exp_a" not in s:
        problems.append("nothing of A's to ask for (the own step failed)")
    else:
        art = f"/api/2.0/mlflow-artifacts/artifacts/{s['art_a']}/hello.txt"
        # The control: B works in its own workspace.
        st, r = call("b", "POST", "/api/2.0/mlflow/experiments/create", B, {"name": name})
        expect(st == 200 and r.get("experiment_id"), f"B could not make an experiment of the same name in B (the control): {st} {str(r)[:200]}")
        s["exp_b"] = r.get("experiment_id") if st == 200 else None
        for ws in (A, B):
            st, r = call("b", "GET", "/api/2.0/mlflow/experiments/get", ws, query={"experiment_id": s["exp_a"]})
            expect(refused(st), f"B read A's experiment asking in workspace {ws}: {st}")
            st, r = call("b", "GET", "/api/2.0/mlflow/runs/get", ws, query={"run_id": s["run_a"]})
            expect(refused(st), f"B read A's run asking in workspace {ws}: {st}")
            st, r = call("b", "GET", art, ws)
            expect(refused(st, r) and r != s["body_a"].encode(), f"B read A's artifact asking in workspace {ws}: {st} {str(r)[:120]}")
            st, r = call("b", "PUT", f"/api/2.0/mlflow-artifacts/artifacts/{s['art_a']}/planted.txt", ws, raw=b"planted\n")
            expect(refused(st, r), f"B wrote into A's run's artifacts asking in workspace {ws}: {st} {str(r)[:120]}")
            st, r = call("b", "POST", "/api/2.0/mlflow/runs/log-parameter", ws, {"run_id": s["run_a"], "key": "planted", "value": "1"})
            expect(refused(st), f"B logged a parameter to A's run asking in workspace {ws}: {st}")
        # The same path without its workspace prefix, asked in B: MLflow
        # resolves it under B's own, where there is nothing (it answers 500,
        # a failed download, not 404).
        bare = s["art_a"].split("/", 2)[2] if s["art_a"].startswith("workspaces/") else s["art_a"]
        st, r = call("b", "GET", f"/api/2.0/mlflow-artifacts/artifacts/{bare}/hello.txt", B)
        expect(not 200 <= st < 300 and s["body_a"].encode() not in (r if isinstance(r, bytes) else b""),
               f"B asking for A's path without its workspace, in B: {st} {str(r)[:120]}")
        # B's search in its own workspace lists its own experiment, not A's.
        st, r = call("b", "POST", "/api/2.0/mlflow/experiments/search", B, {"max_results": 1000})
        ids = [e["experiment_id"] for e in (r.get("experiments") or [])] if st == 200 else []
        expect(st == 200 and s["exp_a"] not in ids, f"B's search in B lists A's experiment: {st} {ids}")
        # And A's artifact is as A left it.
        st, r = call("a", "GET", art, A)
        expect(st == 200 and r == s["body_a"].encode(), f"A's artifact changed: {st}")
        st, r = call("a", "GET", f"/api/2.0/mlflow-artifacts/artifacts/{s['art_a']}/planted.txt", A)
        expect(st != 200, "a file B planted is in A's run's artifacts")
    save(s)

elif STEP == "viewer":
    if "exp_a" not in s:
        problems.append("nothing of A's to read (the own step failed)")
    else:
        st, r = call("v", "GET", "/api/2.0/mlflow/runs/get", A, query={"run_id": s["run_a"]})
        expect(st == 200, f"A's viewer cannot read A's run: {st}")
        st, r = call("v", "GET", f"/api/2.0/mlflow-artifacts/artifacts/{s['art_a']}/hello.txt", A)
        expect(st == 200 and r == s["body_a"].encode(), f"A's viewer cannot read A's artifact: {st}")
        st, r = call("v", "POST", "/api/2.0/mlflow/experiments/create", A, {"name": name + "-viewer"})
        expect(refused(st), f"A's viewer made an experiment in A: {st}")
        st, r = call("v", "PUT", f"/api/2.0/mlflow-artifacts/artifacts/{s['art_a']}/viewer.txt", A, raw=b"viewer\n")
        expect(refused(st), f"A's viewer wrote an artifact in A: {st}")

elif STEP == "unscoped":
    st, r = call("a", "POST", "/api/2.0/mlflow/experiments/search", None, {"max_results": 10})
    expect(st == 400 and "workspace" in json.dumps(r).lower(), f"a search without a workspace: {st} {str(r)[:160]}")

elif STEP == "list":
    if "run_a" not in s:
        problems.append("nothing of A's to list (the own step failed)")
    else:
        st, r = call("a", "GET", "/api/2.0/mlflow/artifacts/list", A, query={"run_id": s["run_a"]})
        files = [f["path"] for f in (r.get("files") or [])] if st == 200 else []
        expect("hello.txt" in files, f"A cannot list its run's artifacts: {st} {files}")
        st, r = call("a", "GET", "/api/2.0/mlflow-artifacts/artifacts", A, query={"path": s["art_a"]})
        text = json.dumps(json.loads(r)) if st == 200 else ""
        expect("hello.txt" in text, f"A cannot list its artifacts through the proxy: {st} {str(r)[:120]}")
        for ws in (A, B):
            st, r = call("b", "GET", "/api/2.0/mlflow/artifacts/list", ws, query={"run_id": s["run_a"]})
            expect(refused(st, r), f"B listed A's run's artifacts asking in workspace {ws}: {st}")
            st, r = call("b", "GET", "/api/2.0/mlflow-artifacts/artifacts", ws, query={"path": s["art_a"]})
            expect(refused(st, r) and b"hello.txt" not in (r if isinstance(r, bytes) else b""), f"B listed A's artifacts through the proxy asking in {ws}: {st}")

elif STEP == "model":
    if "run_a" not in s:
        problems.append("nothing of A's to register (the own step failed)")
    else:
        m = f"{name}-m"
        root = "mlflow-artifacts:/" + s["art_a"]
        for who, ws in (("a", A), ("b", B)):
            st, r = call(who, "POST", "/api/2.0/mlflow/registered-models/create", ws, {"name": m})
            expect(st == 200, f"{ws} could not make a registered model: {st} {str(r)[:160]}")
        # The control: A registers its own run's artifacts and reads one.
        st, r = call("a", "POST", "/api/2.0/mlflow/model-versions/create", A, {"name": m, "source": root, "run_id": s["run_a"]})
        expect(st == 200, f"A could not register its own run's artifacts: {st} {str(r)[:200]}")
        if st == 200:
            v = r["model_version"]["version"]
            st, r = call("a", "GET", "/model-versions/get-artifact", A, query={"name": m, "version": v, "path": "hello.txt"})
            expect(st == 200 and r == s["body_a"].encode(), f"A cannot read its model version's artifact: {st} {str(r)[:120]}")
        # B's attempts, each refused at create, or yielding nothing at read.
        for src, run in (("s3://mlpipeline/mlflow-multi-user/" + s["art_a"], None),
                         ("s3://mlpipeline/mlflow-multi-user", None),
                         (root, s["run_a"]),
                         (f"runs:/{s['run_a']}/", s["run_a"])):
            body = {"name": m, "source": src}
            if run:
                body["run_id"] = run
            st, r = call("b", "POST", "/api/2.0/mlflow/model-versions/create", B, body)
            if st == 200:
                v = r["model_version"]["version"]
                st2, r2 = call("b", "GET", "/model-versions/get-artifact", B, query={"name": m, "version": v, "path": "hello.txt"})
                expect(st2 != 200 and s["body_a"].encode() not in (r2 if isinstance(r2, bytes) else b""),
                       f"B read A's artifact through a model version with source {src}: {st2}")
            else:
                expect(st in (400, 403, 404), f"B's model version with source {src}: {st} {str(r)[:160]}")
        s["models"] = m
    save(s)

elif STEP == "big":
    if "art_a" not in s:
        problems.append("no run of A's to upload into (the own step failed)")
    else:
        blob = (b"0123456789abcdef" * 65536) * 200   # 200 MiB
        path = f"/api/2.0/mlflow-artifacts/artifacts/{s['art_a']}/big.bin"
        st, r = call("a", "PUT", path, A, raw=blob)
        expect(st == 200, f"A could not upload 200 MiB: {st} {str(r)[:160]}")
        if st == 200:
            st, r = call("a", "GET", path, A)
            expect(st == 200 and len(r) == len(blob) and r == blob, f"A did not read its 200 MiB back: {st} {len(r) if isinstance(r, bytes) else r}")

elif STEP == "cleanup":
    if s.get("models"):
        for who, ws in (("a", A), ("b", B)):
            call(who, "DELETE", "/api/2.0/mlflow/registered-models/delete", ws, {"name": s["models"]})
    for who, ws, key in (("a", A, "exp_a"), ("b", B, "exp_b")):
        if s.get(key):
            st, r = call(who, "POST", "/api/2.0/mlflow/experiments/delete", ws, {"experiment_id": s[key]})
            expect(st == 200, f"could not delete experiment {s[key]} in {ws}: {st}")
    save(s)

else:
    sys.exit(f"unknown step {STEP}")

for p in problems:
    print(p)
sys.exit(1 if problems else 0)
