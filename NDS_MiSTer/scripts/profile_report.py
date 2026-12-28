# SPDX-License-Identifier: GPL-3.0-or-later
"""Generate an offline GuardianDS profiling report.

    python3 scripts/profile_report.py results.json index.html

Keep results.csv next to the input JSON. Shot paths are relative to that
directory. The report links to the original PNGs and never rewrites them.
"""
import argparse
from collections import Counter
from html import escape
import json
import math
import os
from pathlib import Path
from urllib.parse import quote


STATUS = ("Gameplay", "Interactive", "Intro", "Stalled", "Too large")
COLUMNS = (
    ("rank", "#"), ("title", "Game"), ("status", "Stage reached"),
    ("main", "Main"), ("touch", "Touch"), ("geometry", "3D swaps"),
    ("output", "Video Hz"), ("duration", "Time (s)"),
)


def local_link(path, page):
    return quote(os.path.relpath(path, page.parent), safe="/")


def shots(game, base, page):
    frames = []
    for position, name in enumerate(game.get("shots", [])[:3], 1):
        path = Path(name)
        if path.is_absolute() or path.suffix.lower() != ".png" or ":" in name or "\\" in name:
            raise ValueError(f"Expected a relative PNG path, got {name!r}")
        url = local_link(base / path, page)
        frames.append(
            f'<a href="{url}" target="_blank" rel="noopener">'
            f'<img loading="lazy" src="{url}" alt="{escape(game["title"])} capture {position}">'
            f'Open capture {position:02} ↗</a>'
        )
    return '<div class="shots">' + "".join(frames) + '</div>' if frames else ""


def measure(key, label, value):
    # Keep unrounded numbers for sorting. An idle or absent reading is
    # distinct from a measured zero in both the table and the sort order.
    bar = ""
    raw = ""
    if value is None:
        visible = '<span class="absent" aria-label="No reading">—</span>'
    else:
        if type(value) not in (int, float) or not math.isfinite(value):
            raise ValueError(f"Invalid {key} measurement {value!r}")
        raw = str(value)
        visible = f"{value:.2f}" if key == "output" else f"{value:.1f}"
        if value and not float(visible):
            visible = f"{value:.2g}"
        if key in ("main", "touch"):
            width = max(0, min(100, value * 100 / 60))
            bar = f'<i aria-hidden="true" style="--p:{width:.3f}%"></i>'
    return (f'<td class="num {key}" data-value="{raw}"><span class="small-label">{label}</span>'
            f'{visible}{bar}</td>')


def game_rows(game, index, base, page):
    title, stage = escape(game["title"]), escape(game["status"])
    code = escape(game["code"])
    metadata = " · ".join(filter(None, (escape(game["version"]), code, f'{int(game["size"])} MiB')))
    metrics = "".join(measure(key, label, game.get(key)) for key, label in COLUMNS[3:])
    config = game.get("configuration", "")
    badge = (f'<div class="scene special">{escape(config)}</div>'
             if config.startswith("Personal") else "")
    log = game.get("measurement", "")
    raw = (f'<a href="{quote(log, safe="/")}" download>Raw observations ↓</a>'
           if log and Path(log).parent == Path("measurements") else "")
    return f"""
    <tbody data-stage="{stage}" data-code="{code}">
      <tr class="result">
        <td class="rank">{int(game["rank"]):02}</td>
        <th scope="row"><button class="expand" aria-expanded="true" aria-controls="info-{index}">{title}</button>
          <div class="scene">{escape(game["scene"])}</div>{badge}</th>
        <td class="status"><span class="tag">{stage}</span></td>
        {metrics}
      </tr>
      <tr class="detail" id="info-{index}"><td colspan="{len(COLUMNS)}">
        <div class="inside"><div class="meta">{metadata}</div>
          <p>{escape(game["detail"])}</p>{raw}
          {shots(game, base, page)}
        </div>
      </td></tr>
    </tbody>"""


def section(title, items):
    if not items:
        return ""
    return (f"<section><h2>{title}</h2><ul>" +
            "".join(f"<li>{escape(text)}</li>" for text in items) + "</ul></section>")


def report(data, source, page):
    title = escape(data["title"])
    games = sorted(data["games"], key=lambda game: game["rank"])
    counts = Counter(game["status"] for game in games)
    stages = ["All"] + sorted(counts, key=lambda x: STATUS.index(x) if x in STATUS else len(STATUS))
    filters = "".join(
        f'<button aria-pressed="{str(stage == "All").lower()}" data-stage="{escape(stage)}">'
        f'{escape(stage)} <b>{counts[stage] if stage != "All" else len(games)}</b></button>'
        for stage in stages
    )
    headers = "".join(f'<th scope="col"><button>{name}</button></th>' for _, name in COLUMNS)
    choices = "".join(f'<option value="{i}">{label if i else "List order"}</option>'
                      for i, (_, label) in enumerate(COLUMNS))
    rows = "".join(game_rows(g, i, source.parent, page) for i, g in enumerate(games))
    return f"""<!doctype html>
<html lang="en"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}</title>
<style>{CSS}</style>
</head><body>
<header><div class="wrap">
  <div class="mark">
    <svg viewBox="0 0 32 32" width="32" height="32" fill="none" aria-hidden="true">
      <rect x="2" y="1" width="28" height="30" rx="5" fill="#123649"/>
      <path d="M8 6h16v8H8z" fill="#77e7c8"/><path d="M8 18h16v8H8z" fill="#e0f4ff"/>
    </svg> GuardianDS <span>MiSTer FPGA</span>
  </div>
  <nav aria-label="Data files">
    <a href="{local_link(source.with_suffix('.csv'), page)}" download>CSV ↓</a>
    <a href="{local_link(source, page)}" download>JSON ↓</a>
  </nav>
</div></header>
<main class="wrap">
  <h1>{title}</h1>
  <p class="intro">{escape(data['intro'])}</p>
  <div class="key"><b>Per 60 DS frames</b>
    <span>Main and Touch count changes to each screen. 3D counts geometry swaps.
    Video Hz measures the output refresh rate. These readings alone cannot establish game FPS.
    A dash means no reading.</span></div>
  <div class="tools">
    <div role="group" aria-label="Filter by stage" class="filters">{filters}</div>
    <div class="sort"><label>Sort by <select>{choices}</select></label>
      <button aria-label="Reverse sort order">↑</button></div>
    <button id="expand-all" aria-expanded="false">Expand all</button>
  </div>
  <div class="sr" aria-live="polite" id="announce"></div>
  <table aria-label="Game profile measurements">
    <thead><tr>{headers}</tr></thead>
    {rows}
  </table>
  <div class="notes">
    {section('Method', data.get('method'))}
    {section('Notes', data.get('notes'))}
  </div>
</main>
<script>{JS}</script>
</body></html>
"""


CSS = """
:root {
  --ink:#132f40; --muted:#496274; --line:#d4dfe3; --accent:#006750;
  --mono:ui-monospace, "SFMono-Regular", Menlo, Consolas, monospace;
  color:var(--ink); background:#f4f7f8; font:16px/1.5 system-ui, sans-serif;
}
* { box-sizing:border-box }
body, h1, h2, p, ul { margin:0 }
button, select { font:inherit; color:inherit; background:none; border:0; padding:0 }
button, select { cursor:pointer }
button:hover, a:hover { color:#005740 }
:focus-visible { outline:3px solid #006eae; outline-offset:3px }
a { color:var(--accent); text-underline-offset:3px }
.wrap { width:min(1184px, 94%); margin:auto }
header { background:white; border-bottom:1px solid var(--line) }
header .wrap, .mark, nav, .tools, .filters, .sort, .key { display:flex; align-items:center }
header .wrap, .tools { justify-content:space-between }
header .wrap { padding:15px 0; gap:10px }
.mark { gap:10px; font-weight:750; letter-spacing:-.04em; font-size:18px }
.mark span { font:12px var(--mono); letter-spacing:0; color:var(--muted); margin-left:6px }
nav { gap:14px; font:600 13px var(--mono) }
h1 { margin:36px 0 10px; font-size:clamp(1.7rem,4vw,2.55rem); line-height:1.12; letter-spacing:-.045em }
.intro { color:var(--muted); max-width:90ch; text-wrap:pretty }
.key { gap:20px; margin:22px 0; padding:14px 18px; color:#214c4d; background:#e3f2ee;
  border-inline-start:3px solid #24896e; font-size:14px }
.key b { flex:none; font:600 13px var(--mono) }
.tools { display:none; flex-wrap:wrap; gap:10px; margin-bottom:14px; font-size:14px }
.active .tools { display:flex }
.filters { flex-wrap:wrap; gap:5px }
.filters button, .sort select, .sort button, #expand-all {
  padding:7px 10px; border:1px solid var(--line); border-radius:6px; background:white;
}
.filters button:hover, #expand-all:hover { border-color:#5e8193 }
.filters button[aria-pressed=true] { background:var(--ink); border-color:var(--ink); color:white }
.filters b { font:600 13px var(--mono); margin-left:4px }
.sort, .small-label { display:none }
table { background:white; width:100%; border-spacing:0; border:1px solid var(--line); border-radius:10px;
  overflow:hidden; font-size:14px; table-layout:fixed }
th, td { padding:15px 10px; text-align:left; overflow-wrap:anywhere }
thead th { background:#eaf0f3; color:#375568; padding-block:11px; font-size:13px; font-weight:650 }
thead th:first-child { width:5%; text-align:center }
thead th:nth-child(2) { width:34% }
thead th:nth-child(3) { width:14% }
thead th:nth-child(n+4), .num { text-align:right; white-space:nowrap }
thead th:last-child, .num:last-child { padding-right:18px }
thead button:after { content:""; display:inline-block; width:12px; font-weight:bold }
.active thead button:after { content:"↕"; color:#627986 }
th[aria-sort] button { color:var(--accent) }
.active th[aria-sort=ascending] button:after { content:"↑"; color:inherit }
.active th[aria-sort=descending] button:after { content:"↓"; color:inherit }
.result > * { border-top:1px solid var(--line) }
.active .result { cursor:pointer }
.result:hover, .result:focus-within { background:#f5fafb }
.rank, .meta, .num { font:14px var(--mono); font-variant-numeric:tabular-nums }
.rank { text-align:center; color:var(--muted) }
.expand { position:relative; font-size:15px; font-weight:680; text-align:left; line-height:1.35 }
.active .expand, .active .scene { padding-left:22px }
.active .expand:before { content:"+"; position:absolute; left:0; font:600 17px var(--mono); color:var(--accent) }
.active .expand[aria-expanded=true]:before { content:"−" }
.scene { font-size:13px; font-weight:400; color:var(--muted); margin-top:4px }
.special { color:#864a04; font-weight:650; font-size:12px }
.inside > a { display:inline-block; font-size:13px; margin-top:8px }
.tag { display:inline-block; padding:3px 9px; border-radius:5px; font-size:13px; font-weight:625;
  background:#e7edf0; color:#385467 }
[data-stage=Gameplay] .tag { color:#005b47; background:#d9f5e9 }
[data-stage=Interactive] .tag { color:#195788; background:#e1f1ff }
[data-stage=Intro] .tag { color:#504284; background:#eeebfb }
[data-stage=Stalled] .tag { color:#7d4505; background:#fbeed5 }
.num { font-size:15px; font-weight:550 }
.absent { color:#718794 }
.num i { display:block; height:4px; width:min(100%, 64px); margin:6px 0 0 auto; border-radius:2px;
  background:linear-gradient(to right,var(--bar) var(--p), #e3ebee var(--p)) }
.main { --bar:#008266 }
.touch { --bar:#2871a8 }
.detail > td { background:#f7fafb; padding:0 }
.inside { margin:0 5%; padding:16px 10px 22px; border-top:1px dashed var(--line) }
.inside p { max-width:88ch; white-space:pre-line }
.meta { font-size:13px; color:var(--muted); margin-bottom:7px }
.shots { display:flex; flex-wrap:wrap; gap:18px; margin-top:17px }
.shots a { display:flex; flex-direction:column; align-items:flex-start; justify-content:flex-end;
  max-width:100%; font:600 12px var(--mono); gap:8px }
.shots img { display:block; height:auto; width:auto; max-height:284px; max-width:100%;
  object-fit:contain; image-rendering:pixelated }
.notes { display:grid; grid-template-columns:repeat(auto-fit,minmax(min(100%,360px),1fr));
  gap:32px; margin:30px 0 48px }
h2 { font-size:18px; letter-spacing:-.02em; margin-bottom:10px }
ul { padding-left:18px; color:var(--muted); font-size:14px; overflow-wrap:anywhere }
li + li { margin-top:7px }
.sr { position:absolute; width:1px; height:1px; overflow:hidden; clip-path:inset(50%) }
[hidden] { display:none !important }
@media screen and (max-width:1000px) {
  .sort { display:flex; gap:6px }
  .filters { width:100% }
  table, tbody, .detail, .detail td { display:block }
  table { border:none; background:none; overflow:visible }
  thead { position:absolute; clip-path:inset(50%); height:1px; width:1px; overflow:hidden }
  tbody { display:block; background:white; margin-bottom:10px; border:1px solid var(--line); border-radius:9px }
  .result { display:grid; grid-template-columns:repeat(5,1fr); position:relative; border-radius:9px }
  .result > * { border:0 }
  .rank { position:absolute; top:16px; left:11px; padding:0 }
  .result th { grid-column:1 / 5; padding:13px 5px 13px 38px }
  .status { justify-self:end; padding:11px }
  .tag { white-space:nowrap }
  .small-label { display:block; color:var(--muted); font:500 12px/1.3 system-ui; margin-bottom:5px }
  .num, .num:last-child { text-align:center; border-top:1px solid #e2e9ec; padding:10px 2px 12px }
  .num i { margin:6px auto 0; width:min(75%, 64px) }
  .inside { margin:0 14px; padding-inline:0 }
}
@media screen and (max-width:600px) {
  .mark span { display:none }
  h1 { margin-top:24px }
  .intro { font-size:15px }
  .key { display:block; margin:18px 0; padding:12px 14px }
  .key b { display:block; margin-bottom:5px }
  .status { position:absolute; top:10px; right:12px; padding:0 }
  .result th { grid-column:1 / -1; padding:44px 11px 12px }
  .num { font-size:13px }
  .small-label { font-size:11px }
  .filters button { padding:6px 8px; font-size:13px }
  .shots { justify-content:center }
}
@media print {
  :root { background:white }
  .wrap { width:100% }
  .active .tools, nav { display:none }
  tbody { break-inside:avoid }
  thead th, .num, .expand, .scene { font-size:10px; padding:6px 3px }
  .detail[hidden] { display:table-row !important }
  .shots img { max-height:150px }
}
"""


JS = """
const table = document.querySelector('table');
const headers = [...table.tHead.rows[0].cells];
const games = [...table.tBodies];
const filters = [...document.querySelectorAll('.filters button')];
const expand = document.querySelector('#expand-all');
const select = document.querySelector('.sort select');
const reverse = document.querySelector('.sort button');
let column = 0, direction = 1;

function show(group, open) {
  group.rows[1].hidden = !open;
  group.querySelector('.expand').setAttribute('aria-expanded', String(open));
}
function update() {
  const shown = games.filter(group => !group.hidden);
  const open = shown.every(group => !group.rows[1].hidden);
  expand.textContent = open ? 'Collapse all' : 'Expand all';
  expand.setAttribute('aria-expanded', String(open));
  expand.disabled = shown.length === 0;
  document.querySelector('#announce').textContent = shown.length + ' of ' + games.length +
    ' games, sorted by ' + select.options[column].text + (direction === 1 ? ' ascending' : ' descending');
}
for (const group of games) {
  show(group, false);
  group.rows[0].onclick = () => { show(group, group.rows[1].hidden); update(); };
}
expand.onclick = () => {
  const open = expand.getAttribute('aria-expanded') !== 'true';
  for (const group of games) if (!group.hidden) show(group, open);
  update();
};
for (const filter of filters) {
  filter.onclick = () => {
    for (const item of filters) item.setAttribute('aria-pressed', String(item === filter));
    for (const g of games) g.hidden = filter !== filters[0] && g.dataset.stage !== filter.dataset.stage;
    update();
  };
}
function value(group) {
  const cell = group.rows[0].cells[column];
  if (column === 0) return Number(cell.textContent);
  if (column === 1) return cell.querySelector('button').textContent;
  if (column === 2) return group.dataset.stage;
  return cell.dataset.value === '' ? null : Number(cell.dataset.value);
}
function sortBy(index, order) {
  column = index;
  direction = order;
  select.selectedIndex = column;
  reverse.textContent = direction === 1 ? '↑' : '↓';
  for (const header of headers) header.removeAttribute('aria-sort');
  headers[column].setAttribute('aria-sort', direction === 1 ? 'ascending' : 'descending');
  const sorted = [...games].sort((a, b) => {
    const x = value(a), y = value(b);
    if (x === null || y === null) return Number(x === null) - Number(y === null);
    return direction * (typeof x === 'string' ? x.localeCompare(y) : x - y);
  });
  for (const item of sorted) table.append(item);
  update();
}
function pick(i) { sortBy(i, column === i ? -direction : i < 3 ? 1 : -1); }
headers.forEach((th, i) => th.querySelector('button').onclick = () => pick(i));
select.onchange = () => pick(select.selectedIndex);
reverse.onclick = () => pick(column);
sortBy(0, 1);
document.body.classList.add('active');
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("results", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    if args.output.resolve() == args.results.resolve():
        parser.error("Choose a separate HTML output path")
    try:
        data = json.loads(args.results.read_text(encoding="utf-8"))
        html = report(data, args.results, args.output)
        args.output.write_text(html, encoding="utf-8")
    except (KeyError, TypeError, ValueError, OSError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
