"""Build standalone guide pages with shared navigation."""
import csv
from html import escape
import json
from math import isfinite
from pathlib import Path
import re
from statistics import mean
from string import Template
import sys

site = Path(__file__).resolve().parent


def read(name):
    return (site / name).read_text(encoding="utf-8")


def highlight(page):
    # Prism 1.30.0. Load dependencies before the grammars that use them.
    components = {
        "core": "zLRFO4dwowZvh8kzutOb5AWhH7f39HeJp+N7PtHF1SQtTBnifRx0AtmvTYs3F4YV",
        "bash": "9WmlN8ABpoFSSHvBGGjhvB3E/D8UkNB9HpLJjBQFC2VSQsM1odiQDv4NbEo+7l15",
        "zig": "hfKbQvZOs3De+h5yVoNm7G2egzAnaLYttrg9wRunNm4sTmrpM06EATFxHtXEZS2J",
        "clike": "7LHwxHIDSHTBleLmgDWZbC/IMJsfYfFVOihKhvsrxYW4j47YQcRwZja4ToFE3bA8",
        "javascript": "D44bgYYKvaiDh4cOGlj1dbSDpSctn2FSUj118HZGmZEShZcO2v//Q5vvhNy206pp",
    }
    languages = set(re.findall(r'<code class="language-([a-z]+)">', page))
    if not languages:
        return page
    if "javascript" in languages:
        languages.add("clike")
    scripts = [
        f'<script defer data-manual crossorigin="anonymous" integrity="sha384-{digest}" '
        f'src="https://cdn.jsdelivr.net/npm/prismjs@1.30.0/components/prism-{name}.min.js"></script>'
        for name, digest in components.items() if name == "core" or name in languages
    ]
    scripts.append('<script defer src="highlight.js"></script>')
    return page.replace("</head>", "\n".join(scripts) + "\n</head>")


def tutorial():
    return (site.parent / "examples/sdl3/tutorial.zig").read_text(encoding="utf-8")


def player_walkthrough(content):
    # Each marker gives the first line of the next excerpt. Keep all lines
    # between markers so the reader can assemble the file in order.
    code = tutorial()
    markers = list(re.finditer(r"<!-- zig: (.+?) -->", content))
    starts = [code.index(m[1]) for m in markers] + [len(code)]
    if starts[0] != 0 or starts != sorted(set(starts)):
        raise ValueError("Tutorial excerpts must follow tutorial.zig in order")
    for marker, start, end in zip(markers, starts, starts[1:]):
        excerpt = escape(code[start:end].rstrip(), quote=False)
        content = content.replace(marker[0], f'<pre class="excerpt"><code class="language-zig">{excerpt}</code></pre>')
    return content.replace("<!-- tutorial source -->", escape(code, quote=False))


def benchmarks():
    games = {}
    versions = set()
    with (site / "benchmarks.csv").open(encoding="utf-8", newline="") as stream:
        rows = csv.reader(stream)
        if next(rows) != ["rom", "Zaza", "mGBA", "NanoBoyAdvance", "mGBA version"]:
            raise ValueError("Unexpected benchmark columns")
        for name, zaza, mgba, nba, version in rows:
            scores = [None if v in ("", "FAILED") else float(v) for v in (zaza, mgba, nba)]
            if not version or not name or name in games or any(v <= 0 or not isfinite(v) for v in scores if v is not None):
                raise ValueError(f"Invalid benchmark for {name}")
            games[name] = scores + [not nba]
            versions.add(version)
    sales = {}
    with (site / "sales.csv").open(encoding="utf-8", newline="") as stream:
        for row in csv.DictReader(stream):
            units = int(row["units"])
            for name in filter(None, (row["rom"], row["paired_rom"])):
                if name not in games or name in sales or units <= 0:
                    raise ValueError(f"Invalid sales entry for {name}")
                sales[name] = (units, bool(row["paired_rom"]))
    for name, scores in games.items():
        scores.extend(sales.get(name, (None, False)))
    data = json.dumps(games, separators=(",", ":")).replace("<", r"\u003c")
    with (site / "memory.csv").open(encoding="utf-8", newline="") as stream:
        rows = csv.reader(stream)
        header = next(rows)
        if (len(header) != 3 or header[:2] != ["rom", "Zaza peak RSS bytes"]
                or not re.fullmatch(r"mGBA \S+ peak RSS bytes", header[2])):
            raise ValueError("Unexpected memory columns")
        peaks = {}
        for name, zaza, mgba in rows:
            pair = int(zaza), int(mgba)
            if not name or name in peaks or min(pair) <= 0 or Path(name).stem not in games:
                raise ValueError(f"Invalid memory sample for {name}")
            peaks[name] = pair
    if len(peaks) != 30:
        raise ValueError("Expected 30 paired memory samples")
    zaza, mgba = (mean(values) / 2**20 for values in zip(*peaks.values()))
    summary = "".join(
        f'<div><span>{name}</span><strong>{value:.2f} MiB</strong>'
        f'<div class="track"><i style="width:{value / max(zaza, mgba):.2%}"></i></div></div>'
        for name, value in (("Zaza", zaza), (escape(header[2].removesuffix(" peak RSS bytes")), mgba))
    )
    latest = max(versions, key=lambda v: tuple(map(int, re.findall(r"\d+", v))))
    label = escape(latest) if len(versions) == 1 else f"(latest {escape(latest)})"
    return (read("benchmarks.html").replace("<!-- fps version -->", label)
            .replace("<!-- memory -->", summary).replace("<!-- results -->", data))


def home(template):
    speed = json.loads(read("speed.json"))
    headers = [
        f'<th scope="col">{escape(name)} <small>{escape(version)}</small></th>'
        for name, version in speed["versions"].items()
    ]
    speed_rows = []
    for title, scores in speed["games"].items():
        cells = "".join(f"<td>{scores[name]:.2f}</td>" for name in speed["versions"])
        speed_rows.append(f'<tr><th scope="row">{escape(title)}</th>{cells}</tr>')
    template = template.replace("<!-- speed headers -->", "\n          ".join(headers))
    template = template.replace("<!-- speed rows -->", "\n          ".join(speed_rows))

    scores = json.loads(read("scores.json"))
    suites = [
        ("SingleStepTests", "SingleStepTests/ARM7TDMI", "instructions"),
        ("mGBA", "mgba-emu/suite", "checks"),
        ("gba-tests", "jsmolka/gba-tests", "ROMs"),
        ("FuzzARM", "DenSinH/FuzzARM", "ROMs"),
        ("Armwrestler", "destoer/armwrestler-gba-fixed", "screens"),
    ]
    rows = []
    for name, repo, unit in suites:
        passed, total = scores[name]
        if not 0 <= passed <= total or total <= 0:
            raise ValueError(f"Invalid score for {name}")
        rate = 100 * passed / total
        label = f"{rate:.2f}".rstrip("0").rstrip(".")
        rows.append(
            f'<li><a href="https://github.com/{repo}">{name}</a>'
            f'<span>{passed:,} of {total:,} {unit}</span>'
            f'<i aria-hidden="true" style="--rate:{rate:.5f}%"></i>'
            f'<strong>{label}%</strong></li>'
        )
    return highlight(template.replace("<!-- suite scores -->", "\n        ".join(rows)))


def render(slug, groups, source=read, label=lambda key, text: escape(text)):
    content = source(f"guide/{slug}.html")
    topics, pager = [], []
    for group, info in groups.items():
        topics.append(f'<h2>{label(group, info["label"])}</h2>')
        pages = list(info["pages"])
        for index, name in enumerate(pages):
            active = ' aria-current="page"' if name == slug else ""
            title = label(name, info["pages"][name])
            topics.append(f'<a href="{name}.html"{active}>{title}</a>')
            if name != slug:
                continue
            sections = re.findall(r'<h([23]) id="([a-z0-9-]+)" data-topic="([^"]+)">', content)
            if sections:
                topics.append('<ul class="sections">')
                for level, anchor, caption in sections:
                    topics.append(f'<li class="level-{level}"><a href="#{anchor}">{escape(caption)}</a></li>')
                topics.append('</ul>')
            if index:
                prev = pages[index - 1]
                text = label(prev, info["pages"][prev])
                pager.append(f'<a rel="prev" href="{prev}.html">← {text}</a>')
            if index + 1 < len(pages):
                nxt = pages[index + 1]
                text = label(nxt, info["pages"][nxt])
                pager.append(f'<a rel="next" href="{nxt}.html">{text} →</a>')
            heading = title
            page_title = escape(info["pages"][name])

    if slug == "libzaza":
        content = player_walkthrough(content)
    if slug == "compatibility":
        catalog = site.parent / "scripts/bench"
        titles = (catalog / "licensed-games.txt").read_text(encoding="utf-8").splitlines()
        results = dict(line.split("\t") for line in read("startup.tsv").splitlines())
        if results.keys() - set(titles) or set(results.values()) - {"Passed", "Failed"}:
            raise ValueError("Invalid game or result in startup.tsv")
        aliases = {}
        for line in (catalog / "regions.tsv").read_text(encoding="utf-8").splitlines():
            name, _, *other = line.split("\t")
            aliases[name] = " ".join(other)
        rows = []
        for index, name in enumerate(sorted(titles, key=str.casefold)):
            result = results.get(name, "Untested")
            letter = name[0].upper() if name[0].isalpha() else "0"
            attrs = f'id="game-{index}" data-letter="{letter}"'
            if aliases.get(name):
                attrs += f' data-aliases="{escape(aliases[name])}"'
            rows.append(f'<tr {attrs}><th scope="row">{escape(name)}</th>'
                        f'<td class="{result.lower()}">{result}</td></tr>')
        content = content.replace("<!-- startup rows -->", "\n".join(rows))
    page = Template(source("guide.html")).substitute(
        title=page_title, heading=heading, topics="\n".join(topics),
        content=content, pager="".join(pager),
    )
    return highlight(page)


if __name__ == "__main__":
    out = Path(sys.argv[1])
    (out / "tutorial.zig").write_text(tutorial(), encoding="utf-8")
    (out / "benchmarks.html").write_text(benchmarks(), encoding="utf-8")
    (out / "index.html").write_text(home(read("index.html")), encoding="utf-8")
    groups = json.loads(read("guide.json"))
    for group in groups.values():
        for slug in group["pages"]:
            (out / f"{slug}.html").write_text(render(slug, groups), encoding="utf-8")
