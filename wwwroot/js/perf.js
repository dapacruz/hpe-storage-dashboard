// Performance panel: heatmap and line charts.
// One row per array, one cell per time slot (15 min over 24 h, 1 h over 7 d, 4 h over 30 d). "vs normal" colors
// each cell by how far it is above that array's own normal (median of the history kept), so a spike stands out even on a
// quiet array; values under a floor (1 ms, 200 IOPS, 20 MiB/s) never count as spikes, so a jump from 0.2 to
// 0.6 ms on an idle array stays calm. "absolute" uses one scale for every array.
import { $, el, iopsText, latText, rangeText, rate, shortName, svgEl } from './format.js';
import { state } from './state.js';
import { compileFilter, inScope, passes } from './filters.js';
import { spikesFor } from './tiles.js';
import { openArrayDetail } from './detail.js';
import { setOn, showError } from './ui.js';

// Remembers the Performance panel's settings (open, view, metric, range, ...) in this browser.
export function savePerfPrefs() {
  const { open, view, metric, hours, mode, sort, highlight, log, split } = state.perf;
  try { localStorage.setItem('hpeDashPerf', JSON.stringify({ open, view, metric, hours, mode, sort, highlight, log, split })); } catch { /* ignore */ }
}

export const PERF_METRICS = {
  latency:    { label: 'latency',    fmt: v => latText(v),  floor: 1000 },
  iops:       { label: 'IOPS',       fmt: v => iopsText(v) + ' IOPS', floor: 200 },
  throughput: { label: 'throughput', fmt: v => rate(v),     floor: 20 * 1048576 }
};

// Colors start at 2× normal; normal is the same hour of day where there's enough history, so an ordinary busy
// afternoon isn't colored. The outline marks slots that meet the spike rule itself (-SpikeFactor and floors).
export const SPIKE_LEVELS = /** @type {[number, string, string][]} */ ([   // ratio to normal -> color, highest first
  [5, 'var(--heat-5)', '5× normal or more'], [3, 'var(--heat-3)', '3×'], [2, 'var(--heat-2)', '2×']
]);

export const calm = a => `color-mix(in srgb, var(--accent) ${Math.round(a * 100)}%, transparent)`;

export function perfRatio(v, normal, metric) {
  if (v == null || normal == null) return null;
  if (v < PERF_METRICS[metric].floor) return Math.min(v / Math.max(normal, 1e-9), 1.99);
  return v / Math.max(normal, 1e-9);
}

export function cellColor(v, row, metric, mode, max, normal) {
  if (mode === 'absolute') {
    const k = max > 0 ? v / max : 0;           // linear: a log scale made busy and quiet arrays look alike
    return calm(0.06 + 0.9 * k);
  }
  const r = perfRatio(v, normal ?? row.normal, metric);
  for (const [min, color] of SPIKE_LEVELS) if (r >= min) return color;
  return calm(0.06 + 0.5 * Math.min(r, 2) / 2);    // calm: the shade still shows the daily rhythm
}

export function renderPerfHead() {
  const p = state.perf;
  $('pmap').classList.toggle('open', p.open);
  $('pmapToggle').setAttribute('aria-expanded', String(p.open));
  for (const b of document.querySelectorAll('.pmap-tools button')) {
    const d = b.dataset;
    setOn(b, d.view === p.view || d.metric === p.metric || Number(d.hours) === p.hours || d.mode === p.mode || d.sort === p.sort ||
      (d.toggle !== undefined && !!p[d.toggle]));
  }
  for (const x of document.querySelectorAll('.pmap-tools .heat-only')) x.hidden = p.view !== 'heatmap';
  for (const x of document.querySelectorAll('.pmap-tools .lines-only')) x.hidden = p.view !== 'lines';
}

export async function loadPerfMap(force) {
  const p = state.perf;
  const key = `${p.metric}|${p.hours}|${p.version}`;
  if (!force && p.loadedKey === key) return;    // fetched while closed too, so opening is instant
  try {
    const res = await fetch(`api/perfmap?metric=${p.metric}&hours=${p.hours}`, { cache: 'no-store', priority: force ? 'auto' : 'low' });
    if (!res.ok) throw new Error(`Server returned ${res.status}`);
    p.data = await res.json();
    p.loadedKey = key;
  } catch (e) {
    p.data = null;
    showError('Could not load the performance heatmap: ' + e.message);
  }
  renderPerfMap();
}

// The Performance panel's own array filter (name, group, model, PowerShell ArrayType), on top of the
// global filter.
export function inPerfFilter(name) {
  const tf = compileFilter(state.perf.text);
  if (!tf) return true;
  const r = state.rows.find(x => x.Name === name);
  return passes(tf, r ? [r.Name, r.GroupName, r.Model, r.Family] : [name]);
}

export function renderPerfMap() {
  const p = state.perf, d = p.data, box = $('pmapGrid'), legend = $('pmapLegend');
  box.replaceChildren(); legend.replaceChildren();
  if (!d) { box.append(el('div', 'pmap-empty', 'Loading…')); return; }
  if (p.view === 'lines') { renderPerfLines(); return; }
  const m = PERF_METRICS[d.metric];
  // Every array gets a row. One with samples but no values for this metric did no I/O (latency only exists
  // while there's I/O); one with no samples at all hasn't been read since history started.
  const rows = d.arrays.filter(a => inScope(a.name) && inPerfFilter(a.name));
  if (!rows.length && d.arrays.length) { box.append(el('div', 'pmap-empty', 'No arrays match the filter.')); return; }
  if (!rows.some(a => a.samples > 0)) {
    box.append(el('div', 'pmap-empty', 'Collecting: each array adds one sample per round (every 5 minutes), so the heatmap fills in over the next hours.'));
    $('pmapSummary').textContent = 'Collecting per-array performance history';
    return;
  }

  // Order: A–Z, or by how far above normal each array was in the last hour (its latest slots).
  const recent = Math.max(1, Math.round(3600 / d.slotSeconds));
  const normalAt = (a, i) => (a.baselines && a.baselines[i] != null) ? a.baselines[i] : a.normal;
  const peakRecent = a => Math.max(0, ...a.values.map((v, i) => i >= a.values.length - recent ? (perfRatio(v, normalAt(a, i), d.metric) ?? 0) : 0));
  const ordered = [...rows].sort(p.sort === 'unusual'
    ? (x, y) => peakRecent(y) - peakRecent(x) || x.name.localeCompare(y.name)
    : (x, y) => x.name.localeCompare(y.name));
  const max = Math.max(0, ...rows.flatMap(a => a.values.filter(v => v != null)));

  const grid = el('div', 'pmap-grid');
  grid.style.gridTemplateColumns = `200px repeat(${d.columns}, minmax(0, 1fr))`;
  const slotText = i => {
    const a = new Date((d.start + i * d.slotSeconds) * 1000), b = new Date(a.getTime() + d.slotSeconds * 1000);
    const t = x => x.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
    return d.hours === 24 ? `${t(a)}–${t(b)}` : `${a.toLocaleDateString([], { weekday: 'short', month: 'short', day: 'numeric' })} ${t(a)}–${t(b)}`;
  };
  for (const a of ordered) {
    const label = el('div', 'rowlabel');
    const who = el('button', 'who', a.name);
    who.type = 'button';
    who.title = `Open ${a.name}'s details`;
    who.addEventListener('click', () => openArrayDetail(a.name));
    label.append(who, el('div', 'norm', a.normal != null ? `normal ${m.fmt(a.normal)}` : emptyReason(a, d.metric) || 'no normal yet'));
    grid.append(label);
    a.values.forEach((v, i) => {
      const flagged = p.mode === 'normal' && a.flags && a.flags[i];    // spikes are relative to normal: not marked in absolute
      const c = el('div', 'cell' + (v == null ? ' none' : '') + (flagged ? ' flagged' : ''));
      if (v != null) {
        const n = normalAt(a, i);
        const hourly = a.baselines && a.baselines[i] != null;
        c.style.background = cellColor(v, a, d.metric, p.mode, max, n);
        const r = n ? v / n : null;
        c.title = `${a.name}\n${slotText(i)}\n${m.label}: ${m.fmt(v)}` +
          (n != null ? `\nnormal ${m.fmt(n)} ${hourly ? 'for this hour' : '(all-day)'}` + (r != null ? ` (${r.toFixed(1)}×)` : '') : '') +
          (flagged ? `\nFlagged as a spike (${d.spikeFactor}× normal or more)` : '') +
          (v < m.floor && p.mode === 'normal' && !flagged ? `\nbelow ${m.fmt(m.floor)}, not colored as a spike` : '');
      } else {
        c.title = `${a.name}\n${slotText(i)}\n` + (a.samples === 0 && a.recorded > 0 && d.metric === 'latency'
          ? 'no I/O, so no latency to measure' : 'no data (array not read in this slot)');
      }
      grid.append(c);
    });
  }
  // Time axis: a label every 3 hours (24 h), every day at midnight (7 d) or every Monday (30 d; its first slot,
  // which starts at midnight or 1 AM depending on daylight saving time).
  grid.append(el('div', 'axis', ''));
  for (let i = 0; i < d.columns; i++) {
    const t = new Date((d.start + i * d.slotSeconds) * 1000);
    const label = d.hours === 24
      ? (t.getMinutes() === 0 && t.getHours() % 3 === 0 ? t.toLocaleTimeString([], { hour: 'numeric' }) : '')
      : d.hours === 168
        ? (t.getHours() === 0 ? t.toLocaleDateString([], { weekday: 'short', day: 'numeric' }) : '')
        : (t.getDay() === 1 && t.getHours() < d.slotSeconds / 3600 ? t.toLocaleDateString([], { month: 'short', day: 'numeric' }) : '');
    grid.append(el('div', 'axis', label));
  }
  box.append(grid);

  // Legend
  if (p.mode === 'normal') {
    const item = (color, text) => { const s = el('span'); const w = el('span', 'sw'); w.style.background = color; s.append(w, text); return s; };
    const flag = el('span'); const fw = el('span', 'sw'); fw.style.boxShadow = 'inset 0 0 0 2px var(--text)'; flag.append(fw, `flagged spike (${d.spikeFactor}×+)`);
    legend.append(item(calm(0.2), 'at or below normal (shade = level)'),
      ...[...SPIKE_LEVELS].reverse().map(([, color, text]) => item(color, text)),
      flag, item('var(--track)', 'no data'),
      el('span', 'lnote', `Normal = that array's median ${m.label} for the same hour of day over the history kept (all-day median until there's enough history).` +
        (d.slotSeconds > 3600 ? ' A 4-hour cell compares with the average of its hours\' normals.' : '')));
  } else {
    const grad = el('span', 'sw'); grad.style.width = '120px';
    grad.style.background = `linear-gradient(to right, ${calm(0.08)}, ${calm(0.95)})`;
    const s = el('span'); s.append('0 ', grad, ` ${m.fmt(max)} (highest shown)`);
    legend.append(s);
  }

  // Header summary: arrays well above normal in the last hour.
  const hot = rows.filter(a => peakRecent(a) >= 2).map(a => a.name);
  $('pmapSummary').textContent = hot.length
    ? `${hot.length} arra${hot.length === 1 ? 'y' : 'ys'} at 2× normal ${m.label} or more in the last hour: ${hot.join(', ')}`
    : `No array above 2× its normal ${m.label} in the last hour`;
}

// ----- Performance: one line per array -----
// Every array's slot averages for the chosen metric on one chart (the same data as the heatmap). Clicking
// names in the legend highlights them and fades the rest; with exactly one highlighted, its normal for the
// hour is drawn dashed. Slots that met the spike rule get a red dot. Hovering lists every array's value at
// that moment, highest first. The legend is ordered by the latest value.

// Why an array has no values for a metric: no I/O at all (latency needs I/O), or no samples yet.
export const emptyReason = (a, metric) => a.samples > 0 ? '' : a.recorded > 0
  ? (metric === 'latency' ? 'no I/O, no latency to show' : `no ${PERF_METRICS[metric].label} recorded`)
  : 'no performance data yet';

// Spread around the color wheel; saturation and lightness come from the theme (SVG attributes can't use var()).
export const lineColor = (i, n) => {
  const cs = getComputedStyle(document.documentElement);
  const sat = cs.getPropertyValue('--line-s').trim() || '70%', light = cs.getPropertyValue('--line-l').trim() || '62%';
  return `hsl(${Math.round(i * 360 / Math.max(n, 1) + 170) % 360} ${sat} ${light})`;
};

export function renderPerfLines() {
  const p = state.perf, d = p.data, box = $('pmapGrid'), legend = $('pmapLegend');
  const m = PERF_METRICS[d.metric];
  const rows = d.arrays.filter(a => a.samples > 0 && inScope(a.name) && inPerfFilter(a.name));
  const empty = d.arrays.filter(a => a.samples === 0 && inScope(a.name) && inPerfFilter(a.name));
  if (!rows.length && !empty.length && d.arrays.length) { box.append(el('div', 'pmap-empty', 'No arrays match the filter.')); return; }    // listed in the legend so every array is accounted for
  if (!rows.length) {
    box.append(el('div', 'pmap-empty', 'Collecting: each array adds one sample per round (every 5 minutes), so the chart fills in over the next hours.'));
    return;
  }
  const names = rows.map(a => a.name).sort((a, b) => a.localeCompare(b));
  const color = Object.fromEntries(names.map((n, i) => [n, lineColor(i, names.length)]));
  p.highlight = (p.highlight || []).filter(n => names.includes(n));
  const lit = new Set(p.highlight);
  const latest = a => { for (let i = a.values.length - 1; i >= 0; i--) if (a.values[i] != null) return [a.values[i], i]; return [null, -1]; };

  const W = 1200, H = 280, cols = d.columns;
  const all = rows.flatMap(a => a.values.filter(v => v != null));
  const one = lit.size === 1 ? rows.find(a => lit.has(a.name)) : null;
  const split = p.split && lit.size > 0;
  const extra = rows.filter(a => split && lit.has(a.name)).flatMap(a => [...(a.reads || []), ...(a.writes || [])]).filter(v => v != null);
  const peak = Math.max(1, ...all, ...extra, ...(one && !split && one.baselines ? one.baselines.filter(v => v != null) : []));
  const x = i => (cols === 1 ? 0.5 : i / (cols - 1)) * W;
  let y, ticks;
  if (p.log) {
    // Log scale from the power of ten under the smallest value to just above the peak; gridlines at
    // 1, 2 and 5 x each power of ten (only the powers of ten when the range is wide).
    const positives = [...all, ...extra].filter(v => v > 0);
    const lo = Math.pow(10, Math.floor(Math.log10(Math.max(Math.min(...positives, peak), 1e-3))));
    const hi = peak * 1.15;
    const span = Math.log10(hi) - Math.log10(lo) || 1;
    y = v => H - 4 - ((Math.log10(Math.max(v, lo)) - Math.log10(lo)) / span) * (H - 10);
    ticks = [];
    for (let e = Math.log10(lo); e <= Math.log10(hi) + 1e-9; e++) {
      for (const f of span > 4 ? [1] : [1, 2, 5]) { const v = f * Math.pow(10, e); if (v >= lo && v <= hi) ticks.push(v); }
    }
  } else {
    // Round gridlines: a step of 1, 2, 2.5 or 5 x a power of ten, about four lines, top just above the peak.
    const raw = peak / 4, mag = Math.pow(10, Math.floor(Math.log10(raw)));
    const tick = [1, 2, 2.5, 5, 10].map(f => f * mag).find(st => st >= raw);
    const top = Math.ceil(peak * 1.04 / tick) * tick;
    y = v => H - 4 - (v / top) * (H - 10);
    ticks = []; for (let v = tick; v <= top + 1e-9; v += tick) ticks.push(v);
  }

  const svg = svgEl('svg', { class: 'plines', viewBox: `0 0 ${W} ${H}`, preserveAspectRatio: 'none', role: 'img',
    'aria-label': `${m.label} per array, last ${rangeText(d.hours)}. Current values are listed below the chart.` });
  for (const v of ticks) svg.append(svgEl('line', { class: 'grid', x1: 0, x2: W, y1: y(v), y2: y(v), 'vector-effect': 'non-scaling-stroke' }));
  const pathOf = vals => {
    let dstr = '', on = false;
    vals.forEach((v, i) => { if (v == null) { on = false; return; } dstr += (on ? 'L' : 'M') + x(i).toFixed(1) + ',' + y(v).toFixed(1); on = true; });
    return dstr;
  };
  // Faded lines first, highlighted ones on top.
  const order = [...rows].sort((a, b) => (lit.has(a.name) ? 1 : 0) - (lit.has(b.name) ? 1 : 0));
  for (const a of order) {
    const on = lit.has(a.name), dim = lit.size > 0 && !on;
    if (on && split) {
      // Read solid, write short-dashed; the total isn't drawn so the two directions stand out.
      svg.append(svgEl('path', { d: pathOf(a.reads || []), fill: 'none', stroke: color[a.name], 'stroke-width': 2.4,
        'vector-effect': 'non-scaling-stroke', 'stroke-linejoin': 'round' }));
      svg.append(svgEl('path', { d: pathOf(a.writes || []), fill: 'none', stroke: color[a.name], 'stroke-width': 2.4, 'stroke-dasharray': '3 3',
        'vector-effect': 'non-scaling-stroke', 'stroke-linejoin': 'round' }));
      continue;
    }
    svg.append(svgEl('path', { d: pathOf(a.values), fill: 'none', stroke: color[a.name], 'stroke-width': on ? 2.6 : 1.3,
      opacity: dim ? 0.22 : on ? 1 : 0.75, 'vector-effect': 'non-scaling-stroke', 'stroke-linejoin': 'round' }));
  }
  if (one && one.baselines && !split) {
    svg.append(svgEl('path', { class: 'normal', d: pathOf(one.baselines), 'vector-effect': 'non-scaling-stroke' }));
  }
  const markers = el('div', 'pmarkers');      // spike dots as HTML, so they stay round when the chart stretches
  for (const a of rows) {
    if (lit.size && !lit.has(a.name)) continue;
    (a.flags || []).forEach((f, i) => {
      if (!f || a.values[i] == null) return;
      // With read/write split the total isn't drawn, so the dot sits on the higher of the two lines.
      const at = split && lit.has(a.name) ? Math.max(a.reads?.[i] ?? 0, a.writes?.[i] ?? 0) || a.values[i] : a.values[i];
      const dot = el('span', 'pdot');
      dot.style.left = (x(i) / W * 100) + '%'; dot.style.top = (y(at) / H * 100) + '%';
      markers.append(dot);
    });
  }

  const chart = el('div', 'pline-chart');
  const scale = el('div', 'pline-scale');
  for (const v of ticks) { const s = el('span', '', m.fmt(v)); s.style.top = (y(v) / H * 100) + '%'; scale.append(s); }
  const cross = el('div', 'cross'), tip = el('div', 'ptip');
  cross.hidden = tip.hidden = true;
  chart.append(svg, markers, scale, cross, tip);
  box.append(chart);

  // Time axis
  const axis = el('div', 'axis pline-axis');
  const tAt = i => new Date((d.start + i * d.slotSeconds) * 1000);
  for (let k = 0; k <= 4; k++) {
    const t = tAt(Math.round((cols - 1) * k / 4));
    axis.append(el('span', '', d.hours === 24 ? t.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })
                                             : t.toLocaleDateString([], { weekday: 'short', month: 'short', day: 'numeric' })));
  }
  box.append(axis);

  // Hover: every array's value at the nearest slot, highest first (highlighted arrays always included).
  chart.addEventListener('mousemove', ev => {
    const r = svg.getBoundingClientRect();
    const fx = (ev.clientX - r.left) / r.width;
    if (fx < 0 || fx > 1) { cross.hidden = tip.hidden = true; return; }
    const i = Math.max(0, Math.min(cols - 1, Math.round(fx * (cols - 1))));
    const px = x(i) / W * r.width;
    cross.style.left = px + 'px'; cross.hidden = false;
    const at = rows.map(a => ({ a, v: a.values[i] })).filter(o => o.v != null).sort((p1, p2) => p2.v - p1.v);
    const shown = at.filter((o, k) => k < 10 || lit.has(o.a.name));
    tip.replaceChildren(el('div', 't', `${tAt(i).toLocaleString()}${d.hours === 24 ? '' : ''} · ${m.label}`));
    for (const o of shown) {
      const line = el('div', 'trow' + (lit.has(o.a.name) ? ' lit' : ''));
      const sw = el('i'); sw.style.background = color[o.a.name];
      const n = o.a.baselines && o.a.baselines[i];
      line.append(sw, el('span', 'nm', o.a.name), el('span', 'v', m.fmt(o.v)));
      if (split && lit.has(o.a.name)) {
        const rv = o.a.reads && o.a.reads[i], wv = o.a.writes && o.a.writes[i];
        line.append(el('span', 'rw', `R ${rv == null ? '—' : m.fmt(rv)} · W ${wv == null ? '—' : m.fmt(wv)}`));
      }
      if (n != null) line.append(el('span', 'n', `${(o.v / n).toFixed(1)}×`));
      if (o.a.flags && o.a.flags[i]) line.append(el('span', 'spk', 'spike'));
      tip.append(line);
    }
    if (at.length > shown.length) tip.append(el('div', 't', `+${at.length - shown.length} more`));
    if (!at.length) tip.append(el('div', 't', 'no data in this slot'));
    tip.hidden = false;
    const bw = chart.getBoundingClientRect().width;
    tip.style.left = (px + 14 + tip.offsetWidth > bw ? Math.max(0, px - 14 - tip.offsetWidth) : px + 14) + 'px';
  });
  chart.addEventListener('mouseleave', () => { cross.hidden = tip.hidden = true; });

  // Legend: latest value first; click to highlight (several allowed), click again to remove.
  const byLatest = [...rows].sort((a, b) => (latest(b)[0] ?? -1) - (latest(a)[0] ?? -1));
  for (const a of byLatest) {
    const [v] = latest(a);
    const item = el('button', 'litem' + (lit.has(a.name) ? ' on' : '') + (lit.size && !lit.has(a.name) ? ' dim' : ''));
    item.type = 'button';
    item.setAttribute('aria-pressed', String(lit.has(a.name)));
    const sw = el('i'); sw.style.background = color[a.name];
    item.append(sw, shortName(a.name), el('span', 'v', v == null ? '—' : m.fmt(v)));
    if (spikesFor(a.name).some(x => x.metric === d.metric)) item.append(el('span', 'spk', '⚡'));
    item.title = `${a.name}\nClick to ${lit.has(a.name) ? 'stop highlighting' : 'highlight'} · double-click to open its details` +
      (a.normal != null ? `\nnormal ${m.fmt(a.normal)}` : '');
    // A single click waits briefly so a double-click can open the details without also toggling the highlight.
    let clickTimer = null;
    item.addEventListener('click', () => {
      clearTimeout(clickTimer);
      clickTimer = setTimeout(() => {
        const set = new Set(p.highlight);
        if (set.has(a.name)) set.delete(a.name); else set.add(a.name);
        p.highlight = [...set];
        savePerfPrefs();
        renderPerfMap();
      }, 250);
    });
    item.addEventListener('dblclick', () => { clearTimeout(clickTimer); openArrayDetail(a.name); });
    legend.append(item);
  }
  for (const a of empty) {
    const item = el('span', 'litem none');
    item.append(shortName(a.name), el('span', 'v', emptyReason(a, d.metric)));
    item.title = `${a.name}: ${emptyReason(a, d.metric)}`;
    legend.append(item);
  }
  if (lit.size) {
    const clear = el('button', 'ghost', 'Clear highlight');
    clear.type = 'button';
    clear.addEventListener('click', () => { p.highlight = []; savePerfPrefs(); renderPerfMap(); });
    legend.append(clear);
  }
  const note = el('span', 'lnote',
    (split ? 'Highlighted arrays: read solid, write dashed. ' : one ? `Dashed: ${shortName(one.name)}'s normal for the hour. ` : 'Highlight one array to see its normal. ') +
    (p.split && !lit.size ? 'Highlight an array to split it into read and write. ' : '') +
    `Red dots: spikes. ${p.log ? 'Log scale. ' : ''}${{ 24: '15-minute', 168: '1-hour' }[d.hours] || '4-hour'} averages. Double-click a name to open its details.`);
  legend.append(note);

  const hot = rows.filter(a => (a.flags || []).slice(-Math.max(1, Math.round(3600 / d.slotSeconds))).some(Boolean)).map(a => a.name);
  $('pmapSummary').textContent = hot.length ? `Spike in the last hour (${m.label}): ${hot.join(', ')}` : `No ${m.label} spikes in the last hour`;
}
