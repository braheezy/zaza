"""Exercise BizHawk GBA movie conversion through the normal replay entry point."""
from pathlib import Path
import hashlib
import json
import subprocess
import sys
import tempfile
import zipfile

cli = Path(sys.argv[1]).resolve()


def run(*args, error=None):
    result = subprocess.run([cli, *args], cwd=root, text=True,
                            capture_output=True, timeout=30)
    if error:
        assert result.returncode and error in result.stderr and not result.stdout, result
    else:
        assert result.returncode == 0, result.stderr
    return result.stdout


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    rom = bytes.fromhex("feffffea") * 64
    (root / "loop.gba").write_bytes(rom)
    digest = hashlib.sha1(rom).hexdigest().upper()
    header = (f"MovieVersion BizHawk v2.0\r\nemuVersion 1.11.6\r\nPlatform GBA\r\n"
              f"GameName Loop test\r\nAuthor Fixture Author\r\nSHA1 {digest}\r\n"
              "Core VBA-Next\r\nGBA_Firmware_Bios 300C20DF6731A33952DED8C436F7F186D25D3492\r\n")
    # The digital controls are reordered and placed in different groups to
    # verify that decoding follows LogKey rather than a fixed mnemonic layout.
    key = "LogKey:#Tilt X|Tilt Y|Tilt Z|Light Sensor|Power|#R|B|Up|Start|L|A|Select|Down|Left|Right|"
    rows = ["|    0,    0,    0,  100,.|..........|",
            "|    0,    0,    0,    0,.|r.U.LAs..R|",
            "|    0,    0,    0,  100,.|.B.S...DL.|",
            "|    0,    0,    0,  100,.|..........|"]
    sync = {"o": {"SkipBios": True, "RTCUseRealTime": True,
                  "RTCInitialTime": "2010-01-01T00:00:00"}}

    def movie(name="movie.bk2", metadata=header, layout=key, inputs=rows,
              settings=sync, extra=None):
        with zipfile.ZipFile(root / name, "w", zipfile.ZIP_DEFLATED) as archive:
            archive.writestr("Header.txt", metadata)
            archive.writestr("Input Log.txt", "\ufeff[Input]\r\n" + layout + "\r\n"
                             + "\r\n".join(inputs) + "\r\n[/Input]\r\n")
            archive.writestr("SyncSettings.json", json.dumps(settings))
            if extra:
                archive.writestr(extra, b"not a native Zaza state")

    movie()
    run("bundle-bk2", "loop.gba", "movie.bk2", "watch.zip")
    with zipfile.ZipFile(root / "watch.zip") as archive:
        lines = archive.read("recording.zaza-session").decode().splitlines()
        assert lines[2:6] == ["step 1 none", "step 1 a select right up r l",
                              "step 1 b start left down", "step 1 none"], lines
        assert lines[6].startswith("end 4 ")
        source = json.loads(archive.read("diagnostic.json"))["source_movie"]
        assert source["core"] == "VBA-Next" and source["author"] == "Fixture Author"
        assert source["original_frames"] == source["imported_frames"] == 4
        assert source["boot"] == "cartridge" and not source["bios_matches"]
        assert not source["source_synchronization_verified"]
    assert json.loads(run("replay-bundle", "watch.zip", "--rom", "loop.gba"))["frames"] == 4
    run("bundle-bk2", "loop.gba", "movie.bk2", "watch.zip", error="PathAlreadyExists")
    run("bundle-bk2", "loop.gba", "movie.bk2", "prefix.zip", "--frames", "2")
    assert json.loads(run("inspect-replay", "prefix.zip"))["frames"] == 2
    run("bundle-bk2", "loop.gba", "movie.bk2", "bad.zip", "--frames", "5", error="InvalidFrameCount")

    movie("mgba.bk2", header.replace("VBA-Next", "mGBA"),
          layout="LogKey:#Up|Down|Left|Right|Start|Select|B|A|L|R|Power|",
          inputs=["|...........|", "|...R...Alr.|"])
    run("bundle-bk2", "loop.gba", "mgba.bk2", "mgba.zip", "--skip-bios")
    with zipfile.ZipFile(root / "mgba.zip") as archive:
        assert archive.read("recording.zaza-session").decode().splitlines()[3] == "step 1 a right r l"
        assert json.loads(archive.read("diagnostic.json"))["source_movie"]["boot"] == "cartridge"
    run("bundle-bk2", "loop.gba", "mgba.bk2", "mgba-boot.zip", "--frames", "1")
    with zipfile.ZipFile(root / "mgba-boot.zip") as archive:
        assert json.loads(archive.read("diagnostic.json"))["source_movie"]["boot"] == "bios"

    for name, metadata, layout, frames, settings, extra, error in [
        ("wrong-rom", header.replace(digest, "0" * 40), key, rows, sync, None, "Bk2RomMismatch"),
        ("state", header + "StartsFromSavestate True\n", key, rows, sync, None, "UnsupportedBk2StartingState"),
        ("state-member", header, key, rows, sync, "Core.bin", "UnsupportedBk2StartingState"),
        ("save-start", header + "StartsFromSaveRam True\n", key, rows, sync, None, "UnsupportedBk2StartingState"),
        ("power", header, key, [rows[0].replace(",.|", ",P|")], sync, None, "UnsupportedBk2PowerReset"),
        ("subframe", header, key.replace("Tilt X|", "Input Length|Tilt X|"), rows, sync, None, "UnsupportedBk2Subframe"),
        ("bad-input", header, key, [rows[0][:-2] + "|"], sync, None, "InvalidBk2Input"),
        ("other-platform", header.replace("Platform GBA", "Platform GB"), key, rows, sync, None, "UnsupportedBk2Platform"),
    ]:
        movie(name + ".bk2", metadata, layout, frames, settings, extra)
        run("bundle-bk2", "loop.gba", name + ".bk2", "bad.zip", error=error)
        assert not (root / "bad.zip").exists()
