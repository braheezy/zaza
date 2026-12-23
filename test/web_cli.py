"""Smoke-test the release downloads and CLI in a directory without Zig sources."""
from http.client import HTTPConnection
from pathlib import Path
import re
import selectors
import subprocess
import sys
import tempfile
import zipfile

downloads = Path(sys.argv[1]).resolve()
name = "zaza-cli-" + sys.argv[2]
assets = {"index.html", "zaza.mjs", "zaza.wasm", "LICENSE", "NOTICE", "THIRD_PARTY_NOTICES"}
rom = (Path(__file__).resolve().parents[1] / "site/sunset.gba").read_bytes()
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    subprocess.run(["tar", "-xzf", downloads / (name + ".tar.gz"), "-C", root], check=True)
    cli = root / name / "zaza-cli"
    assert (cli.parent / "licenses/THIRD_PARTY_NOTICES").is_file()

    def run(*args, ok=True):
        result = subprocess.run([cli, "web", *args], cwd=root, capture_output=True, timeout=30)
        assert (result.returncode == 0) == ok, result.stderr

    (root / "Sunset.gba").write_bytes(rom)
    run("Sunset.gba")
    game = root / "Sunset"
    assert {p.name for p in game.iterdir()} == assets | {"game.gba"}
    assert (game / "game.gba").read_bytes() == rom
    assert (game / "zaza.wasm").read_bytes().startswith(b"\0asm")
    assert "<title>Sunset</title>" in (game / "index.html").read_text()
    run("Sunset.gba", "--title", "Changed", ok=False)
    assert "<title>Sunset</title>" in (game / "index.html").read_text()
    run("Sunset.gba", "--output", "dist/My game", "--title", "A & B </title>", "--zip")
    with zipfile.ZipFile(root / "dist/My game.zip") as z:
        assert set(z.namelist()) == assets | {"game.gba"}
        assert b"<title>A &amp; B &lt;/title&gt;</title>" in z.read("index.html")
        for item in assets - {"index.html"} | {"game.gba"}:
            assert z.read(item) == (game / item).read_bytes()
    run("Sunset.gba", "--zip", "--output", "dist/My game.zip", ok=False)
    run("Sunset.gba", "--output", ok=False)
    (root / "bad.gba").write_bytes(b"")
    run("bad.gba", ok=False)
    assert not (root / "bad").exists()

    if sys.argv[2] == "linux-x86_64":
        with zipfile.ZipFile(downloads / "zaza-web.zip") as z:
            assert set(z.namelist()) == assets
            assert z.testzip() is None
            assert z.read("zaza.wasm") == (game / "zaza.wasm").read_bytes()

    proc = subprocess.Popen([cli, "web", "Sunset.gba", "--output", "public/", "--serve"],
                            cwd=root, stderr=subprocess.PIPE)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(proc.stderr, selectors.EVENT_READ)
            output = b""
            while not re.search(rb"http://127.0.0.1:(\d+)/", output):
                assert selector.select(15), output
                data = proc.stderr.read1()
                assert data, output
                output += data
        port = int(re.search(rb"http://127.0.0.1:(\d+)/", output)[1])
        (root / "public/private").write_bytes(b"private")
        for path, mime in [("/", "text/html"), ("/zaza.wasm", "application/wasm"),
                           ("/zaza.mjs", "text/javascript"), ("/game.gba", "application/octet-stream"),
                           ("/private", None), ("/../Sunset.gba", None)]:
            conn = HTTPConnection("127.0.0.1", port, timeout=10)
            conn.request("GET", path)
            response = conn.getresponse()
            if mime:
                assert response.status == 200 and response.headers.get_content_type() == mime
                assert response.read() == (game / (path[1:] or "index.html")).read_bytes()
            else:
                assert response.status == 404
            conn.close()
    finally:
        proc.terminate()
        proc.wait(timeout=10)
