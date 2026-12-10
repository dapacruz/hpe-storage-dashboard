// The executive summary page (summary.html?array=<name>): one array's summary from /api/summary, laid out like
// the Word document the server writes (SummaryDocx.ps1), with charts drawn as SVG. Also edits the array's notes
// (what the arrays can't report) and emails the summary as PDF or Word.

import { setFormats } from './summaryformat.js';

const $ = id => /** @type {any} */ (document.getElementById(id));

/** @returns {any} */
function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined && text !== null) e.textContent = text;
  return e;
}

const SVG = 'http://www.w3.org/2000/svg';
/** @returns {any} */
function svg(tag, attrs = {}, text) {
  const e = document.createElementNS(SVG, tag);
  for (const [k, v] of Object.entries(attrs)) e.setAttribute(k, String(v));
  if (text !== undefined) e.textContent = text;
  return e;
}

// ----- Formatting (the same rules as the server's Format-Summary* functions) -----------------------------------

const TIB = 1024 ** 4, GIB = 1024 ** 3;
const num = (v, d = 0) => Number(v).toLocaleString('en-US', { minimumFractionDigits: d, maximumFractionDigits: d });
function size(bytes, short = false) {
  if (bytes == null) return '—';
  let v = bytes / TIB, unit = 'TiB';
  if (Math.abs(v) < 1) { v = bytes / GIB; unit = 'GiB'; }
  const d = !short ? 2 : Math.abs(v) >= 100 ? 0 : Math.abs(v) >= 10 ? 1 : 2;
  return `${num(v, d)} ${unit}`;
}
const share = p => p == null ? 'n/a' : p <= 0 ? '–' : p < 2 ? '<2%' : `${Math.round(p)}%`;
const lat = us => us == null ? 'n/a' : `${num(us / 1000, us < 10000 ? 2 : 1)} ms`;
const period = days => { const n = Math.max(1, Math.round(days || 0)); return n === 1 ? 'last day' : `last ${n} days`; };
const longDate = iso => new Date(iso).toLocaleDateString('en-GB', { day: 'numeric', month: 'long', year: 'numeric' });
const plural = (n, word) => `${n} ${word}${n === 1 ? '' : 's'}`;
const rate = bps => bps == null ? 'n/a' : bps / 1048576 >= 1024 ? `${num(bps / 1073741824, 2)} GiB/s` : `${num(bps / 1048576, 1)} MiB/s`;
const qd = v => v == null ? 'n/a' : num(v, v < 1 ? 2 : v < 10 ? 1 : 0);
// Heat shades for a share in the protection table, light to dark (white text on the darkest).
const heat = p => p <= 0 ? null : p < 2 ? '#F4F8FC' : p < 25 ? '#DCE8F6' : p < 50 ? '#B5CEEC' : p < 75 ? '#7DA6DA' : '#2F6DB5';
// Unprotected shares are a risk, not coverage: orange.
const heatWarm = p => p <= 0 ? null : p < 2 ? '#FEF6F1' : p < 25 ? '#FCE3D3' : p < 50 ? '#F8C3A3' : p < 75 ? '#EF9466' : '#C8582A';
const SERIES = ['#2E7DD7', '#F05A7E', '#8CBD22', '#808080', '#3F3F46', '#2A9090', '#6E6B21', '#C4C243', '#E0884B', '#7A5195', '#4FB0C6', '#B5651D'];

// ----- State ------------------------------------------------------------------------------------------------

const params = new URLSearchParams(location.search);
let arrayName = params.get('array') || '';
/** @type {any} */
let summary = null;

function showError(msg) { const e = $('error'); e.textContent = msg || ''; e.hidden = !msg; }

async function load() {
  if (!arrayName) { $('doc').replaceChildren(el('p', 'loading', 'Choose an array.')); return; }
  try {
    const r = await fetch(`api/summary?array=${encodeURIComponent(arrayName)}`, { cache: 'no-store' });
    if (!r.ok) throw new Error(await r.text() || `HTTP ${r.status}`);
    summary = await r.json();
    showError('');
    render();
  } catch (e) {
    showError(`Could not load the summary: ${e.message}`);
  }
}

async function loadArrays() {
  try {
    const r = await fetch('api/status', { cache: 'no-store' });
    const d = await r.json();
    const pick = $('arrayPick');
    pick.replaceChildren();
    for (const a of d.arrays) {
      const o = el('option', '', a.GroupName && a.GroupName !== a.Name ? `${a.GroupName} (${a.Name})` : a.Name);
      o.value = a.Name;
      pick.append(o);
    }
    if (!arrayName && d.arrays.length) { arrayName = d.arrays[0].Name; history.replaceState(null, '', `?array=${encodeURIComponent(arrayName)}`); load(); }
    pick.value = arrayName;
  } catch { /* the select stays empty; the summary still loads from the URL */ }
}

// ----- Rendering ----------------------------------------------------------------------------------------------

function bullet(item) {
  const li = el('li');
  if (item.lead) li.append(el('b', '', item.lead + (item.text ? ' ' : '')));
  if (item.text) li.append(item.text);
  return li;
}

function render() {
  const s = summary;
  document.title = `${s.group} · Executive summary`;
  $('docxLink').href = `api/summary/docx?array=${encodeURIComponent(s.array)}`;
  fillNotes(s.notes);
  const mail = s.mail || {};
  $('mailBtn').disabled = !mail.enabled;
  $('mailBtn').title = mail.enabled ? 'Email this summary as a PDF or Word document' : mail.why;
  if (!$('mailTo').value) $('mailTo').value = mail.recipients || '';
  setFormats($('mailFormat'), mail);

  const doc = $('doc');
  doc.replaceChildren();
  const page = el('section', 'page');
  doc.append(page);

  page.append(el('h1', 'title', s.title));
  let details = `Array group: ${s.group}`;
  if (s.group !== s.array) details += ` (${s.array})`;
  if (s.model) details += `  ·  ${s.model}`;
  if (s.version) details += `  ·  NimbleOS ${s.version}`;
  page.append(el('p', 'source details', details), el('p', 'source', `Source: HPE Storage Dashboard, generated ${longDate(s.generatedAt)}`));
  if (s.stale) {
    page.append(el('p', 'stale', `The array could not be read in the last collection (${s.status}); figures are from the last successful read (${s.collectedAt ? new Date(s.collectedAt).toLocaleString() : 'never'}).`));
  }

  // Tiles. Open support cases can be changed right on the tile (0 unless entered).
  const sv = s.savings, rec = s.recommendation;
  const tiles = el('div', 'tiles');
  const tile = (value, label, sub) => { const t = el('div', 'tile'); const v = el('div', 'v', value); t.append(v, el('div', 'l', label), el('div', 's', sub)); tiles.append(t); return v; };
  tile(sv.available && sv.ratio ? `${num(sv.ratio, 2)}x` : '—', 'Data reduction', 'Compression + deduplication');
  tile(sv.available ? size(sv.totalBytes, true) : '—', 'Capacity saved', sv.available ? `${Math.round(sv.totalPct)}% of pre-savings data` : 'Not collected yet');
  const casesValue = tile(String(s.support.cases), 'Open support cases', 'Tracked with HPE support');
  editable(casesValue, { label: 'Open support cases (a number)', single: true }, text => {
    const n = Number(text);
    if (!/^\d+$/.test(text) || n < 0) throw new Error('Open support cases must be a whole number.');
    return { supportCases: n };
  });
  tile(rec.headline, rec.label, rec.detail || '');
  page.append(tiles);

  page.append(el('h2', '', 'Key findings'));
  const kf = el('ul', 'bullets');
  for (const f of s.findings) kf.append(bullet(f));
  page.append(kf);

  // 1. Capacity and performance
  const cap = s.capacity, pf = s.performance;
  page.append(el('h2', '', '1. Capacity and performance'));
  const dl = el('div', 'facts');
  const fact = (k, v) => { const p = el('p'); p.append(el('b', '', `${k}: `), v); dl.append(p); };
  if (cap.usedPct != null) {
    fact('Capacity', `${size(cap.usedBytes)} used of ${size(cap.capacityBytes)} (${Math.round(cap.usedPct)}% full, ${num(cap.freePct, 1)}% free)`);
    let growth = 'Not enough history yet';
    if (cap.state === 'flat') growth = `Not growing over the last ${cap.windowDays} days`;
    if (cap.state === 'growing') {
      growth = `${size(cap.growthPerDay, true)} a day over the last ${cap.windowDays} days`;
      if (cap.daysToWarning > 0) growth += `; warning level (${cap.warningPct}% free) in about ${Math.round(cap.daysToWarning)} days`;
      if (cap.fullDate) growth += `; full in about ${Math.round(cap.daysToFull)} days (${longDate(cap.fullDate)})`;
    }
    fact('Growth', growth);
  } else {
    dl.append(el('p', 'muted', 'Capacity not read yet.'));
  }
  dl.append(el('h4', '', `Performance, ${period(pf.days)}, ${pf.window}`));
  if (pf.samples) {
    fact('IOPS', `${num(pf.avgIops)} average, ${num(pf.peakIops)} peak`);
    fact('Throughput', `${rate(pf.avgThroughput)} average, ${rate(pf.peakThroughput)} peak`);
    fact('Latency', `${lat(pf.avgLatencyUs)} average, ${lat(pf.p95LatencyUs)} at the 95th percentile`);
    fact('Queue depth', `${qd(pf.avgQueueDepth)} average, ${qd(pf.peakQueueDepth)} peak`);
    fact('Performance spikes', `${pf.spikes} in the ${period(pf.spikeDays)}`);
  } else {
    dl.append(el('p', 'muted', `No performance samples on ${pf.window} yet.`));
  }
  if (s.notes.cpuPercent != null) fact('Controller CPU', `About ${Math.round(s.notes.cpuPercent)}% (from InfoSight)`);
  if (!rec.derived) fact('InfoSight recommendation', `${rec.headline}${rec.detail ? ` (${rec.detail})` : ''}`);
  page.append(dl);

  // 2. Open support cases: the text can be changed in place ("No open support cases." unless typed in).
  page.append(el('h2', '', '2. Open support cases'));
  const support = el('div', 'support', s.support.text);
  editable(support, { label: 'Open support cases text' }, text => ({ supportNotes: text === s.support.defaultText ? '' : text }));
  page.append(support);

  // 3. Space savings
  page.append(el('h2', '', '3. Space savings'));
  if (sv.available) {
    page.append(el('p', 'muted', 'How much data the array holds before and after data reduction.'));
    const t = el('table', 'savings');
    t.innerHTML = '<thead><tr><th>Measure</th><th class="num">Data (TiB)</th><th class="num">% of pre-savings</th></tr></thead>';
    const tb = el('tbody');
    const row = (label, bytes, pct, minus, total) => {
      const tr = el('tr', total ? 'total' : '');
      tr.append(el('td', '', label), el('td', 'num', (minus ? '−' : '') + num(bytes / TIB, 2)), el('td', 'num', `${num(pct, 1)}%`));
      tb.append(tr);
    };
    row('Capacity used (pre-savings)', sv.preBytes, 100);
    row('Compression savings', sv.compressionBytes, sv.compressionPct, true);
    row('Deduplication savings', sv.dedupeBytes, sv.dedupePct, true);
    row('Total savings', sv.totalBytes, sv.totalPct, true, true);
    row('Capacity used (post-savings)', sv.postBytes, sv.postPct, false, true);
    t.append(tb);
    page.append(t);
    if (sv.ratio) {
      const p = el('p', 'ratio');
      p.append(el('b', '', 'Data reduction ratio: '),
        `${num(sv.preBytes / TIB, 2)} ÷ ${num(sv.postBytes / TIB, 2)} = ${num(sv.ratio, 2)}x. Every ${num(sv.ratio, 2)} TiB written takes about 1 TiB of physical space.`);
      page.append(p);
    }
  } else {
    page.append(el('p', 'muted', 'Not available yet: the array\'s savings figures are read with the detail data (every few minutes after startup).'));
  }

  // 4. Data protection
  const prot = s.protection;
  page.append(el('h2', '', '4. Data protection by application'));
  if (prot.available) {
    page.append(el('p', 'muted', 'Volumes are grouped into applications by their performance policy\'s application category. Each value is the share ' +
      'of that application\'s data (used space, volumes and snapshots) in the category. Darker cells mean a larger share.'));
    page.append(protectionTable(prot));
    page.append(el('p', 'legend', '"–" = none   ·   "<2%" = a sliver   ·   Frequency is the shortest snapshot interval of the volume\'s collection, ' +
      'retention the longest. Replicated, local only and unprotected add up to 100%; unprotected is shaded orange.'));
    page.append(el('h3', '', 'What the table shows'));
    const ul = el('ul', 'bullets');
    for (const n of s.protectionNotes) ul.append(bullet(n));
    page.append(ul);
  } else {
    page.append(el('p', 'muted', prot.reason));
  }

  // Appendix
  if (sv.available || (prot.available && prot.apps.length)) {
    const ap = el('section', 'page appendix');
    ap.append(el('h2', '', 'Appendix: charts'), el('p', 'muted', 'The figures above as charts, for reference.'));
    if (sv.available && sv.preBytes > 0) {
      ap.append(el('h3', '', 'A1. Space savings'));
      const row = el('div', 'chartrow');
      row.append(waterfall(sv), donut(sv));
      ap.append(row);
    }
    if (prot.available && prot.apps.length) {
      ap.append(el('h3', '', 'A2. Data protection'));
      const apps = prot.apps.slice(0, SERIES.length);
      ap.append(grouped('RPO', 'Snapshot schedule intervals', prot.freqColumns.map(c => c.label), apps, a => a.freq));
      ap.append(grouped('Local retention configuration', 'Snapshot schedule retention period', prot.retainColumns.map(c => c.label), apps, a => a.retain));
      ap.append(grouped('Disaster recovery', '', ['Unprotected', 'Local only', 'Replicated'], apps, a => [a.unprotected, a.local, a.replicated]));
    }
    doc.append(ap);
  }
}

// Application, Volumes, then the frequency, retention and disaster recovery groups: each labeled over a thin dark
// rule, with a white gutter between groups. A group of one column is wider so its label fits.
function protectionTable(prot) {
  const groups = [
    { label: 'Snapshot frequency (RPO)', cols: prot.freqColumns.map(c => c.label), values: a => a.freq },
    { label: 'Local snapshot retention', cols: prot.retainColumns.map(c => c.label), values: a => a.retain },
    { label: 'Disaster recovery', cols: ['Replicated', 'Local only', 'Unprotected'], values: a => [a.replicated, a.local, a.unprotected], warm: 2, unit: 1.1 }
  ].filter(g => g.cols.length);
  for (const g of groups) g.unit ??= g.cols.length === 1 ? 1.5 : 1;
  const units = groups.reduce((n, g) => n + g.unit * g.cols.length, 0) || 1;
  const gap = 1.5, appW = 19.5, volW = 8, dataW = 100 - appW - volW - gap * groups.length;
  const t = el('table', 'prot');
  const cg = el('colgroup');
  const col = w => { const c = el('col'); c.style.width = `${w}%`; cg.append(c); };
  col(appW); col(volW);
  for (const g of groups) { col(gap); for (const _ of g.cols) col(dataW * g.unit / units); }
  t.append(cg);
  const thead = el('thead');
  const top = el('tr', 'group'), sub = el('tr', 'sub');
  const head = (cls, text) => { const th = el('th', cls, text); th.rowSpan = 2; top.append(th); };
  head('app', 'Application'); head('vol', 'Volumes');
  for (const g of groups) {
    top.append(el('td', 'gap'));
    const th = el('th', 'grp', g.label);
    th.colSpan = g.cols.length;
    top.append(th);
    sub.append(el('td', 'gap'));
    for (const c of g.cols) sub.append(el('th', 'col', c));
  }
  thead.append(top, sub);
  const tb = el('tbody');
  for (const a of [...prot.apps, prot.all]) {
    const tr = el('tr', a === prot.all ? 'all' : '');
    tr.append(el('td', 'app', a.name), el('td', 'vol', String(a.volumes)));
    for (const g of groups) {
      tr.append(el('td', 'gap'));
      g.values(a).forEach((p, i) => {
        const td = el('td', p >= 75 ? 'dark' : p <= 0 ? 'none' : '', share(p));
        const bg = (i === g.warm ? heatWarm : heat)(p);
        if (bg) td.style.background = bg;
        tr.append(td);
      });
    }
    tb.append(tr);
  }
  t.append(thead, tb);
  return t;
}

// ----- Charts -------------------------------------------------------------------------------------------------

function chartFrame(title, subtitle, w, h) {
  const fig = el('figure', 'chart');
  fig.append(el('figcaption', '', title));
  if (subtitle) fig.append(el('div', 'chart-sub', subtitle));
  const s = svg('svg', { viewBox: `0 0 ${w} ${h}`, role: 'img', 'aria-label': title });
  fig.append(s);
  return { fig, s };
}

// Value axis with gridlines; returns y(v).
function axis(s, { x0, x1, y0, y1, max, ticks, fmt, label }) {
  const y = v => y0 - (v / max) * (y0 - y1);
  for (let i = 0; i <= ticks; i++) {
    const v = max * i / ticks, yy = y(v);
    s.append(svg('line', { x1: x0, x2: x1, y1: yy, y2: yy, stroke: i ? '#E1E6EB' : '#B8C2CC' }));
    s.append(svg('text', { x: x0 - 6, y: yy + 3, 'text-anchor': 'end', class: 'tick' }, fmt(v)));
  }
  if (label) s.append(svg('text', { x: 12, y: (y0 + y1) / 2, transform: `rotate(-90 12 ${(y0 + y1) / 2})`, 'text-anchor': 'middle', class: 'tick' }, label));
  return y;
}

function niceMax(v) {
  if (v <= 0) return 1;
  const p = 10 ** Math.floor(Math.log10(v)), m = v / p;
  return ([1, 1.2, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10].find(step => m <= step) || 10) * p;
}

function waterfall(sv) {
  const W = 640, H = 270, x0 = 56, x1 = W - 10, y0 = H - 40, y1 = 14;
  const { fig, s } = chartFrame('Space savings', 'Capacity used before and after compression and deduplication', W, H);
  const pre = sv.preBytes / TIB, comp = sv.compressionBytes / TIB, dd = sv.dedupeBytes / TIB, post = sv.postBytes / TIB;
  const max = niceMax(pre);
  const y = axis(s, { x0, x1, y0, y1, max, ticks: 4, fmt: v => num(v), label: 'Data (TiB)' });
  const bars = [
    ['Capacity used (pre-savings)', 0, pre, '#808080'], ['Compression savings', pre - comp, comp, '#2F7ED8'],
    ['Deduplication savings', post, dd, '#2F7ED8'], ['Capacity used (post-savings)', 0, post, '#01876A']
  ];
  const slot = (x1 - x0) / bars.length, bw = slot * 0.62;
  bars.forEach(([label, base, v, color], i) => {
    const x = x0 + slot * i + (slot - bw) / 2;
    const top = y(base + v), h = Math.max(1, y(base) - top);
    s.append(svg('rect', { x, y: top, width: bw, height: h, fill: color }));
    s.append(svg('text', { x: x + bw / 2, y: h > 16 ? top + h / 2 + 4 : top - 4, 'text-anchor': 'middle', class: h > 16 ? 'barlabel' : 'tick' },
      `${i === 1 || i === 2 ? '−' : ''}${num(v, 2)} TiB`));
    s.append(svg('text', { x: x + bw / 2, y: y0 + 16, 'text-anchor': 'middle', class: 'tick' }, label));
  });
  return fig;
}

function donut(sv) {
  const W = 240, H = 270, cx = 120, cy = 125, r = 88, sw = 26;
  const { fig, s } = chartFrame('Data reduction', 'Share of pre-savings data', W, H);
  const saved = sv.totalBytes / sv.preBytes, C = 2 * Math.PI * r;
  s.append(svg('circle', { cx, cy, r, fill: 'none', stroke: '#5B9BE0', 'stroke-width': sw }));
  s.append(svg('circle', { cx, cy, r, fill: 'none', stroke: '#AECDF2', 'stroke-width': sw, 'stroke-dasharray': `${saved * C} ${C}`, transform: `rotate(-90 ${cx} ${cy})` }));
  s.append(svg('text', { x: cx, y: cy + 4, 'text-anchor': 'middle', class: 'big' }, `${num(sv.ratio, 2)}x`));
  s.append(svg('text', { x: cx, y: cy + 24, 'text-anchor': 'middle', class: 'tick' }, 'Reduction'));
  const lg = [['Stored', '#5B9BE0', 1 - saved], ['Saved', '#AECDF2', saved]];
  lg.forEach(([label, color, f], i) => {
    const lx = 30 + i * 100;
    s.append(svg('rect', { x: lx, y: H - 22, width: 10, height: 10, fill: color }));
    s.append(svg('text', { x: lx + 14, y: H - 13, class: 'tick' }, `${label} ${Math.round(f * 100)}%`));
  });
  return fig;
}

function grouped(title, axisTitle, cats, apps, valuesOf) {
  const W = 940, H = 280, x0 = 46, x1 = W - 10, y0 = H - 62, y1 = 12;
  const { fig, s } = chartFrame(title, 'Applications derived from the volume performance policy' + (axisTitle ? `  ·  ${axisTitle}` : ''), W, H);
  if (!cats.length) { fig.append(el('p', 'muted', 'No snapshot schedules.')); return fig; }
  const y = axis(s, { x0, x1, y0, y1, max: 100, ticks: 4, fmt: v => String(v), label: '% of app data' });
  const slot = (x1 - x0) / cats.length, bw = Math.min(slot * 0.8 / apps.length, 56), inner = bw * apps.length;
  cats.forEach((c, ci) => {
    const gx = x0 + slot * ci + (slot - inner) / 2;
    apps.forEach((a, ai) => {
      const v = valuesOf(a)[ci] || 0;
      if (v <= 0) return;
      const rect = svg('rect', { x: gx + ai * bw + 1, y: y(v), width: Math.max(1, bw - 2), height: Math.max(1, y0 - y(v)), fill: SERIES[ai] });
      rect.append(svg('title', {}, `${a.name}, ${c}: ${share(v)}`));
      s.append(rect);
    });
    s.append(svg('text', { x: x0 + slot * ci + slot / 2, y: y0 + 16, 'text-anchor': 'middle', class: 'tick' }, c));
  });
  // Legend, wrapping onto a second line if needed
  let lx = x0, ly = H - 30;
  apps.forEach((a, i) => {
    const w = 22 + a.name.length * 6.4;
    if (lx + w > x1) { lx = x0; ly += 16; }
    s.append(svg('rect', { x: lx, y: ly - 9, width: 10, height: 10, fill: SERIES[i] }));
    s.append(svg('text', { x: lx + 14, y: ly, class: 'legend' }, a.name));
    lx += w;
  });
  return fig;
}

// ----- Editing in place ---------------------------------------------------------------------------------------

// Saves some of the array's notes, keeping the rest, and reloads the summary.
async function saveNotes(changes) {
  const notes = { ...summary.notes, ...changes };
  delete notes.updatedAt;
  await post('api/summary/notes', { array: arrayName, notes });
  await load();
}

// Makes an element editable in place: click, type, then Enter (single line) or click away to save. toNotes turns
// the text into the notes to save, or throws to reject it.
function editable(node, { label, single = false }, toNotes) {
  node.contentEditable = 'plaintext-only';
  node.classList.add('editable');
  node.title = `${label}: click to change${single ? ', Enter to save' : ''}. Saved for this array.`;
  node.setAttribute('role', 'textbox');
  node.setAttribute('aria-label', label);
  if (!single) node.setAttribute('aria-multiline', 'true');
  const original = node.innerText;
  node.addEventListener('keydown', e => {
    if (e.key === 'Escape') { node.innerText = original; node.blur(); }
    if (e.key === 'Enter' && single) { e.preventDefault(); node.blur(); }
  });
  node.addEventListener('blur', async () => {
    const text = node.innerText.trim();
    if (text === original.trim()) return;
    try {
      await saveNotes(toNotes(text));
    } catch (err) {
      node.innerText = original;
      showError(`Not saved: ${err.message}`);
    }
  });
}

// ----- Notes and email ----------------------------------------------------------------------------------------

function fillNotes(notes) {
  const f = $('notes');
  if (f.contains(document.activeElement)) return;   // don't overwrite what's being typed
  for (const name of ['supportCases', 'cpuPercent', 'recommendation', 'recommendationDetail', 'supportNotes', 'comments']) {
    f.elements[name].value = notes[name] ?? '';
  }
}

async function post(path, body) {
  const r = await fetch(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
  const text = await r.text();
  if (!r.ok) throw new Error(text || `HTTP ${r.status}`);
  return text ? JSON.parse(text) : null;
}

function toggle(btn, panel) {
  const open = panel.hidden;
  panel.hidden = !open;
  btn.setAttribute('aria-expanded', String(open));
  if (open) panel.querySelector('input, textarea')?.focus();
}

async function watchMail() {
  const status = $('mailStatus');
  for (let i = 0; i < 90; i++) {
    await new Promise(r => setTimeout(r, 2000));
    try {
      const m = await (await fetch('api/summary/mail', { cache: 'no-store' })).json();
      if (!m.sending) {
        status.textContent = m.last ? m.last.text : 'Sent.';
        status.className = 'status ' + (m.last && !m.last.ok ? 'bad' : 'good');
        $('mailSend').disabled = false;
        return;
      }
    } catch { /* keep waiting */ }
  }
  $('mailSend').disabled = false;
}

$('editBtn').addEventListener('click', () => toggle($('editBtn'), $('notes')));
$('mailBtn').addEventListener('click', () => toggle($('mailBtn'), $('mailForm')));
$('printBtn').addEventListener('click', () => window.print());
$('arrayPick').addEventListener('change', e => {
  arrayName = e.target.value;
  history.replaceState(null, '', `?array=${encodeURIComponent(arrayName)}`);
  $('notes').reset();
  load();
});
$('notes').addEventListener('submit', async e => {
  e.preventDefault();
  const f = $('notes'), status = $('notesStatus');
  const notes = {};
  for (const name of ['supportCases', 'cpuPercent', 'recommendation', 'recommendationDetail', 'supportNotes', 'comments']) notes[name] = f.elements[name].value;
  status.textContent = 'Saving…'; status.className = 'status';
  try {
    await post('api/summary/notes', { array: arrayName, notes });
    status.textContent = 'Saved.'; status.className = 'status good';
    /** @type {any} */ (document.activeElement)?.blur();
    load();
  } catch (err) {
    status.textContent = err.message; status.className = 'status bad';
  }
});
$('mailForm').addEventListener('submit', async e => {
  e.preventDefault();
  const status = $('mailStatus');
  $('mailSend').disabled = true;
  status.textContent = $('mailFormat').value === 'pdf' ? 'Printing the PDF and sending…' : 'Sending…'; status.className = 'status';
  try {
    await post('api/summary/email', { arrays: [arrayName], to: $('mailTo').value, format: $('mailFormat').value });
    watchMail();
  } catch (err) {
    status.textContent = err.message; status.className = 'status bad';
    $('mailSend').disabled = false;
  }
});

loadArrays();
load();
