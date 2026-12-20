// Homebrew Hub's GBA database serves both metadata and ROMs with browser CORS.
const treeUrl = "https://api.github.com/repos/gbadev-org/games/git/trees/HEAD?recursive=1";
const raw = "https://raw.githubusercontent.com/gbadev-org/games/HEAD/";
let catalog;

async function getCatalog() {
    const response = await fetch(treeUrl, { signal: AbortSignal.timeout(15000) });
    if (!response.ok) throw new Error("Homebrew Hub catalog unavailable. Try again later.");
    const { tree, truncated } = await response.json();
    if (truncated) throw new Error("Incomplete Homebrew Hub catalog.");
    const files = new Map(tree.filter(item => item.type === "blob").map(item => [item.path, item.size]));
    const entries = [...files.keys()].filter(path => /^entries\/[^/]+\/game\.json$/.test(path));
    return { entries, files };
}

function authors(developer) {
    if (Array.isArray(developer)) return developer.map(authors).filter(Boolean).join(", ");
    if (typeof developer === "string") return developer;
    return [developer?.name, developer?.role].filter(Boolean).join(" · ");
}

function urlFor(path) {
    return raw + path.split("/").map(encodeURIComponent).join("/");
}

export async function randomGame() {
    catalog ??= await getCatalog();
    const remaining = catalog.entries.slice();
    // Sample entries, not files, so games with multiple builds get one chance.
    while (remaining.length) {
        const index = Math.floor(Math.random() * remaining.length);
        const [path] = remaining.splice(index, 1);
        const response = await fetch(urlFor(path), { signal: AbortSignal.timeout(15000) });
        if (response.status === 404) continue;
        if (!response.ok) throw new Error("Couldn’t read Homebrew Hub game information.");
        const game = await response.json();
        if (game.platform !== "GBA" || game.typetag !== "game") continue;
        const directory = path.slice(0, -"game.json".length);
        const builds = (game.files ?? []).filter(file => {
            const size = catalog.files.get(directory + file.filename);
            return file.playable && /\.gba$/i.test(file.filename) && size >= 192 && size <= 64*1024*1024;
        });
        const build = builds.find(file => file.default) ?? builds[0];
        if (!build) continue;
        return {
            file: urlFor(directory + build.filename),
            title: game.title || game.slug,
            author: authors(game.developer) || "Unknown author",
            url: "https://hh.gbdev.io/game/" + encodeURIComponent(game.slug),
            credits: (game.license || "License not listed") + " · Homebrew Hub",
            website: /^https?:\/\//i.test(game.website) ? game.website : null,
        };
    }
    throw new Error("No playable GBA games found on Homebrew Hub.");
}
