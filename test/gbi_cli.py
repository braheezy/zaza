"""Exercise GBI conversion and agent handoff with a disposable GBA loop."""
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile

cli = Path(sys.argv[1]).resolve()


def run(*args, commands=None, error=None):
    result = subprocess.run([cli, *args], cwd=root, text=True, input=commands,
                            capture_output=True, timeout=20)
    if error:
        assert result.returncode and error in result.stderr and not result.stdout, result
    else:
        assert result.returncode == 0, result.stderr
    return result.stdout


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    log = "00000030 0000\r\n00000074 0011\r\n00000142 0000\r\n"
    (root / "movie.txt").write_bytes(log.encode())
    with zipfile.ZipFile(root / "movie.zip", "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("GBI/gbisr.cli", "--movie=movie.txt")
        archive.writestr("GBI/movie.txt", log)
    for name in ("movie.txt", "movie.zip"):
        assert run("import-gbi", name) == "step 1 none\nstep 3 a right\nstep 1 none\n"
        prefix = run("import-gbi", name, "--frames", "3")
        assert prefix == "step 1 none\nstep 2 a right\n"
    (root / "loop.gba").write_bytes(bytes.fromhex("feffffea") * 64)
    commands = prefix + "checkpoint fork\nstep 2 B\nrestore fork\nstep 1 Start\nquit\n"
    assert "error" not in run("session", "loop.gba", "--record", "route.txt", commands=commands)
    assert run("export-movie", "loop.gba", "route.txt", "route.movie") == "ok 4\n"
    assert (root / "route.movie").read_text().splitlines()[4:8] == ["000", "011", "011", "008"]
    for row, error in [("00000030 0001", "InvalidGbiOrder"),
                       ("00000080 0000", "OffGridGbiTime"),
                       ("00000074 0400", "UnsupportedGbiButtons"),
                       ("00000074 00_X", "InvalidGbiRow")]:
        (root / "bad.txt").write_text("00000030 0000\n" + row)
        run("import-gbi", "bad.txt", "--frames", "1", error=error)
    with zipfile.ZipFile(root / "movie.zip", "a") as archive:
        archive.writestr("another.txt", log)
    run("import-gbi", "movie.zip", error="AmbiguousGbiMovie")

    run("bundle-gbi", "loop.gba", "movie.txt", "preview.zip", "--frames", "3")
    with zipfile.ZipFile(root / "preview.zip") as archive:
        lines = archive.read("recording.zaza-session").decode().splitlines()
        assert lines[2:5] == ["step 1 none", "step 1 a right", "step 1 a right"]
        assert lines[5].startswith("end 3 ")
    run("bundle-gbi", "loop.gba", "movie.txt", "preview.zip", error="PathAlreadyExists")
    run("replay-bundle", "preview.zip", "--rom", "loop.gba")

    (root / "shoulders.txt").write_text("00000030 0100\n00000074 0200\n")
    assert run("import-gbi", "shoulders.txt") == "step 1 l\nstep 1 r\n"
    run("import-gbi", "shoulders.txt", "--frames", "3", error="InvalidFrameCount")
    assert run("import-gbi", "movie.txt", "--frames", "7").endswith("step 3 none\n")
