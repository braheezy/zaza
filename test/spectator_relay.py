"""Exercise the real sender and receiver with a local stand-in for SSH."""
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

cli = Path(sys.argv[1]).resolve()
repo = Path(__file__).resolve().parents[1]
script = repo / "scripts/spectator.py"
rom = repo / "site/sunset.gba"


def run(*args, **options):
    return subprocess.Popen([sys.executable, script, *args], **options)


def fetch(path, status=200):
    conn = HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request("GET", path)
        response = conn.getresponse()
        assert response.status == status, (path, response.status)
        return response.read()
    finally:
        conn.close()


def wait_size(target, size):
    deadline = time.monotonic() + 10
    while not target.exists() or target.stat().st_size < size:
        assert time.monotonic() < deadline, "timed out waiting for receiver"
        time.sleep(0.02)


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    ssh = root / "ssh"
    ssh.write_text('#!/bin/sh\n[ "$1 $2 $3" = "-T -- local" ] || exit 1\nexec sh -c "$4"\n')
    ssh.chmod(0o700)
    env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ["PATH"])
    log = root / "play.ndjson"
    remote = root / "received events.ndjson"
    args = ["push", log, "local", remote, "--remote-script", script]
    server = run("serve", remote, "--port", "0", stdout=subprocess.PIPE)
    game = subprocess.Popen([cli, "session", rom, "--spectator-log", log],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    sender = None
    try:
        port = int(server.stdout.readline().strip().split(b":")[-1].rstrip(b"/"))
        fetch("/session.json", 204)
        assert b"Agent activity" in fetch("/")
        fetch("/play.ndjson", 404)

        def command(line):
            game.stdin.write((line + "\n").encode())
            game.stdin.flush()
            assert game.stdout.readline().startswith(b"ok ")

        command("step 5 A")
        command("say Taking the left path")
        command("explore 2 Left | 2 Right")
        command("candidate 1 map mark trail 0 0 Fork")
        # Simulate a disconnect in the middle of a line.
        remote.write_bytes(log.read_bytes()[:-12])
        partial = json.loads(fetch("/session.json"))
        assert not partial["map"] and partial["count"] == 2
        sender = run(*args, env=env)
        wait_size(remote, log.stat().st_size)
        live = json.loads(fetch("/session.json"))
        assert live["map"][0]["value"] == "Fork" and not live["ended"]
        fetch("/session.json?since=" + str(live["revision"]), 204)
        command("commit 1")
        game.stdin.write(b"quit\n")
        game.stdin.flush()
        assert game.wait(timeout=10) == sender.wait(timeout=10) == 0
        assert log.read_bytes() == remote.read_bytes()
        final = json.loads(fetch("/session.json"))
        assert final["ended"] and final["first"] == 0 and final["frame"] == 7
        samples = json.loads(fetch("/playback.json?from=0"))
        assert [s["frame"] for s in samples] == [0, 4, 5, 5, 5, 5, 7]
        assert samples[3]["context"]["events"][0]["text"] == "Taking the left path"
        assert not samples[3]["context"]["map"] and samples[3]["holdMs"] > 0
        assert samples[5]["context"]["count"] == 2
        assert samples[6]["image"] == samples[5]["context"]["candidates"][0]["image"]
        assert samples[6]["context"]["count"] == 0
        assert json.loads(fetch("/playback.json?from=1"))[0]["context"]["events"] == []
        assert run(*args, env=env).wait(timeout=10) == 0
        original = remote.read_bytes()
        log.write_bytes(original.replace(b"Taking", b"Trying"))
        with run(*args, env=env, stderr=subprocess.PIPE) as mismatch:
            assert b"different session" in mismatch.communicate(timeout=10)[1]
            assert mismatch.returncode != 0 and remote.read_bytes() == original
    finally:
        for process in (server, game, sender):
            if process is not None and process.poll() is None:
                process.kill()
                process.wait()
