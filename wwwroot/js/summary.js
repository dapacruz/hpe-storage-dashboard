// The executive summary page (summary.html?array=<name>): one array's summary from /api/summary, laid out like
// the Word document the server writes (SummaryDocx.ps1), with charts drawn as SVG. Also edits the array's notes
// (what the arrays can't report) and emails the summary as PDF or Word.
// Without an array (summary.html?fleet=1), the fleet summary from /api/summary/fleet (FleetSummary.ps1): the
// overview of every array, with links to each array's summary. &all=1 puts every array's summary after it, as one
// document (what the server prints to PDF), the links then jumping within the page.

import { setFormats } from './summaryformat.js';
import { savedHide, saveHide, withHide, renderSectionBoxes } from './summarysections.js';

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
// A share: the real value at either end so columns still add up (see Format-SummaryShare in Summary.ps1).
const share = p => {
  if (p == null) return 'n/a';
  if (p <= 0) return '–';
  if (p >= 100) return '100%';
  const edge = Math.min(p, 100 - p);
  if (edge >= 2) return `${Math.round(p)}%`;
  if (edge >= 0.1) return `${p.toFixed(1)}%`;
  if (edge >= 0.01) return `${p.toFixed(2)}%`;
  return p < 50 ? '<0.01%' : '>99.99%';
};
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
const fleetMode = !arrayName;
const allArrays = fleetMode && params.get('all') === '1';
// The sections left out: the link's hide= (what the server's PDF printing and email links carry), else this browser's
// last choice, else null: the server's -SummaryHide default.
/** @type {string[] | null} */
let hideChoice = params.has('hide') ? (params.get('hide') || '').split(',').filter(Boolean) : savedHide();
/** @type {any} */
let summary = null;
/** @type {any} */
let fleet = null;

function showError(msg) { const e = $('error'); e.textContent = msg || ''; e.hidden = !msg; }

async function load() {
  if (fleetMode) { loadFleet(); return; }
  try {
    const r = await fetch(withHide(`api/summary?array=${encodeURIComponent(arrayName)}`, hideChoice), { cache: 'no-store' });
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
    const top = el('option', '', 'Fleet overview');
    top.value = '';
    pick.append(top);
    for (const a of d.arrays) {
      const o = el('option', '', a.GroupName && a.GroupName !== a.Name ? `${a.GroupName} (${a.Name})` : a.Name);
      o.value = a.Name;
      pick.append(o);
    }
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

function setMail(mail, what) {
  $('mailBtn').disabled = !mail.enabled;
  $('mailBtn').title = mail.enabled ? `Email ${what} as a PDF or Word document` : mail.why;
  if (!$('mailTo').value) $('mailTo').value = mail.recipients || '';
  setFormats($('mailFormat'), mail);
}

// The Sections panel: a checkbox per section of the summary (ticked = shown). A choice is kept in this browser and
// goes with the Word download, the email and the link; without one, the server's -SummaryHide decides.
function setSections(mail, hide) {
  if (!mail.sections) return;
  const boxes = $('sectionBoxes');
  const ticked = [...boxes.querySelectorAll('input')].filter(b => !b.checked).map(b => b.dataset.key);
  const same = boxes.children.length === mail.sections.length && ticked.length === hide.length && ticked.every(k => hide.includes(k));
  if (!same) {
    renderSectionBoxes(boxes, mail.sections, hide, list => { hideChoice = list; saveHide(list); showChoice(); reload(); });
  }
  $('sectionsBtn').textContent = hide.length ? `Sections (${hide.length} left out)` : 'Sections';
  const names = key => mail.sections.find(x => x.key === key)?.label ?? key;
  $('sectionsDefault').textContent = `The server leaves out: ${(mail.hide || []).length ? mail.hide.map(names).join(', ') : 'nothing'}.`;
  $('sectionsReset').hidden = hideChoice === null;
}

// The address, and the page's links, carry the choice.
function showChoice() {
  const url = new URL(location.href);
  if (hideChoice === null) url.searchParams.delete('hide'); else url.searchParams.set('hide', hideChoice.join(','));
  history.replaceState(null, '', url);
}

function reload() { if (fleetMode) loadFleet(); else load(); }

function render() {
  const s = summary;
  document.title = `${s.group} · Executive summary`;
  $('docxLink').href = withHide(`api/summary/docx?array=${encodeURIComponent(s.array)}`, hideChoice);
  fillNotes(s.notes);
  setMail(s.mail || {}, 'this summary');
  setSections(s.mail || {}, s.hide || []);
  $('doc').replaceChildren(...renderArray(s, { edit: true }));
}

// One array's summary: its page, and the appendix page of charts when there's anything to chart. edit: the
// support cases can be changed in place; id: the title's anchor, with a link back to the fleet overview.
function renderArray(s, { edit = false, id = '' } = {}) {
  // Sections left out (-SummaryHide) are not drawn, and the numbered ones renumber.
  const shown = key => !(s.hide || []).includes(key);
  let number = 0;
  const sections = [];
  const page = el('section', 'page' + (id ? ' arraydoc' : ''));
  sections.push(page);

  const title = el('h1', 'title', s.title);
  if (id) title.id = id;
  page.append(title);
  let details = `Array group: ${s.group}`;
  if (s.group !== s.array) details += ` (${s.array})`;
  if (s.model) details += `  ·  ${s.model}`;
  if (s.version) details += `  ·  NimbleOS ${s.version}`;
  page.append(el('p', 'source details', details), el('p', 'source', `Source: HPE Storage Dashboard, generated ${longDate(s.generatedAt)}`));
  if (id) {
    const back = el('a', 'back-link', '↑ Back to the fleet overview');
    back.href = '#fleet';
    const row = el('p', 'backrow');
    row.append(back);
    page.append(row);
  }
  if (s.stale) {
    page.append(el('p', 'stale', `The array could not be read in the last collection (${s.status}); figures are from the last successful read (${s.collectedAt ? new Date(s.collectedAt).toLocaleString() : 'never'}).`));
  }

  // Tiles. Open support cases can be changed right on the tile (0 unless entered).
  const sv = s.savings, rec = s.recommendation;
  const tiles = el('div', 'tiles');
  const tile = (value, label, sub) => { const t = el('div', 'tile'); const v = el('div', 'v', value); t.append(v, el('div', 'l', label), el('div', 's', sub)); tiles.append(t); return v; };
  if (shown('SpaceSavings')) {
    tile(sv.available && sv.ratio ? `${num(sv.ratio, 2)}x` : '—', 'Data reduction', 'Compression + deduplication');
    tile(sv.available ? size(sv.totalBytes, true) : '—', 'Capacity saved', sv.available ? `${Math.round(sv.totalPct)}% of pre-savings data` : 'Not collected yet');
  }
  const casesValue = shown('SupportCases') ? tile(String(s.support.cases), 'Open support cases', 'Tracked with HPE support') : null;
  if (edit && casesValue) {
    editable(casesValue, { label: 'Open support cases (a number)', single: true }, text => {
      const n = Number(text);
      if (!/^\d+$/.test(text) || n < 0) throw new Error('Open support cases must be a whole number.');
      return { supportCases: n };
    });
  }
  if (shown('Recommendation')) tile(rec.headline, rec.label, rec.detail || '');
  if (tiles.children.length) {
    tiles.style.setProperty('--n', String(tiles.children.length));
    page.append(tiles);
  }

  if (shown('KeyFindings')) {
    page.append(el('h2', '', 'Key findings'));
    const kf = el('ul', 'bullets');
    for (const f of s.findings) kf.append(bullet(f));
    page.append(kf);
  }

  // 1. Capacity and performance
  const cap = s.capacity, pf = s.performance;
  const showCap = shown('Capacity'), showPerf = shown('Performance');
  if (showCap || showPerf) page.append(el('h2', '', `${++number}. ${showCap && showPerf ? 'Capacity and performance' : showCap ? 'Capacity' : 'Performance'}`));
  const dl = el('div', 'facts');
  const fact = (k, v) => { const p = el('p'); p.append(el('b', '', `${k}: `), v); dl.append(p); };
  if (showCap && cap.usedPct != null) {
    fact('Capacity', `${size(cap.usedBytes)} used of ${size(cap.capacityBytes)} (${Math.round(cap.usedPct)}% full, ${num(cap.freePct, 1)}% free)`);
    let growth = 'Not enough history yet';
    if (cap.state === 'flat') growth = `Not growing over the last ${cap.windowDays} days`;
    if (cap.state === 'growing') {
      growth = `${size(cap.growthPerDay, true)} a day over the last ${cap.windowDays} days`;
      if (cap.daysToWarning > 0) growth += `; warning level (${cap.warningPct}% free) in about ${Math.round(cap.daysToWarning)} days`;
      if (cap.fullDate) growth += `; full in about ${Math.round(cap.daysToFull)} days (${longDate(cap.fullDate)})`;
    }
    fact('Growth', growth);
  } else if (showCap) {
    dl.append(el('p', 'muted', 'Capacity not read yet.'));
  }
  if (showPerf) dl.append(el('h4', '', `Performance, ${period(pf.days)}, ${pf.window}`));
  if (showPerf && pf.samples) {
    fact('IOPS', `${num(pf.avgIops)} average, ${num(pf.peakIops)} peak`);
    fact('Throughput', `${rate(pf.avgThroughput)} average, ${rate(pf.peakThroughput)} peak`);
    fact('Latency', `${lat(pf.avgLatencyUs)} average, ${lat(pf.p95LatencyUs)} at the 95th percentile`);
    fact('Queue depth', `${qd(pf.avgQueueDepth)} average, ${qd(pf.peakQueueDepth)} peak`);
    fact('Performance spikes', `${pf.spikes} in the ${period(pf.spikeDays)}`);
  } else if (showPerf) {
    dl.append(el('p', 'muted', `No performance samples on ${pf.window} yet.`));
  }
  if (showPerf && s.notes.cpuPercent != null) fact('Controller CPU', `About ${Math.round(s.notes.cpuPercent)}% (from InfoSight)`);
  if (shown('Recommendation') && !rec.derived) fact('InfoSight recommendation', `${rec.headline}${rec.detail ? ` (${rec.detail})` : ''}`);
  if (showCap || showPerf) page.append(dl);

  // 2. Open support cases: the text can be changed in place ("No open support cases." unless typed in).
  if (shown('SupportCases')) {
    page.append(el('h2', '', `${++number}. Open support cases`));
    const support = el('div', 'support', s.support.text);
    if (edit) editable(support, { label: 'Open support cases text' }, text => ({ supportNotes: text === s.support.defaultText ? '' : text }));
    page.append(support);
  }

  // 3. Space savings
  if (shown('SpaceSavings')) {
    page.append(el('h2', '', `${++number}. Space savings`));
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
  }

  // 4. Data protection
  const prot = s.protection;
  if (shown('Protection')) {
    page.append(el('h2', '', `${++number}. Data protection by application`));
    if (prot.available) {
      page.append(el('p', 'muted', 'Volumes are grouped into applications by their performance policy\'s application category. Each value is the share ' +
        'of that application\'s data (used space, volumes and snapshots) in the category. Darker cells mean a larger share.'));
      page.append(protectionTable(prot));
      page.append(el('p', 'legend', '"–" = none   ·   "<0.01%" = next to nothing   ·   Frequency is the shortest snapshot interval of the volume\'s collection, ' +
        'retention the longest. Replicated, local only and unprotected add up to 100%; unprotected is shaded orange.'));
      if (prot.excluded?.text) page.append(el('p', 'legend', prot.excluded.text));
      page.append(el('h3', '', 'What the table shows'));
      const ul = el('ul', 'bullets');
      for (const n of s.protectionNotes) ul.append(bullet(n));
      page.append(ul);
    } else {
      page.append(el('p', 'muted', prot.reason));
    }
    if (prot.replication) page.append(...replicationStatus(prot.replication));
  }

  // Appendix
  const chartSavings = shown('SpaceSavings') && sv.available && sv.preBytes > 0;
  const chartProtection = shown('Protection') && prot.available && prot.apps.length;
  if (shown('Appendix') && (chartSavings || chartProtection)) {
    const ap = el('section', 'page appendix');
    ap.append(el('h2', '', 'Appendix: charts'), el('p', 'muted', 'The figures above as charts, for reference.'));
    let chart = 0;
    if (chartSavings) {
      ap.append(el('h3', '', `A${++chart}. Space savings`));
      const row = el('div', 'chartrow');
      row.append(waterfall(sv), donut(sv));
      ap.append(row);
    }
    if (chartProtection) {
      ap.append(el('h3', '', `A${++chart}. Data protection`));
      const apps = prot.apps.slice(0, SERIES.length);
      ap.append(grouped('RPO', 'Snapshot schedule intervals', prot.freqColumns.map(c => c.label), apps, a => a.freq));
      ap.append(grouped('Local retention configuration', 'Snapshot schedule retention period', prot.retainColumns.map(c => c.label), apps, a => a.retain));
      ap.append(grouped('Disaster recovery', '', ['Unprotected', 'Local only', 'Replicated'], apps, a => [a.unprotected, a.local, a.replicated]));
    }
    sections.push(ap);
  }
  return sections;
}

// Replication status: how many volume collections need attention, whether that's stale, and a row for each one at
// warning or critical (or never read), silenced ones marked (a silence stops email only).
function replicationStatus(rep) {
  const out = [el('h3', '', 'Replication status')];
  if (!rep.available) { out.push(el('p', 'muted', rep.reason)); return out; }
  out.push(el('p', '', rep.text));
  if (rep.note) out.push(el('p', 'muted stale', rep.note));
  const rows = rep.collections.filter(c => c.tone === 'crit' || c.tone === 'warn' || c.level === 'unread');
  if (!rows.length) return out;
  const t = el('table', 'savings repl');
  t.innerHTML = '<thead><tr><th>Volume collection</th><th>Partner</th><th>Status</th><th>Why</th><th class="num">Lag</th><th class="num">Impacted volumes</th><th>Note</th></tr></thead>';
  const tb = el('tbody');
  for (const c of rows) {
    const tr = el('tr');
    const status = el('td', `lvl ${c.tone}`, c.status + (c.stale ? ' (stale)' : ''));
    const detail = c.detail ? `${c.detail} ` : '';
    const note = detail + (c.silence ? `Silenced: ${c.silence.reason}, until ${new Date(`${c.silence.untilDate}T12:00:00`).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric' })}` : '');
    tr.append(el('td', 'name', c.name), el('td', '', c.partner || '—'), status, el('td', '', c.reason || ''),
      el('td', 'num', c.lagText ? `${c.lagText}${c.intervalText ? ` (every ${c.intervalText})` : ''}` : '—'), el('td', 'num', String(c.impacted)), el('td', 'muted', note));
    tb.append(tr);
  }
  t.append(tb);
  out.push(t);
  return out;
}

// Application, Volumes, then the frequency, retention, disaster recovery and replication groups: each labeled over a thin dark
// rule, with a white gutter between groups. A group of one column is wider so its label fits.
function protectionTable(prot) {
  const groups = [
    { label: 'Snapshot frequency (RPO)', cols: prot.freqColumns.map(c => c.label), values: a => a.freq },
    { label: 'Local snapshot retention', cols: prot.retainColumns.map(c => c.label), values: a => a.retain },
    { label: 'Disaster recovery', cols: ['Replicated', 'Local only', 'Unprotected'], values: a => [a.replicated, a.local, a.unprotected], warm: 2, unit: 1.1 },
    { label: 'Replication', cols: prot.all.replication ? ['Status'] : [], values: a => [a.replication], status: true, unit: 1.6 }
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
        if (g.status) {
          // A volume collection level: worst of the application's volumes, as the fleet grid colors it.
          const td = el('td', `lvl ${p.tone}`, p.status + (p.stale ? '*' : ''));
          if (p.stale) td.title = 'Stale: as last judged (protection couldn\'t be read in the last collection)';
          tr.append(td);
          return;
        }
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
    s.append(svg('line', { x1: x0, x2: x1, y1: yy, y2: yy, class: i ? 'gl' : 'gl0' }));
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
  /** @type {[string, number, number, string][]} label, base, value (TiB), color */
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
  /** @type {[string, string, number][]} label, color, fraction */
  const lg = [['Stored', '#5B9BE0', 1 - saved], ['Saved', '#AECDF2', saved]];
  lg.forEach(([label, color, f], i) => {
    const lx = 30 + i * 100;
    s.append(svg('rect', { x: lx, y: H - 22, width: 10, height: 10, fill: color }));
    s.append(svg('text', { x: lx + 14, y: H - 13, class: 'tick' }, `${label} ${Math.round(f * 100)}%`));
  });
  return fig;
}

function grouped(title, axisTitle, cats, apps, valuesOf) {
  // With no snapshot schedules there are no columns: still draw the chart, one empty column, so every array's charts match.
  if (!cats.length) { cats = ['No snapshot schedules']; valuesOf = () => [0]; }
  const W = 940, H = 280, x0 = 46, x1 = W - 10, y0 = H - 62, y1 = 12;
  const { fig, s } = chartFrame(title, 'Applications derived from the volume performance policy' + (axisTitle ? `  ·  ${axisTitle}` : ''), W, H);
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

// ----- The fleet summary ----------------------------------------------------------------------------------------

async function loadFleet() {
  try {
    const r = await fetch(withHide(`api/summary/fleet${allArrays ? '?arrays=1' : ''}`, hideChoice), { cache: 'no-store' });
    if (!r.ok) throw new Error(await r.text() || `HTTP ${r.status}`);
    fleet = await r.json();
    showError('');
    renderFleetDoc();
  } catch (e) {
    showError(`Could not load the fleet summary: ${e.message}`);
  }
}

function renderFleetDoc() {
  const f = fleet;
  document.title = 'Fleet · Executive summary';
  $('docxLink').href = withHide('api/summary/fleet/docx', hideChoice);
  $('docxLink').title = 'Download the fleet summary, with every array\'s summary after it, as one Word document';
  setMail(f.mail || {}, 'the fleet summary, with every array\'s summary after it,');
  setSections(f.mail || {}, f.hide || []);
  // With every array's summary on the page, names jump to them; otherwise they open them.
  const anchors = new Map((f.summaries || []).map((s, i) => [s.array, `a-${i + 1}`]));
  const hrefOf = a => anchors.has(a.name) ? `#${anchors.get(a.name)}` : withHide(`summary.html?array=${encodeURIComponent(a.name)}`, hideChoice);
  const sections = renderFleet(f, hrefOf, anchors.size > 0);
  (f.summaries || []).forEach((s, i) => sections.push(...renderArray(s, { id: `a-${i + 1}` })));
  $('doc').replaceChildren(...sections);
  if (location.hash) document.getElementById(location.hash.slice(1))?.scrollIntoView();
}

const LEVEL_TEXT = { crit: 'act now', warn: 'plan', ok: 'fine', na: 'not known yet' };

function arrayLink(a, hrefOf, cls = '') {
  const link = el('a', cls, a.group);
  link.href = hrefOf(a);
  if (a.group !== a.name) link.title = a.name;
  return link;
}

function renderFleet(f, hrefOf, combined) {
  // Sections left out (-SummaryHide) are not drawn.
  const shown = key => !(f.hide || []).includes(key);
  const page = el('section', 'page fleet');
  const title = el('h1', 'title', f.title);
  title.id = 'fleet';
  page.append(title);
  let details = plural(f.arrays, 'array');
  if (f.reachable < f.arrays) details += ` (${f.arrays - f.reachable} not read in the last collection)`;
  details += `  ·  Performance: ${period(f.perfDays)}, ${f.perfWindow}`;
  page.append(el('p', 'source details', details), el('p', 'source', `Source: HPE Storage Dashboard, generated ${longDate(f.generatedAt)}`));
  if (combined) page.append(el('p', 'muted', 'Each array\'s own summary follows this overview; click an array\'s name to go to it.'));

  const tiles = el('div', 'tiles');
  for (const t of f.tiles) {
    const d = el('div', 'tile');
    d.append(el('div', 'v', t.value), el('div', 'l', t.label), el('div', 's', t.sub));
    tiles.append(d);
  }
  if (tiles.children.length) {
    tiles.style.setProperty('--n', String(tiles.children.length));
    page.append(tiles);
  }

  // Needs attention
  if (shown('NeedsAttention')) {
    page.append(el('h2', '', 'Needs attention'));
    const items = f.attention.items || [];
    if (!items.length) page.append(el('p', '', 'Nothing needs attention.'));
    const ul = el('ul', 'attn');
    for (const a of items) {
      const li = el('li', a.level);
      const dot = el('span', `dot ${a.level}`, '●');
      dot.title = LEVEL_TEXT[a.level];
      li.append(dot);
      a.arrays.forEach((x, i) => { if (i) li.append(el('b', '', ', ')); li.append(arrayLink(x, hrefOf, 'name')); });
      li.append(`: ${a.issue} `, el('b', 'act', `→ ${a.action}`));
      if (a.note) li.append(' ', el('span', 'note', a.note));
      ul.append(li);
    }
    if (items.length) page.append(ul);
    const quiet = f.attention.quiet || [];
    if (quiet.length) page.append(el('p', 'muted', `Nothing to do on ${quiet.length === 1 ? '1 array' : `${quiet.length} arrays`}: ${listText(quiet)}.`));
    const key = el('p', 'legend');
    key.append(el('span', 'dot crit', '●'), 'act now', el('span', 'dot warn', '●'), 'plan within 6 months');
    page.append(key);
  }

  // The status grid
  page.append(el('h2', '', 'Arrays'));
  const t = el('table', 'grid');
  const levels = [['Capacity', 'Capacity', 'capacity'], ['Performance', 'Performance', 'performance'], ['Protection', 'Protection', 'protection'],
    ['NimbleOS', 'NimbleOS', 'software'], ['Health', 'Health', 'health']].filter(([section]) => shown(section));
  t.innerHTML = `<thead><tr><th>Array</th>${levels.map(([, label]) => `<th>${label}</th>`).join('')}${shown('SupportCases') ? '<th class="num">Cases</th>' : ''}${shown('Recommendation') ? '<th>Action</th>' : ''}</tr></thead>`;
  const tb = el('tbody');
  for (const r of f.rows) {
    const tr = el('tr');
    const name = el('td', 'name');
    name.append(arrayLink({ name: r.array, group: r.group }, hrefOf));
    tr.append(name);
    for (const [, , k] of levels) {
      const td = el('td', `lvl ${r[k].level}`, r[k].text);
      td.title = r[k].title || LEVEL_TEXT[r[k].level];
      tr.append(td);
    }
    if (shown('SupportCases')) tr.append(el('td', 'num', String(r.cases)));
    if (shown('Recommendation')) {
      // One line per action, so several read as a short list instead of a run-on paragraph.
      const td = el('td', 'rec');
      for (const a of (r.actions?.length ? r.actions : [r.recommendation])) td.append(el('div', '', a));
      tr.append(td);
    }
    tb.append(tr);
  }
  t.append(tb);
  page.append(t, el('p', 'legend', f.legend));

  // Page 2: month over month, and the figures behind the grid
  const p2 = el('section', 'page fleet2');
  if (shown('MonthOverMonth')) {
    p2.append(el('h2', '', 'Month over month'));
    if (f.changeRows && f.changeRows.length) {
      const ct = el('table', 'savings change');
      const since = new Date(`${f.change.since}T12:00:00`).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric' });
      ct.innerHTML = `<thead><tr><th>Measure</th><th class="num">${since}</th><th class="num">Now</th><th class="num">Change</th></tr></thead>`;
      const cb = el('tbody');
      for (const r of f.changeRows) {
        const tr = el('tr');
        tr.append(el('td', '', r.label), el('td', 'num', r.before), el('td', 'num', r.now), el('td', 'num delta', r.change));
        cb.append(tr);
      }
      ct.append(cb);
      p2.append(ct);
    } else {
      p2.append(el('p', 'muted', f.changeNote));
    }
  }

  const th = f.thresholds, cap = f.capacity;
  const levelColor = { ok: '#3C9D5D', warn: '#D99A1E', crit: '#C8392F', na: '#B8C2CC' };
  if (shown('Capacity')) {
    p2.append(el('h2', '', 'Capacity'));
    const used = f.rows.filter(r => r.usedPct != null);
    if (used.length) {
      p2.append(hbars({
        title: 'Capacity used', subtitle: '% of each array\'s capacity',
        rows: used.map(r => ({ label: r.group, values: [r.usedPct], colors: [levelColor[r.capacity.level]] })),
        series: [{ name: 'Used', color: '#2F6DB5' }], max: 100, fmt: v => `${Math.round(v)}%`,
        refs: [{ v: 100 - cap.warningPct, label: `Warning ${100 - cap.warningPct}%` }, { v: 100 - cap.criticalPct, label: `Critical ${100 - cap.criticalPct}%` }]
      }));
    }
    const runway = f.rows.filter(r => r.daysToFull != null).sort((a, b) => a.daysToFull - b.daysToFull);
    if (runway.length) {
      p2.append(hbars({
        title: 'Capacity runway', subtitle: `Days until full at the last ${cap.windowDays} days' growth`,
        rows: runway.map(r => ({ label: r.group, values: [Math.max(0, Math.min(365, r.daysToFull))], colors: [levelColor[r.capacity.level]], text: [r.daysToFull > 365 ? '> 1 year' : `${Math.round(Math.max(0, r.daysToFull))} days`] })),
        series: [{ name: 'Days', color: '#2F6DB5' }], max: 365, fmt: v => String(Math.round(v)),
        refs: [{ v: th.runwayCritDays, label: `${th.runwayCritDays} days` }, { v: th.runwayWarnDays, label: `${th.runwayWarnDays} days` }]
      }));
    }
    const flat = f.rows.length - runway.length;
    p2.append(el('p', 'muted', runway.length ? `${flat} of ${f.rows.length} arrays aren't growing (or have too little history) and are left out of the runway chart.` : 'No array is growing, so there\'s no runway to show.'));
  }

  if (shown('Performance')) {
    p2.append(el('h2', '', 'Performance'));
    const per = period(f.perfDays);
    p2.append(el('p', 'muted', `${per[0].toUpperCase()}${per.slice(1)}, ${f.perfWindow}. Ranked by average IOPS.`));
    const perf = f.rows.filter(r => r.avgIops != null).sort((a, b) => b.avgIops - a.avgIops);
    if (perf.length) {
      const pt = el('table', 'savings perf');
      pt.innerHTML = '<thead><tr><th>Array</th><th class="num">Avg IOPS</th><th class="num">Peak IOPS</th><th class="num">Avg throughput</th><th class="num">Avg latency</th><th class="num">Avg queue depth</th><th class="num">Spikes</th></tr></thead>';
      const pb = el('tbody');
      for (const r of perf) {
        const tr = el('tr');
        const name = el('td');
        name.append(arrayLink({ name: r.array, group: r.group }, hrefOf));
        tr.append(name, el('td', 'num', num(r.avgIops)), el('td', 'num', num(r.peakIops)), el('td', 'num', rate(r.avgThroughput)),
          el('td', 'num' + (r.avgLatencyUs >= th.latencyAvgUs ? ' hot' : ''), lat(r.avgLatencyUs)),
          el('td', 'num', qd(r.avgQueueDepth)), el('td', 'num', String(r.spikes)));
        pb.append(tr);
      }
      pt.append(pb);
      p2.append(pt);
      const latRows = perf.filter(r => r.avgLatencyUs != null).sort((a, b) => (b.p95LatencyUs || 0) - (a.p95LatencyUs || 0));
      if (latRows.length) {
        const top = Math.max(...latRows.map(r => Math.max(r.avgLatencyUs, r.p95LatencyUs || 0))) / 1000;
        p2.append(hbars({
          title: 'Latency', subtitle: `Milliseconds  ·  target: under ${th.latencyAvgUs / 1000} ms average and under ${th.latencyP95Us / 1000} ms at the 95th percentile`,
          rows: latRows.map(r => ({ label: r.group, values: [r.avgLatencyUs / 1000, r.p95LatencyUs == null ? null : r.p95LatencyUs / 1000] })),
          series: [{ name: 'Average', color: '#2E7DD7' }, { name: '95th percentile', color: '#F05A7E' }],
          max: niceMax(Math.max(top, th.latencyAvgUs / 1000 * 1.1)), fmt: v => num(v, v < 10 ? 2 : 1),
          refs: [{ v: th.latencyAvgUs / 1000, label: `${th.latencyAvgUs / 1000} ms average` }, { v: th.latencyP95Us / 1000, label: `${th.latencyP95Us / 1000} ms p95` }]
        }));
      }
    } else {
      p2.append(el('p', 'muted', 'No performance samples yet.'));
    }
  }

  if (shown('SpaceSavings')) {
    p2.append(el('h2', '', 'Data reduction'));
    const dr = f.rows.filter(r => r.ratio != null).sort((a, b) => b.ratio - a.ratio);
    if (dr.length) {
      const sv = f.savings;
      p2.append(el('p', 'muted', `${size(sv.preBytes, true)} written takes ${size(sv.postBytes, true)} on disk across the fleet (${num(sv.ratio, 2)}x).`));
      p2.append(hbars({
        title: 'Data reduction by array', subtitle: 'Compression and deduplication: data written ÷ space it takes',
        rows: dr.map(r => ({ label: r.group, values: [r.ratio] })),
        series: [{ name: 'Ratio', color: '#01876A' }], max: niceMax(dr[0].ratio), fmt: v => `${num(v, v >= 10 ? 1 : 2)}x`
      }));
    } else {
      p2.append(el('p', 'muted', 'Not collected yet.'));
    }
  }

  if (shown('NimbleOS')) {
    p2.append(el('h2', '', 'NimbleOS'));
    const versions = f.software.versions || [];
    if (versions.length) {
      const vt = el('table', 'savings versions');
      vt.innerHTML = '<thead><tr><th>Version</th><th class="num">Arrays</th><th>Arrays running it</th></tr></thead>';
      const vb = el('tbody');
      for (const v of versions) {
        const tr = el('tr');
        tr.append(el('td', 'ver', v.version), el('td', 'num', String(v.arrays.length)), el('td', '', v.arrays.join(', ')));
        vb.append(tr);
      }
      vt.append(vb);
      p2.append(vt, el('p', 'muted', `${f.software.behind} of ${f.arrays} arrays have a newer release offered (or group members on different versions). Releases on HPE's denied list for an array are not counted.`));
    } else {
      p2.append(el('p', 'muted', 'Not read yet.'));
    }
  }
  return p2.children.length ? [page, p2] : [page];
}

const listText = items => items.length < 2 ? items.join('') : `${items.slice(0, -1).join(', ')} and ${items[items.length - 1]}`;

// The width of a bar label (.chart .rowlabel: 10.5px Arial) in chart units, and the label shortened with "…" to fit
// a width.
let measure = null;
function textWidth(text) {
  measure ??= document.createElement('canvas').getContext('2d');
  measure.font = '10.5px Arial, Helvetica, sans-serif';
  return measure.measureText(text).width;
}
function fitText(text, width) {
  if (textWidth(text) <= width) return text;
  let t = text;
  while (t.length > 1 && textWidth(`${t}…`) > width) t = t.slice(0, -1);
  return `${t}…`;
}

// Horizontal bars, one row per array (each its own color, or the series' color), values at the bar ends, dashed
// reference lines. rows: [{ label, values: [one per series], colors?, text? }].
function hbars({ title, subtitle, rows, series, max, fmt, refs = [] }) {
  const n = series.length, barH = 13, pad = n > 1 ? 8 : 5, groupH = barH * n + pad;
  // The label column fits the longest array name (up to 260 of the 700 units; longer names are shortened).
  const LABEL_MAX = 260;
  const names = rows.map(r => fitText(r.label, LABEL_MAX));
  const labelW = Math.max(60, ...names.map(t => textWidth(t)));
  const W = 700, x0 = Math.ceil(labelW) + 14, x1 = W - 60, top = 6 + refs.length * 13, yEnd = top + rows.length * groupH;
  const H = yEnd + 22 + (n > 1 ? 18 : 0);
  const { fig, s } = chartFrame(title, subtitle, W, H);
  const x = v => x0 + Math.max(0, Math.min(v, max)) / max * (x1 - x0);
  // 4 gridlines, or 5 when that gives rounder steps (2.5 → 0.5 steps rather than 0.625).
  const round = t => Math.abs(max / t * 10 - Math.round(max / t * 10)) < 1e-9;
  const ticks = round(4) ? 4 : round(5) ? 5 : 4;
  for (let i = 0; i <= ticks; i++) {
    const v = max * i / ticks;
    s.append(svg('line', { x1: x(v), x2: x(v), y1: top, y2: yEnd, class: i ? 'gl' : 'gl0' }));
    s.append(svg('text', { x: x(v), y: yEnd + 14, 'text-anchor': 'middle', class: 'tick' }, fmt(v)));
  }
  rows.forEach((r, i) => {
    const gy = top + i * groupH + pad / 2;
    const name = names[i];
    const label = svg('text', { x: x0 - 8, y: gy + barH * n / 2 + 3.5, 'text-anchor': 'end', class: 'rowlabel' }, name);
    if (name !== r.label) label.append(svg('title', {}, r.label));
    s.append(label);
    series.forEach((se, k) => {
      const v = r.values[k];
      if (v == null) return;
      const y = gy + k * barH;
      s.append(svg('rect', { x: x0, y, width: Math.max(1, x(v) - x0), height: barH - 2, fill: (r.colors && r.colors[k]) || se.color }));
      s.append(svg('text', { x: x(v) + 4, y: y + barH / 2 + 2.5, class: 'tick val' }, (r.text && r.text[k]) || fmt(v)));
    });
  });
  // Each reference line's label on its own line above the bars, so close lines don't overlap.
  refs.forEach((ref, j) => {
    if (ref.v > max) return;
    const ly = 9 + j * 13;
    s.append(svg('line', { x1: x(ref.v), x2: x(ref.v), y1: ly + 3, y2: yEnd, class: 'refl', 'stroke-dasharray': '4 3' }));
    s.append(svg('text', { x: x(ref.v) - 4, y: ly, 'text-anchor': 'end', class: 'tick' }, ref.label));
  });
  if (n > 1) {
    let lx = x0;
    series.forEach(se => {
      s.append(svg('rect', { x: lx, y: H - 12, width: 10, height: 10, fill: se.color }));
      s.append(svg('text', { x: lx + 14, y: H - 3, class: 'legend' }, se.name));
      lx += 24 + se.name.length * 6.4;
    });
  }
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

// Light or dark on screen (printing is always light). The head of summary.html picks it from the dashboard's theme;
// this switch overrides it in this browser, until it's switched back to what the theme gives.
function showScheme() {
  const dark = document.documentElement.dataset.scheme === 'dark';
  $('schemeBtn').textContent = dark ? 'Light' : 'Dark';
  $('schemeBtn').title = `Show the summary ${dark ? 'light' : 'dark'} (printing is always light)`;
}
$('schemeBtn').addEventListener('click', () => {
  const next = document.documentElement.dataset.scheme === 'dark' ? 'light' : 'dark';
  document.documentElement.dataset.scheme = next;
  try {
    if (next === /** @type {any} */ (window).summaryThemeScheme) localStorage.removeItem('hpeSummaryScheme');
    else localStorage.setItem('hpeSummaryScheme', next);
  } catch { /* storage unavailable */ }
  showScheme();
});
showScheme();
$('editBtn').hidden = fleetMode;
$('allLabel').hidden = !fleetMode;
$('allBox').checked = allArrays;
$('allBox').addEventListener('change', e => { location.search = withHide(e.target.checked ? '?fleet=1&all=1' : '?fleet=1', hideChoice); });
$('sectionsBtn').addEventListener('click', () => toggle($('sectionsBtn'), $('sectionsPanel')));
$('sectionsReset').addEventListener('click', () => { hideChoice = null; saveHide(null); showChoice(); reload(); });
$('editBtn').addEventListener('click', () => toggle($('editBtn'), $('notes')));
$('mailBtn').addEventListener('click', () => toggle($('mailBtn'), $('mailForm')));
$('printBtn').addEventListener('click', () => window.print());
$('arrayPick').addEventListener('change', e => {
  const name = e.target.value;
  if (!name || fleetMode) { location.search = withHide(name ? `?array=${encodeURIComponent(name)}` : '?fleet=1', hideChoice); return; }
  arrayName = name;
  history.replaceState(null, '', withHide(`?array=${encodeURIComponent(arrayName)}`, hideChoice));
  $('notes').reset();
  post('api/summary/reset-notes', { array: arrayName }).catch(() => {}).then(load);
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
    const target = fleetMode ? { fleet: true } : { arrays: [arrayName] };
    await post('api/summary/email', { ...target, to: $('mailTo').value, format: $('mailFormat').value, ...(hideChoice === null ? {} : { hide: hideChoice }) });
    watchMail();
  } catch (err) {
    status.textContent = err.message; status.className = 'status bad';
    $('mailSend').disabled = false;
  }
});

// Notes and support cases start blank each time a summary is opened by hand: the fleet summary clears every array's,
// an array's summary its own. Not on a reload or back/forward (what was just typed stays), and not on the server's
// own loads for PDFs and email (keep=1), which must see what was entered.
async function start() {
  const navigation = performance.getEntriesByType('navigation')[0];
  const revisit = navigation && (navigation.type === 'reload' || navigation.type === 'back_forward');
  if (!params.has('keep') && !revisit) {
    try { await post('api/summary/reset-notes', fleetMode ? { fleet: true } : { array: arrayName }); } catch { /* shown as saved */ }
  }
  loadArrays();
  reload();
}
start();
