"""Runs the delivery steps that read the parameters with user text.

The Argo controller evaluates double-brace text in the parameter values that it substitutes. Agent Runway sends the
parameters that carry user text base64-encoded (runtime-b64, application-b64, artifact-b64, target-b64), and the steps
decode them; the plain form of the releases before 0.107.0 is gone. A command must keep its braces, and
check-application must refuse an output that a later task could misread in its `when` expression or image field.
"""
import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[1]
FILES = ROOT / "charts/delivery/files"
BRACES = "docker inspect -f '{{.Id}}' app && echo '{{=sprig.repeat(600000000, \"a\")}}' && echo 한글\n"


def encode(text):
    return base64.b64encode(text.encode()).decode()


def step(template, name, init=None):
    """The script and env names of a step, or of its init container `init`."""
    for item in yaml.safe_load((FILES / f"{template}.yaml").read_text())["spec"]["templates"]:
        if item["name"] == name:
            container = next(c for c in item["initContainers"] if c["name"] == init) if init else item["container"]
            return container["args"][0]
    raise AssertionError(f"{template} has no step {name}")


class CheckApplication(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.work = Path(self.directory.name)
        (self.work / "src").mkdir()
        (self.work / "src/application.yaml").write_text("apiVersion: agentops.clush.net/v4\n")
        self.sha256 = hashlib.sha256((self.work / "src/application.yaml").read_bytes()).hexdigest()
        self.script = step("app-build-v2", "check-application").replace("/work", str(self.work))

    def tearDown(self):
        self.directory.cleanup()

    def run_step(self, **env):
        env = {"APPLICATION_SHA256": self.sha256, "PLATFORMS": '["linux/arm64"]', "HOME": "/tmp", **env}
        return subprocess.run(["sh", "-euc", self.script], env={"PATH": os.environ["PATH"], **env}, capture_output=True, text=True, timeout=30)

    def check(self, runtime):
        return self.run_step(RUNTIME_B64=encode(json.dumps(runtime)))

    def output(self, name):
        return (self.work / name).read_text()

    def test_an_encoded_runtime_keeps_the_braces_of_its_commands(self):
        runtime = {"build": {"kind": "artifact", "context": ".", "image": "maven:3.9-eclipse-temurin-21", "command": BRACES},
                   "test": {"image": "ghcr.io/owner/test-image:1.2", "command": BRACES}}
        result = self.check(runtime)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.output("test.sh"), BRACES + "\n")
        self.assertEqual(self.output("build.sh"), BRACES + "\n")
        self.assertEqual(json.loads(self.output("runtime.json")), runtime)
        self.assertEqual([self.output(name) for name in ("test", "kind", "test-image", "build-image", "arch")],
                         ["true\n", "artifact\n", "ghcr.io/owner/test-image:1.2\n", "maven:3.9-eclipse-temurin-21\n", "arm64"])

    def test_a_container_build_with_a_test_gives_its_outputs(self):
        result = self.check({"build": {"context": ".", "dockerfile": "Dockerfile"}, "test": {"image": "node:22", "command": "npm test"}})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([self.output(name) for name in ("test", "kind", "test-image", "build-image", "test.sh", "context", "dockerfile")],
                         ["true\n", "container\n", "node:22\n", "\n", "npm test\n", ".\n", "Dockerfile\n"])

    def test_without_a_test_the_test_task_is_skipped(self):
        result = self.check({"build": {"context": "."}})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([self.output("test"), self.output("test-image"), self.output("kind")], ["false\n", "\n", "container\n"])

    def test_outputs_that_a_later_task_could_misread_are_refused(self):
        cases = {
            "test.image": [{"test": {"image": image, "command": "true"}} for image in
                           ("{{=sprig.repeat(600000000,'a')}}", "node:22' || true", "node:22\n{{=1}}", "Node:22", "node 22", "a" * 256)],
            "build.image": [{"build": {"kind": "artifact", "image": "{{workflow.name}}", "command": "true"}}],
            "build.kind": [{"build": {"kind": kind}} for kind in ("container' == 'container", "Container", "{{=1}}")],
        }
        for field, runtimes in cases.items():
            for runtime in runtimes:
                with self.subTest(runtime=runtime):
                    result = self.check(runtime)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(field, result.stderr)
                    output = {"test.image": "test-image", "build.image": "build-image", "build.kind": "kind"}[field]
                    self.assertFalse((self.work / output).exists(), "a refused output leaves no file for the executor to report")

    def test_a_plain_runtime_or_an_empty_encoded_one_stops_the_step(self):
        # Argo refuses a Workflow without runtime-b64, but a Workflow can give it an empty value. The plain runtime of the
        # releases before 0.107.0 is no longer read.
        plain = json.dumps({"build": {"context": "."}})
        for env in ({"RUNTIME": plain, "RUNTIME_B64": ""}, {"RUNTIME_B64": ""}, {"RUNTIME_B64": encode("")}):
            with self.subTest(env=env):
                result = self.run_step(**env)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("empty runtime-b64", result.stdout)
                self.assertFalse((self.work / "runtime.json").exists())
                self.assertFalse((self.work / "kind").exists())

    def test_a_runtime_that_is_not_base64_json_stops_the_step(self):
        # base64 -d of some implementations skips characters outside the alphabet; the JSON reads then fail.
        for value in ("not base64!", encode("not json")):
            with self.subTest(value=value):
                result = self.run_step(RUNTIME_B64=value)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.work / "test.sh").exists())


class TargetScript(unittest.TestCase):
    """target.sh decodes the Target, the application and the artifact before any step uses them."""

    def source(self, env, check=True):
        script = f". {shlex.quote(str(FILES / 'target.sh'))}\nprintf '%s' \"$TARGET\" > \"$OUT/target\"\n" \
                 "printf '%s' \"${APPLICATION:-}\" > \"$OUT/application\"\nprintf '%s' \"${ARTIFACT:-}\" > \"$OUT/artifact\"\n" \
                 "sh -c 'printf %s \"$TARGET\"' > \"$OUT/exported\"\n"
        with tempfile.TemporaryDirectory() as out:
            result = subprocess.run(["sh", "-euc", script], env={"PATH": os.environ["PATH"], "PROJECT": "todo", "ENVIRONMENT": "dev",
                                                                 "TARGET_KIND": "aws-eb", "OUT": out, **env}, capture_output=True, text=True, timeout=30)
            if not check:
                return result
            self.assertEqual(result.returncode, 0, result.stderr)
            return {name: (Path(out) / name).read_text() for name in ("target", "application", "artifact", "exported")}

    def test_encoded_parameters_are_decoded_and_exported(self):
        target = json.dumps({"kind": "aws-eb", "installScript": "#!/bin/bash\n" + BRACES})
        application = json.dumps({"runtime": {"port": 8080}, "config": {"TEMPLATE": "Hello {{name}}"}})
        artifact = json.dumps({"format": "jar", "url": "https://nexus.example/x.jar", "sha256": "a" * 64, "size": 1})
        decoded = self.source({"TARGET_B64": encode(target), "APPLICATION_B64": encode(application), "ARTIFACT_B64": encode(artifact)})
        self.assertEqual(decoded, {"target": target, "application": application, "artifact": artifact, "exported": target})

    def test_an_empty_encoded_parameter_or_a_plain_one_stops_the_step(self):
        # The plain TARGET, APPLICATION and ARTIFACT of the releases before 0.107.0 are no longer read: target.sh replaces
        # them with the decoded parameters.
        plain = json.dumps({"kind": "aws-eb"})
        target = encode(plain)
        cases = {"no target": ({"TARGET_B64": ""}, "empty target-b64"),
                 "only the plain target": ({"TARGET": plain}, "empty target-b64"),
                 "deploy without application": ({"TARGET_B64": target, "APPLICATION": "{}", "APPLICATION_B64": "", "ARTIFACT_B64": encode("{}")},
                                                "empty application-b64 or artifact-b64"),
                 "deploy without artifact": ({"TARGET_B64": target, "APPLICATION_B64": encode("{}"), "ARTIFACT": "{}", "ARTIFACT_B64": ""},
                                             "empty application-b64 or artifact-b64")}
        for name, (env, message) in cases.items():
            with self.subTest(name):
                result = self.source(env, check=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stdout)

    def test_a_target_that_is_not_base64_stops_the_step(self):
        result = self.source({"TARGET_B64": "not base64!"}, check=False)
        self.assertNotEqual(result.returncode, 0)

    def test_a_host_holds_only_dns_name_characters(self):
        target = encode(json.dumps({"kind": "aws-eb"}))
        self.assertEqual(self.source({"TARGET_B64": target, "HOST": "todo-dev.apps.example.com"})["target"], json.dumps({"kind": "aws-eb"}))
        for host in ("", "todo.example.com}}", "todo.{{=1}}.example.com", "todo.example.com\nx", "Todo.example.com"):
            with self.subTest(host=host):
                result = self.source({"TARGET_B64": target, "HOST": host}, check=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Invalid host", result.stdout)

    def test_a_remove_step_has_only_the_target(self):
        target = json.dumps({"kind": "aws-eb"})
        decoded = self.source({"TARGET_B64": encode(target)})
        self.assertEqual([decoded["target"], decoded["application"]], [target, ""])


class AppDeployRender(unittest.TestCase):
    """The deploy step renders the encoded declaration, braces included, and writes nothing from a plain one."""

    def render(self, env, check=True):
        script = step("app-deploy", "deploy", init="render")
        with tempfile.TemporaryDirectory() as work:
            # /work/ first: the checkout path can hold /work/ (GitHub Actions: /home/runner/work/...).
            script = script.replace("/work/", f"{work}/").replace("/etc/delivery-scripts/", f"{FILES}/")
            result = subprocess.run(["sh", "-euc", script], env={"PATH": os.environ["PATH"], "HOME": "/tmp", **env}, capture_output=True, text=True, timeout=30)
            if not check:
                return result
            self.assertEqual(result.returncode, 0, result.stderr)
            return Path(work, "app.yaml").read_text()

    def test_the_encoded_declaration_renders_and_a_plain_one_is_refused(self):
        application = json.dumps({"runtime": {"port": 8080, "health": "/health"},
                                  "environment": {"replicas": 1, "maxReplicas": 1, "cpu": "100m", "memory": "256Mi", "secrets": [], "env": {}},
                                  "config": {"TEMPLATE": "Hello {{name}}"}})
        env = {"PROJECT": "todo", "ENVIRONMENT": "dev", "DEPLOYMENT": "11111111-1111-4111-8111-111111111111", "REGISTRY": "nexus.example/runway-images",
               "IMAGE": "nexus.example/runway-images/todo@sha256:" + "a" * 64, "HOST": "todo-dev.apps.example"}
        encoded = self.render({**env, "APPLICATION_B64": encode(application)})
        self.assertIn("Hello {{name}}", encoded)
        self.assertIn("deployment: 11111111-1111-4111-8111-111111111111", encoded)
        for refused_env in ({"APPLICATION_B64": ""}, {"APPLICATION": application, "APPLICATION_B64": ""}):
            with self.subTest(env=sorted(refused_env)):
                refused = self.render({**env, **refused_env}, check=False)
                self.assertNotEqual(refused.returncode, 0, "the step writes no app.yaml without application-b64")
                self.assertIn("empty application-b64", refused.stdout)


class Publisher(unittest.TestCase):
    spec = importlib.util.spec_from_file_location("publisher", FILES / "artifacts.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    def test_only_the_encoded_parameter_is_read(self):
        runtime = json.dumps({"build": {"command": BRACES}})
        with patch.dict(os.environ, {"RUNTIME_B64": encode(runtime)}):
            self.assertEqual(self.module.parameter("RUNTIME"), runtime)
        for env in ({"RUNTIME": runtime, "RUNTIME_B64": ""}, {"RUNTIME_B64": "not base64!"}):
            with self.subTest(env=sorted(env)), patch.dict(os.environ, env):
                with self.assertRaises(ValueError):
                    self.module.parameter("RUNTIME")
        with patch.dict(os.environ, {"RUNTIME": runtime}, clear=True):
            with self.assertRaises(KeyError):
                self.module.parameter("RUNTIME")


if __name__ == "__main__":
    unittest.main()
