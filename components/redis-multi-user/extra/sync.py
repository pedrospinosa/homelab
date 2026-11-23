"""The sync hook of the redis-multi-user Profile controller.

metacontroller's DecoratorController `redis-profile-controller` calls this for
every Profile namespace (label app.kubernetes.io/part-of=kubeflow-profile)
and makes what it answers in that namespace: Feast's online store for the
people of that Profile.

    Deployment    feast-redis   one Redis, no persistence (materialize rebuilds it)
    Service       feast-redis   reached from the namespace as feast-redis:6379
    NetworkPolicy feast-redis   only pods of the same namespace may connect

Redis has no password, so the NetworkPolicy is the access control, as in the
standalone components/redis. The pod is outside the mesh, so Istio's policy
in the namespace does not apply to it and the NetworkPolicy is the whole wall.

Standard library only: it runs on the plain Python base image. The answer
depends on the namespace's name and REDIS_IMAGE alone, never on what the
cluster holds, so the same call always makes the same objects.
"""

import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

IMAGE = os.environ["REDIS_IMAGE"]
NAME = "feast-redis"
SELECT = {"app.kubernetes.io/name": NAME}
LABELS = {
    **SELECT,
    "app.kubernetes.io/part-of": "homelab",
    "app.kubernetes.io/component": "redis-multi-user",
    # Outside the mesh: a client with a sidecar or without one reaches it in
    # plain TCP, and components/dashboard's outside-the-mesh wall selects it.
    "sidecar.istio.io/inject": "false",
}


def attachments(ns):
    meta = {"name": NAME, "namespace": ns, "labels": LABELS}
    deployment = {
        "apiVersion": "apps/v1",
        "kind": "Deployment",
        "metadata": meta,
        "spec": {
            "replicas": 1,
            # Two Redis pods behind one Service would split the writes.
            "strategy": {"type": "Recreate"},
            "selector": {"matchLabels": SELECT},
            "template": {
                "metadata": {"labels": LABELS},
                "spec": {
                    "automountServiceAccountToken": False,
                    "enableServiceLinks": False,
                    "securityContext": {
                        "runAsNonRoot": True,
                        "runAsUser": 999,
                        "runAsGroup": 1000,
                        "fsGroup": 1000,
                        "seccompProfile": {"type": "RuntimeDefault"},
                    },
                    "containers": [{
                        "name": "redis",
                        "image": IMAGE,
                        # As components/redis: nothing on disk, protected-mode
                        # set so the NetworkPolicy decides who connects, and a
                        # full store refuses writes instead of dropping keys.
                        "args": ["--save", "", "--appendonly", "no", "--protected-mode", "no",
                                 "--maxmemory", "256mb", "--maxmemory-policy", "noeviction"],
                        "ports": [{"name": "redis", "containerPort": 6379}],
                        # Inside the pod, so the NetworkPolicy never fails them.
                        "readinessProbe": {"exec": {"command": ["redis-cli", "ping"]},
                                           "periodSeconds": 5, "timeoutSeconds": 5},
                        "livenessProbe": {"exec": {"command": ["redis-cli", "ping"]},
                                          "initialDelaySeconds": 10, "periodSeconds": 10,
                                          "timeoutSeconds": 5, "failureThreshold": 6},
                        "resources": {"requests": {"cpu": "50m", "memory": "64Mi"},
                                      "limits": {"memory": "384Mi"}},
                        "securityContext": {"allowPrivilegeEscalation": False,
                                            "readOnlyRootFilesystem": True,
                                            "capabilities": {"drop": ["ALL"]}},
                        "volumeMounts": [{"name": "data", "mountPath": "/data"}],
                    }],
                    "volumes": [{"name": "data", "emptyDir": {"sizeLimit": "64Mi"}}],
                },
            },
        },
    }
    service = {
        "apiVersion": "v1",
        "kind": "Service",
        "metadata": meta,
        "spec": {"type": "ClusterIP", "selector": SELECT,
                 "ports": [{"name": "redis", "port": 6379, "targetPort": "redis"}]},
    }
    policy = {
        "apiVersion": "networking.k8s.io/v1",
        "kind": "NetworkPolicy",
        "metadata": meta,
        "spec": {
            "podSelector": {"matchLabels": SELECT},
            "policyTypes": ["Ingress"],
            # An empty podSelector with no namespaceSelector: this namespace's
            # pods, and no one else's.
            "ingress": [{"from": [{"podSelector": {}}],
                         "ports": [{"port": 6379, "protocol": "TCP"}]}],
        },
    }
    return [deployment, service, policy]


class Hook(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/sync":
            self.send_error(404)
            return
        try:
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
            ns = body["object"]["metadata"]["name"]
        except (ValueError, KeyError, TypeError):
            self.send_error(400, "not a DecoratorController sync request")
            return
        out = json.dumps({"attachments": attachments(ns)}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def do_GET(self):
        # The probes ask this, from inside the pod.
        self.send_response(200 if self.path == "/healthz" else 404)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("", 8080), Hook).serve_forever()
