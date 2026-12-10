"""Checks the trust boundary of charts/ci for scripts/test.sh. Reads the rendered chart on stdin.

Prints one line per check and exits 1 when any check fails.
"""
import re
import sys

import yaml

docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
failures = 0


def check(name, ok):
    global failures
    print(("ok   " if ok else "FAIL ") + name)
    failures += 0 if ok else 1


def objects(kind):
    return [d for d in docs if d["kind"] == kind]


def one(kind, name):
    return next(d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name)


def containers(template):
    yield from template.get("initContainers", [])
    if "container" in template:
        yield template["container"]


# The Sensor: anchored filters, and Workflows that only reference a template.
sensors = objects("Sensor")
check("each repository has a Sensor", len(sensors) >= 1)
for sensor in sensors:
    name = sensor["metadata"]["name"]
    values = [v for dep in sensor["spec"]["dependencies"] for f in dep["filters"]["data"] if f["type"] == "string"
              for v in f["value"]]
    check(f"{name}: every string filter is an anchored pattern", all(v.startswith("^") and v.endswith("$") for v in values))
    paths = {dep["name"]: {f["path"] for f in dep["filters"]["data"]} for dep in sensor["spec"]["dependencies"]}
    check(f"{name}: each dependency filters the signature header, the event type and the repository",
          all({"headers.X-Hub-Signature-256.0", "body.X-GitHub-Event", "body.repository.full_name"} <= p for p in paths.values()))
    check(f"{name}: each trigger fires on its own dependency",
          sorted(t["template"]["conditions"] for t in sensor["spec"]["triggers"]) == sorted(paths))
    for trigger in sensor["spec"]["triggers"]:
        k8s = trigger["template"]["k8s"]
        workflow = k8s["source"]["resource"]
        check(f"{name}/{trigger['template']['name']}: creates a Workflow", k8s["operation"] == "create" and workflow["kind"] == "Workflow")
        check(f"{name}/{trigger['template']['name']}: the Workflow sets only workflowTemplateRef and arguments",
              sorted(workflow["spec"]) == ["arguments", "workflowTemplateRef"])
        parameters = [p["name"] for p in workflow["spec"]["arguments"]["parameters"]]
        check(f"{name}/{trigger['template']['name']}: passes repo, sha, ref, event, pr and base only",
              parameters == ["repo", "sha", "ref", "event", "pr", "base"])
        check(f"{name}/{trigger['template']['name']}: payload values go to argument values only",
              all(re.fullmatch(r"spec\.arguments\.parameters\.\d+\.value", p["dest"]) for p in k8s["parameters"]))
        # sha and base are commits: their payload fields must pass a full-SHA filter of the trigger's own dependency.
        dependency = next(d for d in sensor["spec"]["dependencies"] if d["name"] == trigger["template"]["conditions"])
        full_sha = {f["path"] for f in dependency["filters"]["data"] if f["type"] == "string" and f["value"] == ["^[0-9a-f]{40}$"]}
        commits = [p["src"]["dataKey"] for p in k8s["parameters"]
                   if parameters[int(p["dest"].split(".")[3])] in ("sha", "base")]
        check(f"{name}/{trigger['template']['name']}: sha and base come from fields filtered as full commit SHAs",
              len(commits) == 2 and all(c in full_sha for c in commits))

# Identities.
sensor_rules = [(r["apiGroups"], r["resources"], r["verbs"]) for r in one("Role", "ci-sensor")["rules"]]
check("the Sensor may only create Workflows", sensor_rules == [(["argoproj.io"], ["workflows"], ["create"])])
check("no ClusterRole or ClusterRoleBinding", not objects("ClusterRole") and not objects("ClusterRoleBinding"))
verify_account = one("ServiceAccount", "ci-verify")
check("ci-verify mounts no token and carries no AWS role",
      verify_account.get("automountServiceAccountToken") is False and not verify_account["metadata"].get("annotations"))

# The webhook route: one host, one path, POST, and no sign-in policy.
routes = objects("HTTPRoute")
rules = routes[0]["spec"]["rules"] if len(routes) == 1 else []
check("one route carries the webhook path only",
      len(rules) == 1 and [m["path"]["type"] for m in rules[0]["matches"]] == ["Exact"]
      and [m.get("method") for m in rules[0]["matches"]] == ["POST"]
      and [b["name"] for b in rules[0]["backendRefs"]] == ["github-eventsource-svc"])
check("no AuthorizationPolicy", not objects("AuthorizationPolicy"))

# verify Pods: DNS, the API server and SSH out, nothing in.
policy = one("NetworkPolicy", "ci-verify")["spec"]
ports = sorted((p["protocol"], p["port"]) for rule in policy["egress"] for p in rule["ports"])
check("verify Pods reach DNS, the API server on 443 and SSH only",
      policy["policyTypes"] == ["Ingress", "Egress"] and not policy.get("ingress")
      and ports == [("TCP", 22), ("TCP", 53), ("TCP", 443), ("UDP", 53)])

# WorkflowTemplates.
for template in objects("WorkflowTemplate"):
    name = template["metadata"]["name"]
    spec = template["spec"]
    steps = [t for t in spec["templates"] if "container" in t]
    check(f"{name}: runs as ci-verify with no token in the steps",
          spec["serviceAccountName"] == "ci-verify" and spec["automountServiceAccountToken"] is False
          and spec["executor"] == {"serviceAccountName": "ci-verify"}
          and all("serviceAccountName" not in t and "automountServiceAccountToken" not in t for t in spec["templates"]))
    check(f"{name}: verify Pods carry the NetworkPolicy label", spec["podMetadata"]["labels"] == {"ci.opspresso.com/role": "verify"})
    check(f"{name}: kept 7 days after success and 14 days after failure",
          spec["ttlStrategy"] == {"secondsAfterSuccess": 604800, "secondsAfterFailure": 1209600})
    metadata = spec["workflowMetadata"]
    check(f"{name}: labels repo, sha and pipeline",
          metadata["labels"]["ci.opspresso.com/pipeline"] == "verify" and "ci.opspresso.com/repo" in metadata["labels"]
          and metadata["labelsFrom"] == {"ci.opspresso.com/sha": {"expression": "workflow.parameters.sha"}})
    key_mounts = sorted(f"{t['name']}:{c['name']}" for t in steps for c in containers(t)
                        if any(m["name"] == "checkout-key" for m in c.get("volumeMounts", [])))
    check(f"{name}: only the checkout init containers mount the deploy key",
          key_mounts == sorted(f"{t['name']}:checkout" for t in steps)
          and all(c["name"] == "checkout" for t in steps for c in t.get("initContainers", [])))
    scripts = [s for t in steps for c in containers(t) for s in c.get("command", []) + c.get("args", [])]
    check(f"{name}: parameters reach the steps as env only, never in a script", not any("{{" in s for s in scripts))
    check(f"{name}: every container declares requests and a memory limit",
          all(c["resources"]["requests"].get("cpu") and c["resources"]["requests"].get("memory")
              and c["resources"]["limits"].get("memory") for t in steps for c in containers(t)))

sys.exit(1 if failures else 0)
