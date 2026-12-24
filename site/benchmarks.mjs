const search = document.querySelector("#search");
const filter = document.querySelector("#filter");
const headers = [...document.querySelectorAll("thead th")];
const body = document.querySelector("tbody");
const means = document.querySelectorAll(".means > div");
const pages = document.querySelector(".pages");
const back = document.querySelector("#back");
const next = document.querySelector("#next");
const empty = document.querySelector("#empty");
const count = document.querySelector("#count");
const pageSize = 50;
const titleOrder = new Intl.Collator("en", {numeric: true, sensitivity: "base"});
const fps = new Intl.NumberFormat("en", {minimumFractionDigits: 2, maximumFractionDigits: 2});
const percent = new Intl.NumberFormat("en", {style: "percent", signDisplay: "exceptZero", maximumFractionDigits: 1});

function normalize(text) {
  return text.normalize("NFKD").toLowerCase().replace(/[\u0300-\u036f'’]/g, "")
    .replace(/[^a-z0-9]+/g, " ").trim();
}

const results = JSON.parse(document.querySelector("#results").textContent);
const games = Object.entries(results).map(([name, [zaza, mgba, nba, nbaMissing, units, paired]]) => ({
  values: [name, zaza, mgba, nba, zaza === null || mgba === null ? null : zaza / mgba - 1, units],
  nbaMissing, paired,
  search: normalize(name),
}));
const filters = {
  all: () => true,
  ahead: game => game.values[4] > 0,
  behind: game => game.values[4] < 0,
  failed: game => game.values.slice(1, game.nbaMissing ? 3 : 4).includes(null),
};
let matches;
let column = 0;
let direction = 1;
let page = 0;

function compare(a, b) {
  const left = a.values[column];
  const right = b.values[column];
  if (left === null || right === null) return Number(left === null) - Number(right === null);
  if (!column) return direction * titleOrder.compare(left, right);
  return direction * (left - right) || titleOrder.compare(a.values[0], b.values[0]);
}

function row({values, nbaMissing, paired}) {
  const tr = document.createElement("tr");
  const name = document.createElement("th");
  name.scope = "row";
  const [title, suffix] = values[0].split(/ (\(.*\))$/);
  name.textContent = title;
  if (suffix) {
    const tags = document.createElement("span");
    tags.textContent = " " + suffix;
    name.append(tags);
  }
  tr.append(name);
  for (let i = 1; i <= 3; i++) {
    const value = values[i];
    const cell = tr.insertCell();
    if (i === 3 && nbaMissing) {
      cell.textContent = "—";
      continue;
    }
    cell.textContent = value === null ? "Failed" : fps.format(value);
    if (value === null) cell.className = "failed";
  }
  const change = values[4];
  const delta = tr.insertCell();
  if (change === null) {
    delta.textContent = "—";
  } else {
    delta.className = change < 0 ? "behind" : "ahead";
    const bar = document.createElement("i");
    bar.style.setProperty("--size", Math.min(50, Math.abs(change) * 50) + "%");
    delta.append(bar, percent.format(change));
  }
  const sales = tr.insertCell();
  const units = values[5];
  sales.textContent = units === null ? "—" : (units / 1e6).toFixed(2) + "M" + (paired ? "†" : "");
  sales.title = units === null ? "Unavailable" : units.toLocaleString("en") + (paired ? " combined across both versions" : " units");
  return tr;
}

function showPage() {
  const start = page * pageSize;
  const total = Math.ceil(matches.length / pageSize);
  body.replaceChildren(...matches.slice(start, start + pageSize).map(row));
  pages.hidden = total < 2;
  pages.querySelector("span").textContent = "Page " + (page + 1) + " of " + total;
  back.disabled = page === 0;
  next.disabled = page + 1 >= total;
}

function update() {
  const terms = normalize(search.value).split(" ");
  matches = games.filter(game => filters[filter.value](game) && terms.every(term => game.search.includes(term)));
  matches.sort(compare);
  page = 0;
  count.textContent = matches.length + " of " + games.length + " ROMs";
  empty.hidden = matches.length !== 0;
  const averages = Array.from(means, (_, i) => {
    const scores = matches.map(game => game.values[i + 1]).filter(value => value !== null);
    return scores.length ? scores.reduce((sum, value) => sum + value, 0) / scores.length : 0;
  });
  const max = Math.max(...averages);
  means.forEach((item, i) => {
    item.querySelector("strong").textContent = averages[i] ? Math.round(averages[i]).toLocaleString("en") + " FPS" : "—";
    item.querySelector("i").style.width = (max ? 100 * averages[i] / max : 0) + "%";
  });
  showPage();
}

headers.forEach((header, index) => {
  header.querySelector("button").onclick = () => {
    headers[column].removeAttribute("aria-sort");
    direction = index === column ? -direction : index === 0 ? 1 : -1;
    column = index;
    header.setAttribute("aria-sort", direction === 1 ? "ascending" : "descending");
    update();
    document.querySelector(".tools").scrollIntoView({block: "nearest"});
  };
});
search.oninput = filter.onchange = update;
empty.querySelector("button").onclick = () => {
  search.value = "";
  filter.value = "all";
  update();
  search.focus();
};
function turn(step) {
  page += step;
  showPage();
  headers[column].querySelector("button").focus({preventScroll: true});
  document.querySelector(".tools").scrollIntoView();
}
back.onclick = () => turn(-1);
next.onclick = () => turn(1);
update();
