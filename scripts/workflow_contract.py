"""Prints the Workflow contract of charts/delivery/files for scripts/test.sh and asserts the step isolation.

Lines: "<template> tasks|parameters|outputs <names>" and "all deploy-key <template>:<step>:<ServiceAccount> ...".
"""
import json
from pathlib import Path
import re

import yaml

ENTRYPOINTS = {"app-build-v2": "release", "app-deploy": "deployment", "app-remove": "removal",
               "app-deploy-eb": "deployment", "app-remove-eb": "removal", "app-deploy-vmss": "deployment",
               "app-remove-vmss": "removal", "resource-sync": "sync", "env-cleanup": "sweep"}
VMSS = ("app-deploy-vmss", "app-remove-vmss")
AZURE_TOKEN = {"audience": "api://AzureADTokenExchange", "expirationSeconds": 3600, "path": "azure-identity-token"}


def unassigned_variables(script):
    """Lower-case shell variables a step script reads without assigning them; `sh -u` stops the step on the first one."""
    script = re.sub(r"^\s*#.*$", "", script, flags=re.M)  # comments
    script = re.sub(r"<<'(\w+)'\n.*?\n\s*\1\n", "\n", script, flags=re.S)  # quoted heredocs (python, JSON)
    script = re.sub(r"'[^']*'", "''", script)  # single-quoted text (jq and awk programs)
    used = set(re.findall(r"\$\{?([a-z_][a-z0-9_]*)", script))
    assigned = set(re.findall(r"(?:^|[\s;(&|])(?:local\s+|export\s+)?([a-z_][a-z0-9_]*)=", script, re.M))
    assigned |= set(re.findall(r"\bfor\s+([a-z_][a-z0-9_]*)\s+in\b", script))
    assigned |= {name for names in re.findall(r"\bread\s+(?:-\w+\s+)*([a-z_ ][a-z0-9_ ]*)", script) for name in names.split()}
    return sorted(used - assigned)


def load(name):
    with open(f"charts/delivery/files/{name}.yaml") as file:
        return yaml.safe_load(file)


key_holders = []
target_steps = []
for name, entry in ENTRYPOINTS.items():
    template = load(name)
    spec = template["spec"]
    assert template["metadata"]["name"] == name
    assert spec["entrypoint"] == entry, name
    # Agent Runway reads results and logs: Workflows stay 1 day. The build and deploy steps keep every Pod as long,
    # so deployment_logs can return a successful step's output too; resource-sync output is not read.
    # secondsAfterCompletion covers phase Error, which Argo's TTL counts as neither success nor failure: without it
    # an Error Workflow is never removed.
    assert spec["ttlStrategy"] == {"secondsAfterSuccess": 86400, "secondsAfterFailure": 86400, "secondsAfterCompletion": 86400}, name
    if name in ("app-build-v2", "app-deploy", "app-remove", "app-deploy-eb", "app-remove-eb", *VMSS):
        # Explicit, because the controller's workflowDefaults (OnPodSuccess) apply when podGC is absent.
        assert spec["podGC"] == {"strategy": "OnWorkflowCompletion", "deleteDelayDuration": "24h"}, name
    else:
        assert spec["podGC"]["strategy"] == "OnWorkflowSuccess", name
    steps = {t["name"]: t for t in spec["templates"]}
    for step in spec["templates"]:
        if step.get("serviceAccountName") == "delivery-target":
            # Target steps run for minutes on nodes that can go away: Karpenter must not consolidate them, and they
            # retry a lost Pod.
            assert step.get("metadata", {}).get("annotations", {}).get("karpenter.sh/do-not-disrupt") == "true", f"{name}:{step['name']}"
            assert 'lastRetry.status == "Error"' in step.get("retryStrategy", {}).get("expression", ""), f"{name}:{step['name']}"
        if name in ("app-deploy", "app-remove") and "container" in step:
            # verify waits up to 10 minutes for a rollout: a Pod that Karpenter deletes to consolidate fails the Deployment.
            assert step.get("metadata", {}).get("annotations", {}).get("karpenter.sh/do-not-disrupt") == "true", f"{name}:{step['name']}"
        if name in VMSS and "container" in step:
            # Entra exchanges only a token of this audience (the federated credential of delivery-target), read from the
            # file that target.sh azure_login reads. The Workflow passes no Azure credential otherwise.
            tokens = [source["serviceAccountToken"] for volume in step.get("volumes", []) for source in volume.get("projected", {}).get("sources", [])
                      if "serviceAccountToken" in source]
            assert tokens == [AZURE_TOKEN], f"{name}:{step['name']} projected token {tokens}"
            env = {item["name"]: item for item in step["container"]["env"]}
            assert env["AZURE_FEDERATED_TOKEN_FILE"]["value"] == "/var/run/secrets/azure/tokens/azure-identity-token", f"{name}:{step['name']}"
            assert {"name": "azure-identity-token", "mountPath": "/var/run/secrets/azure/tokens", "readOnly": True} in step["container"]["volumeMounts"]
            assert spec["securityContext"]["fsGroup"] == step["container"]["securityContext"]["runAsGroup"], f"{name} cannot read its token"
            # No secret value reaches a vmss step: only deploy reads a Kubernetes Secret, the Nexus reader password.
            secrets = [item["valueFrom"]["secretKeyRef"]["name"] for item in env.values() if "secretKeyRef" in item.get("valueFrom", {})]
            assert secrets == (["delivery-nexus"] if (name, step["name"]) == ("app-deploy-vmss", "deploy") else []), f"{name}:{step['name']} {secrets}"
            assert "secretRef" not in yaml.safe_dump(step["container"].get("envFrom", [])), f"{name}:{step['name']}"
            assert not any("secret" in volume for volume in step.get("volumes", [])), f"{name}:{step['name']} mounts a Secret"
    for step in spec["templates"]:
        for container in [step.get("container")] + step.get("initContainers", []):
            if container and container.get("args"):
                missing = unassigned_variables(container["args"][0])
                assert not missing, f"{name}:{step['name']} reads unassigned variables {missing}"
    print(name, "tasks", " ".join(task["name"] for task in steps[entry]["dag"]["tasks"]))
    print(name, "parameters", " ".join(p["name"] for p in spec.get("arguments", {}).get("parameters", [])))
    outputs = sorted(
        o["globalName"] for t in spec["templates"] for o in t.get("outputs", {}).get("parameters", []) if "globalName" in o
    )
    # Argo keeps one value per global output and does not define which of several writers wins: one step owns each.
    assert len(outputs) == len(set(outputs)), f"{name}: more than one step writes a global output: {outputs}"
    print(name, "outputs", " ".join(outputs))
    mutexes = [m["name"] for m in spec.get("synchronization", {}).get("mutexes", [])]
    print(name, "mutexes", " ".join(mutexes))
    for step in spec["templates"]:
        if "dag" in step or "steps" in step:
            continue
        # Every step names its identity. delivery-runner steps run app code: the token is in the executor only and
        # the runner NetworkPolicy applies.
        account = step.get("serviceAccountName") or step["executor"]["serviceAccountName"]
        if account == "delivery-runner":
            assert step.get("serviceAccountName") is None, (name, step["name"])
            assert step.get("automountServiceAccountToken") is False, (name, step["name"])
            assert step["metadata"]["labels"]["agentops.clush.net/delivery-role"] == "runner", (name, step["name"])
        if account == "delivery-target":
            target_steps.append(f"{name}:{step['name']}")
        secrets = [v["secret"]["secretName"] for v in step.get("volumes", []) if "secret" in v]
        if "gitops-deploy-key" in secrets:
            key_holders.append(f"{name}:{step['name']}:{account}")
print("all deploy-key", " ".join(key_holders))
print("all delivery-target", " ".join(target_steps))

# No step of the build holds a Git credential or runs git: checkout unpacks the archive Agent Runway uploaded.
build = {t["name"]: t for t in load("app-build-v2")["spec"]["templates"]}
for task in ("test", "build", "build-artifact", "check-application"):
    assert build[task]["executor"]["serviceAccountName"] == "delivery-runner", task
    assert "secretKeyRef" not in yaml.safe_dump(build[task]) and "secretRef" not in yaml.safe_dump(build[task]), task
checkout = build["checkout"]
assert checkout["serviceAccountName"] == "delivery-source", "checkout reads the archive as delivery-source"
assert [n for n, t in build.items() if "secretKeyRef" in yaml.safe_dump(t.get("container", {}))] == ["publish-image", "publish-artifact"], "only trusted publishers receive Nexus credentials"
for task in ("publish-image", "publish-artifact"):
    mounts = build[task]["container"]["volumeMounts"]
    assert next(m for m in mounts if m["name"] == "work").get("readOnly") is True, "publisher credentials and outputs must not enter the source volume"
assert "--no-push" in build["build"]["container"]["args"][0], "Dockerfile code must not have push credentials"
assert "volumes" not in checkout, "checkout mounts no Secret or key"
script = checkout["container"]["args"][0]
assert "git " not in script and "ssh " not in script, "checkout does not reach a Git host"
assert 'aws s3 cp --only-show-errors "${SOURCE}"' in script and "s3://*/_sources/*.tar.gz" in script, "checkout reads only a Release source archive"

# A large build runs up to two hours on a build NodePool (terraform-env-opsp demo/7-eks-shared delivery-<arch>), whose
# taint only these steps tolerate. Karpenter must not consolidate a node under a step that runs app code.
assert build["build"]["nodeSelector"] == {"kubernetes.io/arch": "{{inputs.parameters.arch}}",
                                          "karpenter.sh/nodepool": "delivery-{{inputs.parameters.arch}}"}, "build runs on its build NodePool"
for task in ("test", "build", "build-artifact"):
    assert build[task]["metadata"]["annotations"]["karpenter.sh/do-not-disrupt"] == "true", task
workflow_deadline = load("app-build-v2")["spec"]["activeDeadlineSeconds"]
for task, step in build.items():
    assert step.get("activeDeadlineSeconds", 0) < workflow_deadline, f"{task} deadline exceeds the Workflow deadline"

# The controller evaluates double-brace text in the parameter values and the task outputs that it substitutes. Agent
# Runway sends the parameters that carry user text base64-encoded as <name>-b64, and the templates take only that form:
# no template declares or reads the plain parameter, the encoded one has no default (Argo refuses a Workflow without
# it), and every container that reads <NAME> gets only <NAME>_B64 and decodes it: in its own script, through target.sh
# (sourced before the first use) or through artifacts.py.
ENCODED = {"runtime": "RUNTIME", "application": "APPLICATION", "artifact": "ARTIFACT", "target": "TARGET"}
DECODED_BY_TARGET_SH = {"TARGET", "APPLICATION", "ARTIFACT"}
readers = []
for name in ENTRYPOINTS:
    spec = load(name)["spec"]
    declared = {p["name"]: p for p in spec.get("arguments", {}).get("parameters", [])}
    for parameter in ENCODED:
        assert parameter not in declared, f"{name} declares the plain {parameter}"
        if f"{parameter}-b64" in declared:
            assert set(declared[f"{parameter}-b64"]) == {"name"}, f"{name}: {parameter}-b64 is required and has no default"
    for step in spec["templates"]:
        for container in [step.get("container")] + step.get("initContainers", []):
            if not container:
                continue
            env = {item["name"]: item.get("value", "") for item in container.get("env", [])}
            script = (container.get("args") or [""])[0]
            for parameter, variable in ENCODED.items():
                if env.get(f"{variable}_B64") != f"{{{{workflow.parameters.{parameter}-b64}}}}":
                    assert f"workflow.parameters.{parameter}-b64}}" not in json.dumps(container), \
                        f"{name}:{step['name']} reads {parameter}-b64 other than as {variable}_B64"
                    continue
                assert variable not in env, f"{name}:{step['name']} sets {variable} next to {variable}_B64"
                inline = f'{variable}=$(printf \'%s\' "${variable}_B64" | base64 -d)'
                sourced = script.find(". /etc/delivery-scripts/target.sh")
                uses = [i for i in (script.find(f'"${variable}"'), script.find(f"${{{variable}")) if i >= 0]
                if inline in script:
                    assert not uses or script.index(inline) < min(uses), f"{name}:{step['name']} reads {variable} before it decodes it"
                elif variable in DECODED_BY_TARGET_SH and sourced >= 0:
                    assert not uses or sourced < min(uses), f"{name}:{step['name']} reads {variable} before target.sh decodes it"
                else:
                    assert variable == "RUNTIME" and container.get("command", [])[-1:] == ["/scripts/artifacts.py"], \
                        f"{name}:{step['name']} never decodes {variable}_B64"
                readers.append(f"{name}:{step['name']}:{variable}")
# No reference outside those env entries (a DAG argument, a sidecar, a script) reads an encoded parameter, and nothing
# reads a plain one. The loaded template expands the YAML anchors that the VM Target steps share.
for name in ENTRYPOINTS:
    text = json.dumps(load(name))
    for parameter, variable in ENCODED.items():
        count = sum(reader.startswith(f"{name}:") and reader.endswith(f":{variable}") for reader in readers)
        assert text.count(f"{{{{workflow.parameters.{parameter}-b64}}}}") == count, f"{name}: {parameter}-b64 is read outside the decoding steps"
        assert f"{{{{workflow.parameters.{parameter}}}}}" not in text, f"{name} reads the plain {parameter}"
print("all encoded-readers", " ".join(readers))

# check-application refuses outputs other than the ones the release tasks expect, and the `when` expressions compare
# them unquoted: an output inside quotes could close the quote.
for task in load("app-build-v2")["spec"]["templates"][0]["dag"]["tasks"]:
    assert "'" not in task.get("when", ""), f"{task['name']}: an output inside quotes in its when expression"
# Each checked output is written from a variable that its jq check set, so a refused value leaves no file behind.
script = build["check-application"]["container"]["args"][0]
for output, variable in (("test-image", "test_image"), ("build-image", "build_image"), ("kind", "kind")):
    writes = [line.strip() for line in script.splitlines() if line.rstrip().endswith(f"> /work/{output}")]
    assert writes == [f"printf '%s\\n' \"${variable}\" > /work/{output}"], f"check-application writes {output} other than from ${variable}"
    check = next(line for line in script.splitlines() if line.strip().startswith(f"{variable}=$(jq "))
    assert "error(" in check and script.index(check) < script.index(writes[0]), f"check-application writes {output} before its check"
writes = [line.strip() for line in script.splitlines() if "/work/test;" in line or line.rstrip().endswith("> /work/test")]
assert writes == ['if [ -n "$test_image" ]; then echo true > /work/test; else echo false > /work/test; fi'], "test is true or false"

# No template puts a substitution right after another one or after a brace, so values cannot join into a new tag.
for name in ENTRYPOINTS:
    text = (Path("charts/delivery/files") / f"{name}.yaml").read_text()
    assert not re.search(r"\}\}\{|\}\{\{|\{\{\{", text), f"{name}: a substitution next to another brace"

# Admission policy app-delivery-task-results refuses a task result whose parameters hold double braces, and checks the
# values of test, live and kind. So every output here is flat, and a step can always report what it wrote. The table
# lists each output with its file and every line that writes the file; the comment names what makes the value flat. A
# new output, file or writer fails here until it is listed with the same guarantee.
FLAT_OUTPUTS = {
    # Hexadecimal: checkout stops on any other character.
    ("app-build-v2", "checkout", "revision"): ("/work/revision", ["printf '%s\\n' \"${REVISION}\" > /work/revision"]),
    # An image reference that matches $image_ref (no brace), else check-application stops before it writes the file.
    ("app-build-v2", "check-application", "test-image"): ("/work/test-image", ["printf '%s\\n' \"$test_image\" > /work/test-image"]),
    ("app-build-v2", "check-application", "test"): ("/work/test", ['if [ -n "$test_image" ]; then echo true > /work/test; else echo false > /work/test; fi']),
    # container or artifact, else check-application stops before it writes the file.
    ("app-build-v2", "check-application", "kind"): ("/work/kind", ["printf '%s\\n' \"$kind\" > /work/kind"]),
    ("app-build-v2", "check-application", "build-image"): ("/work/build-image", ["printf '%s\\n' \"$build_image\" > /work/build-image"]),
    # amd64 or arm64: the jq check stops the step on any other platform list.
    ("app-build-v2", "check-application", "arch"): ("/work/arch", ["printf '%s' \"$arch\" > /work/arch"]),
    # The registry of the chart values, the project and a digest: crane must accept the same reference with the tag
    # (no brace) and read the digest from the registry before the step writes the file.
    ("app-build-v2", "publish-image", "image"): ("/tmp/image", ['crane push /work/image.tar "$image" --image-refs /tmp/image',
                                                              "printf '%s/%s@%s' \"$REGISTRY\" \"$PROJECT\" \"$actual\" > /tmp/image"]),
    # One JSON object of a format, a URL of checked parts, a digest and a size (scripts/test_native_artifacts.py).
    ("app-build-v2", "publish-artifact", "artifact"): ("/tmp/artifact.json", []),
    # https:// and the host, written only after the host answered with 2xx. target.sh admits only DNS name characters
    # for the VM Targets.
    ("app-deploy", "verify", "url"): ("/tmp/url", ["printf '%s' \"$url\" > /tmp/url"]),
    ("app-deploy-eb", "verify", "url"): ("/tmp/url", ["printf '%s' \"$url\" > /tmp/url"]),
    ("app-deploy-vmss", "verify", "url"): ("/tmp/url", ["printf '%s' \"$url\" > /tmp/url"]),
    ("resource-sync", "write", "empty"): ("/work/empty", ["echo true > /work/empty", "echo false > /work/empty"]),
    # A list of objects of two checked names (scripts/test.sh, scan).
    ("env-cleanup", "scan", "environments"): ("/tmp/environments.json", ['echo "[$list]" > /tmp/environments.json']),
    ("env-cleanup", "live", "live"): ("/tmp/live", ["echo true > /tmp/live", "echo true > /tmp/live", "echo false > /tmp/live"]),
}
outputs = {}
for name in ENTRYPOINTS:
    spec = load(name)["spec"]
    # Argo captures a step's standard output only for a script template or a reference to outputs.result.
    assert "outputs.result" not in json.dumps(spec), f"{name}: a reference to outputs.result"
    assert not spec.get("outputs"), f"{name}: Workflow outputs"
    for step in spec["templates"]:
        assert "script" not in step, f"{name}:{step['name']}: a script template"
        declared = step.get("outputs") or {}
        assert set(declared) <= {"parameters"}, f"{name}:{step['name']}: outputs other than parameters"
        scripts = [arg for container in [step.get("container") or {}, *step.get("initContainers", [])] for arg in container.get("args") or []]
        for parameter in declared.get("parameters") or []:
            key = (name, step["name"], parameter["name"])
            assert set(parameter) <= {"name", "valueFrom", "globalName"} and set(parameter["valueFrom"]) == {"path"}, f"{key}: an output not read from a file"
            path = parameter["valueFrom"]["path"]
            writes = [line.strip() for script in scripts for line in script.splitlines()
                      if re.search(rf"(?:>|--image-refs)\s*{re.escape(path)}(?![\w.-])", line)]
            outputs[key] = (path, writes)
differ = sorted(":".join(key) for key in outputs.keys() | FLAT_OUTPUTS.keys() if outputs.get(key) != FLAT_OUTPUTS.get(key))
assert not differ, f"outputs or their writers differ from FLAT_OUTPUTS: {differ}"
artifacts = (Path("charts/delivery/files") / "artifacts.py").read_text()
assert [line.strip() for line in artifacts.splitlines() if "/tmp/artifact.json" in line] == \
    ['Path("/tmp/artifact.json").write_text(json.dumps(artifact))'], "artifacts.py writes the artifact output other than from publish()"
# The policy checks test, live and kind by name in every task result of the namespace: only these steps write them.
assert {key for key in outputs if key[2] in ("test", "live", "kind")} == \
    {("app-build-v2", "check-application", "test"), ("app-build-v2", "check-application", "kind"), ("env-cleanup", "live", "live")}
print("all flat-outputs " + " ".join(f"{name}:{step}:{output}" for name, step, output in outputs))
