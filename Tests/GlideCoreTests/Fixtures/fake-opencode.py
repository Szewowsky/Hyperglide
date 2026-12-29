#!/usr/bin/python3
"""A stand-in for `opencode serve` and `opencode models` used by OpenCodeSessionTests. Synthetic data only.

The support folder is the parent of the working folder (`serve`) or of XDG_CONFIG_HOME (`models`). A connection test
runs in <folder>/probes/<id>: every file named below is then read from and written to <folder>, which stands for where
OpenCode itself keeps its sign-ins (they are never copied). Every start is appended to `launched.jsonl` there.

The "account" is the content of `auth.json` in the support folder,
read once at launch, the way OpenCode keeps an API key. Every prompt is appended to `requests.jsonl`
there, with the account and everything said in that OpenCode session so far: what would go to the provider.
Every prompt is answered with "done". Magic words in its text:
    LOOK  answer with "look" instead, so that the agent takes another step
    HOLD  wait with the answer until there is a file `release` in the support folder

With a file `answers.json` (a list) the nth prompt of a session is answered with its nth entry, as long as there is one.

The version it reports is the content of `version` there ("1.18.3" without the file; an empty file: it doesn't say).
A file `fails` there makes it exit before it listens ("launch"), run without ever saying where it listens ("noport"),
refuse to create sessions ("session", or quoting SECRET: "session-secret"), take prompts without ever answering them
("silent"), or answer them with an error quoting SECRET ("error-secret"). For `models` it makes
it hang ("models-hang"), fail ("models-error") or list nothing ("models-empty"). It always writes PRIVATE-STDERR to
stderr, which must never reach anyone.
"""
import base64
import json
import os
import queue
import signal
import socketserver
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODE = sys.argv[1] if len(sys.argv) > 1 else ""
SUPPORT = os.path.dirname(os.environ["XDG_CONFIG_HOME"] if MODE == "models" else os.getcwd())
ROOT = (os.path.dirname(os.path.dirname(SUPPORT)) if os.path.basename(os.path.dirname(SUPPORT)) == "probes"
        else SUPPORT)
EXPECTED = "Basic " + base64.b64encode(
    ("opencode:" + os.environ["OPENCODE_SERVER_PASSWORD"]).encode()).decode()


def read_file(name, missing):
    try:
        with open(os.path.join(ROOT, name)) as f:
            return f.read()
    except OSError:
        return missing


ACCOUNT = read_file("auth.json", "")
VERSION = read_file("version", "1.18.3")
FAILS = read_file("fails", "")
ANSWERS = json.loads(read_file("answers.json", "[]"))
# "wrapper…": like an npm or bun shim, this process only starts the server (or `models`) as its child, which acts on
# the rest of the word ("wrapper-noport", "wrapper-models-hang"); a signal to it doesn't reach the child.
CHILD = os.environ.get("FAKE_OPENCODE_CHILD") == "1"
if CHILD and FAILS.startswith("wrapper"):
    FAILS = FAILS[len("wrapper"):].lstrip("-")
SILENT = FAILS in ("silent", "stubborn-silent")
# What a failing server may quote: synthetic, and never to be shown or logged ("session-secret", "error-secret").
SECRET = "SYNTH-SECRET-7Q sk-synthetic-0000 someone@example.invalid https://auth.example.invalid/login?code=SYNTH"
sessions = {}
events = queue.Queue()
lock = threading.Lock()


def emit(kind, session, **properties):
    events.put({"type": kind, "properties": dict(properties, sessionID=session)})


def prompt(session, body):
    with lock:
        sessions[session].append(body["parts"])
        number = len(sessions[session])
        with open(os.path.join(ROOT, "requests.jsonl"), "a") as f:
            f.write(json.dumps({"pid": os.getpid(), "dir": SUPPORT, "account": ACCOUNT, "session": session,
                                "conversation": json.dumps(sessions[session])}) + "\n")
    if SILENT:
        return  # Taken and noted, never answered.
    if FAILS == "error-secret":
        emit("session.status", session, status={"type": "busy"})
        emit("session.error", session, error={"name": "APIError", "data": {"message": SECRET}})
        return
    said = "".join(part.get("text", "") for part in body["parts"])
    while "HOLD" in said and not os.path.exists(os.path.join(ROOT, "release")):
        time.sleep(0.002)
    answer = ANSWERS[number - 1] if number <= len(ANSWERS) else "look\n" if "LOOK" in said else "done"
    message = "msg_%d" % number
    emit("session.status", session, status={"type": "busy"})
    emit("message.updated", session, info={"id": message, "role": "assistant"})
    emit("message.part.updated", session,
         part={"id": "prt_%d" % number, "type": "text", "messageID": message, "text": answer})
    emit("session.status", session, status={"type": "idle"})


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def authorized(self):
        if self.headers.get("Authorization") == EXPECTED:
            return True
        self.send_error(401)
        return False

    def reply(self, value):
        data = json.dumps(value).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if not self.authorized():
            return
        if self.path == "/global/health" and VERSION:
            self.reply({"healthy": True, "version": VERSION})
            return
        if self.path != "/event":
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        while True:
            self.wfile.write(("data: %s\n\n" % json.dumps(events.get())).encode())
            self.wfile.flush()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        if not self.authorized():
            return
        path = self.path.strip("/").split("/")
        if path == ["session"] and FAILS == "session":
            self.send_error(500)
        elif path == ["session"] and FAILS == "session-secret":
            data = SECRET.encode()
            self.send_response(500)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        elif path == ["session"]:
            with lock:
                session = "ses_%d_%d" % (os.getpid(), len(sessions) + 1)
                sessions[session] = []
            self.reply({"id": session})
        elif len(path) == 3 and path[0] == "session" and path[1] in sessions and path[2] == "prompt_async":
            self.reply({})
            prompt(path[1], body)
        elif len(path) == 3 and path[0] == "session" and path[2] == "abort":
            self.reply(True)
        else:
            self.send_error(404)


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def server_bind(self):
        # HTTPServer's own also looks up the host name, which can take seconds on a CI machine.
        socketserver.TCPServer.server_bind(self)

    def handle_error(self, request, client_address):
        pass  # The client going away ends its event stream.


def log_launch():
    with open(os.path.join(ROOT, "launched.jsonl"), "a") as f:
        f.write(json.dumps({"pid": os.getpid(), "mode": MODE + ("-child" if CHILD else ""), "dir": SUPPORT}) + "\n")


if __name__ == "__main__":
    print("fake-opencode: PRIVATE-STDERR", file=sys.stderr, flush=True)
    log_launch()
    if FAILS.startswith("wrapper"):
        child = subprocess.Popen([sys.executable] + sys.argv, env=dict(os.environ, FAKE_OPENCODE_CHILD="1"))
        sys.exit(child.wait())
    if MODE == "models":
        while FAILS == "models-hang":
            time.sleep(1)
        if FAILS == "models-error":
            sys.exit(2)
        if FAILS != "models-empty":
            print("opencode/paid-model\nopencode/free-model-free\nother/some-model", flush=True)
        sys.exit(0)
    if FAILS == "stubborn-silent":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)  # Only a SIGKILL ends it.
    if FAILS == "launch":
        sys.exit(3)
    while FAILS == "noport":
        time.sleep(1)
    server = Server(("127.0.0.1", 0), Handler)
    # A local address that is no announcement, then the announcement in two pieces: the first names a shorter port.
    print("fake-opencode: see http://127.0.0.1:0 before it listens", flush=True)
    announcement = "opencode server listening on http://127.0.0.1:%d" % server.server_address[1]
    sys.stdout.write(announcement[:-2])
    sys.stdout.flush()
    time.sleep(0.05)
    print(announcement[-2:], flush=True)
    server.serve_forever()
