#!/usr/bin/env bash
#
# render.sh — regenerate components/spark-operator-multi-user/manifests/
# (spec P4-7), from the Kubeflow Community Distribution at
# KUBEFLOW_DIST_VERSION: applications/spark/spark-operator/overlays/kubeflow,
# the Kubeflow Spark Operator in namespace kubeflow (components/istio's),
# watching every namespace, and the roles that give a Profile's owner and
# contributors SparkApplications in their own namespace.
#
#   manifests/01-crds.yaml      the operator's three CRDs
#   manifests/02-guard.yaml     ours: the admission policies that keep a
#                               person's SparkApplication from steering the
#                               operator's own spark-submit (below)
#   manifests/03-cluster.yaml   ClusterRoles and their bindings, the webhook
#                               configurations
#   manifests/04-operator.yaml  in kubeflow: the controller and the webhook
#
# The guard. The operator runs spark-submit inside its own pod, with its own
# service account (pods, services and configmaps in every namespace) and
# its own files, and hands it the person's settings: `sparkConf` after its
# own `spark.kubernetes.namespace`, so the person's wins. Read from the
# operator's source at this version and from Spark's, a SparkApplication
# could otherwise: start its driver in any namespace, as any service account
# there (`spark.kubernetes.namespace`, or a pod template that names one);
# have a file of the operator's, its token included, copied into a Secret in
# the person's namespace (`spark.kubernetes.authenticate.driver.*File`,
# `spark.kerberos.keytab`); run spark-submit in client mode, the driver
# inside the operator (`mode: client`, or no `--deploy-mode`); put jars
# from any Maven repository on spark-submit's own classpath (`deps.packages`
# with `deps.repositories`); or have spark-submit open a path itself (a
# dependency without a scheme, or with one other than local, http or https).
# Upstream's own webhook refuses none of it. So two ValidatingAdmissionPolicies
# (one per kind, generated from one list of rules) allow what is known to be
# read only inside the person's own pods and refuse the rest, for everyone:
# an allow-list, because Spark keeps old names for its settings.
#
# Built with the pinned kustomize from a checkout verified against
# KUBEFLOW_DIST_COMMIT. Our patches, each asserting what it expects upstream
# to ship so a change there fails the render:
#   - the version is the distribution's
#     (KUBEFLOW_DIST_SPARK_OPERATOR_VERSION): a bump that moves it stops here;
#   - a ClusterRole and a ClusterRoleBinding have no namespace (kustomize's
#     namespace transformer gives the operator's a `namespace: kubeflow`);
#   - nothing in git that a controller rewrites (C12): no webhook ships a
#     caBundle, and no Secret is shipped (the webhook makes its certificate);
#   - the pods are outside the mesh: the guard requires the label upstream's
#     example carries, on the driver and the executors (README says why);
#   - Argo CD keeps the CRDs (Delete=false) when the Application is deleted
#     by hand: deleting them deletes every person's SparkApplications.
#     uninstall.sh deletes them.
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require python3-yaml
hl_tool kustomize
kustomize() { "$HL_BIN_DIR/kustomize" "$@"; }

here="$HL_ROOT/components/spark-operator-multi-user"
dist="$(hl_kubeflow_dist)"
overlay="applications/spark/spark-operator/overlays/kubeflow"
src="kubeflow/manifests @ ${KUBEFLOW_DIST_VERSION} $overlay"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

kustomize build "$dist/$overlay" > "$tmp/all.yaml"
python3 -I - "$tmp" "$KUBEFLOW_DIST_SPARK_OPERATOR_VERSION" <<'PY'
import sys, yaml
tmp, version = sys.argv[1:3]
docs = [d for d in yaml.safe_load_all(open(f"{tmp}/all.yaml")) if d]
def save(n, ds):
    open(f"{tmp}/{n}", "w").write(yaml.safe_dump_all(ds, sort_keys=False, default_flow_style=False, width=1000))
def one(kind, name):
    found = [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name]
    assert len(found) == 1, f"upstream changed: {len(found)} {kind}/{name}"
    return found[0]

# The version is the distribution's, and both Deployments are the operator.
ARGS = {
    "spark-operator-controller": [
        "controller", "start", "--zap-log-level=info", "--zap-encoder=console", '--namespaces=""',
        "--controller-threads=10", "--enable-ui-service=true", "--enable-metrics=true",
        "--metrics-bind-address=:8080", "--metrics-endpoint=/metrics", "--metrics-prefix=",
        "--metrics-labels=app_type", "--metrics-job-submit-latency-buckets=0.5,1,2,4,8,16,32,64,128,256",
        "--metrics-job-start-latency-buckets=30,60,90,120,150,180,210,240,270,300",
        "--leader-election=true", "--leader-election-lock-name=spark-operator-controller-lock",
        "--leader-election-lock-namespace=kubeflow", "--leader-election-lease-duration=15s",
        "--leader-election-renew-deadline=10s", "--leader-election-retry-period=2s",
        "--workqueue-ratelimiter-bucket-qps=50", "--workqueue-ratelimiter-bucket-size=500",
        "--workqueue-ratelimiter-max-delay=6h", "--driver-pod-creation-grace-period=10s",
        "--max-tracked-executor-per-app=1000", "--kube-api-qps=20", "--kube-api-burst=30",
        "--scheduled-spark-application-timestamp-precision=nanos",
        "--feature-gates=PartialRestart=false,LoadSparkDefaults=false"],
    "spark-operator-webhook": [
        "webhook", "start", "--zap-log-level=info", "--zap-encoder=console", '--namespaces=""',
        "--webhook-secret-name=spark-operator-webhook-certs", "--webhook-secret-namespace=kubeflow",
        "--webhook-svc-name=spark-operator-webhook-svc", "--webhook-svc-namespace=kubeflow",
        "--webhook-port=9443", "--mutating-webhook-name=spark-operator-webhook",
        "--validating-webhook-name=spark-operator-webhook", "--enable-metrics=true",
        "--metrics-bind-address=:8080", "--metrics-endpoint=/metrics", "--metrics-prefix=",
        "--metrics-labels=app_type", "--kube-api-qps=20", "--kube-api-burst=30",
        "--leader-election=true", "--leader-election-lock-name=spark-operator-webhook-lock",
        "--leader-election-lock-namespace=kubeflow"],
}
want = f"ghcr.io/kubeflow/spark-operator/controller:{version}"
for name in ("spark-operator-controller", "spark-operator-webhook"):
    pod = one("Deployment", name)["spec"]["template"]
    (c,) = pod["spec"]["containers"]
    assert c["image"] == want, f"the distribution's {name} is {c['image']}, not KUBEFLOW_DIST_SPARK_OPERATOR_VERSION"
    # Upstream keeps them out of the mesh (the API server calls the webhook,
    # and has no sidecar).
    assert pod["metadata"]["labels"].get("sidecar.istio.io/inject") == "false", f"{name} is no longer labelled out of the mesh"
    # It watches every namespace: a Profile's namespace is made later.
    assert '--namespaces=""' in c["args"], f"{name} no longer watches every namespace"
    # Every argument, read: a new flag (an ingress URL format, a batch
    # scheduler) would make objects from fields the guard does not check.
    assert c["args"] == ARGS[name], f"{name}'s arguments changed: {sorted(set(c['args']) ^ set(ARGS[name]))}"

CLUSTER = {"CustomResourceDefinition", "ClusterRole", "ClusterRoleBinding",
           "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration"}
assert not any(d["kind"] in ("Namespace", "Secret") for d in docs), "upstream now ships a Namespace or a Secret"
for d in docs:
    ns = d["metadata"].get("namespace")
    if d["kind"] in ("ClusterRole", "ClusterRoleBinding"):
        # kustomize gave these cluster-scoped objects a namespace.
        assert ns in (None, "kubeflow"), f"{d['kind']}/{d['metadata']['name']} carries namespace {ns}"
        d["metadata"].pop("namespace", None)
    elif d["kind"] not in CLUSTER:
        assert ns == "kubeflow", f"{d['kind']}/{d['metadata']['name']} is not in kubeflow"
for d in docs:
    if d["kind"].endswith("WebhookConfiguration"):
        for w in d["webhooks"]:
            assert "caBundle" not in w["clientConfig"], f"{d['metadata']['name']} now ships a caBundle"
            assert w["clientConfig"]["service"]["namespace"] == "kubeflow"
assert not any("aggregationRule" in d for d in docs if d["kind"] == "ClusterRole"), "upstream now ships an aggregated role (C12: drop its rules)"

# A Profile's people get SparkApplications through kubeflow-edit (their
# default-editor too), and read them through kubeflow-view. They never write
# a status: that is the operator's, and would let a step fake COMPLETED.
edit = one("ClusterRole", "kubeflow-spark-edit")
assert edit["metadata"]["labels"].get("rbac.authorization.kubeflow.org/aggregate-to-kubeflow-edit") == "true"
assert one("ClusterRole", "kubeflow-spark-view")["metadata"]["labels"].get("rbac.authorization.kubeflow.org/aggregate-to-kubeflow-view") == "true"
# 26.10 adds SparkConnects to these roles. The guard below checks
# SparkApplications and ScheduledSparkApplications only, and a SparkConnect's
# server is a pod the operator makes from fields the guard never reads, so
# the grant is taken out again, as 26.03.1 shipped it (spec §12).
CONNECT = {"sparkconnects", "sparkconnects/status"}
for role in ("kubeflow-spark-edit", "kubeflow-spark-view"):
    rules = one("ClusterRole", role)["rules"]
    assert [sorted(CONNECT & set(r["resources"])) for r in rules] == [["sparkconnects"], ["sparkconnects/status"]], \
        f"{role}: upstream's SparkConnect grants changed"
    for r in rules:
        r["resources"] = [x for x in r["resources"] if x not in CONNECT]
GRANTED = {"sparkapplications", "scheduledsparkapplications", "sparkapplications/status", "scheduledsparkapplications/status"}
for role in ("kubeflow-spark-edit", "kubeflow-spark-view", "kubeflow-spark-admin"):
    for rule in one("ClusterRole", role).get("rules") or []:
        assert rule.get("apiGroups") == ["sparkoperator.k8s.io"], f"{role} now grants another API group: {rule.get('apiGroups')}"
        assert "*" not in rule["verbs"] and not rule.get("resourceNames") and not rule.get("nonResourceURLs"), f"{role} now has a wildcard or a name rule"
        assert set(rule["resources"]) <= GRANTED, f"{role} now grants {sorted(set(rule['resources']) - GRANTED)}"
        for r in rule["resources"]:
            if r.endswith("/status"):
                assert set(rule["verbs"]) <= {"get", "list", "watch"}, f"{role} now writes {r}"
            assert r.split("/")[0] != "sparkconnects", f"{role} now grants SparkConnects"

crds = [d for d in docs if d["kind"] == "CustomResourceDefinition"]
assert sorted(d["metadata"]["name"] for d in crds) == [
    "scheduledsparkapplications.sparkoperator.k8s.io", "sparkapplications.sparkoperator.k8s.io",
    "sparkconnects.sparkoperator.k8s.io"], "upstream's CRDs changed"
for d in crds:
    d["metadata"].setdefault("annotations", {})["argocd.argoproj.io/sync-options"] = "Delete=false"

cluster = [d for d in docs if d["kind"] in CLUSTER and d["kind"] != "CustomResourceDefinition"]
namespaced = [d for d in docs if d["kind"] not in CLUSTER]
assert len(crds) + len(cluster) + len(namespaced) == len(docs)

# --- the guard ---------------------------------------------------------------
# What the rules read must be what the CRD still calls it.
def spec_of(crd):
    (v,) = crd["spec"]["versions"]
    assert v["name"] == "v1beta2", f"{crd['metadata']['name']} is now served as {v['name']}"
    return v["schema"]["openAPIV3Schema"]["properties"]["spec"]
app = spec_of(one("CustomResourceDefinition", "sparkapplications.sparkoperator.k8s.io"))
sched = spec_of(one("CustomResourceDefinition", "scheduledsparkapplications.sparkoperator.k8s.io"))["properties"]["template"]
for where, sp in (("SparkApplication", app), ("ScheduledSparkApplication's template", sched)):
    p = sp["properties"]
    assert p["mode"]["enum"] == ["cluster", "client"], f"{where}: the modes changed"
    assert "mainApplicationFile" in sp["required"], f"{where}: mainApplicationFile is no longer required"
    assert sorted(p["deps"]["properties"]) == ["archives", "excludePackages", "files", "jars", "packages", "pyFiles", "repositories"], \
        f"{where}: deps changed (a new list is a new way to hand spark-submit a path)"
    assert p["sparkConf"] == {**p["sparkConf"], "type": "object", "additionalProperties": {"type": "string"}}, f"{where}: sparkConf changed"
    for who in ("driver", "executor"):
        t = p[who]["properties"]
        assert t["template"].get("x-kubernetes-preserve-unknown-fields") is True, f"{where}: {who}.template is now typed"
        assert t["labels"]["additionalProperties"] == {"type": "string"}, f"{where}: {who}.labels changed"
    # Their fields too: each becomes a fixed-prefix --conf of the driver's
    # or executors' own; a new one is read before it is let through.
    pod = {"affinity", "annotations", "configMaps", "coreLimit", "coreRequest", "cores", "dnsConfig", "env",
           "envFrom", "envSecretKeyRefs", "envVars", "gpu", "hostAliases", "hostNetwork", "image", "initContainers",
           "javaOptions", "labels", "lifecycle", "memory", "memoryLimit", "memoryOverhead", "nodeSelector",
           "podSecurityContext", "ports", "priorityClassName", "schedulerName", "secrets", "securityContext",
           "serviceAccount", "shareProcessNamespace", "sidecars", "template", "terminationGracePeriodSeconds",
           "tolerations", "volumeMounts"}
    fields = {"driver": pod | {"kubernetesMaster", "podName", "serviceAnnotations", "serviceLabels"},
              "executor": pod | {"deleteOnTermination", "instances"}}
    for who, want in fields.items():
        got = set(p[who]["properties"])
        assert got == want, f"{where}: {who} fields changed: {sorted(got ^ want)}"
    for f in p["deps"]["properties"].values():
        assert f == {**f, "type": "array", "items": {"type": "string"}}, f"{where}: a deps list is no longer a list of strings"
    # Every field of the spec has been read for what spark-submit does with
    # it; a new one is read before it is let through.
    known = {"arguments", "batchScheduler", "batchSchedulerOptions", "deps", "driver", "driverIngressOptions",
             "dynamicAllocation", "executor", "failureRetries", "hadoopConf", "hadoopConfigMap", "image",
             "imagePullPolicy", "imagePullSecrets", "mainApplicationFile", "mainClass", "memoryOverheadFactor",
             "mode", "monitoring", "nodeSelector", "proxyUser", "pythonVersion", "restartPolicy", "retryInterval",
             "sparkConf", "sparkConfigMap", "sparkUIOptions", "sparkVersion", "suspend", "timeToLiveSeconds",
             "type", "volumes"}
    assert set(p) == known, f"{where}: spec fields changed: {sorted(set(p) ^ known)}"

# sparkConf: the settings only a person's own pods read. Whole families by
# prefix, and the few spark.kubernetes.* ones by name.
FAMILIES = ["sql", "hadoop", "executor", "driver", "dynamicAllocation", "shuffle", "memory", "network", "rpc",
            "task", "scheduler", "speculation", "kryo", "kryoserializer", "eventLog", "ui", "io", "rdd", "locality",
            "broadcast", "storage", "python", "pyspark", "executorEnv", "streaming", "cleaner", "files", "reducer",
            "stage", "excludeOnFailure", "decommission", "databricks", "delta", "checkpoint", "default", "metrics"]
EXACT = ["serializer", "speculation", "plugins", "extraListeners"]
KUBERNETES = ["executor.deleteOnTermination", "executor.request.cores", "executor.limit.cores",
              "driver.request.cores", "driver.limit.cores", "memoryOverheadFactor", "local.dirs.tmpfs",
              "allocation.batch.size", "allocation.batch.delay", "allocation.executor.timeout",
              "driver.reusePersistentVolumeClaim", "driver.ownPersistentVolumeClaim",
              "driver.waitToReusePersistentVolumeClaim"]
esc = lambda names: "|".join(n.replace(".", r"\.") for n in names)
CONF = (rf"^spark\.({esc(FAMILIES)})\.[A-Za-z0-9._-]+$"
        rf"|^spark\.({esc(EXACT)})$"
        rf"|^spark\.kubernetes\.({esc(KUBERNETES)})$")
# Of the driver family, what Spark's launcher reads for spark-submit's own
# JVM, inside the operator (SparkSubmitCommandBuilder, Spark 4.0): its
# classpath and Java options. driver.javaOptions is the field for those.
DRIVER_JVM = r"^spark\.driver\.(extraClassPath|defaultExtraClassPath|extraLibraryPath|extraJavaOptions|defaultJavaOptions)$"
# A main class of Spark's own launcher-facing packages: for some (the shells,
# the SQL CLI, the Thrift and Connect servers) the launcher parses the
# person's `arguments` as spark-submit options (specialClasses, Spark 4.0;
# the list moves with the Spark in the operator's image, so the packages are
# refused whole).
CLASS = r"^[A-Za-z_$][A-Za-z0-9_$]*(\.[A-Za-z_$][A-Za-z0-9_$]*)*$"
SPARK_OWN = r"^org\.apache\.spark\.(repl|deploy|launcher|sql\.hive\.thriftserver|sql\.connect|sql\.application)\."
DEP = r"^(local|https?)://[^,]+$"
MAIN = r"^[a-z][a-z0-9+.-]*://"
MESH = "sidecar.istio.io/inject"

def rules(S):
    """The validations, reading the SparkApplicationSpec at CEL path S."""
    out = [
        # The operator's webhook writes `cluster` where none is given, before
        # this is asked; an empty mode that reached spark-submit would be
        # read as client by its launcher.
        {"expression": f"has({S}.mode) && {S}.mode == 'cluster'",
         "message": "mode must be cluster: client runs the driver inside the operator"},
        {"expression": f"{S}.mainApplicationFile.matches(r'{MAIN}') && !{S}.mainApplicationFile.startsWith('file:')",
         "message": "mainApplicationFile must be a URL the driver reads (local:// for a path in the image, or s3a://, https://...): a bare path or file: is read from the operator's own disk"},
    ]
    for f in ("jars", "files", "pyFiles", "archives"):
        out.append({
            "expression": f"!has({S}.deps) || !has({S}.deps.{f}) || {S}.deps.{f}.all(x, x.matches(r'{DEP}'))",
            "message": f"deps.{f}: each entry must be local:// (in the image), http:// or https://, one URL per entry: spark-submit opens anything else itself, inside the operator"})
    out += [
        {"expression": " && ".join(f"(!has({S}.deps) || !has({S}.deps.{f}) || size({S}.deps.{f}) == 0)"
                                   for f in ("packages", "excludePackages", "repositories")),
         "message": "deps.packages, deps.excludePackages and deps.repositories are refused: spark-submit downloads the packages into the operator and puts them on its own classpath. Put the jars in the image, or name them in deps.jars"},
        {"expression": f"!has({S}.mainClass) || ({S}.mainClass.matches(r'{CLASS}') && !{S}.mainClass.matches(r'{SPARK_OWN}'))",
         "message": "mainClass must be one Java class name, not one of Spark's own shells or servers (org.apache.spark.repl, .deploy, .launcher, .sql.hive.thriftserver, .sql.connect, .sql.application): for those, spark-submit reads `arguments` as its own options, inside the operator"},
        {"expression": f"!has({S}.proxyUser) || {S}.proxyUser == ''",
         "message": "proxyUser is refused: it is who spark-submit acts as inside the operator"},
        {"expression": "size(variables.refused) == 0",
         "messageExpression": "'sparkConf: not on the list of settings a SparkApplication may carry here: ' + variables.refused.sort().join(', ') + '. The list is in components/spark-operator-multi-user/render.sh; what the operator sets from the other fields (image, cores, labels, secrets, service account) is written in those fields'",
         "message": "sparkConf carries a setting that is not on the list of those a SparkApplication may carry here (components/spark-operator-multi-user/render.sh)"},
    ]
    for who in ("driver", "executor"):
        t = f"{S}.{who}.template"
        out.append({"expression": f"!has({t}) || !has({t}.metadata) || !has({t}.metadata.namespace)",
                    "message": f"{who}.template must not name a namespace: the pod is made in the SparkApplication's own"})
    for who in ("driver", "executor"):
        out.append({"expression": f"has({S}.{who}.labels) && '{MESH}' in {S}.{who}.labels && {S}.{who}.labels['{MESH}'] == 'false'",
                    "message": f"{who}.labels must carry {MESH}: \"false\": Spark's pods talk to each other on ports no Service names, which the mesh refuses"})
    for r in out:
        r["reason"] = "Forbidden"
    return out

def guard(name, resource, S):
    wave = {"argocd.argoproj.io/sync-wave": "-1"}   # before anything that accepts a SparkApplication
    return [
        {"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicy",
         "metadata": {"name": name, "annotations": dict(wave)},
         "spec": {
             "failurePolicy": "Fail",
             "matchConstraints": {"resourceRules": [{
                 "apiGroups": ["sparkoperator.k8s.io"], "apiVersions": ["*"],
                 "operations": ["CREATE", "UPDATE"], "resources": [resource]}]},
             # The operator's own updates (a finalizer, an annotation) leave the spec as it was admitted.
             "matchConditions": [{"name": "spec-is-new", "expression": "request.operation == 'CREATE' || object.spec != oldObject.spec"}],
             # The sparkConf names that are not on the list.
             "variables": [{"name": "refused",
                            "expression": f"has({S}.sparkConf) ? {S}.sparkConf.filter(k, !k.matches(r'{CONF}') || k.matches(r'{DRIVER_JVM}')) : []"}],
             "validations": rules(S)}},
        {"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicyBinding",
         "metadata": {"name": name, "annotations": dict(wave)},
         "spec": {"policyName": name, "validationActions": ["Deny"]}},
    ]
guards = (guard("homelab-sparkapplication-guard", "sparkapplications", "object.spec")
          + guard("homelab-scheduledsparkapplication-guard", "scheduledsparkapplications", "object.spec.template"))

save("01.yaml", crds); save("02.yaml", guards); save("03.yaml", cluster); save("04.yaml", namespaced)
PY

mkdir -p "$here/manifests"
out() {  # out FILE NAME SOURCE
  { hl_rendered_header components/spark-operator-multi-user/render.sh "$3"; cat "$tmp/$1"; } > "$tmp/$2"
  mv "$tmp/$2" "$here/manifests/$2"
  ok "rendered manifests/$2 ($(grep -c '^kind:' "$here/manifests/$2") objects)"
}
out 01.yaml 01-crds.yaml "$src (CRDs)"
out 02.yaml 02-guard.yaml "components/spark-operator-multi-user/render.sh (ours: the admission policies)"
out 03.yaml 03-cluster.yaml "$src (cluster-scoped)"
out 04.yaml 04-operator.yaml "$src (kubeflow)"
