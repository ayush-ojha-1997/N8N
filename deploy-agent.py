#!/usr/bin/env python3
"""Small, token-protected deployment agent for the Kong_Gateway Codespace."""
import json
import os
import subprocess
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HOST = "0.0.0.0"
PORT = 8765
ROOT = Path(__file__).resolve().parent
TOKEN_FILE = ROOT / ".deploy_token"
REPO = os.environ.get("GITHUB_REPOSITORY", "")
OWNER_REPO = REPO or os.environ.get("DEPLOY_REPOSITORY", "")

def load_token():
    if not TOKEN_FILE.exists():
        TOKEN_FILE.parent.mkdir(parents=True, exist_ok=True)
        token = subprocess.check_output(["openssl", "rand", "-hex", "32"], text=True).strip()
        TOKEN_FILE.write_text(token + "\n", encoding="utf-8")
        TOKEN_FILE.chmod(0o600)
    return TOKEN_FILE.read_text(encoding="utf-8").strip()

def verify_github_token(token, repo):
    if not token or not repo or "/" not in repo:
        return False
    request = urllib.request.Request(
        "https://api.github.com/repos/" + repo,
        headers={
            "Authorization": "Bearer " + token,
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "codespace-deploy-agent",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=15) as response:
            return response.status == 200
    except Exception:
        return False

class Handler(BaseHTTPRequestHandler):
    def send_json(self, status, data):
        raw = json.dumps(data).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def read_json(self):
        length = int(self.headers.get("Content-Length", "0"))
        return json.loads(self.rfile.read(length) or b"{}")

    def do_GET(self):
        if self.path == "/health":
            return self.send_json(200, {"ok": True, "service": "codespace-deploy-agent"})
        self.send_json(404, {"error": "not_found"})

    def do_POST(self):
        if self.path == "/bootstrap-token":
            body = self.read_json()
            github_token = body.get("github_token", "")
            repo = body.get("repository", OWNER_REPO)
            if not verify_github_token(github_token, repo):
                return self.send_json(401, {"error": "github_token_validation_failed"})
            return self.send_json(200, {"deploy_token": load_token()})

        if self.path == "/deploy":
            supplied = self.headers.get("Authorization", "")
            if supplied != "Bearer " + load_token():
                return self.send_json(401, {"error": "unauthorized"})
            if not (ROOT / "deploy.sh").is_file():
                return self.send_json(500, {"error": "deploy.sh_missing", "expected": str(ROOT / "deploy.sh")})
            try:
                result = subprocess.run(
                    ["bash", str(ROOT / "deploy.sh")],
                    cwd=str(ROOT),
                    text=True,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    timeout=1800,
                    check=False,
                )
                return self.send_json(
                    200 if result.returncode == 0 else 500,
                    {"ok": result.returncode == 0, "returncode": result.returncode, "output": result.stdout[-12000:]},
                )
            except subprocess.TimeoutExpired as exc:
                return self.send_json(504, {"error": "deployment_timeout", "output": (exc.stdout or "")[-12000:]})
        self.send_json(404, {"error": "not_found"})

    def log_message(self, fmt, *args):
        # Avoid logging request headers, request bodies, or secrets.
        print("[deploy-agent] " + (fmt % args), flush=True)

if __name__ == "__main__":
    ROOT.mkdir(parents=True, exist_ok=True)
    load_token()
    print(f"[deploy-agent] listening on {HOST}:{PORT}; repository={OWNER_REPO or 'not-set'}", flush=True)
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
