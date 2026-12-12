"""GitHub App calls of the release namespace: Workflow ci-status and Workflow agent-forge-sandbox-pins.

ConfigMap ci-github-app mounts this file at /opt/ci. The App key is at /github-app/key, and env GITHUB_APP_ID and
GITHUB_APP_INSTALLATION_ID name the App. The key, the App JWT and the installation tokens stay in this process:
never in argv, a file or the log.
"""
import base64
import json
import os
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from contextlib import contextmanager

API = "https://api.github.com"
KEY = "/github-app/key"
RAW = "application/vnd.github.raw+json"

# SIGTERM (Argo stops the step) leaves through the finally blocks, so a token is revoked.
signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))


def _b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def call(method, path, authorization, body=None, accept="application/vnd.github+json", missing=False):
    """One REST call. Returns the parsed JSON, the text for accept RAW, or None for a 404 when missing is true.
    Any other error ends the step with the method, the path and GitHub's message."""
    request = urllib.request.Request(
        API + path, method=method, data=None if body is None else json.dumps(body).encode(),
        headers={"Authorization": authorization, "Accept": accept, "X-GitHub-Api-Version": "2022-11-28",
                 "User-Agent": "opspresso-ci"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            data = response.read()
    except urllib.error.HTTPError as error:
        if missing and error.code == 404:
            return None
        message = json.loads(error.read() or b"{}").get("message", "")
        sys.exit(f"{method} {path}: HTTP {error.code} {message}")
    if accept == RAW:
        return data.decode()
    return json.loads(data or b"null")


def app_jwt():
    """An App JWT for five minutes, signed with the App key."""
    now = int(time.time())
    unsigned = _b64(b'{"alg":"RS256","typ":"JWT"}') + b"." + _b64(json.dumps(
        {"iat": now - 60, "exp": now + 300, "iss": os.environ["GITHUB_APP_ID"]}).encode())
    signature = subprocess.run(["openssl", "dgst", "-sha256", "-sign", KEY], input=unsigned,
                               capture_output=True, check=True).stdout
    return (unsigned + b"." + _b64(signature)).decode()


def bot_identity(authorization):
    """'<slug>[bot] <id+slug[bot]@users.noreply.github.com>': the author of the App's commits."""
    login = call("GET", "/app", f"Bearer {app_jwt()}")["slug"] + "[bot]"
    user = call("GET", "/users/" + urllib.request.quote(login), authorization)
    return f"{login} <{user['id']}+{login}@users.noreply.github.com>"


@contextmanager
def token(repository, permissions):
    """An installation token for one repository of the installation with only these permissions. It is revoked when
    the block ends, failed or not."""
    value = call("POST", f"/app/installations/{os.environ['GITHUB_APP_INSTALLATION_ID']}/access_tokens",
                 f"Bearer {app_jwt()}", {"repositories": [repository], "permissions": permissions})["token"]
    try:
        yield value
    finally:
        call("DELETE", "/installation/token", f"Bearer {value}")
