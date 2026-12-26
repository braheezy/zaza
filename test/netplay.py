"""Compare two localhost peers to one local cable with the same guest inputs."""
from pathlib import Path
import select
import subprocess
import sys
import tempfile

from link_checkpoint import cartridge


def peers(root, paths, commands, mismatch=None):
    base = [cli, "netplay"]
    opts = dict(cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, text=True)
    host = subprocess.Popen([*base, "host", "127.0.0.1", "0", *paths], **opts)
    try:
        assert select.select([host.stderr], [], [], 10)[0], "listener timeout"
        line = host.stderr.readline().strip()
        assert "Netplay listening" in line, line
        port = line.rsplit(":", 1)[1]
        host.stdin.write(commands[0])
        host.stdin.flush()
        guest = subprocess.run([*base, "join", "127.0.0.1", port,
                                *(paths[::-1] if mismatch == "Config" else paths)],
                               cwd=root, input=commands[1], capture_output=True,
                               text=True, timeout=10)
        out, err = host.communicate(timeout=10)
        for code, stdout, stderr in [(host.returncode, out, err),
                                     (guest.returncode, guest.stdout, guest.stderr)]:
            if mismatch:
                assert code and f"Netplay{mismatch}Mismatch" in stderr, stderr
            else:
                assert code == 0, stderr
                assert stdout.splitlines() == ["ok 1", "ok 5", "ok 5", "ok 5"], stdout
    finally:
        if host.poll() is None:
            host.kill()
            host.wait()


def script(first, second, prefix):
    return (f"step 1 {first}\nstep 4 {second}\nscreen 1 {prefix}1.bmp\n"
            f"screen 2 {prefix}2.bmp\nquit\n")


cli = Path(sys.argv[1]).resolve()
for mode in ("normal8", "normal32", "multi"):
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        paths = [root / f"{i}.gba" for i in range(2)]
        for i, path in enumerate(paths):
            path.write_bytes(cartridge(i, 2, mode))
        subprocess.run([cli, "link", *paths], cwd=root, check=True, timeout=10,
                       input=script("A | B", "Right | Start", "local"), text=True)
        peers(root, paths, [script("A", "Right", "host"), script("B", "Start", "guest")])
        for i in (1, 2):
            assert len({(root / f"{name}{i}.bmp").read_bytes()
                        for name in ("host", "guest", "local")}) == 1, (mode, i)
        if mode == "multi":
            peers(root, paths, ["quit\n", "quit\n"], "Config")
            peers(root, paths, ["step 1 A\n", "step 2 B\n"], "Step")
