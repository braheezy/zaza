"""Export licensed game boot results from the site's 3,000-frame benchmarks."""
import csv

from missing import ROOT, catalog


def main():
    database, _ = catalog()
    releases = {release.casefold(): title for title, release in database.values()}
    results = {}
    with (ROOT / "site/benchmarks.csv").open(encoding="utf-8", newline="") as stream:
        for row in csv.DictReader(stream):
            title = releases.get(row["rom"].casefold())
            if not title or not row["Zaza"]:
                continue
            # One completed release is enough to demonstrate a boot for this game.
            if row["Zaza"] == "FAILED":
                results.setdefault(title, "Failed")
            elif float(row["Zaza"]) > 0:
                results[title] = "Passed"
    if not results:
        raise SystemExit("No benchmark results match the licensed inventory")
    output = ROOT / "site/startup.tsv"
    output.write_text("".join(f"{title}\t{results[title]}\n" for title in sorted(results, key=str.casefold)),
                      encoding="utf-8")
    print(f"{len(results)} games, {list(results.values()).count('Failed')} failed")


if __name__ == "__main__":
    main()
