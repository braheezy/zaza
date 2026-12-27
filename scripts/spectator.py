"""Forward Zaza spectator logs over SSH or serve a local, growing archive."""
import argparse
import fcntl
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import shlex
import subprocess
import sys
import threading
import time
from urllib.parse import parse_qs, urlsplit

HEADER = b'{"version":1}\n'
END = b'{"end":true}\n'
PAGE = Path(__file__).resolve().parents[1] / "src/cli/spectator.html"


def prefix(file, size):
    digest = hashlib.sha256()
    while size:
        data = file.read(min(size, 1024 * 1024))
        if not data:
            raise ValueError("receiver has more data than the local log")
        digest.update(data)
        size -= len(data)
    return digest.hexdigest()


def receive(path):
    # Only the SSH process writes. The website has no upload endpoint.
    with path.open("a+b") as target:
        fcntl.flock(target, fcntl.LOCK_EX | fcntl.LOCK_NB)
        size = target.tell()
        target.seek(0)
        if size and target.read(len(HEADER)) != HEADER[:size]:
            raise ValueError("destination is not a spectator log")
        target.seek(0)
        print(size, prefix(target, size), flush=True)
        while data := sys.stdin.buffer.read1(256 * 1024):
            target.write(data)
            target.flush()


def forward(path, receiver):
    with path.open("rb") as source:
        if source.readline() != HEADER:
            raise ValueError("expected a version 1 spectator log")
        source.seek(0)
        size, digest = receiver.stdout.readline().split()
        size = int(size)
        if size < 0 or prefix(source, size) != digest.decode("ascii"):
            raise ValueError("different session at destination, choose a fresh path")
        # The link may have failed partway through any line, including the footer.
        source.seek(max(0, size - len(END)))
        tail = source.read(min(size, len(END)))
        while tail != END:
            data = source.read(256 * 1024)
            if not data:
                time.sleep(0.1)
                continue
            receiver.stdin.write(data)
            receiver.stdin.flush()
            tail = (tail + data)[-len(END):]


def push(args):
    remote = shlex.join(["python3", args.remote_script, "receive", "--", args.destination])
    with subprocess.Popen(["ssh", "-T", "--", args.host, remote],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as receiver:
        forward(args.log, receiver)
    if receiver.returncode:
        raise SystemExit(receiver.returncode)


class Archive:
    """Index offsets, keeping image data on disk. Only complete lines are visible."""

    def __init__(self, path):
        self.path = path
        self.offset = 0
        self.samples = []
        self.latest = None
        self.ended = False
        self.decision = False
        self.lock = threading.Lock()

    def refresh(self, file):
        file.seek(self.offset)
        while not self.ended:
            line = file.readline()
            if not line.endswith(b"\n"):
                break
            if not self.offset:
                if line != HEADER:
                    raise ValueError("unsupported spectator log")
            elif line == END:
                self.ended = True
            elif line.startswith(b'{"sample":'):
                self.samples.append((self.offset, self.latest, False))
                self.decision = False
            else:
                # A decision at the same emulated frame gets a separate position.
                # The next step must not overwrite its commentary or candidates.
                image = self.samples[-1][0]
                self.latest = self.offset
                if self.decision:
                    self.samples.append((image, self.latest, True))
                else:
                    self.samples[-1] = (image, self.latest, False)
                self.decision = True
            self.offset += len(line)

    @staticmethod
    def read(file, offset, key):
        file.seek(offset)
        return json.loads(file.readline())[key]

    def query(self, route, params):
        if not self.path.exists():
            return None
        with self.path.open("rb") as file:
            with self.lock:
                self.refresh(file)
                if not self.latest:
                    return None
                latest, count, ended = self.latest, len(self.samples), self.ended
                revision, screen = self.offset, self.samples[-1][0]
                start = int(params.get("from", ["0"])[0])
                if start < 0:
                    raise ValueError("negative sample")
                chunk = self.samples[start:start + 24]
            if route == "/session.json":
                # Offset changes for every new sample, even during long commands.
                if params.get("since") == [str(revision)]:
                    return None
                state = self.read(file, latest, "session")
                sample = self.read(file, screen, "sample")
                state.update(frame=sample["frame"], image=sample["image"], buttons=sample["buttons"],
                             peers=sample.get("peers", []))
                state.update(first=0, latest=count - 1, archive=True, ended=ended,
                             revision=revision)
                return state
            result = []
            previous = None
            for index, (image, context, repeated) in enumerate(chunk, start):
                sample = self.read(file, image, "sample")
                if repeated:
                    sample["holdMs"] = 1000
                sample["id"] = index
                if context != previous:
                    state = self.read(file, context, "session")
                    sample["context"] = {k: state[k] for k in
                                         ("revision", "events", "map", "candidates", "count")}
                    sample["context"]["revision"] = -context
                    previous = context
                result.append(sample)
            return result or None


class Viewer(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlsplit(self.path)
        if url.path == "/":
            data = self.server.page
            mime = "text/html; charset=utf-8"
        elif url.path in ("/session.json", "/playback.json"):
            try:
                result = self.server.archive.query(url.path, parse_qs(url.query))
            except ValueError:
                self.send_error(400)
                return
            data = json.dumps(result, separators=(",", ":")).encode() if result else b""
            mime = "application/json"
        else:
            self.send_error(404)
            return
        self.send_response(200 if data else 204)
        self.send_header("Content-Type", mime)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_request(self, *args):
        pass


def serve(args):
    with ThreadingHTTPServer(("127.0.0.1", args.port), Viewer) as server:
        server.archive = Archive(args.log)
        server.page = PAGE.read_bytes()
        print(f"Spectator at http://127.0.0.1:{server.server_port}/", flush=True)
        server.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    for name, callback in [("push", push), ("serve", serve), ("receive", lambda args: receive(args.log))]:
        command = commands.add_parser(name)
        command.set_defaults(run=callback)
        command.add_argument("log", type=Path)
        if name == "push":
            command.add_argument("host")
            command.add_argument("destination")
            command.add_argument("--remote-script", default="scripts/spectator.py")
        elif name == "serve":
            command.add_argument("--port", type=int, default=8080)
    args = parser.parse_args()
    args.run(args)
