"""Check the opt-in loopback viewer while a real CLI session waits on stdin."""
from http.client import HTTPConnection
import base64
import json
from pathlib import Path
import re
import selectors
import subprocess
import sys
import tempfile

cli = Path(sys.argv[1]).resolve()
rom = Path(__file__).resolve().parents[1] / "site/sunset.gba"
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    with subprocess.Popen(
        [cli, "session", rom, "--spectate", "--record", "run.txt"],
        cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    ) as proc:
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(proc.stderr, selectors.EVENT_READ)
                output = b""
                while not (match := re.search(rb"http://127.0.0.1:(\d+)/", output)):
                    assert selector.select(20), output
                    data = proc.stderr.read1()
                    assert data, output
                    output += data
            port = int(match[1])

            def fetch(path, expected=200, method="GET"):
                conn = HTTPConnection("127.0.0.1", port, timeout=5)
                try:
                    conn.request(method, path)
                    response = conn.getresponse()
                    body = response.read()
                    assert response.status == expected, (path, response.status, body[:100])
                    return body
                finally:
                    conn.close()

            def command(line):
                proc.stdin.write((line + "\n").encode())
                proc.stdin.flush()
                with selectors.DefaultSelector() as selector:
                    selector.register(proc.stdout, selectors.EVENT_READ)
                    assert selector.select(15), line
                result = proc.stdout.readline()
                assert result.startswith(b"ok "), (line, result)
                return result

            def state():
                return json.loads(fetch("/session.json"))

            assert b"Agent activity" in fetch("/")
            fetch("/game.gba", 404)
            fetch("/../run.txt", 404)
            fetch("/session.json", 405, "POST")
            start = state()
            assert start["frame"] == 0 and start["game"] == "sunset" and start["events"] == []
            assert fetch("/session.json?since=" + str(start["revision"]), 204) == b""
            command("step 4 Right A")
            command("checkpoint ridge")
            command("screen active.png")
            command("say Checking <left> & right")
            command("explore 2 Left | 3 Right")
            command("candidate 1 screen first.png")
            command("candidate 1 map mark hill 0 0 First ledge")
            pending = state()
            assert pending["frame"] == 4 and pending["buttons"] == 17
            assert pending["first"] == 0 and pending["latest"] == 1
            assert pending["events"][1] == {"frame": 4, "text": "Checking <left> & right", "commentary": True}
            assert pending["map"][0]["origin"]["candidate"] == 1
            assert pending["count"] == 2 and pending["candidates"][0]["inputs"] == "2 Left"
            assert base64.b64decode(pending["image"]) == (root / "active.png").read_bytes()
            assert base64.b64decode(pending["candidates"][0]["image"]) == (root / "first.png").read_bytes()
            command("commit 1")
            chosen = state()
            assert chosen["frame"] == 6 and chosen["buttons"] == 32 and not chosen["candidates"]
            assert chosen["image"] == pending["candidates"][0]["image"]
            command("restore ridge")
            assert state()["frame"] == 4
            command("act 10 A, 2 Right")
            live = state()
            samples = json.loads(fetch("/playback.json?from=0"))
            assert [s["id"] for s in samples] == list(range(8))
            assert [s["frame"] for s in samples] == [0, 4, 6, 4, 8, 12, 14, 16]
            assert [s["buttons"] for s in samples[4:]] == [1, 1, 1, 16]
            assert samples[1]["image"] == samples[3]["image"] == pending["image"]
            assert samples[2]["image"] == chosen["image"]
            assert samples[-1]["image"] == live["image"]
            assert json.loads(fetch("/playback.json?from=5")) == samples[5:]
            fetch("/playback.json?from=8", 204)
            assert state() == live
            for i in range(14):
                command(f"say Message {i}")
            assert [e["text"] for e in state()["events"]] == [
                f"Message {i}" for i in range(13, 1, -1)
            ]
            assert state()["latest"] == 7
            command("step 100 none")
            assert len(json.loads(fetch("/playback.json?from=0"))) == 24
            assert json.loads(fetch("/playback.json?from=24"))[-1]["frame"] == 116
            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            assert proc.wait(timeout=10) == 0, proc.stderr.read()
            assert (root / "run.txt").read_text().splitlines()[2:-1] == [
                "step 4 Right A", "checkpoint ridge", "step 2 Left", "restore ridge",
                "step 10 A", "step 2 Right", "step 100 none",
            ]
        finally:
            if proc.poll() is None:
                proc.kill()
