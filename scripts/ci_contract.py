"""Checks the trust boundary of charts/ci for scripts/test.sh. Reads the chart rendered into namespace agent-ci on stdin.

Prints one line per check and exits 1 when any check fails.
"""
import json
import re
import sys

import yaml

try:
    import re._parser as sre_parse
except ImportError:  # Python before 3.11
    import sre_parse

RELEASE = "agent-ci"
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
failures = 0


def check(name, ok):
    global failures
    print(("ok   " if ok else "FAIL ") + name)
    failures += 0 if ok else 1


def namespace(d):
    return d["metadata"].get("namespace", RELEASE)


def objects(kind, ns=None):
    return [d for d in docs if d["kind"] == kind and (ns is None or namespace(d) == ns)]


def one(kind, name, ns=RELEASE):
    return next(d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name and namespace(d) == ns)


def containers(template):
    yield from template.get("initContainers", [])
    yield from template.get("sidecars", [])
    if "container" in template:
        yield {"name": "main", **template["container"]}


def egress_ports(policy):
    return sorted((p["protocol"], p["port"]) for rule in policy["spec"]["egress"] for p in rule["ports"])


def env(container):
    return {e["name"]: e.get("value") for e in container.get("env", [])}


BRACES = {ord("{"), ord("}")}
SAFE_CLASSES = {"CATEGORY_DIGIT", "CATEGORY_WORD"}


def may_match_brace(items):
    """Whether a parsed pattern can match { or }. Unknown elements count as a match."""
    for op, av in items:
        op = str(op)
        if op == "AT":
            continue
        if op == "LITERAL":
            if av in BRACES:
                return True
        elif op == "IN":
            for item, value in av:
                item = str(item)
                if item == "NEGATE" or (item == "LITERAL" and value in BRACES) \
                        or (item == "RANGE" and any(value[0] <= b <= value[1] for b in BRACES)) \
                        or (item == "CATEGORY" and str(value) not in SAFE_CLASSES) \
                        or item not in ("LITERAL", "RANGE", "CATEGORY"):
                    return True
        elif op in ("MAX_REPEAT", "MIN_REPEAT", "POSSESSIVE_REPEAT"):
            if may_match_brace(av[2]):
                return True
        elif op == "SUBPATTERN":
            if may_match_brace(av[-1]):
                return True
        elif op == "BRANCH":
            if any(may_match_brace(branch) for branch in av[1]):
                return True
        else:  # ANY, NOT_LITERAL, CATEGORY outside a class, and anything else
            return True
    return False


def brace_free(pattern):
    """An anchored pattern that cannot match { or }: Argo evaluates double-brace text in global parameters again."""
    return pattern.startswith("^") and pattern.endswith("$") and not may_match_brace(sre_parse.parse(pattern))


def pipeline(template):
    return template["spec"]["workflowMetadata"]["labels"]["ci.opspresso.com/pipeline"]


# The Sensors: anchored filters, and Workflows that only reference a template. A verify Sensor is named after its
# repository; the release Sensor <repository>-release starts on a new release tag only.
STATUS = "ci-status"
sensors = [x for x in objects("Sensor") if x["metadata"]["name"] != STATUS]
templates = {(namespace(t), t["metadata"]["name"]): t for t in objects("WorkflowTemplate")}
RELEASE_TAG = r"^refs/tags/v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$"
check("each repository has a Sensor", len(sensors) >= 1)
for sensor in sensors:
    name = sensor["metadata"]["name"]
    release = name.endswith("-release")
    repo = f"^opspresso/{name.removesuffix('-release')}$"
    values = [v for dep in sensor["spec"]["dependencies"] for f in dep["filters"]["data"] if f["type"] == "string"
              for v in f["value"]]
    check(f"{name}: every string filter is an anchored pattern", all(v.startswith("^") and v.endswith("$") for v in values))
    paths = {dep["name"]: {f["path"] for f in dep["filters"]["data"]} for dep in sensor["spec"]["dependencies"]}
    check(f"{name}: each dependency filters the signature header, the event type and the repository",
          all({"headers.X-Hub-Signature-256.0", "body.X-GitHub-Event", "body.repository.full_name"} <= p for p in paths.values()))
    check(f"{name}: each dependency accepts its repository only",
          all({"path": "body.repository.full_name", "type": "string", "value": [repo]} in d["filters"]["data"]
              for d in sensor["spec"]["dependencies"]))
    if release:
        tag = [d["filters"]["data"] for d in sensor["spec"]["dependencies"]]
        check(f"{name}: release tags only, vMAJOR.MINOR.PATCH from a push",
              len(tag) == 1 and {"path": "body.ref", "type": "string", "value": [RELEASE_TAG]} in tag[0]
              and {"path": "body.X-GitHub-Event", "type": "string", "value": ["^push$"]} in tag[0])
        check(f"{name}: a new tag only, not a moved or deleted one",
              len(tag) == 1 and {"path": "body.created", "type": "bool", "value": ["true"]} in tag[0]
              and {"path": "body.deleted", "type": "bool", "value": ["false"]} in tag[0])
    else:
        pull_request = next(d for d in sensor["spec"]["dependencies"] if d["name"] == "pullRequest")
        check(f"{name}: a pull request runs only from a branch of the repository itself",
              {"path": "body.pull_request.head.repo.full_name", "type": "string", "value": [repo]} in pull_request["filters"]["data"])
    check(f"{name}: each trigger fires on its own dependency",
          sorted(t["template"]["conditions"] for t in sensor["spec"]["triggers"]) == sorted(paths))
    for trigger in sensor["spec"]["triggers"]:
        label = f"{name}/{trigger['template']['name']}"
        k8s = trigger["template"]["k8s"]
        workflow = k8s["source"]["resource"]
        check(f"{label}: creates a Workflow", k8s["operation"] == "create" and workflow["kind"] == "Workflow")
        check(f"{label}: the Workflow sets only workflowTemplateRef and arguments",
              sorted(workflow["spec"]) == ["arguments", "workflowTemplateRef"])
        target = (workflow["metadata"].get("namespace", RELEASE), workflow["spec"]["workflowTemplateRef"]["name"])
        check(f"{label}: the Workflow is created next to its WorkflowTemplate, of its pipeline",
              target in templates and pipeline(templates[target]) == ("release" if release else "verify"))
        parameters = [p["name"] for p in workflow["spec"]["arguments"]["parameters"]]
        expected, shas = (["repo", "ref", "hint"], ("hint",)) if release else (["repo", "sha", "ref", "event", "pr", "base"], ("sha", "base"))
        check(f"{label}: passes {', '.join(expected)} only", parameters == expected)
        check(f"{label}: payload values go to argument values only",
              all(re.fullmatch(r"spec\.arguments\.parameters\.\d+\.value", p["dest"]) for p in k8s["parameters"])
              and all(set(p["src"]) == {"dependencyName", "dataKey"} for p in k8s["parameters"]))
        # Commits and objects: their payload fields must pass a full-SHA filter of the trigger's own dependency.
        dependency = next(d for d in sensor["spec"]["dependencies"] if d["name"] == trigger["template"]["conditions"])
        full_sha = {f["path"] for f in dependency["filters"]["data"] if f["type"] == "string" and f["value"] == ["^[0-9a-f]{40}$"]}
        commits = [p["src"]["dataKey"] for p in k8s["parameters"]
                   if parameters[int(p["dest"].split(".")[3])] in shas]
        check(f"{label}: {' and '.join(shas)} {'come' if len(shas) > 1 else 'comes'} from fields filtered as full SHAs",
              len(commits) == len(shas) and all(c in full_sha for c in commits))
        filters = {}
        for f in dependency["filters"]["data"]:
            filters.setdefault(f["path"], []).append(f)
        check(f"{label}: every payload argument passes a filter of its dependency that cannot match a brace",
              all(filters.get(p["src"]["dataKey"]) and all(
                  (f["type"] == "string" and all(brace_free(v) for v in f["value"])) or f["type"] == "number"
                  for f in filters[p["src"]["dataKey"]]) for p in k8s["parameters"]))

# Identities. ci-sensor may only create Workflows, in every namespace that has Workflows.
check("no ClusterRole or ClusterRoleBinding", not objects("ClusterRole") and not objects("ClusterRoleBinding"))
workflow_namespaces = {ns for ns, _ in templates}
sensor_roles = {namespace(r): [(x["apiGroups"], x["resources"], x["verbs"]) for x in r["rules"]]
                for r in objects("Role") if r["metadata"]["name"] == "ci-sensor"}
check("the Sensor may only create Workflows, in each Workflow namespace",
      set(sensor_roles) == workflow_namespaces
      and all(rules == [(["argoproj.io"], ["workflows"], ["create"])] for rules in sensor_roles.values()))
STEP_ACCOUNTS = ("ci-verify", "ci-forge-publish", "ci-forge-kube", "ci-release", "ci-release-gate", "ci-release-build", "ci-status",
                 "ci-release-fetch", "ci-release-propose")
for account in objects("ServiceAccount"):
    if account["metadata"]["name"] in STEP_ACCOUNTS + ("sandbox", "controller"):
        check(f"{namespace(account)}/{account['metadata']['name']}: mounts no token by default",
              account.get("automountServiceAccountToken") is False)
check("ci-verify and the release accounts carry no AWS role", all(
    not a["metadata"].get("annotations") for a in objects("ServiceAccount")
    if a["metadata"]["name"] in ("ci-verify", "ci-release", "ci-release-gate", "ci-release-build", "ci-status", "ci-release-fetch",
                                 "ci-release-propose")))
verify_namespaces = {ns for (ns, _), t in templates.items() if pipeline(t) == "verify"}
release_namespaces = {ns for (ns, _), t in templates.items() if pipeline(t) == "release"}
check("a namespace holds verify or release Workflows, not both", not verify_namespaces & release_namespaces)

# The webhook route: one host, one path, POST, and no sign-in policy.
routes = objects("HTTPRoute")
rules = routes[0]["spec"]["rules"] if len(routes) == 1 else []
check("one route carries the webhook path only",
      len(rules) == 1 and [m["path"]["type"] for m in rules[0]["matches"]] == ["Exact"]
      and [m.get("method") for m in rules[0]["matches"]] == ["POST"]
      and [b["name"] for b in rules[0]["backendRefs"]] == ["github-eventsource-svc"])
check("no AuthorizationPolicy", not objects("AuthorizationPolicy"))

# Egress. agent-ci verify Pods: DNS, the API server and SSH. Docker Workflows also reach HTTP and HTTPS on public
# addresses, and only the publish step reaches the Pod Identity agent.
check("agent-ci verify Pods reach DNS, the API server on 443 and SSH only",
      egress_ports(one("NetworkPolicy", "ci-verify")) == [("TCP", 22), ("TCP", 53), ("TCP", 443), ("UDP", 53)]
      and not one("NetworkPolicy", "ci-verify")["spec"].get("ingress"))
for ns in sorted(workflow_namespaces - {RELEASE}):
    check(f"{ns}: Pods take no connections",
          one("NetworkPolicy", "ci-ingress", ns)["spec"] == {"podSelector": {}, "policyTypes": ["Ingress"]})
    egress = one("NetworkPolicy", "ci-egress", ns)
    public = [r for r in egress["spec"]["egress"] if any(b.get("ipBlock", {}).get("cidr") == "0.0.0.0/0" for b in r["to"])]
    check(f"{ns}: Pods reach DNS, the API server and public SSH, HTTP and HTTPS only",
          egress_ports(egress) == [("TCP", 22), ("TCP", 53), ("TCP", 80), ("TCP", 443), ("TCP", 443), ("UDP", 53)]
          and len(public) == 1 and "169.254.0.0/16" in public[0]["to"][0]["ipBlock"]["except"])
    if ns in release_namespaces:
        check(f"{ns}: no Pod reaches the Pod Identity agent", not objects("NetworkPolicy", ns) or all(
            p["metadata"]["name"] in ("ci-ingress", "ci-egress") for p in objects("NetworkPolicy", ns)))
        continue
    publish = one("NetworkPolicy", "ci-publish", ns)["spec"]
    check(f"{ns}: only the publish step reaches the Pod Identity agent",
          publish["podSelector"] == {"matchLabels": {"ci.opspresso.com/step": "publish"}}
          and publish["egress"] == [{"to": [{"ipBlock": {"cidr": "169.254.170.23/32"}}], "ports": [{"protocol": "TCP", "port": 80}]}])

# Namespaces this chart creates.
for ns in objects("Namespace"):
    level = ns["metadata"]["labels"]["pod-security.kubernetes.io/enforce"]
    check(f"{ns['metadata']['name']}: Pod Security {level} only where a Docker daemon runs",
          level == ("privileged" if ns["metadata"]["name"] in workflow_namespaces else "baseline"))

# Step outputs: the controller substitutes a task output in the next step's inputs again, and the executor token of
# each Workflow namespace (on the node) may write task results. A policy keeps double braces out of every string the
# controller reads from a task result, in every Workflow namespace.
TASK_RESULTS = "agent-ci-task-results"
BRACE_FREE = "!s.contains('{{') && !s.contains('}}')"
task_results = [p for p in objects("ValidatingAdmissionPolicy") if p["metadata"]["name"] == TASK_RESULTS]
check("a task result policy covers every Workflow namespace", len(task_results) == 1 and task_results[0]["spec"]["matchConstraints"]
      ["namespaceSelector"]["matchExpressions"] == [{"key": "kubernetes.io/metadata.name", "operator": "In",
                                                    "values": sorted(workflow_namespaces)}])
if task_results:
    policy = task_results[0]
    bindings = [b for b in objects("ValidatingAdmissionPolicyBinding") if b["spec"]["policyName"] == TASK_RESULTS]
    check("the task result policy denies, and fails closed",
          policy["spec"]["failurePolicy"] == "Fail" and [b["spec"]["validationActions"] for b in bindings] == [["Deny"]]
          and not any(b["spec"].get("matchResources") for b in bindings))
    check("the task result policy covers every create and update of a task result",
          [(r["apiGroups"], r["resources"], r["operations"]) for r in policy["spec"]["matchConstraints"]["resourceRules"]]
          == [(["argoproj.io"], ["workflowtaskresults"], ["CREATE", "UPDATE"])])
    expressions = [" ".join(v["expression"].split()) for v in policy["spec"]["validations"]]
    check("the task result policy refuses double braces in parameters, the output and the exit code, and artifacts", expressions == [
        "!has(object.outputs) || !has(object.outputs.parameters) || object.outputs.parameters.all(p, [p.name, has(p.value) ? "
        "p.value : '', has(p.default) ? p.default : '', has(p.globalName) ? p.globalName : ''] .all(s, " + BRACE_FREE + "))",
        "!has(object.outputs) || [has(object.outputs.result) ? object.outputs.result : '', has(object.outputs.exitCode) ? "
        "object.outputs.exitCode : ''] .all(s, " + BRACE_FREE + ")",
        "!has(object.outputs) || !has(object.outputs.artifacts) || size(object.outputs.artifacts) == 0",
    ])
for (_, name), template in templates.items():
    check(f"{name}: no template reads outputs.result, so Argo captures no step output", "outputs.result" not in json.dumps(template))

# The Kubernetes check namespace: who holds what, and the admission policy that bounds the Pods.
POLICY = "agent-release-pods"
WORKFLOWS_POLICY = "agent-release-workflows"
STORES_POLICY = "agent-release-secret-stores"
policies = [p for p in objects("ValidatingAdmissionPolicy")
            if p["metadata"]["name"] not in (TASK_RESULTS, POLICY, WORKFLOWS_POLICY, STORES_POLICY)]
for policy in policies:
    selector = policy["spec"]["matchConstraints"]["namespaceSelector"]["matchLabels"]["kubernetes.io/metadata.name"]
    bindings = [b for b in objects("ValidatingAdmissionPolicyBinding") if b["spec"]["policyName"] == policy["metadata"]["name"]]
    check(f"{selector}: the admission policy denies, and fails closed",
          policy["spec"]["failurePolicy"] == "Fail" and [b["spec"]["validationActions"] for b in bindings] == [["Deny"]])
    accounts = sorted(a["metadata"]["name"] for a in objects("ServiceAccount", selector))
    check(f"{selector}: holds only the sandbox and controller accounts", accounts == ["controller", "sandbox"])
    bound = sorted((b["roleRef"]["name"], s["namespace"], s["name"]) for b in objects("RoleBinding", selector) for s in b["subjects"])
    docker = sorted(verify_namespaces - {RELEASE})
    check(f"{selector}: Roles go to controller and the check's ci-forge-kube only",
          bound == sorted([("controller", selector, "controller")] + [("ci-forge-check", n, "ci-forge-kube") for n in docker]))
    forbidden = [r for role in objects("Role", selector) for r in role["rules"]
                 if {"secrets", "roles", "rolebindings", "pods/attach", "pods/ephemeralcontainers"} & set(r["resources"])
                 or ("pods" in r["resources"] and "create" in r["verbs"])]
    check(f"{selector}: no Role reads Secrets, changes RBAC or creates Pods directly", not forbidden)
    check_rules = one("Role", "ci-forge-check", selector)["rules"]
    writable = [(r["resources"], r.get("resourceNames")) for r in check_rules if {"patch", "update", "delete"} & set(r["verbs"])]
    check(f"{selector}: the check changes only its own quota sandbox-count, Pods and Jobs",
          all(res != ["resourcequotas"] or names == ["sandbox-count"] for res, names in writable)
          and any(r["resources"] == ["serviceaccounts/token"] and r.get("resourceNames") == ["controller"] for r in check_rules))
    ceiling = one("ResourceQuota", "ci-ceiling", selector)
    check(f"{selector}: the ceiling quota is labelled for the check and bounds Pods and Jobs",
          ceiling["metadata"]["labels"] == {"ci.opspresso.com/forge-check": "true"}
          and {"pods", "count/jobs.batch", "requests.cpu", "limits.memory"} <= set(ceiling["spec"]["hard"]))
    egress = one("NetworkPolicy", "ci-sandboxes", selector)["spec"]
    check(f"{selector}: Sandbox Pods take no connections and reach DNS and the API server only",
          egress["podSelector"] == {} and egress["policyTypes"] == ["Ingress", "Egress"] and not egress.get("ingress")
          and egress_ports({"spec": egress}) == [("TCP", 53), ("TCP", 443), ("UDP", 53)])
    # One policy covers Pods, ServiceAccount tokens and ResourceQuotas (AppProject ci allows this policy name only).
    rules = sorted((tuple(r["resources"]), tuple(r["operations"])) for r in policy["spec"]["matchConstraints"]["resourceRules"])
    check(f"{selector}: the policy covers Pods, ServiceAccount tokens and ResourceQuotas",
          rules == [(("pods", "pods/ephemeralcontainers"), ("CREATE", "UPDATE")), (("resourcequotas",), ("CREATE",)),
                    (("serviceaccounts/token",), ("CREATE",))])
    validations = [v["expression"] for v in policy["spec"]["validations"]]
    check(f"{selector}: the policy admits Pods with emptyDir volumes only",
          "!variables.pod || !has(object.spec.volumes) || object.spec.volumes.all(v, has(v.emptyDir))" in validations)
    check(f"{selector}: the policy admits ServiceAccount tokens of one hour at most",
          "request.resource.resource != 'serviceaccounts' || (has(object.spec.expirationSeconds)"
          " && object.spec.expirationSeconds <= 3600)" in validations)
    check(f"{selector}: the policy lets ci-forge-kube create the ResourceQuota sandbox-count only",
          all(f"request.resource.resource != 'resourcequotas' || request.userInfo.username != "
              f"'system:serviceaccount:{n}:ci-forge-kube' || object.metadata.name == 'sandbox-count'" in validations
              for n in docker))
    image = next(v["expression"] for v in policy["spec"]["variables"] if v["name"] == "image")
    settings = [c["data"] for c in objects("ConfigMap") if c["metadata"]["name"] == "ci-settings"]
    check(f"{selector}: the policy admits images of the scratch registry by digest only",
          len(settings) == 1 and image == f"'{settings[0]['scratch-registry']}/agent-forge-sandbox@sha256:'")
    # The static WorkflowTemplate names the namespace and the NodePool; they must match the rendered policy.
    for (ns, name), template in templates.items():
        for t in template["spec"]["templates"]:
            for c in containers(t):
                variables = env(c)
                if "FORGE_TEST_KUBE_NAMESPACE" in variables:
                    pool = re.search(r"\['karpenter.sh/nodepool'\] == '([^']+)'", " ".join(v["expression"] for v in policy["spec"]["validations"]))
                    check(f"{name}/{t['name']}: runs the check in {selector} on the NodePool the policy admits",
                          variables["FORGE_TEST_KUBE_NAMESPACE"] == selector and pool and variables["FORGE_TEST_KUBE_NODE_POOL"] == pool.group(1))
                if c.get("args") and "delete" in c["args"] and "jobs" in c["args"]:
                    check(f"{name}/{t['name']}/{c['name']}: cleans up {selector} only", f"--namespace={selector}" in c["args"])
            if t.get("serviceAccountName") == "ci-forge-kube":
                check(f"{name}/{t['name']}: holds the mutex of {selector}",
                      t.get("synchronization") == {"mutexes": [{"name": selector}]})

# WorkflowTemplates.
publishers = {"ci-forge-publish"}
# A step gets a Kubernetes API token only from a projected volume. Argo 4.1.6 copies automountServiceAccountToken into
# the Pod only when it is false (workflow/controller/workflowpod.go setupServiceAccount); a template's true leaves the
# Pod field unset, and these ServiceAccounts' own false then mounts nothing.
TOKEN_PATH = "/var/run/secrets/kubernetes.io/serviceaccount"
# The accounts that a Role binds, other than the executor: a step that runs as one of them calls the API.
api_accounts = {(s.get("namespace", namespace(b)), s["name"]) for b in objects("RoleBinding") for s in b["subjects"]
                if s["kind"] == "ServiceAccount" and b["roleRef"]["name"] != "ci-executor"}


# The one token volume: the in-cluster config layout (token of the default audience for one hour, the cluster CA, the
# namespace).
TOKEN_VOLUME = {"name": "kube-api", "projected": {"sources": [
    {"serviceAccountToken": {"path": "token", "expirationSeconds": 3600}},
    {"configMap": {"name": "kube-root-ca.crt", "items": [{"key": "ca.crt", "path": "ca.crt"}]}},
    {"downwardAPI": {"items": [{"path": "namespace", "fieldRef": {"apiVersion": "v1", "fieldPath": "metadata.namespace"}}]}},
]}}
TOKEN_MOUNT = {"name": TOKEN_VOLUME["name"], "mountPath": TOKEN_PATH, "readOnly": True}


def projecting(spec):
    """Names of the volumes that project a ServiceAccount token, valid or not."""
    return {v["name"] for v in spec.get("volumes", []) if any("serviceAccountToken" in x for x in v.get("projected", {}).get("sources", []))}


def projects_token(spec):
    return bool(projecting(spec))

# The NodePool of each pipeline's privileged Docker step (terraform-env-opsp 7-eks-shared ci-docker, ci-release) and its
# taint: their nodes run nothing else, so the step's way to node root reaches no credential of another step. Pull
# request code runs on ci-docker, so a release image is never built there.
POOLS = {"verify": ("ci-docker", "opspresso.com/ci-docker"), "release": ("ci-release", "opspresso.com/ci-release")}
ACCOUNTS = {"verify": "ci-verify", "release": "ci-release", "status": "ci-status", "pins": "ci-release"}
# Every template of the release namespace uses the executor ci-release, the token that policy agent-release-pods admits.
EXECUTORS = {"verify": "ci-verify", "release": "ci-release", "status": "ci-release", "pins": "ci-release"}
POOLS["status"] = POOLS["pins"] = POOLS["release"]
# The accounts without a Role that a step may run as: the default one, and the release build's (admission policy
# agent-release-pods admits a Pod that may run on NodePool ci-release only as ci-release-build).
NO_ROLE = {"verify": {"ci-verify"}, "release": {"ci-release", "ci-release-build"}, "status": set(),
           "pins": {"ci-release-fetch", "ci-release-build", "ci-release-propose"}}
# The EventSources and Sensors of agent-ci keep off the CI NodePools.
OFF_CI_NODES = {"nodeAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": {"nodeSelectorTerms": [{"matchExpressions": [
    {"key": "karpenter.sh/nodepool", "operator": "NotIn", "values": ["ci-release", "ci-docker", "ci-sandboxes"]}]}]}}}
# Every release step but the repository code runs only on NodePool core-2c (platform services only: no repository code,
# CI or Runway tenant app), an allowlist, and tolerates only its taint.
TRUSTED_POOL = {"nodeAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": {"nodeSelectorTerms": [{"matchExpressions": [
    {"key": "karpenter.sh/nodepool", "operator": "In", "values": ["core-2c"]}]}]}}}
# The node label that gives each repository code Pod a new node of its own (NodePool ci-release requires it with Exists).
RUN_LABEL = "node-restriction.kubernetes.io/ci-release-run"
CORE_TOLERATIONS = [{"key": "opspresso.com/tier", "operator": "Equal", "value": "core", "effect": "NoSchedule"}]
RELEASE_TOLERATIONS = [{"key": "opspresso.com/ci-release", "operator": "Equal", "value": "true", "effect": "NoSchedule"}]
OWN_RELEASE_NODE = {"karpenter.sh/nodepool": "ci-release", RUN_LABEL: "{{pod.name}}"}
# The one step with a credential on a CI node: the sandbox pins' propose holds the GitHub App key and mounts the claims
# that the update step wrote with repository code. Node root there can write a crafted file system, which the kernel of
# the node that mounts the claim parses, so propose runs on a new ci-release node of its own, never on core-2c.
PROPOSE = ("agent-forge-sandbox-pins", "propose")


def longest_workflow_name(ns, template):
    """The longest name of a Workflow of this template: argo submit --from and a Sensor's generateName add 5 characters; a
    CronWorkflow names its Workflow <CronWorkflow>-<Unix time, 10 digits>, and argo resubmit names a Workflow without a
    generateName <name>-<5 characters> (it keeps a generateName, so a second resubmit adds nothing)."""
    lengths = [len(template) + 1 + 5]
    for cron in objects("CronWorkflow", ns):
        if cron["spec"]["workflowSpec"].get("workflowTemplateRef", {}).get("name") == template:
            lengths += [len(cron["metadata"]["name"]) + 1 + 10 + 1 + 5, len(cron["metadata"]["name"]) + 1 + 5]
    for sensor in objects("Sensor"):
        for trigger in sensor["spec"]["triggers"]:
            workflow = trigger["template"].get("k8s", {}).get("source", {}).get("resource", {})
            meta = workflow.get("metadata", {})
            if meta.get("namespace", RELEASE) == ns and workflow.get("spec", {}).get("workflowTemplateRef", {}).get("name") == template:
                lengths.append(len(meta["generateName"]) + 5 if "generateName" in meta else len(meta.get("name", "")) + 1 + 5)
    return max(lengths)


for (ns, name), template in templates.items():
    spec = template["spec"]
    kind = pipeline(template)
    steps = [t for t in spec["templates"] if "container" in t]
    default = ACCOUNTS[kind]
    DOCKER_POOL, DOCKER_TAINT = POOLS[kind]
    check(f"{name}: runs as {default} with no token by default",
          spec["serviceAccountName"] == default and spec["automountServiceAccountToken"] is False
          and spec["executor"] == {"serviceAccountName": EXECUTORS[kind]})
    for t in steps:
        account = t.get("serviceAccountName", default)
        pool = t.get("nodeSelector", {}).get("karpenter.sh/nodepool")
        keys = [c["name"] for c in containers(t) if any(m["name"].startswith("checkout-key") for m in c.get("volumeMounts", []))]
        check(f"{name}/{t['name']}: sets no automountServiceAccountToken, which Argo never writes as true",
              "automountServiceAccountToken" not in t)
        if (ns, account) in api_accounts:
            mounts = {c["name"]: [m for m in c.get("volumeMounts", []) if m["name"] in projecting(t) or m["mountPath"] == TOKEN_PATH]
                      for c in containers(t)}
            check(f"{name}/{t['name']}: the {account} token reaches each container but checkout, read-only at {TOKEN_PATH}, "
                  f"from the projected volume {TOKEN_VOLUME['name']} only",
                  projecting(t) == {TOKEN_VOLUME["name"]} and TOKEN_VOLUME in t["volumes"]
                  and all(found == ([] if c.startswith("checkout") or (kind == "status" and c in ("post", "main")) else [TOKEN_MOUNT])
                          for c, found in mounts.items()))
        else:
            check(f"{name}/{t['name']}: mounts no ServiceAccount token", not projects_token(t))
        if account in publishers:
            check(f"{name}/{t['name']}: the AWS identity runs no repository checkout and mounts no deploy key", not keys)
        elif (ns, account) not in api_accounts:
            check(f"{name}/{t['name']}: runs as {' or '.join(sorted(NO_ROLE[kind]))}", account in NO_ROLE[kind])
        if ns in release_namespaces:
            volumes = {v["name"]: v for v in spec.get("volumes", []) + t.get("volumes", [])}
            claims = {c["metadata"]["name"] for c in spec.get("volumeClaimTemplates", [])}
            mounted = [volumes.get(m["name"], {"claim": m["name"]} if m["name"] in claims else {"unknown": m["name"]})
                       for c in containers(t) for m in c.get("volumeMounts", [])]
            secret_env = [e for c in containers(t) for e in c.get("env", []) if "secretKeyRef" in e.get("valueFrom", {})] + [
                f for c in containers(t) for f in c.get("envFrom", []) if "secretRef" in f]
            check(f"{name}/{t['name']}: no container reads a Secret through env", not secret_env)
            own_node = (not t.get("affinity") and t.get("nodeSelector") == OWN_RELEASE_NODE
                        and t.get("tolerations") == RELEASE_TOLERATIONS)
            if (name, t["name"]) == PROPOSE:
                check(f"{name}/{t['name']}: holds the App key as ci-release-propose on a new ci-release node of its own, tolerating its "
                      "taint only: the kernel that parses the claims of the update node is not core-2c's",
                      account == "ci-release-propose" and own_node)
            elif pool or any(x.get("key") != "opspresso.com/tier" for x in t.get("tolerations", [])):
                check(f"{name}/{t['name']}: a step on NodePool ci-release runs as ci-release-build, with emptyDir and claim volumes only, "
                      "on a node of its own",
                      account == "ci-release-build" and own_node
                      and all("emptyDir" in v or "claim" in v for v in mounted + [volumes[x["name"]] for x in t.get("volumes", [])]))
            else:
                check(f"{name}/{t['name']}: runs only on NodePool core-2c by required node affinity, tolerating its taint only",
                      t.get("affinity") == TRUSTED_POOL and t.get("tolerations") == CORE_TOLERATIONS)
        check(f"{name}/{t['name']}: only checkout init containers mount a deploy key",
              all(k.startswith("checkout") for k in keys)
              and all(c["name"] in [i["name"] for i in t.get("initContainers", [])] for c in containers(t) if c["name"] in keys))
        privileged = [c["name"] for c in containers(t) if c.get("securityContext", {}).get("privileged")]
        tolerated = [x["key"] for x in t.get("tolerations", [])]
        check(f"{name}/{t['name']}: privileged only as the dind sidecar, on NodePool {DOCKER_POOL} of a Docker namespace",
              not privileged or (privileged == ["dind"] and [s["name"] for s in t.get("sidecars", [])] == ["dind"]
                                 and ns != RELEASE and pool == DOCKER_POOL and tolerated == [DOCKER_TAINT]))
        # A release-namespace step without a credential, and the pins' propose, may run on ci-release too (policy
        # agent-release-pods).
        check(f"{name}/{t['name']}: only a privileged step, a credential-free step of the release namespace or the pins' propose "
              "runs on a Docker NodePool",
              bool(privileged) or (ns in release_namespaces and (account == "ci-release-build" or (name, t["name"]) == PROPOSE))
              or all(pool != p and taint not in tolerated for p, taint in POOLS.values()))
        # The run label value is the Pod name, and a label value has 63 characters at most. Argo 4.1.6 names a Pod
        # <Workflow>-<template>-<FNV-32a of the node name, 10 digits at most> (workflow/util/pod_name.go).
        if RUN_LABEL in t.get("nodeSelector", {}):
            longest = longest_workflow_name(ns, name) + 1 + len(t["name"]) + 1 + 10
            check(f"{name}/{t['name']}: the Pod name, the run label value, has 63 characters at most ({longest})", longest <= 63)
    check(f"{name}: no Workflow-level volume projects a ServiceAccount token", not projects_token(spec))
    check(f"{name}: {kind} Pods carry the label of their role", spec["podMetadata"]["labels"] == {"ci.opspresso.com/role": kind})
    if any(projects_token(t) for t in spec["templates"]):
        check(f"{name}: a step with a ServiceAccount token has its Pod deleted when it ends, failed or not",
              spec.get("podGC") == {"strategy": "OnPodCompletion"})
    if spec.get("volumeClaimTemplates"):
        check(f"{name}: deletes its claims when the Workflow ends, failed or not",
              spec.get("volumeClaimGC") == {"strategy": "OnWorkflowCompletion"})
    metadata = spec["workflowMetadata"]
    users = sorted({t.get("serviceAccountName") for t in spec["templates"] if t.get("serviceAccountName")})
    if kind == "verify":
        check(f"{name}: kept 7 days after success and 14 days after failure",
              spec["ttlStrategy"] == {"secondsAfterSuccess": 604800, "secondsAfterFailure": 1209600})
        check(f"{name}: labels repo, sha and pipeline",
              "ci.opspresso.com/repo" in metadata["labels"]
              and metadata["labelsFrom"] == {"ci.opspresso.com/sha": {"expression": "workflow.parameters.sha"}})
        check(f"{name}: the publish identity serves one template only",
              sum(t.get("serviceAccountName") in publishers for t in spec["templates"]) <= 1 and set(users) <= {"ci-forge-publish", "ci-forge-kube"})
    elif kind == "status":
        check(f"{name}: kept 10 minutes after success and 3 days (the EventBus stream's maxAge) after failure",
              spec["ttlStrategy"] == {"secondsAfterSuccess": 600, "secondsAfterFailure": 259200})
        check(f"{name}: labels its pipeline only", metadata == {"labels": {"ci.opspresso.com/pipeline": "status"}})
        check(f"{name}: takes the namespace, name and commit of a verify Workflow",
              spec["arguments"] == {"parameters": [{"name": "namespace"}, {"name": "name"}, {"name": "sha"}]})
        check(f"{name}: one Workflow per commit at a time, in the order of the events",
              spec.get("synchronization") == {"mutexes": [{"name": "ci-status-{{workflow.parameters.sha}}"}]})
        check(f"{name}: one step, and no step output", [t["name"] for t in spec["templates"]] == ["post"]
              and "{{tasks." not in json.dumps(spec) and not any(t.get("outputs") for t in spec["templates"]))
        # Argo 4.1.6 copies the volume mounts of the main container into the wait container (workflowpod.go
        # addOutputArtifactsVolumes), not those of init containers: a credential goes to an init container only.
        post = spec["templates"][0]
        app_volumes = [v["name"] for v in post.get("volumes", []) if v.get("secret", {}).get("secretName") == "release-github-app"]
        mounting = lambda volume: [c["name"] for c in containers(post) for m in c.get("volumeMounts", []) if m["name"] == volume]
        check(f"{name}: the App key reaches the post init container only, the API token the read init container only, and the "
              "main container, whose mounts Argo copies into the wait container, mounts nothing",
              [c["name"] for c in containers(post)] == ["read", "post", "main"] and len(app_volumes) == 1
              and mounting(app_volumes[0]) == ["post"] and mounting(TOKEN_VOLUME["name"]) == ["read"]
              and not post["container"].get("volumeMounts") and not any(c.get("mirrorVolumeMounts") for c in containers(post)))
    elif kind == "pins":
        steps_by_name = {t["name"]: t for t in spec["templates"] if "container" in t}
        check(f"{name}: kept 7 days after success and 14 days after failure",
              spec["ttlStrategy"] == {"secondsAfterSuccess": 604800, "secondsAfterFailure": 1209600})
        check(f"{name}: labels repo and pipeline, from the template only",
              sorted(metadata["labels"]) == ["ci.opspresso.com/pipeline", "ci.opspresso.com/repo"] and not metadata.get("labelsFrom"))
        check(f"{name}: one run at a time", spec.get("synchronization") == {"mutexes": [{"name": name}]})
        check(f"{name}: fetch, then update, then propose", [t for t in spec["templates"] if "dag" in t][0]["dag"]["tasks"] == [
            {"name": "fetch", "template": "fetch"}, {"name": "update", "template": "update", "depends": "fetch"},
            {"name": "propose", "template": "propose", "depends": "update"}])
        check(f"{name}: fetch holds the deploy key, update runs the repository code without a credential, propose holds the App key",
              {n: t.get("serviceAccountName") for n, t in steps_by_name.items()}
              == {"fetch": "ci-release-fetch", "update": "ci-release-build", "propose": "ci-release-propose"})
        check(f"{name}: no step reads or declares a step output",
              "{{tasks." not in json.dumps(spec) and not any(t.get("outputs") for t in spec["templates"]))
        propose = steps_by_name.get("propose", {})
        app_volumes = [v["name"] for v in propose.get("volumes", []) if v.get("secret", {}).get("secretName") == "release-github-app"]
        claim_mounts = lambda t: sorted((m["name"], bool(m.get("readOnly"))) for c in containers(t) for m in c.get("volumeMounts", [])
                                        if m["name"] in ("source", "pins"))
        check(f"{name}: the App key reaches the propose init container only, and the main container, whose mounts Argo copies "
              "into the wait container, mounts nothing",
              [c["name"] for c in containers(propose)] == ["propose", "main"] and len(app_volumes) == 1
              and [t["name"] for t in spec["templates"] for v in t.get("volumes", [])
                   if v.get("secret", {}).get("secretName") == "release-github-app"] == ["propose"]
              and [m["name"] for c in containers(propose) for m in c.get("volumeMounts", [])].count(app_volumes[0]) == 1
              and [m["name"] for m in propose["initContainers"][0].get("volumeMounts", [])].count(app_volumes[0]) == 1
              and not propose["container"].get("volumeMounts") and not any(c.get("mirrorVolumeMounts") for c in containers(propose)))
        # podGC deletes the Pod when it ends: the last log lines of propose are the only failure message in the Workflow.
        check(f"{name}: a failed propose leaves its last log lines as the step message",
              [c.get("terminationMessagePolicy") for c in propose.get("initContainers", [])] == ["FallbackToLogsOnError"])
        check(f"{name}: update reads the source and writes the pins; propose only reads both",
              claim_mounts(steps_by_name.get("update", {})) == [("pins", False), ("source", True)]
              and claim_mounts(propose) == [("pins", True), ("source", True)])
    else:
        check(f"{name}: kept 30 days, the record of its tag",
              spec["ttlStrategy"] == {"secondsAfterSuccess": 2592000, "secondsAfterFailure": 2592000})
        check(f"{name}: labels repo and pipeline, from the template only",
              sorted(metadata["labels"]) == ["ci.opspresso.com/pipeline", "ci.opspresso.com/repo"] and not metadata.get("labelsFrom"))
        check(f"{name}: one release at a time", spec.get("synchronization") == {"mutexes": [{"name": name}]})
        check(f"{name}: the gate runs as ci-release-gate and the build as ci-release-build",
              {t["name"]: t.get("serviceAccountName") for t in spec["templates"] if t.get("serviceAccountName")}
              == {"gate": "ci-release-gate", "build": "ci-release-build"})
        # The build Pod can reach the executor token, which may write any task result here: no step reads a step output,
        # and no template declares one.
        check(f"{name}: no step reads or declares a step output",
              "{{tasks." not in json.dumps(spec)
              and not any(t.get("outputs") for t in spec["templates"]))
    scripts = [s for t in steps for c in containers(t) for s in c.get("command", []) + c.get("args", [])]
    check(f"{name}: parameters reach the steps as env only, never in a script", not any("{{" in s for s in scripts))
    check(f"{name}: every container declares requests and a memory limit",
          all(c["resources"]["requests"].get("cpu") and c["resources"]["requests"].get("memory")
              and c["resources"]["limits"].get("memory") for t in steps for c in containers(t)))

# The release namespace: a SecretStore for each secret, which only it names, and Roles that read the verify evidence only.
# Each store assumes the role of its one secret (terraform-env-opsp): agent-release the checkout key, agent-release-github-app
# the App key. STORE_ROLES is the table of policy agent-release-secret-stores, store by store.
STORE_ROLES = {"agent-release": "agent-release-secrets", "agent-release-github-app": "agent-release-github-app"}
STORE_SECRETS = {"release-checkout-agent-forge": "agent-release", "release-github-app": "agent-release-github-app"}
stores = objects("SecretStore")
check("a SecretStore exists only in the release namespace, one for each secret",
      all(namespace(s) in release_namespaces and s["metadata"]["name"] in STORE_ROLES for s in stores)
      and len({s["metadata"]["name"] for s in stores}) == len(stores) and bool(stores) == bool(release_namespaces))
for store in stores:
    aws = store["spec"]["provider"]["aws"]
    role = STORE_ROLES.get(store["metadata"]["name"], "?")
    check(f"{namespace(store)}/{store['metadata']['name']}: assumes role {role} alone with the controller's identity",
          sorted(store["spec"]["provider"]) == ["aws"] and aws.get("service") == "SecretsManager"
          and str(aws.get("role", "")).endswith(f":role/{role}") and "auth" not in aws and "additionalRoles" not in aws)
for es in objects("ExternalSecret"):
    ref = es["spec"]["secretStoreRef"]
    keys = [d["remoteRef"]["key"] for d in es["spec"].get("data", [])]
    label = f"{namespace(es)}/{es['metadata']['name']}"
    if namespace(es) in release_namespaces:
        check(f"{label}: reads one /agent-release/ secret through the SecretStore of that secret",
              ref == {"kind": "SecretStore", "name": STORE_SECRETS.get(es["metadata"]["name"])} and len(keys) == 1
              and keys[0].startswith("/agent-release/"))
    else:
        check(f"{label}: reads through ClusterSecretStore secrets-manager, never /agent-release/",
              ref == {"kind": "ClusterSecretStore", "name": "secrets-manager"} and not any(k.startswith("/agent-release/") for k in keys))
for ns in sorted(release_namespaces):
    status_accounts = ["ci-status", "ci-release-fetch", "ci-release-propose"] if (ns, STATUS) in templates else []
    check(f"{ns}: holds only the release accounts", sorted(a["metadata"]["name"] for a in objects("ServiceAccount", ns))
          == sorted(["ci-release", "ci-release-build", "ci-release-gate"] + status_accounts))
    # The Secrets here reach a Pod only through the volumes that policy agent-release-pods admits, never through the API.
    check(f"{ns}: no Role reads Secrets, and no RoleBinding grants a ClusterRole",
          not any(set(x["resources"]) & {"secrets", "*"} for r in objects("Role", ns) for x in r["rules"])
          and all(b["roleRef"]["kind"] == "Role" for b in objects("RoleBinding", ns)))
check("no RoleBinding names ci-release-build", not any(
    s["name"] == "ci-release-build" for b in objects("RoleBinding") for s in b["subjects"]))
# The admission policy that keeps credentials off the build node.
pods_policy = [p for p in objects("ValidatingAdmissionPolicy") if p["metadata"]["name"] == POLICY]
check("an admission policy covers the Pods of the release namespace", len(pods_policy) == len(release_namespaces) <= 1 and all(
    p["spec"]["matchConstraints"]["namespaceSelector"] == {"matchLabels": {"kubernetes.io/metadata.name": ns}}
    for p, ns in zip(pods_policy, sorted(release_namespaces))))
if pods_policy:
    policy = pods_policy[0]
    bindings = [b for b in objects("ValidatingAdmissionPolicyBinding") if b["spec"]["policyName"] == POLICY]
    check(f"{POLICY}: denies, and fails closed",
          policy["spec"]["failurePolicy"] == "Fail" and [b["spec"]["validationActions"] for b in bindings] == [["Deny"]]
          and not any(b["spec"].get("matchResources") for b in bindings))
    check(f"{POLICY}: covers every create and update of a Pod and its ephemeral containers",
          [(r["apiGroups"], r["resources"], r["operations"]) for r in policy["spec"]["matchConstraints"]["resourceRules"]]
          == [([""], ["pods", "pods/ephemeralcontainers"], ["CREATE", "UPDATE"])])

    def flat(x):
        return " ".join(x.split())

    variables = {v["name"]: flat(v["expression"]) for v in policy["spec"]["variables"]}
    check(f"{POLICY}: a Pod that tolerates a CI taint (ci-release, ci-docker, ci-sandboxes) or every taint, or selects ci-release, "
          "may run on a CI node",
          variables.get("mayRunOnCiNodes") == flat("""
            (has(object.spec.tolerations) && object.spec.tolerations.exists(t, has(t.key)
            ? t.key in ['opspresso.com/ci-release', 'opspresso.com/ci-docker', 'agent-forge/workspace']
            : (has(t.operator) && t.operator == 'Exists')))
            || (has(object.spec.nodeSelector) && 'karpenter.sh/nodepool' in object.spec.nodeSelector
            && object.spec.nodeSelector['karpenter.sh/nodepool'] == 'ci-release')"""))
    check(f"{POLICY}: every required node affinity term allows NodePool core-2c only (In, an allowlist)",
          variables.get("trustedPools") == "['core-2c']"
          and variables.get("onTrustedPool", "").endswith(flat("""nodeSelectorTerms.all(term,
            has(term.matchExpressions) && term.matchExpressions.exists(e, e.key == 'karpenter.sh/nodepool' && e.operator == 'In'
            && has(e.values) && size(e.values) > 0 && e.values.all(p, p in variables.trustedPools)))""")))
    check(f"{POLICY}: every other Pod tolerates only the core-2c taint and the NoExecute defaults",
          variables.get("coreTolerationsOnly") == flat("""!has(object.spec.tolerations) || object.spec.tolerations.all(t, has(t.key)
            && ((t.key == 'opspresso.com/tier' && has(t.value) && t.value == 'core' && (!has(t.operator) || t.operator == 'Equal'))
            || (t.key in ['node.kubernetes.io/not-ready', 'node.kubernetes.io/unreachable'] && has(t.effect) && t.effect == 'NoExecute')))"""))
    check(f"{POLICY}: a credential-free Pod runs as ci-release-build with emptyDir, claim and image volumes and the executor token, "
          "and no image pull Secret",
          variables.get("executorToken") == "'ci-release.service-account-token'" and variables.get("credentialFree") == flat("""
            has(object.spec.serviceAccountName) && object.spec.serviceAccountName == 'ci-release-build'
            && has(object.spec.automountServiceAccountToken) && !object.spec.automountServiceAccountToken
            && (!has(object.spec.volumes) || object.spec.volumes.all(v, has(v.emptyDir) || has(v.persistentVolumeClaim)
            || has(v.image) || (v.name == 'exec-sa-token' && has(v.secret) && v.secret.secretName == variables.executorToken)))
            && (!has(object.spec.imagePullSecrets) || size(object.spec.imagePullSecrets) == 0)"""))
    check(f"{POLICY}: a credential-free Pod selects a node of its own, the run label equal to its Pod name",
          variables.get("ownNode") == flat(f"""
            has(object.spec.nodeSelector) && '{RUN_LABEL}' in object.spec.nodeSelector
            && object.spec.nodeSelector['{RUN_LABEL}'] == object.metadata.name"""))
    check(f"{POLICY}: the one credential Pod on a CI node is ci-release-propose, on a new ci-release node of its own, without a token "
          "or an image pull Secret, tolerating only the ci-release taint and the NoExecute defaults",
          variables.get("proposeOnOwnNode") == flat("""
            has(object.spec.serviceAccountName) && object.spec.serviceAccountName == 'ci-release-propose'
            && variables.onRelease && variables.ownNode
            && has(object.spec.automountServiceAccountToken) && object.spec.automountServiceAccountToken == false
            && (!has(object.spec.imagePullSecrets) || object.spec.imagePullSecrets.size() == 0)
            && (!has(object.spec.tolerations) || object.spec.tolerations.all(t, has(t.key)
            && ((t.key == 'opspresso.com/ci-release' && has(t.value) && t.value == 'true' && (!has(t.operator) || t.operator == 'Equal'))
            || (t.key in ['node.kubernetes.io/not-ready', 'node.kubernetes.io/unreachable'] && has(t.effect) && t.effect == 'NoExecute'))))""")
          and [v["name"] for v in policy["spec"]["variables"]].index("proposeOnOwnNode")
          > max([v["name"] for v in policy["spec"]["variables"]].index(x) for x in ("onRelease", "ownNode")))
    check(f"{POLICY}: a Pod on ci-release selects it, and host access is privileged containers or the host network, PID or IPC",
          variables.get("onRelease") == flat("""
            has(object.spec.nodeSelector) && 'karpenter.sh/nodepool' in object.spec.nodeSelector
            && object.spec.nodeSelector['karpenter.sh/nodepool'] == 'ci-release'""")
          and variables.get("hostAccess") == flat("""
            (has(object.spec.hostNetwork) && object.spec.hostNetwork) || (has(object.spec.hostPID) && object.spec.hostPID)
            || (has(object.spec.hostIPC) && object.spec.hostIPC)
            || object.spec.containers.exists(c, has(c.securityContext) && has(c.securityContext.privileged) && c.securityContext.privileged)
            || (has(object.spec.initContainers) && object.spec.initContainers.exists(c, has(c.securityContext)
            && has(c.securityContext.privileged) && c.securityContext.privileged))"""))
    # The accounts that need each Secret: the gate and the pins' fetch the checkout key, ci-status and the pins'
    # propose the App key. Only the accounts of this render count.
    READERS = {"release-checkout-agent-forge": ["ci-release-gate", "ci-release-fetch"],
               "release-github-app": ["ci-status", "ci-release-propose"]}
    secrets = sorted(es["spec"]["target"]["name"] for es in objects("ExternalSecret") if namespace(es) in release_namespaces)
    present = {a["metadata"]["name"] for ns in release_namespaces for a in objects("ServiceAccount", ns)}
    check(f"{POLICY}: each Secret of the namespace goes to the ServiceAccounts that need it, and none to the build",
          set(secrets) <= set(READERS) and variables.get("secretReaders") == "{" + ", ".join(
              f"'{x}': [" + ", ".join(f"'{a}'" for a in READERS[x] if a in present) + "]" for x in secrets) + "}")
    mounted_by = {(namespace(t), t["metadata"]["name"]) for t in objects("WorkflowTemplate") for x in t["spec"]["templates"]
                  for v in x.get("volumes", []) if v.get("secret", {}).get("secretName") == "release-github-app"}
    check(f"{POLICY}: only Workflows ci-status and agent-forge-sandbox-pins mount the App key",
          mounted_by <= {(ns, n) for ns in release_namespaces for n in (STATUS, "agent-forge-sandbox-pins")})
    validations = [flat(v["expression"]) for v in policy["spec"]["validations"]]
    check(f"{POLICY}: refuses a credential on ci-release but propose's on its own node, any other credential Pod without the affinity "
          "or with another toleration, propose anywhere else, repository code on a used node, host access for every credential Pod, "
          "a Secret for another account, Secrets in projected volumes and env, placement by name and ephemeral containers",
          len(validations) == 13
          and validations[:8] == ["!variables.mayRunOnCiNodes || variables.credentialFree || variables.proposeOnOwnNode",
                                  "variables.credentialFree || variables.onTrustedPool || variables.proposeOnOwnNode",
                                  "variables.credentialFree || variables.coreTolerationsOnly || variables.proposeOnOwnNode",
                                  "!has(object.spec.serviceAccountName) || object.spec.serviceAccountName != 'ci-release-propose' "
                                  "|| variables.proposeOnOwnNode",
                                  "!variables.credentialFree || variables.onRelease",
                                  "!variables.credentialFree || variables.ownNode", "!variables.hostAccess || variables.credentialFree",
                                  "!has(object.spec.volumes) || object.spec.volumes.all(v, !has(v.hostPath))"]
          and validations[11:] == ["request.operation != 'CREATE' || !has(object.spec.nodeName)",
                                  "!has(request.subResource) || request.subResource != 'ephemeralcontainers'"]
          and "variables.secretReaders[v.secret.secretName]" in validations[8] and "!has(x.secret)" in validations[9]
          and "secretKeyRef" in validations[10] and "secretRef" in validations[10])


def one_policy(name):
    found = [p for p in objects("ValidatingAdmissionPolicy") if p["metadata"]["name"] == name]
    bindings = [b for b in objects("ValidatingAdmissionPolicyBinding") if b["spec"]["policyName"] == name]
    return (found[0] if found else None), bindings


# A release Workflow runs its template with arguments only: no entrypoint skips the gate.
workflows_policy, bindings = one_policy(WORKFLOWS_POLICY)
check(f"{WORKFLOWS_POLICY}: exists with the release, denies and fails closed",
      (workflows_policy is not None) == bool(release_namespaces) and (workflows_policy is None or (
          workflows_policy["spec"]["failurePolicy"] == "Fail" and [b["spec"]["validationActions"] for b in bindings] == [["Deny"]]
          and not any(b["spec"].get("matchResources") for b in bindings))))
if workflows_policy:
    spec = workflows_policy["spec"]
    flat = lambda x: " ".join(x.split())
    check(f"{WORKFLOWS_POLICY}: covers every create and update of a Workflow in the release namespace",
          spec["matchConstraints"] == {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": sorted(release_namespaces)[0]}},
                                       "resourceRules": [{"apiGroups": ["argoproj.io"], "apiVersions": ["*"], "resources": ["workflows"],
                                                          "operations": ["CREATE", "UPDATE"]}]}
          and not spec.get("matchConditions"))
    variables = {v["name"]: flat(v["expression"]) for v in spec["variables"]}
    validations = [flat(v["expression"]) for v in spec["validations"]]
    # Each Sensor account starts only its own template: ci-status-sensor never a release, ci-sensor never a commit status.
    status_on = any(s["metadata"]["name"] == STATUS for s in objects("Sensor"))
    sensor_templates = (f"{{'system:serviceaccount:{RELEASE}:ci-sensor': 'agent-forge-release'"
                        + (f", 'system:serviceaccount:{RELEASE}:ci-status-sensor': 'ci-status'" if status_on else "") + "}")
    check(f"{WORKFLOWS_POLICY}: a Workflow sets workflowTemplateRef by name and parameter arguments without a double brace; "
          "a Sensor account starts only its own template; "
          "an update keeps both and may only stop or suspend, and a finished Workflow stays finished",
          variables == {"spec": "has(object.spec) ? object.spec : {}", "fields": "request.operation == 'CREATE' ? "
                        "['workflowTemplateRef', 'arguments'] : ['workflowTemplateRef', 'arguments', 'shutdown', 'suspend']",
                        "sensorTemplates": sensor_templates}
          and validations == ["variables.spec.all(k, k in variables.fields)",
                              "has(variables.spec.workflowTemplateRef) && variables.spec.workflowTemplateRef.all(k, k == 'name')",
                              flat("""request.operation != 'CREATE' || !(request.userInfo.username in variables.sensorTemplates)
                                || (has(variables.spec.workflowTemplateRef) && has(variables.spec.workflowTemplateRef.name)
                                && variables.spec.workflowTemplateRef.name == variables.sensorTemplates[request.userInfo.username])"""),
                              "!has(variables.spec.arguments) || variables.spec.arguments.all(k, k == 'parameters')",
                              flat("""!has(variables.spec.arguments) || !has(variables.spec.arguments.parameters)
                                || variables.spec.arguments.parameters.all(p, p.all(k, k in ['name', 'value', 'default'])
                                && (!has(p.value) || (!p.value.contains('{{') && !p.value.contains('}}')))
                                && (!has(p.default) || (!p.default.contains('{{') && !p.default.contains('}}'))))"""),
                              flat("""request.operation == 'CREATE' || (variables.spec.workflowTemplateRef == oldObject.spec.workflowTemplateRef
                                && (has(variables.spec.arguments) && has(variables.spec.arguments.parameters) ? variables.spec.arguments.parameters : [])
                                == (has(oldObject.spec.arguments) && has(oldObject.spec.arguments.parameters) ? oldObject.spec.arguments.parameters : []))"""),
                              flat("""request.operation == 'CREATE' || !has(oldObject.status) || !has(oldObject.status.phase)
                                || !(oldObject.status.phase in ['Succeeded', 'Failed', 'Error'])
                                || (has(object.status) && has(object.status.phase) && object.status.phase == oldObject.status.phase)""")])
# Role agent-release-secrets only in a SecretStore of the release namespace.
stores_policy, bindings = one_policy(STORES_POLICY)
check(f"{STORES_POLICY}: exists whatever the release mode, denies and fails closed",
      stores_policy is not None and stores_policy["spec"]["failurePolicy"] == "Fail"
      and [b["spec"]["validationActions"] for b in bindings] == [["Deny"]] and not any(b["spec"].get("matchResources") for b in bindings))
if stores_policy:
    spec = stores_policy["spec"]
    flat = lambda x: " ".join(x.split())
    check(f"{STORES_POLICY}: covers every store and generator in every namespace",
          spec["matchConstraints"] == {"resourceRules": [
              {"apiGroups": ["external-secrets.io"], "apiVersions": ["*"], "resources": ["secretstores", "clustersecretstores"],
               "operations": ["CREATE", "UPDATE"]},
              {"apiGroups": ["generators.external-secrets.io"], "apiVersions": ["*"], "resources": ["*"], "operations": ["CREATE", "UPDATE"]}]}
          and not spec.get("matchConditions"))
    variables = {v["name"]: flat(v["expression"]) for v in spec["variables"]}
    check(f"{STORES_POLICY}: reads a store or generator without a spec, and finds the role in every AWS role field of "
          "External Secrets 2.15 (store role and additional roles, generator role, ClusterGenerator role): any role string "
          "that contains the name",
          variables.get("spec") == "has(object.spec) ? object.spec : {}"
          and variables.get("aws") == flat("""has(variables.spec.provider) && has(variables.spec.provider.aws)
            ? variables.spec.provider.aws : {}""")
          and variables.get("generator") == "has(variables.spec.generator) ? variables.spec.generator : {}"
          and variables.get("roles") == flat("""(has(variables.aws.role) ? [variables.aws.role] : [])
            + (has(variables.aws.additionalRoles) ? variables.aws.additionalRoles : [])
            + (has(variables.spec.role) && type(variables.spec.role) == string ? [variables.spec.role] : [])
            + (has(variables.generator.ecrAuthorizationTokenSpec) && has(variables.generator.ecrAuthorizationTokenSpec.role)
            ? [variables.generator.ecrAuthorizationTokenSpec.role] : [])
            + (has(variables.generator.stsSessionTokenSpec) && has(variables.generator.stsSessionTokenSpec.role)
            ? [variables.generator.stsSessionTokenSpec.role] : [])""")
          and variables.get("storeOf") == "{" + ", ".join(f"'{r}': 'agent-release/{s}'" for s, r in STORE_ROLES.items()) + "}"
          and variables.get("named") == "variables.storeOf.filter(n, variables.roles.exists(r, r.lowerAscii().contains(n)))")
    check(f"{STORES_POLICY}: admits each role of the table only as the one role of its own SecretStore",
          [flat(v["expression"]) for v in spec["validations"]] == [flat("""size(variables.named) == 0
            || (request.kind.group == 'external-secrets.io' && request.kind.kind == 'SecretStore'
            && size(variables.named) == 1 && size(variables.roles) == 1
            && request.namespace + '/' + object.metadata.name == variables.storeOf[variables.named[0]])""")])
check("no ServiceAccount or template of the release namespace has an image pull Secret", not any(
    a.get("imagePullSecrets") for a in objects("ServiceAccount") if namespace(a) in release_namespaces) and not any(
    "imagePullSecrets" in json.dumps(t) for (ns, _), t in templates.items() if ns in release_namespaces))
gate_roles = [r for r in objects("Role") if r["metadata"]["name"] == "ci-release-gate"]
check("the release gate only reads the Workflows of the verify namespaces",
      sorted(namespace(r) for r in gate_roles) == sorted(verify_namespaces - {RELEASE}) if release_namespaces else not gate_roles)
check("the release gate's Role reads Workflows only", all(
    [(x["apiGroups"], x["resources"], x["verbs"]) for x in r["rules"]] == [(["argoproj.io"], ["workflows"], ["get", "list", "watch"])]
    for r in gate_roles))

# Commit status argo/verify: EventSource ci-workflows and Sensor ci-status in agent-ci start Workflow ci-status in the
# release namespace. No account here reads Secrets, creates Pods or tokens, or execs: their tokens stay in their Pods.
check(f"{RELEASE}: Roles grant Argo resources only, so no Pod here reaches another Pod's token",
      all(x["apiGroups"] == ["argoproj.io"] for r in objects("Role", RELEASE) for x in r["rules"]))
# Repository code runs as the step accounts (ci-verify, the Docker build and publish accounts, ci-release-build) and as
# the sandboxes of agent-ci-forge. The merge gate, the release gate and Sensor ci-status trust a verify Workflow, so no
# account but the webhook Sensor's may create, update or patch one, and that account only creates.
WRITE_VERBS = {"create", "update", "patch", "*"}
role_rules = {(r["kind"], namespace(r) if r["kind"] == "Role" else None, r["metadata"]["name"]): r.get("rules", [])
              for r in objects("Role") + objects("ClusterRole")}
workflow_writers = {}
for b in objects("RoleBinding") + objects("ClusterRoleBinding"):
    scope = namespace(b) if b["kind"] == "RoleBinding" else None
    if scope is not None and scope not in verify_namespaces:
        continue
    ref = b["roleRef"]
    rules = role_rules.get((ref["kind"], scope if ref["kind"] == "Role" else None, ref["name"]))
    # A ClusterRole that the chart does not define (edit, admin, an aggregate) may grant Workflows: count it as a write.
    verbs = {"*"} if rules is None else {v for r in rules if set(r.get("apiGroups", [])) & {"argoproj.io", "*"}
                                         and set(r.get("resources", [])) & {"workflows", "*"} for v in r.get("verbs", [])}
    for subject in b["subjects"]:
        if verbs & WRITE_VERBS:
            key = (subject["kind"], subject.get("namespace", namespace(b)), subject["name"])
            workflow_writers.setdefault(key, set()).update(verbs & WRITE_VERBS)
check("no account that runs repository code, and none but the webhook Sensor's ci-sensor, may create, update or patch "
      "a Workflow in a verify namespace; ci-sensor only creates",
      workflow_writers == {("ServiceAccount", RELEASE, "ci-sensor"): {"create"}})
status_sensors = [x for x in objects("Sensor") if x["metadata"]["name"] == STATUS]
check("commit status runs with the release, from its own Sensor",
      len(status_sensors) == len([t for t in templates if t[1] == STATUS]) <= len(release_namespaces))


def quote_meta(text):
    """Go regexp.QuoteMeta, which Helm's regexQuoteMeta calls."""
    return re.sub(r"([\\.+*?()|\[\]{}^$])", r"\\\1", text)


def roles(name):
    found = {namespace(r): [(x["apiGroups"], x["resources"], x["verbs"]) for x in r["rules"]]
             for r in objects("Role") if r["metadata"]["name"] == name}
    bound = {namespace(b): [(x.get("namespace", namespace(b)), x["name"]) for x in b["subjects"]]
             for b in objects("RoleBinding") if b["roleRef"] == {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": name}}
    return found, bound


if status_sensors:
    sensor = status_sensors[0]
    status_ns = sorted(release_namespaces)[0]
    watched = sorted(verify_namespaces)
    for account, where, verbs, home in [("ci-watch", watched, ["get", "list", "watch"], RELEASE),
                                        ("ci-status", watched, ["get", "list"], status_ns),
                                        ("ci-status-sensor", [status_ns], ["create"], RELEASE)]:
        found, bound = roles(account)
        check(f"{account}: {', '.join(verbs)} on Workflows in {', '.join(where)} only",
              sorted(found) == where and all(r == [(["argoproj.io"], ["workflows"], verbs)] for r in found.values())
              and sorted(bound) == where and all(b == [(home, account)] for b in bound.values())
              and not any(x["name"] == account for b in objects("RoleBinding") for x in b["subjects"]
                          if b["roleRef"]["name"] != account))
    source = one("EventSource", "ci-workflows")
    VERIFY_LABEL = {"key": "ci.opspresso.com/pipeline", "operation": "==", "value": "verify"}
    COMPLETED_LABEL = {"key": "workflows.argoproj.io/completed", "operation": "==", "value": "true"}
    check("ci-workflows: as ci-watch, off the CI NodePools and on core-2c when it has room, sends one ADD when a verify "
          "Workflow starts and one when it completes, and at its start one for each kept completed Workflow, none for a "
          "started one",
          sorted(source["spec"]) == ["eventBusName", "resource", "template"]
          and source["spec"]["template"]["serviceAccountName"] == "ci-watch"
          and source["spec"]["template"].get("affinity") == {"nodeAffinity": {
              **OFF_CI_NODES["nodeAffinity"], "preferredDuringSchedulingIgnoredDuringExecution": [{"weight": 100, "preference":
                  TRUSTED_POOL["nodeAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]["nodeSelectorTerms"][0]}]}}
          and source["spec"]["template"].get("tolerations") == CORE_TOLERATIONS
          and source["spec"]["resource"] == {f"{ns}-{event}": {
              "namespace": ns, "group": "argoproj.io", "version": "v1alpha1", "resource": "workflows", "eventTypes": ["ADD"],
              "filter": {"afterStart": event == "started", "labels": [VERIFY_LABEL] + ([COMPLETED_LABEL] if event == "completed" else [])}}
              for ns in watched for event in ("started", "completed")})
    bus = one("EventBus", "default")
    check("EventBus default: one JetStream replica per node, so losing a node keeps the quorum",
          bus["spec"]["jetstream"]["replicas"] == 3
          and bus["spec"]["jetstream"].get("affinity") == {"podAntiAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": [
              {"topologyKey": "kubernetes.io/hostname", "labelSelector": {"matchLabels": {"ci.opspresso.com/role": "eventbus"}}}]}})
    check(f"{STATUS}: the Sensor runs as ci-status-sensor, off the CI NodePools",
          sensor["spec"]["template"]["serviceAccountName"] == "ci-status-sensor"
          and sensor["spec"]["template"].get("affinity") == OFF_CI_NODES)
    dependencies = {d["name"]: d for d in sensor["spec"]["dependencies"]}
    expected = {}
    for i, ns in enumerate(watched):
        for event in ("started", "completed"):
            expected[f"{event}{i}"] = (ns, event)
    check(f"{STATUS}: a started and a completed dependency for each verify namespace", sorted(dependencies) == sorted(expected))
    SHA_PATH = 'body.spec.arguments.parameters.#(name=="sha").value'
    REPO_PATH = 'body.spec.arguments.parameters.#(name=="repo").value'
    # The repositories that ci-status posts for (owner/name=namespace): each has its verify WorkflowTemplate there.
    listed = [x.split("=") for x in one("ConfigMap", "ci-status-settings", status_ns)["data"]["repositories"].split(" ")]
    check(f"{STATUS}: each listed repository has its verify WorkflowTemplate in its namespace, and each verify template is listed",
          sorted((ns, repo.split("/")[1] + "-verify") for repo, ns in listed)
          == sorted(t for t in templates if pipeline(templates[t]) == "verify"))
    for dep_name, (ns, event) in expected.items():
        d = dependencies.get(dep_name, {})
        repos = [repo for repo, n in listed if n == ns]
        check(f"{STATUS}/{dep_name}: the {event} ADD of a verify Workflow in {ns}, of exactly a repository of that namespace, "
              "with a full commit SHA, and filters that cannot match a brace",
              d.get("eventSourceName") == "ci-workflows" and d.get("eventName") == f"{ns}-{event}"
              and d.get("filters", {}).get("data") == [
                  {"path": "type", "type": "string", "value": ["^ADD$"]},
                  {"path": "body.metadata.namespace", "type": "string", "value": [f"^{ns}$"]},
                  {"path": "body.metadata.name", "type": "string", "value": ["^[a-z0-9][a-z0-9-]{0,252}$"]},
                  {"path": REPO_PATH, "type": "string", "value": [f"^{quote_meta(r)}$" for r in repos]},
                  {"path": "body.spec.workflowTemplateRef.name", "type": "string",
                   "value": [f"^{quote_meta(r.split('/')[1])}-verify$" for r in repos]},
                  {"path": SHA_PATH, "type": "string", "value": ["^[0-9a-f]{40}$"]}]
              and all(brace_free(v) for f in d["filters"]["data"] for v in f["value"])
              and "exprs" not in d["filters"] and sorted(d["filters"]) == ["data"])
    triggers = sensor["spec"]["triggers"]
    check(f"{STATUS}: each trigger fires on its own dependency",
          sorted(t["template"]["conditions"] for t in triggers) == sorted(expected))
    for trigger in triggers:
        k8s = trigger["template"]["k8s"]
        workflow = k8s["source"]["resource"]
        own = trigger["template"]["conditions"]
        check(f"{STATUS}/{trigger['template']['name']}: creates Workflow ci-status in {status_ns} with the Workflow's namespace, name and commit only",
              k8s["operation"] == "create" and workflow["kind"] == "Workflow" and workflow["metadata"].get("namespace") == status_ns
              and sorted(workflow["spec"]) == ["arguments", "workflowTemplateRef"]
              and workflow["spec"]["workflowTemplateRef"] == {"name": STATUS}
              and [x["name"] for x in workflow["spec"]["arguments"]["parameters"]] == ["namespace", "name", "sha"]
              and k8s["parameters"] == [
                  {"src": {"dependencyName": own, "dataKey": key}, "dest": f"spec.arguments.parameters.{i}.value"}
                  for i, key in enumerate(["body.metadata.namespace", "body.metadata.name", SHA_PATH])])

# The schedule of the sandbox pins: a CronWorkflow that only references its WorkflowTemplate, once a day, one at a time.
crons = objects("CronWorkflow")
check("the only CronWorkflow starts the sandbox pins daily, one run at a time, from the template only", all(
    namespace(c) in release_namespaces and (namespace(c), "agent-forge-sandbox-pins") in templates and c["spec"] == {
        "schedules": ["17 0 * * *"], "timezone": "UTC", "concurrencyPolicy": "Forbid", "startingDeadlineSeconds": 3600,
        "successfulJobsHistoryLimit": 3, "failedJobsHistoryLimit": 3,
        "workflowSpec": {"workflowTemplateRef": {"name": "agent-forge-sandbox-pins"}}} for c in crons)
    and len(crons) == len([t for t in templates if t[1] == "agent-forge-sandbox-pins"]))

sys.exit(1 if failures else 0)
