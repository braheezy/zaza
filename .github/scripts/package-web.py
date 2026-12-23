"""Build standalone CLI and ROM-free static player downloads from a Zig prefix."""
from pathlib import Path
import sys
import tarfile
import zipfile

prefix, out = map(Path, sys.argv[1:3])
platform = sys.argv[3]
out.mkdir(parents=True, exist_ok=True)
name = "zaza-cli-" + platform
with tarfile.open(out / (name + ".tar.gz"), "w:gz") as tar:
    tar.add(prefix / "bin/zaza-cli", arcname=name + "/zaza-cli")
    tar.add(prefix / "share/licenses", arcname=name + "/licenses")

# Only one runner publishes this target-independent archive. Never glob web/
# because a local build directory can contain a developer's private game.gba.
if platform == "linux-x86_64":
    with zipfile.ZipFile(out / "zaza-web.zip", "w", zipfile.ZIP_DEFLATED) as archive:
        for file in ("index.html", "zaza.mjs", "zaza.wasm", "LICENSE", "NOTICE", "THIRD_PARTY_NOTICES"):
            archive.write(prefix / "web" / file, file)
