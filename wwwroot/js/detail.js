// An array's expanded details: performance history, hardware, logs and capacity cards.
import { arrows, el, eventWhen, forecastInfo, iopsText, latText, pctText, qdOf, qdText, rangeText, rate, size, stamp, svgEl } from './format.js';
import { state } from './state.js';
import { COLUMNS } from './columns.js';
import { compileFilter, passes, withClearButton } from './filters.js';
import { closeDetails, renderRows, rowAnim, showVolumesFor, untilLoaded } from './table.js';
import { scrollToArrayRow, setOn } from './ui.js';
import { searchFields, searchFor } from './search.js';

// Opens an array's details (if they aren't open already) and scrolls its row into view. The scroll waits for the
// details to open: the table is redrawn when they do, which would cut a smooth scroll short.
export async function openArrayDetail(name) {
  if (state.detail.name !== name) await toggleDetail(name);
  scrollToArrayRow(name);
}

let opening = 0;
export async function toggleDetail(name) {
  if (state.detail.name === name) {
    closeDetails(() => { if (state.detail.name === name) { state.detail.name = null; renderRows(); } });
    return;
  }
  // Fetch first (see untilLoaded); the row shows it's loading meanwhile.
  const ticket = ++opening;
  if (!state.detail.cache[name] || !state.detail.series[name]) {
    state.detail.pending = name;
    renderRows();
    await untilLoaded(Promise.all([loadDetail(name, true), loadPerfSeries(name, true)]));
    if (state.detail.pending === name) state.detail.pending = null;
    if (ticket !== opening) return;               // another row was clicked meanwhile
  }
  else { loadDetail(name, true); loadPerfSeries(name, true); }
  state.detail.name = name;
  rowAnim.opening = 'a|' + name;
  renderRows();
}

// Refetch when the server has newer data for this array (new snapshot or new detail collection).
export async function loadDetail(name, force) {
  const r = state.rows.find(x => x.Name === name);
  const key = `${state.generatedAt}|${r ? r.DetailsAt : ''}|${state.logsVersion}`;
  const cached = state.detail.cache[name];
  if (!force && cached && cached.key === key) return;
  try {
    const res = await fetch('api/detail?name=' + encodeURIComponent(name), { cache: 'no-store', priority: force ? 'auto' : 'low' });
    if (!res.ok) throw new Error(`Server returned ${res.status}: ${await res.text()}`);
    state.detail.cache[name] = { key, data: await res.json(), error: null };
  } catch (e) {
    state.detail.cache[name] = { key, data: null, error: e.message };
  }
  if (state.detail.name === name) renderRows();
}

// ----- Detail panel: performance history -----
// Three stacked charts (IOPS, throughput, latency) for one array over 24 hours (5-minute samples) or 7 days
// (30-minute averages). Read and write are separate lines, the shaded area is the total, the dashed line is
// that array's normal for the same hour of day, and the dotted red line is the spike level (SpikeFactor x
// normal) when it fits on the chart. Slots that met the spike rule are marked red. Hovering shows the values at
// that moment across all three charts.

export async function loadPerfSeries(name, force) {
  const hours = state.detail.hours;
  const key = `${name}|${hours}|${state.perf.version}`;
  const cached = state.detail.series[name];
  if (!force && cached && cached.key === key) return;
  try {
    const res = await fetch(`api/perfseries?name=${encodeURIComponent(name)}&hours=${hours}`, { cache: 'no-store', priority: force ? 'auto' : 'low' });
    if (!res.ok) throw new Error(`Server returned ${res.status}: ${await res.text()}`);
    state.detail.series[name] = { key, data: await res.json(), error: null };
  } catch (e) {
    state.detail.series[name] = { key, data: null, error: e.message };
  }
  if (state.detail.name === name) renderRows();
}

export const CHARTS = [
  { metric: 'iops', title: 'IOPS', fmt: v => iopsText(v), read: p => p[1], write: p => p[2], total: p => p[1] + p[2] },
  { metric: 'throughput', title: 'Throughput', fmt: v => rate(v), read: p => p[3], write: p => p[4], total: p => p[3] + p[4] },
  { metric: 'latency', title: 'Latency', fmt: v => latText(v), read: p => p[5], write: p => p[6],
    total: p => { const w = (p[5] != null ? p[1] : 0) + (p[6] != null ? p[2] : 0);
                  return w > 0 ? ((p[5] ?? 0) * (p[5] != null ? p[1] : 0) + (p[6] ?? 0) * (p[6] != null ? p[2] : 0)) / w : null; } },
  // Derived (IOPS × latency, Little's Law): the arrays don't report queue depth. Read + write = total.
  { metric: 'qd', title: 'Queue depth', fmt: v => qdText(v), read: p => qdOf(p[1], p[5]), write: p => qdOf(p[2], p[6]),
    total: p => { const r = qdOf(p[1], p[5]), w = qdOf(p[2], p[6]); return r == null && w == null ? null : (r || 0) + (w || 0); } }
];

export function perfHistoryCard(r) {
  return perfSeriesCard({
    hours: state.detail.hours,
    setHours: h => { state.detail.hours = h; loadPerfSeries(r.Name, true); },
    cached: state.detail.series[r.Name],
    empty: 'Collecting: one sample is added every round (5 minutes), so the charts fill in over the next hours.'
  });
}

// The stacked performance charts (IOPS, throughput, latency, queue depth) with a 24 h / 7 d / 30 d switch, for an
// array or a volume. `cached` is { data, error } for the series JSON (points of [t, rIops, wIops, rTp, wTp,
// rLat, wLat]); arrays add normals and spike flags, volumes don't, and the legend shows only what's drawn.
export function perfSeriesCard({ hours, setHours, cached, empty }) {
  const card = el('section', 'dcard wide');
  const head = el('div', 'phist-head');
  head.append(el('h3', '', 'Performance history'));
  const tools = el('div', 'tools');
  for (const [h, label] of /** @type {[number, string][]} */ ([[24, '24 h'], [168, '7 d'], [720, '30 d']])) {
    const b = el('button', 'ghost' + (hours === h ? ' on' : ''), label);
    b.type = 'button';
    b.setAttribute('aria-pressed', String(hours === h));
    b.addEventListener('click', ev => { ev.stopPropagation(); setHours(h); });
    tools.append(b);
  }
  head.append(tools);
  card.append(head);

  if (!cached) { card.append(el('div', 'none', 'Loading…')); return card; }
  if (cached.error) { card.append(el('div', 'none', 'Could not load performance history: ' + cached.error)); return card; }
  const d = cached.data, pts = d.points || [];
  if (pts.length < 2) { card.append(el('div', 'none', empty)); return card; }

  // The time range drawn is the window asked for, except that an edge within normal sampling distance of the
  // first or last point moves to that point, so the lines reach both sides: points sit a few minutes inside the
  // window (an array's last read, a volume's mid-slot averages). A longer gap (no data then) still shows empty.
  const steps = pts.slice(1).map((p, i) => p[0] - pts[i][0]).sort((a, b) => a - b);
  const near = 2.5 * Math.max(d.interval, steps[steps.length >> 1] || 0);
  const t0 = Math.abs(pts[0][0] - d.start) <= near ? pts[0][0] : d.start;
  const t1 = Math.abs(d.end - pts[pts.length - 1][0]) <= near ? pts[pts.length - 1][0] : d.end;
  const W = 1000, H = 96, span = t1 - t0;
  const x = t => (t - t0) / span * W;
  const gap = d.interval * 2.5;       // a longer gap between points (array not read) breaks the lines
  const box = el('div', 'pcharts');

  for (const c of CHARTS) {
    const normals = d.normals[c.metric] || [], flags = d.flags[c.metric] || [];
    const vals = pts.flatMap(p => [c.read(p), c.write(p), c.total(p)]).filter(v => v != null);
    const top = Math.max(1, ...vals, ...normals.filter(v => v != null).map(v => v * 1.15));
    const y = v => H - 3 - (v / top) * (H - 8);
    const path = get => {
      let dstr = '', prevT = null;
      for (const p of pts) {
        const v = get(p);
        if (v == null) { prevT = null; continue; }
        dstr += (prevT === null || p[0] - prevT > gap ? 'M' : 'L') + x(p[0]).toFixed(1) + ',' + y(v).toFixed(1);
        prevT = p[0];
      }
      return dstr;
    };
    const area = () => {     // filled total, split into runs where data is continuous
      let out = '', run = [];
      const flush = () => { if (run.length > 1) out += 'M' + run.map(([t, v]) => `${x(t).toFixed(1)},${y(v).toFixed(1)}`).join('L') + `L${x(run[run.length - 1][0]).toFixed(1)},${H}L${x(run[0][0]).toFixed(1)},${H}Z`; run = []; };
      let prevT = null;
      for (const p of pts) {
        const v = c.total(p);
        if (v == null || (prevT !== null && p[0] - prevT > gap)) flush();
        if (v != null) run.push([p[0], v]);
        prevT = v == null ? null : p[0];
      }
      flush();
      return out;
    };
    // Normal for the hour (dashed), and the spike threshold (SpikeFactor x normal, dotted) where it fits on
    // the chart; drawn only while it's in range, so a quiet chart isn't squashed to make room for it.
    const linePath = (scale, clip) => {
      let out = '', prevT = null;
      pts.forEach((p, i) => {
        const n = normals[i] == null ? null : normals[i] * scale;
        if (n == null || (clip && n > top)) { prevT = null; return; }
        out += (prevT === null || p[0] - prevT > gap ? 'M' : 'L') + x(p[0]).toFixed(1) + ',' + y(n).toFixed(1); prevT = p[0];
      });
      return out;
    };

    // The spike level is drawn only when it fits for most of the range; otherwise it would appear in scattered
    // fragments wherever the normal dips, which reads as noise.
    const known = normals.filter(n => n != null);
    const showThreshold = known.length > 0 && known.filter(n => n * d.spikeFactor <= top).length >= known.length / 2;
    const svg = svgEl('svg', { viewBox: `0 0 ${W} ${H}`, preserveAspectRatio: 'none', role: 'img',
      'aria-label': `${c.title}, last ${rangeText(d.hours)}` });
    const step = d.interval / span * W;
    pts.forEach((p, i) => { if (flags[i]) svg.append(svgEl('rect', { class: 'flag', x: (x(p[0]) - step / 2).toFixed(1), y: 0, width: Math.max(step, 2).toFixed(1), height: H })); });
    svg.append(svgEl('path', { class: 'total', d: area() }),
      svgEl('path', { class: 'normal', d: linePath(1, false), 'vector-effect': 'non-scaling-stroke' }),
      ...(showThreshold ? [svgEl('path', { class: 'threshold', d: linePath(d.spikeFactor, true), 'vector-effect': 'non-scaling-stroke' })] : []),
      svgEl('path', { class: 'read', d: path(c.read), 'vector-effect': 'non-scaling-stroke' }),
      svgEl('path', { class: 'write', d: path(c.write), 'vector-effect': 'non-scaling-stroke' }));

    const chart = el('div', 'pchart');
    const title = el('div', 'ptitle');
    const key = (color, text, dashed) => { const s = el('span'); const i = el('i'); i.style.background = color; if (dashed) i.style.background = `repeating-linear-gradient(90deg, ${color} 0 4px, transparent 4px 7px)`; s.append(i, text); return s; };
    const flaggedCount = flags.filter(Boolean).length;
    title.append(el('b', '', c.title), key('var(--accent)', 'read'), key('var(--violet)', 'write'), key('color-mix(in srgb, var(--text) 25%, transparent)', 'total'));
    if (known.length) title.append(key('var(--muted)', 'normal for the hour', true));
    if (known.length) title.append(showThreshold ? key('var(--crit-bar)', `spike level (${d.spikeFactor}× normal)`, true)
                                                 : el('span', '', `spike level (${d.spikeFactor}× normal) is above the chart`));
    if (flaggedCount) { const f = el('span'); f.style.color = 'var(--crit)'; f.textContent = `${flaggedCount} spike slot${flaggedCount === 1 ? '' : 's'}`; title.append(f); }
    title.append(el('span', 'scale', `max ${c.fmt(top)}`));
    chart.append(title, svg);
    box.append(chart);
  }

  // Time axis
  const axis = el('div', 'axis');
  const fmtT = t => d.hours === 24 ? new Date(t * 1000).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })
                                   : new Date(t * 1000).toLocaleDateString([], { weekday: 'short', month: 'short', day: 'numeric' });
  for (let i = 0; i <= 4; i++) axis.append(el('span', '', fmtT(t0 + span * i / 4)));
  box.append(axis);

  // Shared crosshair and tooltip
  const cross = el('div', 'cross'), tip = el('div', 'ptip');
  cross.hidden = tip.hidden = true;
  box.append(cross, tip);
  box.addEventListener('mousemove', ev => {
    const svg = box.querySelector('svg'); const rect = svg.getBoundingClientRect();
    const fx = (ev.clientX - rect.left) / rect.width;
    if (fx < 0 || fx > 1) { cross.hidden = tip.hidden = true; return; }
    const t = t0 + fx * span;
    let best = 0;
    for (let i = 1; i < pts.length; i++) if (Math.abs(pts[i][0] - t) <= Math.abs(pts[best][0] - t)) best = i;   // ties: the later point
    const p = pts[best];
    if (Math.abs(p[0] - t) > gap) { cross.hidden = tip.hidden = true; return; }
    const px = (p[0] - t0) / span * rect.width + (rect.left - box.getBoundingClientRect().left);
    cross.style.left = px + 'px'; cross.hidden = false;
    tip.replaceChildren();
    const latest = d.latest && best === pts.length - 1;     // a volume's latest reading, as in the table (volumedetail.js)
    const when = new Date((latest ? d.latest.at : p[0]) * 1000);
    tip.append(el('div', 't', latest ? `${when.toLocaleString()} (latest reading, as in the table)`
                                    : d.interval <= 300 ? when.toLocaleString() : `${when.toLocaleString()} (${d.interval / 60}-min average)`));
    for (const c of CHARTS) {
      const n = (d.normals[c.metric] || [])[best];
      const line = el('div', '', `${c.title}: ${c.total(p) == null ? '—' : c.fmt(c.total(p))}  (R ${c.read(p) == null ? '—' : c.fmt(c.read(p))}, W ${c.write(p) == null ? '—' : c.fmt(c.write(p))}${c.metric === 'latency' ? '; average weighted by IOPS' : ''})` +
        (n != null ? ` · normal ${c.fmt(n)}` : ''));
      if ((d.flags[c.metric] || [])[best]) line.append(el('span', 'spk', '  spike'));
      tip.append(line);
    }
    tip.hidden = false;
    const bw = box.getBoundingClientRect().width;
    tip.style.left = Math.min(Math.max(0, px + 12), bw - tip.offsetWidth) + 'px';
    if (px + 12 + tip.offsetWidth > bw) tip.style.left = Math.max(0, px - 12 - tip.offsetWidth) + 'px';
  });
  box.addEventListener('mouseleave', () => { cross.hidden = tip.hidden = true; });
  card.append(box);
  return card;
}

export function hardwareCard(r) {
  const h = r.Hardware;
  const card = dcard('Hardware', 'wide');
  if (!h) {
    card.append(el('div', 'none', r.HardwareError || (r.Status === 'Up' ? 'Collected with the next round.' : 'Not available while the array cannot be read.')));
    return card;
  }
  if (h.Problems && h.Problems.length) {
    const ul = el('ul', 'list');
    for (const p of h.Problems) {
      const li = el('li'); const body = el('div');
      body.append(el('div', '', `${p.Component}: ${p.Text}`));
      li.append(el('span', 'dot ' + p.Severity), body);
      ul.append(li);
    }
    card.append(ul, el('hr', 'sep'));
  } else {
    const ok = el('div', 'sub', 'No hardware problems.');
    ok.style.color = 'var(--ok)'; ok.style.fontWeight = '600'; ok.style.marginBottom = '6px';
    card.append(ok);
  }

  const okText = (v, good) => !v ? '—' : v === good ? 'OK' : v.replace(/^(ps|fan|temperature)_/, '');
  const t = el('table'); const hd = el('tr');
  for (const x of ['Controller', 'Hostname', 'State', 'Power', 'Fans', 'Temperature']) hd.append(el('th', '', x));
  t.append(el('thead')); t.tHead.append(hd);
  const tb = el('tbody');
  for (const c of h.Controllers || []) {
    const row = el('tr');
    const st = el('td', '', c.State || '—');
    if (c.State === 'active') st.style.color = 'var(--ok)';
    else if (c.State !== 'standby') { st.style.color = 'var(--crit)'; st.style.fontWeight = '600'; }
    const cell = (v, good) => { const td = el('td', '', okText(v, good)); if (v && v !== good) { td.style.color = 'var(--warn)'; td.style.fontWeight = '600'; } return td; };
    row.append(el('td', '', `${c.Array}-${c.Name}`), el('td', '', c.Hostname || '—'), st,
      cell(c.Power, 'ps_okay'), cell(c.Fans, 'fan_okay'), cell(c.Temperature, 'temperature_okay'));
    tb.append(row);
  }
  t.append(tb);
  card.append(t);

  const d = h.Disks || {}, s = h.Shelves || {};
  const diskBits = [`${d.Total} disks (${d.Hdd} HDD, ${d.Ssd} SSD)`, `${d.InUse} in use`];
  if (d.Spare) diskBits.push(`${d.Spare} spare`);
  if (d.Other) diskBits.push(`${d.Other} not in use`);
  if (d.Rebuilding) diskBits.push(`${d.Rebuilding} rebuilding`);
  if (d.MinSsdLife != null) diskBits.push(`lowest SSD life remaining ${d.MinSsdLife}%`);
  card.append(kv([
    ['Shelves', `${s.Count} (${s.Ok === s.Count ? 'all OK' : `${s.Count - s.Ok} with problems`})`],
    ['Disks', diskBits.join(' · ')],
    ['Checked', h.CollectedAt ? stamp(h.CollectedAt) + (r.DataStale ? ' (last successful read)' : '') : null]
  ]));
  return card;
}

export function dcard(title, cls) {
  const c = el('section', 'dcard' + (cls ? ' ' + cls : ''));
  c.append(el('h3', '', title));
  return c;
}

// Label and value pairs. Every pair is listed, with — when it has no value, so a card always shows the same
// fields. A pair's optional third item, [field key, value], adds a button that searches the table for rows with
// that value (search.js).
export function kv(pairs) {
  const dl = el('dl', 'kv');
  for (const [k, v, find] of pairs) {
    const dd = el('dd', '', v === null || v === undefined || v === '' ? '—' : String(v));
    if (find && find[1] != null && find[1] !== '') dd.append(searchButton(k, find[0], String(find[1])));
    dl.append(el('dt', '', k), dd);
  }
  return dl;
}

const SEARCH_ICON = '<svg viewBox="0 0 16 16" width="13" height="13" aria-hidden="true"><circle cx="7" cy="7" r="4.5" fill="none" stroke="currentColor" stroke-width="1.6"/><path d="M10.5 10.5L14 14" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"/></svg>';

function searchButton(label, key, value) {
  const b = el('button', 'kvsearch');
  b.type = 'button';
  const what = state.tview === 'volumes' ? 'volumes' : 'arrays';
  b.title = `Find ${what} with this ${label.toLowerCase()} (adds ${searchFields().find(f => f.key === key)?.names[0] ?? key}: to the search)`;
  b.setAttribute('aria-label', b.title);
  b.innerHTML = SEARCH_ICON;
  b.addEventListener('click', ev => { ev.stopPropagation(); searchFor(key, value); });
  return b;
}

// Larger used-space chart. The SVG stretches to the card width, so labels are HTML around it (SVG text
// would be distorted by the stretch).
export function bigChart(points) {
  if (!points || points.length < 2) return null;
  const w = 600, h = 70;
  const t0 = points[0][0], t1 = points[points.length - 1][0];
  const ys = points.map(p => p[1]), lo = Math.min(...ys), hi = Math.max(...ys);
  const x = t => (t1 === t0 ? 0 : (t - t0) / (t1 - t0)) * w;
  const y = v => hi === lo ? h / 2 : 3 + (1 - (v - lo) / (hi - lo)) * (h - 6);
  const pts = points.map(p => `${x(p[0]).toFixed(1)},${y(p[1]).toFixed(1)}`).join(' ');
  const svg = svgEl('svg', { class: 'chart', viewBox: `0 0 ${w} ${h}`, preserveAspectRatio: 'none', role: 'img', 'aria-label': 'Used capacity over time' });
  svg.append(
    svgEl('polygon', { class: 'area', points: `${pts} ${w},${h} 0,${h}` }),
    svgEl('polyline', { class: 'line', points: pts, 'vector-effect': 'non-scaling-stroke' }));
  const day = t => new Date(t * 1000).toLocaleDateString(undefined, { month: 'short', day: 'numeric' });
  const row = (a, b) => { const d = el('div', 'chart-labels'); d.append(el('span', '', a), el('span', '', b)); return d; };
  const box = el('div', 'chartbox');
  box.append(row(`high ${size(hi)}`, `low ${size(lo)}`), svg, row(day(t0), day(t1)));
  return box;
}

// ----- Array log card -----
// Time range (24 h / 7 d / 30 d) and a regex text filter (! = not). Clicking an entry focuses on
// that issue (same summary and target): every occurrence in the kept history, with first and last seen.

export const logKey = e => `${e.Summary || ''}|${e.TargetType || ''}|${e.Target || ''}`;

export const logEpoch = e => e.Time ? Date.parse(e.Time) : 0;

export function logCard(r, d) {
  const lv = state.logView;
  if (lv.name !== r.Name) { lv.name = r.Name; lv.focus = null; }
  const lg = d.logs;
  const kept = (lg && lg.KeptDays) || 30;
  const card = dcard('Array log · critical, warning & notice entries', 'wide');

  if (!lg || !lg.Entries || (!lg.Entries.length && lg.Error)) {
    card.append(el('div', 'none',
      lg ? 'Could not read the log: ' + lg.Error
         : d.logsCollecting ? 'Collecting log entries…'
         : `Collected after each detail round (every ${state.detailMinutes} min), or press Collect Now.`));
    return card;
  }

  // Toolbar
  const tools = el('div', 'logtools');
  const ranges = [[1, '24 h'], [7, '7 d'], [30, '30 d']].filter(([n]) => n <= kept);
  const btns = ranges.map(([n, label]) => {
    const b = el('button', 'ghost', label);
    b.type = 'button';
    b.addEventListener('click', () => setDays(n));
    return [n, b];
  });
  const search = el('input');
  Object.assign(search, { type: 'search', placeholder: 'Filter entries (regex, ! = not)…', spellcheck: false, autocomplete: 'off' });
  search.setAttribute('aria-label', 'Filter this array\'s log entries by regular expression');
  search.dataset.keep = 'logsearch';
  search.value = lv.text;
  const searchBox = el('search');
  searchBox.setAttribute('aria-label', 'Array log filter');
  searchBox.append(search);
  tools.append('Show', ...btns.map(([, b]) => b), searchBox);
  withClearButton(search);

  const focusBar = el('div', 'logfocus');
  const summary = el('div', 'sub');
  const ul = el('ul', 'list loglist');
  card.append(tools, focusBar, summary, ul);

  function setDays(n) {
    lv.days = Math.max(1, Math.min(kept, Math.round(n) || 1));
    try { localStorage.setItem('hpeDashDetailLogDays', String(lv.days)); localStorage.removeItem('hpeDashLogDays'); } catch { /* ignore */ }
    lv.focus = null;
    apply();
  }
  search.addEventListener('input', () => { lv.text = search.value; apply(); });
  search.addEventListener('keydown', e => { if (e.key === 'Escape') { search.value = ''; lv.text = ''; apply(); } });

  function apply() {
    for (const [n, b] of btns) setOn(b, !lv.focus && n === lv.days);
    const tf = compileFilter(lv.text);
    search.classList.toggle('invalid', !!(tf && tf.error));
    search.title = tf && tf.error ? 'Invalid regex, matching literally: ' + tf.error
                                  : 'Matches summary, message, category, target and severity. Prefix with ! to exclude.';

    const all = lg.Entries;
    let shown;
    focusBar.replaceChildren();
    if (lv.focus) {
      // Focused issue: whole kept history, ignoring the day range, so the start of the issue is visible.
      shown = all.filter(e => logKey(e) === lv.focus);
      const times = shown.map(logEpoch).filter(Boolean);
      const first = times.length ? new Date(Math.min(...times)) : null;
      const last  = times.length ? new Date(Math.max(...times)) : null;
      const what = shown[0] ? `${shown[0].Summary || '(no summary)'}${shown[0].Target ? ' · ' + [shown[0].TargetType, shown[0].Target].filter(Boolean).join(' ') : ''}` : '';
      const txt = el('span', '', `${what} — ${shown.length} occurrence${shown.length === 1 ? '' : 's'}` +
        (first ? `, first seen ${first.toLocaleString()}` : '') + (last ? `, last seen ${last.toLocaleString()}` : '') +
        (lg.Truncated ? ` (only the newest ${all.length} entries are kept, so it may have started earlier)`
                      : ` (log kept for ${kept} days)`));
      const x = el('button', 'ghost x', 'Show all');
      x.type = 'button';
      x.addEventListener('click', () => { lv.focus = null; apply(); });
      focusBar.append(txt, x);
      focusBar.hidden = false;
    } else {
      const since = Date.now() - lv.days * 86400000;
      shown = all.filter(e => logEpoch(e) >= since);
      focusBar.hidden = true;
    }
    if (tf) shown = shown.filter(e => passes(tf, [e.Summary, e.Activity, e.Category, e.Target, e.TargetType, e.Severity]));

    const range = lv.focus ? 'for this issue' : `in the last ${lv.days === 1 ? '24 hours' : lv.days + ' days'}`;
    // When nothing is shown, the list's own message says so; the summary keeps only the collection details.
    const notes = shown.length ? [`${shown.length} entr${shown.length === 1 ? 'y' : 'ies'} ${range}`] : [];
    if (lg.CollectedAt) notes.push(`collected ${stamp(lg.CollectedAt)}`);
    if (lg.Saved) notes.push('saved copy, refreshed after the next detail round or Collect Now');
    if (lg.Stale) notes.push('not refreshed in the last round (timed out)');
    if (lg.Error) notes.push('partial: ' + lg.Error);
    if (d.logsCollecting) notes.push('refreshing…');
    if (!lv.focus && shown.length) notes.push('click an entry to trace that issue');
    const line = notes.join(' · ');
    summary.textContent = line.charAt(0).toUpperCase() + line.slice(1);

    ul.replaceChildren();
    if (!shown.length) {
      ul.append(el('li', 'none', lv.text ? 'No entries match the filter.' : `No critical, warning or notice entries ${range}.`));
      return;
    }
    for (const e of shown) {
      const li = el('li'); const body = el('div');
      // With no issue selected the summary is a button (the click reaches the row's handler), so it works from the keyboard.
      const head = el(lv.focus ? 'div' : 'button', 'lhead', e.Summary || e.Activity || '(no summary)');
      if (!lv.focus) head.type = 'button';
      body.append(head);
      if (e.Activity && e.Activity !== e.Summary) body.append(el('div', '', e.Activity));
      body.append(el('div', 'sub', [e.Severity, e.Time ? stamp(e.Time) : null, e.Category,
        e.Target ? `${e.TargetType ? e.TargetType + ' ' : ''}${e.Target}` : null].filter(Boolean).join(' · ')));
      li.append(el('span', 'dot ' + (e.Severity || 'info')), body);
      if (!lv.focus) {
        li.title = 'Show every occurrence of this issue';
        li.addEventListener('click', ev => { ev.stopPropagation(); lv.focus = logKey(e); apply(); });
      } else {
        li.style.cursor = 'default';
      }
      ul.append(li);
    }
  }
  apply();
  return card;
}

export function detailRow(r) {
  const tr = el('tr', 'detail-row');
  const td = el('td');
  td.colSpan = COLUMNS.length;
  tr.append(td);
  const cached = state.detail.cache[r.Name];
  if (!cached) { td.append(el('div', 'none', 'Loading details…')); return tr; }
  if (cached.error) { td.append(el('div', 'none', 'Could not load details: ' + cached.error)); return tr; }

  const d = cached.data, det = d.details || {}, grp = det.Group || {}, vols = det.Volumes;
  const wrap = el('div', 'detail');

  // Capacity
  const cap = dcard('Capacity');
  const chart = bigChart(d.history);
  if (chart) cap.append(chart); else cap.append(el('div', 'none', 'Chart appears once there are two or more history samples.'));
  const fi = forecastInfo(r);
  const sumLink = /** @type {HTMLAnchorElement} */ (el('a', 'sumlink', 'Executive summary ↗'));
  sumLink.href = `summary.html?array=${encodeURIComponent(r.Name)}`;
  sumLink.target = '_blank';
  sumLink.rel = 'noopener';
  sumLink.title = 'This array\'s executive summary: view, print, edit its notes, download or email it as a Word document';
  cap.append(sumLink);
  cap.append(kv([
    ['Used', r.UsedBytes !== null ? `${size(r.UsedBytes)} of ${size(r.CapacityBytes)}` : '—'],
    ['Free', r.FreeBytes !== null ? `${size(r.FreeBytes)} (${pctText(r)})` : '—'],
    ['Forecast', fi ? fi.text : null]
  ]));
  if (fi && fi.tip) { const ft = el('div', 'sub', fi.tip); ft.style.whiteSpace = 'pre-line'; ft.style.margin = '6px 0'; cap.append(ft); }
  // Efficiency: data reduction (dedupe + compression, what actually saves disk) first; clone sharing and thin
  // provisioning separately, since they don't reduce stored data. Falls back to savings_ratio only on
  // NimbleOS versions without the detailed fields, labeled as total savings.
  const ratio = (r, b) => r == null ? null : `${Number(r).toFixed(2)} : 1` + (b != null && Number(b) > 0 ? ` · saves ${size(Number(b))}` : '');
  const eff = [
    ['Data reduction', ratio(grp.DataReductionRatio, grp.DataReductionBytes)],
    ['  Deduplication', ratio(grp.DedupeRatio, grp.DedupeBytes)],
    ['  Compression', ratio(grp.CompressionRatio, grp.CompressionBytes)],
    ['Clones', ratio(grp.CloneRatio, grp.CloneBytes)],
    ['Thin provisioning', grp.ThinRatio != null ? `${Number(grp.ThinRatio).toFixed(2)} : 1` + (grp.ThinBytes != null ? ` · ${size(Number(grp.ThinBytes))} provisioned, unwritten` : '') : null]
  ];
  // NimbleOS versions without the detailed fields report only total savings (which includes thin provisioning).
  if (eff.every(([, v]) => v == null) && grp.SavingsRatio != null) eff.push(['Total savings', `${Number(grp.SavingsRatio).toFixed(2)} : 1 (incl. thin provisioning)`]);
  cap.append(el('div', 'sub', 'Efficiency, as reported by the array'));
  const effList = kv(eff);
  effList.classList.add('eff');
  cap.append(effList);
  if (grp.VolumeUsageBytes || grp.SnapshotUsageBytes) {
    const v = Number(grp.VolumeUsageBytes || 0), sn = Number(grp.SnapshotUsageBytes || 0), tot = v + sn || 1;
    const split = el('div', 'split');
    const a = el('span', 'vol'); a.style.width = (v / tot * 100) + '%';
    const b = el('span', 'snap'); b.style.width = (sn / tot * 100) + '%';
    split.append(a, b);
    const legend = el('div', 'legend-row');
    const item = (cls, text) => { const s = el('span'); const i = el('i'); i.className = ''; i.style.background = cls; s.append(i, text); return s; };
    legend.append(item('var(--accent)', `Volumes ${(v / tot * 100).toFixed(0)}%`),
                  item('var(--violet)', `Snapshots ${(sn / tot * 100).toFixed(0)}%`));
    const label = el('div', 'sub', 'Share of data: volumes vs snapshots');
    const why = `Compressed volume data ${size(v)}, snapshot data ${size(sn)}. These are counted before ` +
                `deduplication, so they add up to more than Used.`;
    for (const e of [label, split, legend]) { e.title = why; e.style.cursor = 'help'; }
    cap.append(label, split, legend);
  }
  wrap.append(cap);

  // Performance (last 5 minutes, collected every round)
  const pc = dcard('Performance · last 5 minutes', 'perf');
  const pf = r.Perf;
  if (pf) {
    pc.append(kv([
      ['IOPS', `${iopsText(pf.Iops)} · R ${iopsText(pf.ReadIops)} · W ${iopsText(pf.WriteIops)}`],
      ['Throughput', `${rate(pf.Throughput)} · R ${rate(pf.ReadThroughput)} · W ${rate(pf.WriteThroughput)}`],
      ['Latency', `${latText(pf.Latency)} · R ${latText(pf.ReadLatency)} · W ${latText(pf.WriteLatency)} (average weighted by IOPS)`],
      ['Queue depth', (() => {
        const rq = qdOf(pf.ReadIops, pf.ReadLatency), wq = qdOf(pf.WriteIops, pf.WriteLatency);
        const all = rq == null && wq == null ? qdOf(pf.Iops, pf.Latency) : (rq || 0) + (wq || 0);
        return `${qdText(all)} · R ${qdText(rq)} · W ${qdText(wq)} (outstanding I/Os, IOPS × latency)`;
      })()],
      ['Volumes', pf.Volumes]
    ]));
    if (pf.Busiest && pf.Busiest.length) {
      pc.append(el('div', 'sub', 'Busiest volumes'));
      // Fixed layout: the numbers keep their width and long volume names are shortened with … (full name on hover),
      // so the table always fits the card.
      const t = el('table', 'busiest'); const hd = el('tr');
      for (const [h, num] of [['Volume'], ['IOPS', 1], ['MiB/s', 1], ['ms', 1]]) hd.append(el('th', num ? 'num' : '', h));
      t.append(el('thead')); t.tHead.append(hd);
      const tb = el('tbody');
      for (const v of pf.Busiest) {
        const row = el('tr');
        const vn = el('td', 'vname', v.Name || '—');
        vn.title = v.Name || '';
        row.append(vn, el('td', 'num', iopsText(v.Iops)), el('td', 'num', (v.Throughput / 1048576).toFixed(1)),
                   el('td', 'num', v.Latency == null ? '—' : (v.Latency / 1000).toFixed(2)));
        tb.append(row);
      }
      t.append(tb);
      pc.append(t);
    }
    if (pf.Volumes) {
      const all = el('button', 'ghost allvols', `All ${Number(pf.Volumes).toLocaleString()} volumes →`);
      all.type = 'button';
      all.title = `Show ${r.Name}'s volumes in the Volumes view`;
      all.addEventListener('click', () => showVolumesFor(r.Name));
      pc.append(all);
    }
    if (pf.CollectedAt) pc.append(el('div', 'sub', `Read ${stamp(pf.CollectedAt)}`));
  } else {
    pc.append(el('div', 'none', r.PerfError || (r.Status === 'Up' ? 'Collected with the next round.' : 'Not available while the array cannot be read.')));
  }
  wrap.append(pc);

  // Member arrays. Most groups have one or two members, so each is shown as a label/value list rather than a
  // table, which would wrap badly in a third-width card. Larger groups get a compact table that scrolls.
  const members = det.Members || [];
  const mem = dcard(members.length > 1 ? `Member arrays (${members.length})` : 'Member array');
  if (members.length && members.length <= 2) {
    members.forEach((m, i) => {
      if (i) mem.append(el('hr', 'sep'));
      mem.append(kv([
        ['Name', m.Name],
        ['Model', m.Model],
        ['Serial', m.Serial],
        ['NimbleOS', m.Version || grp.Version],
        ['Role', m.Role]
      ]));
    });
  } else if (members.length) {
    const t = el('table', 'members'); const hd = el('tr');
    for (const h of ['Name', 'Model', 'Serial', 'NimbleOS']) hd.append(el('th', '', h));
    t.append(el('thead')); t.tHead.append(hd);
    const tb = el('tbody');
    for (const m of members) {
      const row = el('tr');
      for (const v of [m.Name, m.Model, m.Serial, m.Version || grp.Version]) row.append(el('td', '', v || '—'));
      tb.append(row);
    }
    t.append(tb);
    const scroller = el('div', 'hscroll'); scroller.append(t); mem.append(scroller);
  } else {
    mem.append(el('div', 'none', det.CollectedAt ? 'Not available.' : 'Collected with the next detail refresh (or press Collect Now).'));
  }
  // Group version only when it adds something (no members listed, or it differs from theirs).
  if (grp.Version && (!members.length || members.some(m => m.Version && m.Version !== grp.Version))) {
    mem.append(kv([['Group version', grp.Version]]));
  }
  wrap.append(mem);

  // Hardware: problems first, then controllers, shelves and disks
  wrap.append(hardwareCard(r));

  // Performance history (24 h / 7 d / 30 d), full width under the first row
  wrap.append(perfHistoryCard(r));

  // Alarms
  // Full width, so the three cards above share their row and get wider.
  const al = dcard(`Active alarms${d.alarms && d.alarms.length ? ` (${r.AlarmTotal ?? r.AlarmCount})` : ''}`, 'wide');
  if (d.alarms && d.alarms.length) {
    const ul = el('ul', 'list');
    for (const a of d.alarms) {
      const li = el('li'); const body = el('div');
      body.append(el('div', '', `${a.Object ? a.Object + ': ' : ''}${a.Description || '(no description)'}${a.Acknowledged ? ' · ✓ acknowledged' : ''}`),
                  el('div', 'sub', [a.Severity, a.Category, a.Onset ? stamp(a.Onset) : null].filter(Boolean).join(' · ')));
      li.append(el('span', 'dot ' + (a.Severity || 'info')), body);
      ul.append(li);
    }
    al.append(ul);
  } else {
    al.append(el('div', 'none', r.AlarmError ? r.AlarmError : 'No active alarms.'));
  }
  wrap.append(al);

  // Top volumes
  const vc = dcard(vols ? `Top volumes by used space · ${vols.Count} volumes${vols.Offline ? `, ${vols.Offline} offline` : ''}` : 'Top volumes by used space', 'wide');
  if (vols && vols.Top && vols.Top.length) {
    const t = el('table', 'vols'); const hd = el('tr');
    for (const [h, num] of [['Volume'], ['Used', 1], ['Size', 1], ['% of array used', 1], ['Snapshots', 1], ['Snapshot usage', 1], ['Connections', 1], ['Performance policy']]) {
      hd.append(el('th', num ? 'num' : '', h));
    }
    t.append(el('thead')); t.tHead.append(hd);
    const tb = el('tbody');
    for (const v of vols.Top) {
      const row = el('tr');
      const name = el('td', '', v.Name || '—');
      if (v.Online === false) name.append(el('span', 'offline', ' offline'));
      row.append(name,
        el('td', 'num', v.UsedBytes != null ? size(Number(v.UsedBytes)) : '—'),
        el('td', 'num', v.SizeBytes != null ? size(Number(v.SizeBytes)) : '—'),
        el('td', 'num', v.UsedBytes != null && r.UsedBytes ? (Number(v.UsedBytes) / r.UsedBytes * 100).toFixed(1) + '%' : '—'),
        el('td', 'num', v.Snaps ?? '—'),
        el('td', 'num', v.SnapBytes != null ? size(Number(v.SnapBytes)) : '—'),
        el('td', 'num', v.Connections ?? '—'),
        el('td', '', v.PerfPolicy || '—'));
      tb.append(row);
    }
    t.append(tb); vc.append(t);
  } else {
    vc.append(el('div', 'none', det.CollectedAt ? 'Not available.' : 'Collected with the next detail refresh (or press Collect Now).'));
  }
  wrap.append(vc);

  // Array log entries (critical, warning and notice), filterable
  wrap.append(logCard(r, d));

  // Recent events for this array
  const days = d.eventDays || 7;
  const ev = dcard(`Events, last ${days} days`, 'wide');
  if (d.events && d.events.length) {
    const ul = el('ul', 'list');
    for (const e of d.events) {
      const li = el('li'); const body = el('div');
      body.append(el('div', '', arrows(e.text)), el('div', 'sub', eventWhen(e.t)));
      li.append(el('span', 'dot ' + e.level), body);
      ul.append(li);
    }
    ev.append(ul);
  } else {
    ev.append(el('div', 'none', `No events in the last ${days} days.`));
  }
  wrap.append(ev);

  const foot = el('div', 'detail-foot');
  foot.append(el('span', '', det.CollectedAt
    ? `Details collected ${stamp(det.CollectedAt)} · refreshed every ${state.detailMinutes} min, or press Collect Now`
    : `Details not collected yet · they're gathered every ${state.detailMinutes} min, or press Collect Now`));
  for (const e of det.Errors || []) foot.append(el('span', 'err', e));
  wrap.append(foot);

  td.append(wrap);
  return tr;
}
