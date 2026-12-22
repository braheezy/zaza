"""Build standalone guide pages with shared navigation."""
from html import escape
import json
from pathlib import Path
from string import Template
import sys

site = Path(__file__).resolve().parent


def read(name):
    return (site / name).read_text(encoding="utf-8")


def render(slug, groups, source=read, label=lambda key, text: escape(text)):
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

    return Template(source("guide.html")).substitute(
        title=page_title, heading=heading, topics="\n".join(topics),
        content=source(f"guide/{slug}.html"), pager="".join(pager),
    )


if __name__ == "__main__":
    out = Path(sys.argv[1])
    groups = json.loads(read("guide.json"))
    for group in groups.values():
        for slug in group["pages"]:
            (out / f"{slug}.html").write_text(render(slug, groups), encoding="utf-8")
