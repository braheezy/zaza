"""Compare two localhost peers to one local cable with the same guest inputs."""
from pathlib import Path
import select
import socket
import time
import subprocess
import sys
import tempfile

from link_checkpoint import cartridge


def peers(root, paths, commands, mismatch=None, expected=(1, 5, 5, 5)):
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
                assert stdout.splitlines() == [f"ok {n}" for n in expected], stdout
    finally:
        if host.poll() is None:
            host.kill()
            host.wait()


def script(first, second, prefix):
    return (f"step 1 {first}\nstep 4 {second}\nscreen 1 {prefix}1.bmp\n"
            f"screen 2 {prefix}2.bmp\nquit\n")


def timed(root, paths, delay):
    (root / "one.txt").write_text("0 A\n13 Right\n")
    (root / "two.txt").write_text("0 B\n13 Start\n")
    def commands(name):
        return (f"play 63 {delay} {name}.txt\nscreen 1 {name}1.bmp\n"
                f"screen 2 {name}2.bmp\nstep 1 none\nquit\n")
    start = time.monotonic()
    peers(root, paths, [commands("one"), commands("two")],
          expected=[63 + delay] * 3 + [64 + delay])
    elapsed = time.monotonic() - start
    assert elapsed >= (63 + delay) / 60 - 0.02, elapsed
    print(f"delay {delay}, {elapsed:.3f}s including launch")
    warmup = f"step {delay} none | none\n" if delay else ""
    local = (warmup + "step 13 A | B\nstep 50 Right | Start\n"
             "screen 1 ref1.bmp\nscreen 2 ref2.bmp\nquit\n")
    subprocess.run([cli, "link", *paths], cwd=root, check=True, timeout=10,
                   input=local, text=True, capture_output=True)
    for i in (1, 2):
        images = [root / f"{name}{i}.bmp" for name in ("one", "two", "ref")]
        assert len({path.read_bytes() for path in images}) == 1, (delay, i)
        for path in images:
            path.unlink()


def simulated_peer(root, paths, behavior):
    # Echo negotiation and vary the delivery of numbered input packets.
    with socket.socket() as server:
        server.bind(("127.0.0.1", 0))
        server.listen()
        server.settimeout(10)
        args = [cli, "netplay", "join", "127.0.0.1", str(server.getsockname()[1]), *paths]
        guest = subprocess.Popen(args, cwd=root, stdin=subprocess.PIPE,
                                 stderr=subprocess.PIPE, text=True)
        try:
            with server.accept()[0] as conn:
                conn.settimeout(10)
                def receive(size):
                    data = bytearray()
                    while len(data) < size:
                        block = conn.recv(size - len(data))
                        assert block, (size, len(data), guest.stderr.read())
                        data.extend(block)
                    return data

                guest.stdin.write("play 10 2\nscreen 1 jitter.bmp\nquit\n")
                guest.stdin.flush()
                for size in (40, 14, 32):
                    data = receive(size)
                    assert len(data) == size
                    conn.sendall(data)
                if behavior in ("jitter", "recover", "diverge"):
                    for i in range(5):
                        # Wait for two inputs before replying. A per-frame
                        # request/response implementation would deadlock here.
                        pair = receive(20)
                        assert len(pair) == 20
                        time.sleep([0.004, 0.011, 0.045, 0.002, 0.008][i])
                        conn.sendall(pair)
                    original = receive(32)
                    if behavior == "jitter":
                        conn.sendall(original)
                    else:
                        different = bytearray(original)
                        different[0] ^= 1
                        conn.sendall(different)
                        replay = receive(32)
                        assert replay == original
                        conn.sendall(replay if behavior == "recover" else different)
                elif behavior == "disconnect":
                    conn.shutdown(socket.SHUT_RDWR)
                _, err = guest.communicate(timeout=9)
                if behavior in ("jitter", "recover"):
                    if behavior == "recover":
                        assert "Netplay recovered at frame 12" in err, err
                    assert guest.returncode == 0, err
                    subprocess.run([cli, "link", *paths], cwd=root, check=True, timeout=10,
                                   input="step 12 none | none\nscreen 1 idle.bmp\nquit\n",
                                   text=True, capture_output=True)
                    assert (root / "idle.bmp").read_bytes() == (root / "jitter.bmp").read_bytes()
                else:
                    reason = {"stall": "NetplayTimeout", "disconnect": "NetplayDisconnected",
                              "diverge": "NetplayRecoveryFailed"}[behavior]
                    assert guest.returncode and reason in err, err
        finally:
            if guest.poll() is None:
                guest.kill()
                guest.wait()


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
            peers(root, paths, ["play 4 0\n", "play 4 1\n"], "Step")
            for delay in (0, 3, 8):
                timed(root, paths, delay)
            for behavior in ("jitter", "recover", "diverge", "disconnect", "stall"):
                with tempfile.TemporaryDirectory(dir=root) as session:
                    simulated_peer(Path(session), paths, behavior)
