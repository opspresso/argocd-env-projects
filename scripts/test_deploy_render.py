"""The deploy step of app-deploy writes app.yaml only from a successful render.

An app.yaml without the workload values makes charts/app render only the tenant objects, so Argo CD prunes the running
Deployment. A render.jq error must fail the render init container, and commit.sh must refuse a file that declares
nothing.
"""
import base64
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
FILES = ROOT / "charts/delivery/files"
DIGEST = "a" * 64
ENV = {"PROJECT": "todo", "ENVIRONMENT": "dev", "DEPLOYMENT": "11111111-1111-4111-8111-111111111111",
       "REGISTRY": "nexus.example/runway-images", "IMAGE": f"nexus.example/runway-images/todo@sha256:{DIGEST}",
       "HOST": "todo-dev.apps.example", "HOME": "/tmp"}


def declaration(**environment):
    return json.dumps({"runtime": {"port": 8080, "health": "/health"},
                       "environment": {"replicas": 1, "maxReplicas": 1, "cpu": "100m", "memory": "256Mi", "secrets": [], "env": {},
                                       **environment}})


class Render(unittest.TestCase):
    def render(self, application, render_jq=None):
        """Runs the render init container. render_jq replaces render.jq with a program that returns other values."""
        template = yaml.safe_load((FILES / "app-deploy.yaml").read_text())
        step = next(item for item in template["spec"]["templates"] if item["name"] == "deploy")
        script = next(container for container in step["initContainers"] if container["name"] == "render")["args"][0]
        with tempfile.TemporaryDirectory() as work, tempfile.TemporaryDirectory() as scripts:
            if render_jq is None:
                scripts = str(FILES)
            else:
                Path(scripts, "render.jq").write_text(render_jq)
            # /work/ first: the checkout path can hold /work/ (GitHub Actions: /home/runner/work/...).
            script = script.replace("/work/", f"{work}/").replace("/etc/delivery-scripts/", f"{scripts}/")
            encoded = base64.b64encode(application.encode()).decode()
            result = subprocess.run(["sh", "-euc", script], env={"PATH": os.environ["PATH"], **ENV, "APPLICATION_B64": encoded},
                                    capture_output=True, text=True, timeout=30)
            path = Path(work, "app.yaml")
            return result, path.read_text() if path.exists() else None

    def test_a_render_error_fails_the_step_and_writes_no_app_yaml(self):
        result, written = self.render(declaration(architecture="x86"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("architecture must be amd64 or arm64", result.stderr)
        self.assertIsNone(written, "the deploy container finds no app.yaml to commit")

    def test_a_declaration_that_is_not_json_fails_the_step(self):
        result, written = self.render("{not json")
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(written)

    def test_values_without_a_workload_fail_the_step_and_write_no_app_yaml(self):
        # commit.sh would commit each of these: the file has a line that is not a comment.
        image = json.dumps(ENV["IMAGE"])
        cases = {"empty object": "{}", "null": "null", "a list": "[]",
                 "disabled controller": '{app: {controller: {enabled: false}, image: {reference: %s}}}' % image,
                 "controller enabled as text": '{app: {controller: {enabled: "true"}, image: {reference: %s}}}' % image,
                 "no image": "{app: {controller: {enabled: true}}}",
                 "empty image reference": '{app: {controller: {enabled: true}, image: {reference: ""}}}',
                 # A number has a length too (its value), so only the !!str tag refuses it.
                 "image reference as a number": "{app: {controller: {enabled: true}, image: {reference: 123}}}"}
        for name, program in cases.items():
            with self.subTest(name):
                result, written = self.render(declaration(), render_jq=program)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("declares no workload", result.stdout)
                self.assertIsNone(written, "the deploy container finds no app.yaml to commit")

    def test_the_check_admits_a_workload_from_the_stand_in_render(self):
        result, written = self.render(declaration(), render_jq='{app: {controller: {enabled: true}, image: {reference: %s}}}' % json.dumps(ENV["IMAGE"]))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(yaml.safe_load(written)["app"]["image"]["reference"], ENV["IMAGE"])

    def test_a_valid_declaration_writes_the_workload_after_the_header(self):
        result, written = self.render(declaration(architecture="arm64"))
        self.assertEqual(result.returncode, 0, result.stderr)
        header, _, values = written.partition("\n")
        self.assertEqual(header, f"# Written by the app-deploy workflow for Deployment {ENV['DEPLOYMENT']}. Do not edit.")
        values = yaml.safe_load(values)
        self.assertTrue(values["app"]["controller"]["enabled"])
        self.assertEqual(values["app"]["image"]["reference"], ENV["IMAGE"])


class Commit(unittest.TestCase):
    """commit.sh refuses a SOURCE file that declares nothing before it touches the deploy key or the repository."""

    def commit(self, **env):
        with tempfile.TemporaryDirectory() as home:
            return subprocess.run(["sh", str(FILES / "commit.sh")], env={"PATH": os.environ["PATH"], "HOME": home, "TARGET": "projects/todo/dev/app.yaml", **env},
                                  capture_output=True, text=True, timeout=30)

    def test_a_file_that_declares_nothing_is_refused(self):
        with tempfile.TemporaryDirectory() as work:
            cases = {"empty": "", "header only": "# Written by the app-deploy workflow for Deployment d. Do not edit.\n\n",
                     "separators and comments": "---\n# a\n  \n---\n"}
            for name, text in cases.items():
                with self.subTest(name):
                    source = Path(work, "app.yaml")
                    source.write_text(text)
                    result = self.commit(SOURCE=str(source))
                    self.assertEqual(result.returncode, 1)
                    self.assertIn("declares nothing", result.stdout)
            with self.subTest("missing"):
                result = self.commit(SOURCE=str(Path(work, "missing.yaml")))
                self.assertEqual(result.returncode, 1)
                self.assertIn("declares nothing", result.stdout)

    def test_a_declaration_a_removal_and_a_prune_pass_the_check(self):
        # They stop later, at the deploy key that this test has not; the check let them through.
        with tempfile.TemporaryDirectory() as work:
            source = Path(work, "app.yaml")
            source.write_text("# Written by the app-deploy workflow for Deployment d. Do not edit.\napp:\n  controller: {enabled: true}\n")
            directory = Path(work, "declaration")
            directory.mkdir()
            for env in ({"SOURCE": str(source)}, {"SOURCE": ""}, {"SOURCE": str(directory)}, {"PRUNE_EMPTY": "1", "TARGET": "projects/todo/dev"}):
                with self.subTest(env):
                    result = self.commit(**env)
                    self.assertNotIn("declares nothing", result.stdout)
                    self.assertIn("/var/run/delivery/deploy-key/key", result.stderr)


if __name__ == "__main__":
    unittest.main()
