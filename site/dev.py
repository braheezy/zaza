"""Local-only copy editor. Published pages never include this server or its script."""
import hashlib
from html import escape
from html.parser import HTMLParser
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import sys
from tempfile import NamedTemporaryFile
from threading import Lock
from urllib.parse import urlsplit

import guide

out = guide.site.parent / "zig-out/pages/web"
lock = Lock()


def revision(text):
    return hashlib.sha256(text.encode()).hexdigest()


def marker(key, text):
    return f'<span data-copy="{escape(key)}">{text}</span>'


class Copy(HTMLParser):
    """Locate source text without reserializing tags, attributes or whitespace."""
    def __init__(self, source):
        super().__init__()
        self.source = source
        self.lines = [0]
        for line in source.splitlines(keepends=True):
            self.lines.append(self.lines[-1] + len(line))
        self.ranges = []
        self.skip = None
        self.feed(source)
        self.close()

    def handle_starttag(self, tag, attrs):
        if tag in ("head", "script", "style") or dict(attrs).get("id") in (
            "touch", "pause", "mute", "status", "credit", "title", "speed-data", "game-filter"
        ):
            self.skip = tag

    def handle_endtag(self, tag):
        if tag == self.skip:
            self.skip = None

    def handle_data(self, data):
        if self.skip or not data.strip() or data.strip() in ("$heading", "$content", "$topics", "$pager"):
            return
        line, column = self.getpos()
        start = self.lines[line - 1] + column
        # HTMLParser decodes entities. Locate the original bytes up to the next tag.
        raw = self.source[start:].split("<", 1)[0]
        self.ranges.append((start + len(raw) - len(raw.lstrip()), start + len(raw.rstrip())))

    def annotate(self, name):
        text = self.source
        for index in reversed(range(len(self.ranges))):
            start, end = self.ranges[index]
            text = text[:start] + marker(f"{name}:{index}", text[start:end]) + text[end:]
        return text


def page(slug):
    versions = {}

    def source(name):
        text = guide.read(name)
        versions[name] = revision(text)
        return Copy(text).annotate(name)

    if slug == "index":
        html = guide.home(source("index.html"))
    else:
        raw = guide.read("guide.json")
        groups = json.loads(raw)
        if not any(slug in group["pages"] for group in groups.values()):
            return None
        versions["guide.json"] = revision(raw)
        html = guide.render(slug, groups, source, lambda key, text: marker("guide.json:" + key, escape(text)))
    script = f'<script src="/_copy.js" data-versions=\'{json.dumps(versions)}\'></script>'
    return html.replace("</body>", script + "</body>")


def save(data):
    name, key = data["key"].rsplit(":", 1)
    value = data["text"].strip()
    if not value:
        raise ValueError
    groups = json.loads(guide.read("guide.json"))
    allowed = {"guide.html", "index.html", "guide.json"}
    allowed.update(f"guide/{slug}.html" for group in groups.values() for slug in group["pages"])
    if name not in allowed:
        raise ValueError
    path = guide.site / name
    old = guide.read(name)
    if revision(old) != data["revision"]:
        return None
    if name == "guide.json":
        if key in groups:
            groups[key]["label"] = value
        else:
            entries = next((g["pages"] for g in groups.values() if key in g["pages"]), None)
            if entries is None:
                raise ValueError
            entries[key] = value
        new = json.dumps(groups, ensure_ascii=False, indent=2) + "\n"
    else:
        start, end = Copy(old).ranges[int(key)]
        text = escape(value, quote=False)
        if name == "guide.html":
            text = text.replace("$", "&#36;")
        new = old[:start] + text + old[end:]
    with NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, delete=False) as tmp:
        tmp.write(new)
    staged = Path(tmp.name)
    staged.chmod(path.stat().st_mode)
    if guide.read(name) != old:
        staged.unlink()
        return None
    staged.replace(path)
    return revision(new)


class Preview(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(out), **kwargs)

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        super().end_headers()

    def respond(self, status, text, mime="text/plain"):
        body = text.encode()
        self.send_response(status)
        self.send_header("Content-Type", mime + "; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/benchmarks.html":
            return self.respond(200, guide.benchmarks(), "text/html")
        if path == "/benchmarks.csv":
            return self.respond(200, guide.read("benchmarks.csv"), "text/csv")
        if path == "/_copy.js":
            return self.respond(200, guide.read("dev.js"), "text/javascript")
        if path == "/" or path.endswith(".html"):
            html = page("index" if path == "/" else path[1:-5])
            if html is not None:
                return self.respond(200, html, "text/html")
        super().do_GET()

    def do_POST(self):
        port = self.server.server_port
        host = self.headers.get("Host")
        if (self.path != "/_copy" or host not in (f"127.0.0.1:{port}", f"localhost:{port}")
                or self.headers.get("Origin") != "http://" + host
                or self.headers.get_content_type() != "application/json"):
            return self.send_error(403)
        try:
            size = int(self.headers.get("Content-Length", 0))
            if not 0 < size <= 65536:
                raise ValueError
            data = json.loads(self.rfile.read(size))
            with lock:
                version = save(data)
        except (ValueError, KeyError, IndexError, AttributeError, TypeError):
            return self.respond(400, "Invalid edit")
        except OSError:
            return self.respond(500, "Could not write the source file")
        if not version:
            return self.respond(409, "Source changed. Copy your edit and reload.")
        self.respond(200, version)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Preview)
    print(f"Local editor: http://127.0.0.1:{server.server_port}/")
    server.serve_forever()
