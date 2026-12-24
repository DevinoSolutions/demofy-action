"""A stand-in for the Demofy jobs API, for tests/run.sh.

The scenario is chosen by the API key the action sends, so one server serves every case:
  dmf_success  queued -> capturing -> done, with a downloadable MP4
  dmf_fail     the job fails with an errorCode
  dmf_stuck    the job never leaves capturing (timeout)
  dmf_signin   the job pauses for a sign-in
  dmf_flaky    a 503 and a 429 while polling, then done
  dmf_bad      401 invalid_api_key
  dmf_scope    403 for a key without the write permission
  dmf_invalid  400 with validation issues on create
  dmf_pro      402 upgrade_required on create
  dmf_quota    429 quota_exhausted on create
Hostile responses (the action must refuse them):
  dmf_evilcreate  the create answer has a status with a newline and a forged output line
  dmf_traversal   the create answer has a job id with path segments
  dmf_evilpoll    a poll answer has a status with a newline and a forged output line
  dmf_evilerror   the failed job has an errorCode with a newline and a forged output line
  dmf_evilshare   the done job has a shareUrl with a newline and a forged output line
  dmf_evilvideo   the done job's video url has a CR LF and a forged output line
  dmf_dollarshare the done job's shareUrl carries shell metacharacters
  dmf_evildownload the done job's download URL has a CR LF and a forged output line
  dmf_spacedownload the done job's download URL has a space
  dmf_fileurl     the done job's download URL is a file:// URL
Legitimate answers that look unusual:
  dmf_punctuated  every link carries ! ' ( ) * (what a signed storage URL can contain)
Each create body is written to <log dir>/<scenario>.json so the tests can check what was sent.
"""

import json
import pathlib
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1])
LOG_DIR = sys.argv[2]
VIDEO = b"\x00\x00\x00\x18ftypmp42" + b"\x00" * 1000
polls = {}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, code, body, headers=None):
        raw = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def scenario(self):
        auth = self.headers.get("Authorization", "")
        return auth[len("Bearer dmf_"):] if auth.startswith("Bearer dmf_") else None

    def refused(self, scenario):
        if scenario is None:
            self.send(500, {"error": "the mock expects a dmf_ bearer key"})
        elif scenario == "bad":
            self.send(401, {"error": "invalid_api_key", "message": "This API key is not valid."},
                      {"WWW-Authenticate": 'Bearer realm="demofy"'})
        else:
            return False
        return True

    def do_POST(self):
        scenario = self.scenario()
        if self.refused(scenario):
            return
        if self.path != "/api/jobs":
            return self.send(404, {"error": "not found"})
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with open(f"{LOG_DIR}/{scenario}.json", "wb") as log:
            log.write(body)
        if scenario == "scope":
            return self.send(403, {"error": "insufficient_scope",
                                   "message": "This key cannot do this: it needs the Write permission."})
        if scenario == "invalid":
            return self.send(400, {"error": "invalid request", "issues": [
                {"path": ["quality"], "message": "Invalid enum value"}]})
        if scenario == "pro":
            return self.send(402, {"error": "upgrade_required", "features": ["quality"],
                                   "message": "High quality is a Pro feature."})
        if scenario == "quota":
            return self.send(429, {"error": "quota_exhausted", "scope": "daily", "limit": 3,
                                   "message": "You have made today's 3 demos."}, {"Retry-After": "3600"})
        if scenario == "evilcreate":
            return self.send(202, {"id": "job-evilcreate", "status": "queued\nvideo-path=/etc/forged",
                                   "url": "/jobs/job-evilcreate"})
        if scenario == "traversal":
            return self.send(202, {"id": "../../escape", "status": "queued", "url": "/jobs/escape"})
        job = f"job-{scenario}"
        polls[job] = 0
        self.send(202, {"id": job, "status": "queued", "quality": "standard", "url": f"/jobs/{job}"})

    def do_GET(self):
        if self.path.startswith("/files/"):
            if "Authorization" in self.headers:
                return self.send(400, {"error": "the API key must not go to storage"})
            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Content-Length", str(len(VIDEO)))
            self.end_headers()
            self.wfile.write(VIDEO)
            return
        scenario = self.scenario()
        if self.refused(scenario):
            return
        job = self.path.rsplit("/", 1)[-1]
        if job not in polls:
            return self.send(404, {"error": "not found"})
        polls[job] += 1
        n = polls[job]
        base = {"id": job, "kind": "demo", "url": f"/jobs/{job}", "error": None, "errorCode": None,
                "needsSignIn": None, "video": None, "shareUrl": None, "cancelled": False}
        if scenario == "fail":
            return self.send(200, {**base, "status": "failed", "errorCode": "page_not_found",
                                   "error": "The URL opened a page not found screen."})
        if scenario == "stuck":
            return self.send(200, {**base, "status": "capturing"})
        if scenario == "evilpoll":
            return self.send(200, {**base, "status": "capturing\nvideo-path=/etc/forged"})
        if scenario == "evilerror":
            return self.send(200, {**base, "status": "failed", "errorCode": "oops\nvideo-path=/etc/forged"})
        if scenario == "signin":
            return self.send(200, {**base, "status": "queued", "needsSignIn": [
                {"site": "app.example.com", "reason": "The dashboard needs a sign-in.",
                 "signInUrl": "https://app.demofy.io/jobs/job-signin#sign-in"}]})
        if scenario == "flaky" and n == 1:
            return self.send(503, {"error": "unavailable"})
        if scenario == "flaky" and n == 2:
            return self.send(429, {"error": "rate_limited", "message": "Slow down."}, {"Retry-After": "1"})
        if n < 3:
            return self.send(200, {**base, "status": ["queued", "capturing"][n - 1]})
        host = f"http://127.0.0.1:{PORT}"
        share = f"{host}/s/abc"
        download = f"{host}/files/{job}.mp4?download=1"
        if scenario == "evilshare":
            share = f"{host}/s/abc\nvideo-path=/etc/forged"
        if scenario == "dollarshare":
            share = f"{host}/s/$(touch${{IFS}}pwned)"
        video = f"{host}/files/{job}.mp4"
        if scenario == "punctuated":
            share = f"{host}/s/a!b'c(d)e*f"
            video = f"{host}/files/{job}.mp4?sig=a!b'c(d)e*f"
            download = f"{host}/files/{job}.mp4?sig=a!b'c(d)e*f&x=1"
        if scenario == "evilvideo":
            video = f"{host}/files/{job}.mp4\r\nvideo-path=/etc/forged"
        if scenario == "evildownload":
            download = f"{host}/files/{job}.mp4\r\nvideo-path=/etc/forged"
        if scenario == "spacedownload":
            download = f"{host}/files/{job}.mp4?name=a b"
        if scenario == "fileurl":
            download = pathlib.Path(LOG_DIR, "secret.txt").resolve().as_uri()
        self.send(200, {**base, "status": "done", "shareUrl": share,
                        "video": {"url": video, "contentType": "video/mp4",
                                  "downloadUrl": download}})


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
