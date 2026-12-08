// Status tiles, fleet capacity and performance tiles, the header line and the tab icon.
import { $, FAILED, REACHABLE, addReason, countedAlarms, days, el, escapeRe, freeReason, hwSev, iopsText, latReason, latText, ms, onDate, qdText, rate, rowSev, signed, size, stamp, svgEl } from './format.js';
import { state } from './state.js';
import { TILE_FILTERS, renderHead, setColumnFilter, setTileFilter, syncClearButtons, visibleRows } from './filters.js';
import { VOL_PAGE, renderRows, setTableView } from './table.js';
import { volStale } from './columns.js';

// Hardware tile: arrays with a controller, shelf or disk problem. The note names the first problem.
export function hwTile(rows, dash) {
  const bad = rows.filter(r => hwSev(r) !== 'ok');
  const read = rows.filter(r => r.Hardware);
  const crit = bad.some(r => hwSev(r) === 'critical');
  const first = bad.length ? bad[0].Hardware.Problems[0] : null;
  return {
    key: 'hardware', label: 'Hardware', value: dash ?? bad.length, n: bad.length,
    cls: bad.length ? (crit ? 'crit' : 'warn') : 'zero',
    note: bad.length ? `${bad.length === 1 ? bad[0].Name + ': ' : ''}${first.Component} ${first.Text}`
        : read.length ? 'controllers, shelves and disks OK' : 'collected each round',
    tip: (bad.length ? `${crit ? 'Red: critical' : 'Amber: warning'} hardware problem on ${bad.filter(r => !crit || hwSev(r) === 'critical').map(r => r.Name).join(', ')}.\n` : '') +
         'Red when any array has a critical hardware problem, amber for a warning one.'
  };
}

export function renderTiles() {
  const rows = state.rows;
  const checking = rows.some(r => r.Status === 'Checking');
  const up = rows.filter(r => REACHABLE.has(r.Status));
  const stale = rows.filter(r => r.Status === 'Stale');
  const down = rows.filter(r => FAILED.has(r.Status));
  const warn = rows.filter(r => r.Severity === 'warning');
  const crit = rows.filter(r => r.Severity === 'critical');
  const alarmRows = rows.filter(r => r.AlarmCount > 0);
  const alarmTotal = alarmRows.reduce((s, r) => s + r.AlarmCount, 0);
  const bySev = sev => (r => r.AlarmSeverity === sev);
  const alarmCls = !alarmTotal ? 'zero' : alarmRows.some(bySev('critical')) ? 'crit'
                 : alarmRows.some(bySev('warning')) ? 'warn' : '';
  // Per-severity counts come from the per-array alarm lists (top 10 each), so they're exact unless an
  // array has more than 10 alarms; the total always uses the full count.
  const listed = alarmRows.flatMap(countedAlarms);
  const sevNote = ['critical', 'warning', 'info']
    .map(sev => /** @type {[string, number]} */ ([sev, listed.filter(a => a.Severity === sev).length]))
    .filter(([, n]) => n > 0).map(([sev, n]) => `${n} ${sev}`).join(' · ');
  const t = state.thresholds;
  const dash = checking ? '…' : null;
  const tiles = [
    { key: 'all',      label: 'Arrays',   value: rows.length, note: `${up.length} reporting capacity`, n: rows.length },
    { key: 'online',   label: 'Online',   value: dash ?? up.length, cls: 'ok', note: stale.length ? `${stale.length} showing stale data` : 'answering ping', n: up.length },
    { key: 'down',     label: 'Down',     value: dash ?? down.length, cls: down.length ? 'down' : 'zero', note: 'unreachable or login failed', n: down.length,
      tip: (down.length ? `Red: ${down.map(r => r.Name).join(', ')} down.\n` : '') + 'Red when any array is unreachable, rejects the login or errors.' },
    { key: 'warning',  label: 'Warning',  value: dash ?? warn.length, cls: warn.length ? 'warn' : 'zero', note: `≤ ${t.warning}% free`, n: warn.length,
      tip: (warn.length ? `Amber: ${warn.map(r => `${r.Name} ${r.FreePercent.toFixed(1)}%`).join(', ')} free.\n` : '') +
           `Amber when any array is at or below ${t.warning}% free (but above ${t.critical}%).` },
    { key: 'critical', label: 'Critical', value: dash ?? crit.length, cls: crit.length ? 'crit' : 'zero', note: `≤ ${t.critical}% free`, n: crit.length,
      tip: (crit.length ? `Red: ${crit.map(r => `${r.Name} ${r.FreePercent.toFixed(1)}%`).join(', ')} free.\n` : '') +
           `Red when any array is at or below ${t.critical}% free.` },
    { key: 'alarms',   label: 'Alarms', value: dash ?? alarmTotal, cls: alarmCls, n: alarmRows.length,
      note: alarmTotal ? `${sevNote} on ${alarmRows.length} array${alarmRows.length === 1 ? '' : 's'}` : 'no active alarms',
      tip: (alarmCls === 'crit' ? `Red: critical alarm on ${alarmRows.filter(bySev('critical')).map(r => r.Name).join(', ')}.\n`
          : alarmCls === 'warn' ? `Amber: warning alarm on ${alarmRows.filter(bySev('warning')).map(r => r.Name).join(', ')}.\n` : '') +
           'Red when any array has a critical alarm, amber for a warning alarm. Info alarms are counted but not colored.' },
    hwTile(rows, dash)
  ];
  const box = $('tiles');
  box.replaceChildren();
  for (const x of tiles) {
    const active = state.tileFilter === x.key;
    // A tile filters the table when it has something to show (or is the active one, so it can be cleared);
    // Arrays clears the tile filter.
    const pickable = active || (x.key === 'all' ? !!state.tileFilter : x.n > 0);
    const d = el('div', 'tile ' + (x.cls || '') + (pickable ? ' pick' : '') + (active ? ' active' : ''));
    d.append(el('div', 'label', x.label), el('div', 'value', String(x.value)));
    if (x.note) d.append(el('div', 'note', x.note));
    if (x.tip) d.title = x.tip;
    if (pickable) {
      const go = () => x.key === 'all' ? setTileFilter(null) : setTileFilter(x.key);
      d.tabIndex = 0;
      d.setAttribute('role', 'button');
      d.setAttribute('aria-pressed', String(active));
      d.title = (x.tip ? x.tip + '\n' : '') + (active ? 'Click to show all arrays again'
              : x.key === 'all' ? 'Click to show all arrays' : x.n === 1 ? 'Click to show only this array' : `Click to show only these ${x.n} arrays`);
      d.addEventListener('click', go);
      d.addEventListener('keydown', e => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); go(); } });
    }
    box.append(d);
  }
}

// Fleet tiles that name one array (Soonest full, Busiest, Highest latency) filter the table to that array
// when clicked, and clear it when clicked again. This uses the Array column's filter, so the funnel and
// Clear filters show and undo it like any other.
export const arrayFilterText = name => '^' + escapeRe(name) + '$';

export function makeArrayPick(tile, name) {
  if (!name) return;
  const active = state.colFilters.name?.text === arrayFilterText(name);
  tile.classList.add('pick');
  if (active) tile.classList.add('active');
  tile.tabIndex = 0;
  tile.setAttribute('role', 'button');
  tile.setAttribute('aria-pressed', String(active));
  tile.title = (tile.title ? tile.title + '\n\n' : '') + (active ? 'Click to show all arrays again' : `Click to show only ${name}`);
  const go = () => {
    setTableView('arrays');
    if (active) { setColumnFilter('name', ''); return; }
    state.tileFilter = null;                        // a status-tile filter could hide this array
    setColumnFilter('name', arrayFilterText(name));
    if (state.colFilters.name) state.colFilters.name.picked = true;
    renderTiles();
  };
  tile.addEventListener('click', go);
  tile.addEventListener('keydown', e => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); go(); } });
}

// Fleet sparklines. A series is [[t, value], ...]; the tooltip gives the range and the change over it.
export function fleetSpark(series, fmt, what, span) {
  const pts = (series || []).filter(p => p[1] !== null && p[1] >= 0);
  if (pts.length < 2) return null;
  // Stretches to the tile's width (so the value never has to wrap); the stroke keeps its width when stretched.
  const w = 200, h = 24;
  const t0 = pts[0][0], t1 = pts[pts.length - 1][0];
  const vals = pts.map(p => p[1]), lo = Math.min(...vals), hi = Math.max(...vals);
  const x = t => (t1 === t0 ? 0 : (t - t0) / (t1 - t0)) * w;
  const y = v => hi === lo ? h / 2 : 2 + (1 - (v - lo) / (hi - lo)) * (h - 4);
  const line = pts.map(p => `${x(p[0]).toFixed(1)},${y(p[1]).toFixed(1)}`).join(' ');
  const svg = svgEl('svg', { class: 'spark fspark', viewBox: `0 0 ${w} ${h}`, preserveAspectRatio: 'none', 'aria-hidden': 'true' });
  svg.append(svgEl('polygon', { class: 'area', points: `${line} ${w},${h} 0,${h}` }),
             svgEl('polyline', { class: 'line', points: line, 'vector-effect': 'non-scaling-stroke' }));
  const first = vals[0], last = vals[vals.length - 1];
  const pct = first ? ((last - first) / first * 100) : null;
  const change = pct === null ? '' : ` (${pct >= 0 ? '+' : '−'}${Math.abs(pct).toFixed(1)}%)`;
  const title = svgEl('title', {});
  title.textContent = `${what}, ${span}: ${fmt(first)} → ${fmt(last)}${change}\nLow ${fmt(Math.min(...vals))} · high ${fmt(Math.max(...vals))}`;
  svg.append(title);
  return svg;
}

export const valueRow = (value, spark) => {
  const r = el('div', 'vrow');
  r.append(el('div', 'value', value));
  if (spark) r.append(spark);
  return r;
};

// Active performance spikes (from the server's spike detection) for one array, and their tooltip text.
export const SPIKE_LABEL = { latency: 'Latency', iops: 'IOPS', throughput: 'Throughput' };

export const spikeValue = (metric, v) => metric === 'latency' ? latText(v) : metric === 'iops' ? iopsText(v) + ' IOPS' : rate(v);

export const spikesFor = name => state.spikes.filter(x => x.array === name);

export const spikeTip = list => list.map(x =>
  `${SPIKE_LABEL[x.metric]} spike since ${new Date(x.since * 1000).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })}: ` +
  `${spikeValue(x.metric, x.value ?? x.peak)} now, peak ${spikeValue(x.metric, x.peak)} ` +
  `(normal ~${spikeValue(x.metric, x.normal)}${x.basis === 'hour' ? ' at this hour' : ' all-day'}` +
  `${x.normal > 0 ? `, ${((x.value ?? x.peak) / x.normal).toFixed(1)}× normal` : ''})`).join('\n');

// Why the spikes are amber or red: the worst spike, by ratio to normal (red at 5×, or latency of 10 ms or more).
export const spikeReason = list => {
  if (!list.length) return '';
  const ratio = x => x.normal > 0 ? (x.value ?? x.peak) / x.normal : 0;
  const hot = x => ratio(x) >= 5 || (x.metric === 'latency' && (x.value ?? x.peak) >= 10000);
  const w = list.find(hot) || [...list].sort((a, b) => ratio(b) - ratio(a))[0];
  const what = `${String(w.array).replace(/\..*$/, '')} ${SPIKE_LABEL[w.metric].toLowerCase()} at ${ratio(w).toFixed(1)}× normal`;
  return hot(w) ? `Red: ${what}${ratio(w) < 5 ? `, ${spikeValue(w.metric, w.value ?? w.peak)} (10 ms or more)` : ''}.`
               : `Amber: ${what} (red at 5×, or latency of 10 ms or more).`;
};

export function renderFleetPerf() {
  const f = state.fleet, box = $('fleetPerf');
  box.replaceChildren();
  box.hidden = $('fleetPerfTitle').hidden = !(f && f.perfArrays);
  if (box.hidden) return;
  const iops = f.readIops + f.writeIops;
  const latency = iops > 0 ? f.latencyWeighted / iops : null;
  const based = `${f.perfArrays} of ${f.arrays} arrays read this round, average over each array's last 5 minutes`;
  const tile = (label, value, notes, cls, tip, spark) => {
    const d = el('div', 'tile' + (cls ? ' ' + cls : ''));
    d.append(el('div', 'label', label), valueRow(value, spark));
    if (notes) { const n = el('div', 'split-note'); for (const x of notes) n.append(el('span', '', x)); d.append(n); }
    d.title = tip || based;
    return d;
  };
  const latCls = us => us == null ? '' : us >= 10000 ? 'crit' : us >= 3000 ? 'warn' : '';
  // 20-minute averages over the last 24 hours, from one fleet sample per collection round.
  const series = i => ((f.trend && f.trend.perf) || []).map(p => [p[0], p[i]]);
  // Laid out as columns: each metric's fleet figure on top, the array with the highest value under it, and
  // Spikes down the right-hand side.
  const qd = f.latencyWeighted / 1e6;    // fleet outstanding I/Os = sum of IOPS × latency over the arrays
  const qdSeries = ((f.trend && f.trend.perf) || []).map(p => [p[0], p[1] != null && p[3] != null ? p[1] * p[3] / 1e6 : null]);
  const leader = (label, value, name, empty, cls, tip) => {
    const t = tile(label, name ? value : '—', [name || empty], cls, tip);
    t.classList.add('leader');
    makeArrayPick(t, name);
    return t;
  };
  box.append(
    tile('IOPS', iopsText(iops), [`R ${iopsText(f.readIops)}`, `W ${iopsText(f.writeIops)}`], '', null,
         fleetSpark(series(1), iopsText, 'Fleet IOPS', 'last 24 hours')),
    tile('Throughput', rate(f.throughput), [`R ${rate(f.readThroughput)}`, `W ${rate(f.writeThroughput)}`], '', null,
         fleetSpark(series(2), rate, 'Fleet throughput', 'last 24 hours')),
    addReason(tile('Latency', latText(latency), ['weighted by IOPS'], latCls(latency),
         `${based}. Amber at ≥ 3 ms, red at ≥ 10 ms.`,
         fleetSpark(series(3), latText, 'Fleet latency', 'last 24 hours')), latReason(latency)),
    tile('Queue depth', qdText(qd), ['outstanding I/Os'], '',
         `${based}. Derived, as the arrays don't report it: the sum over the arrays of IOPS × latency (Little's Law).`,
         fleetSpark(qdSeries, qdText, 'Fleet queue depth', 'last 24 hours')),
    leader('Highest IOPS', f.busiest ? iopsText(f.busiest.iops) + ' IOPS' : '', f.busiest?.name, 'no I/O'),
    leader('Highest throughput', f.fastest ? rate(f.fastest.throughput) : '', f.fastest?.name, 'no I/O'),
    addReason(leader('Highest latency', f.slowest ? latText(f.slowest.latency) : '', f.slowest?.name, 'no array above 100 IOPS',
           f.slowest ? latCls(f.slowest.latency) : '',
           'Among arrays doing at least 100 IOPS, so a nearly idle array with an odd number is not picked. Amber at ≥ 3 ms, red at ≥ 10 ms.'),
           f.slowest ? latReason(f.slowest.latency) : ''),
    leader('Highest queue depth', f.deepest ? qdText(f.deepest.qd) : '', f.deepest?.name, 'no I/O', '',
           'Outstanding I/Os, derived: IOPS × latency.'));

  // Spikes: arrays whose latency, IOPS or throughput is at SpikeFactor x its normal for this hour right now.
  const sp = state.spikes;
  const spikeArrays = [...new Set(sp.map(x => x.array))];
  const worst = sp.some(x => x.value / x.normal >= 5 || (x.metric === 'latency' && x.value >= 10000)) ? 'crit' : sp.length ? 'warn' : 'zero';
  const st = tile('Spikes', String(spikeArrays.length),
    [sp.length ? spikeArrays.join(', ') : 'none right now'], worst,
    (sp.length ? spikeTip(sp) : `Flagged when latency, IOPS or throughput reaches ${state.spikeFactor}× what's normal for that array at that hour.`) +
    '\nAmber while any array has a spike; red when one is at 5× normal or more, or its latency is 10 ms or more.');
  addReason(st, spikeReason(sp));
  st.classList.add('spikes');
  box.append(st);
  const active = state.tileFilter === 'spikes';
  if (sp.length || active) {
    st.classList.add('pick'); if (active) st.classList.add('active');
    st.tabIndex = 0; st.setAttribute('role', 'button'); st.setAttribute('aria-pressed', String(active));
    st.title += active ? '\n\nClick to show all arrays again' : `\n\nClick to show only ${spikeArrays.length === 1 ? 'this array' : 'these arrays'}`;
    const go = () => setTileFilter('spikes');
    st.addEventListener('click', go);
    st.addEventListener('keydown', e => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); go(); } });
  }
}

// Volume performance: the busiest volume for each metric, under that metric's fleet tile, and how many volumes
// are doing I/O. Worked out in the page from the volume list (no extra request). Volumes whose array is down or
// whose figures are old are left out.
export const VOL_LATENCY_MIN_IOPS = 50;

export function renderVolumePerf() {
  const box = $('volPerf');
  box.replaceChildren();
  const vol = state.vol;
  const fleetShown = $('fleetPerf') && !$('fleetPerf').hidden;
  // Until the volume list arrives, the row is held open with its tiles' labels, so it doesn't pop in later and
  // push the page down.
  const waiting = fleetShown && !vol.loaded && !vol.error;
  box.hidden = $('volPerfTitle').hidden = !(waiting || (vol.loaded && vol.rows.length && fleetShown));
  if (box.hidden) return;
  if (waiting) {
    for (const label of ['Highest IOPS', 'Highest throughput', 'Highest latency', 'Highest queue depth', 'Volumes with I/O']) {
      const t = el('div', 'tile waiting leader');
      // Same lines as a filled tile (value, then volume and array), so nothing moves when the figures arrive.
      const note = el('div', 'split-note');
      note.append(el('span', '', 'Loading volumes'), el('span', '', '\u00a0'));
      t.append(el('div', 'label', label), valueRow('…', null), note);
      box.append(t);
    }
    return;
  }
  const live = vol.rows.filter(v => v.Online !== false && !volStale(v));
  const top = (key, ok = (/** @type {any} */ _v) => true) => {
    let best = null;
    for (const v of live) {
      const x = v.spark[key];
      if (x != null && x > 0 && ok(v) && (!best || x > best.spark[key])) best = v;
    }
    return best;
  };
  const latCls = us => us == null ? '' : us >= 10000 ? 'crit' : us >= 3000 ? 'warn' : '';
  const shortArray = a => String(a).replace(/\..*$/, '');
  const leader = (label, v, key, fmt, series, cls, tip) => {
    const d = el('div', 'tile leader' + (cls ? ' ' + cls : ''));
    const pts = v ? (v.spark[series] || []).map((y, i) => [i, y]) : [];
    d.append(el('div', 'label', label), valueRow(v ? fmt(v.spark[key]) : '—',
             v ? fleetSpark(pts, fmt, `${v.Name} ${label.replace(/^Highest /, '')}`, 'last 24 hours') : null));
    const n = el('div', 'split-note');
    if (v) n.append(el('span', '', v.Name), el('span', 'muted', shortArray(v.Array)));
    else n.append(el('span', '', 'no volume I/O'));
    d.append(n);
    d.title = (tip ? tip + '\n\n' : '') + (v ? `${v.Name} on ${v.Array}` : '');
    if (v) makeVolumePick(d, v);
    return d;
  };
  // Every volume falls in exactly one group, so the note adds up to the total: online with current figures
  // (the ones the tiles use), offline, or not current (its array is down or its figures are old).
  const withIo = live.filter(v => v.spark.iopsNow > 0).length;
  const offline = vol.rows.filter(v => v.Online === false).length;
  const notCurrent = vol.rows.length - live.length - offline;
  box.append(
    leader('Highest IOPS', top('iopsNow'), 'iopsNow', x => iopsText(x) + ' IOPS', 'iops'),
    leader('Highest throughput', top('tpNow'), 'tpNow', rate, 'tp'),
    (() => { const v = top('latNow', v => v.spark.iopsNow >= VOL_LATENCY_MIN_IOPS);
             return addReason(leader('Highest latency', v, 'latNow', latText, 'lat', v ? latCls(v.spark.latNow) : '',
                           `Among volumes doing at least ${VOL_LATENCY_MIN_IOPS} IOPS, so a nearly idle volume with an odd number is not picked. Amber at ≥ 3 ms, red at ≥ 10 ms.`),
                              v ? latReason(v.spark.latNow) : ''); })(),
    leader('Highest queue depth', top('qdNow'), 'qdNow', qdText, 'qd', '', 'Outstanding I/Os, derived: IOPS × latency.'));

  // Volumes with I/O: the online volumes (with current figures) doing I/O, out of all of them, then the offline
  // ones and any not current. Opens the Volumes view sorted by IOPS, busiest first.
  const t = el('div', 'tile pick volio');
  const value = el('div', 'value');
  value.append(withIo.toLocaleString(), el('span', 'of', ` / ${live.length.toLocaleString()}`), el('span', 'unit', ' online'));
  t.append(el('div', 'label', 'Volumes with I/O'), value);
  const rest = [offline && `${offline.toLocaleString()} offline`, notCurrent && `${notCurrent.toLocaleString()} not current`].filter(Boolean);
  if (rest.length) t.append(el('div', 'volio-rest', rest.join(' · ')));
  t.title = `${withIo.toLocaleString()} of ${live.length.toLocaleString()} online volumes did I/O in the last 5 minutes.` +
    (offline ? `\n${offline.toLocaleString()} volumes are offline on their arrays.` : '') +
    (notCurrent ? `\n${notCurrent.toLocaleString()} aren't current: their array is down or their figures are out of date.` : '') +
    '\n\nClick to list volumes busiest first';
  t.tabIndex = 0; t.setAttribute('role', 'button');
  const go = () => {
    setTableView('volumes');
    state.sort = [{ key: 'iops', dir: -1 }];
    state.volLimit = VOL_PAGE;
    renderHead(); renderRows();
    $('rows').closest('.card').scrollIntoView({ behavior: 'smooth', block: 'start' });
  };
  t.addEventListener('click', go);
  t.addEventListener('keydown', e => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); go(); } });
  box.append(t);
}

// A volume tile filters the Volumes view to that one volume (its Volume and Array columns), and clears it
// when clicked again.
export function makeVolumePick(tile, v) {
  const nameText = arrayFilterText(v.Name), arrayText = arrayFilterText(v.Array);
  const active = state.tview === 'volumes' && state.colFilters.name?.text === nameText && state.colFilters.array?.text === arrayText;
  tile.classList.add('pick');
  if (active) tile.classList.add('active');
  tile.tabIndex = 0;
  tile.setAttribute('role', 'button');
  tile.setAttribute('aria-pressed', String(active));
  tile.title += active ? '\n\nClick to show all volumes again' : '\n\nClick to show this volume';
  const go = () => {
    setTableView('volumes');
    if (active) { setColumnFilter('name', ''); setColumnFilter('array', ''); renderVolumePerf(); return; }
    setColumnFilter('name', nameText);
    setColumnFilter('array', arrayText);
    renderVolumePerf();
    $('rows').closest('.card').scrollIntoView({ behavior: 'smooth', block: 'start' });
  };
  tile.addEventListener('click', go);
  tile.addEventListener('keydown', e => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); go(); } });
}

// Fleet totals: capacity, used, free, growth, data reduction and the array closest to full.
export function renderFleet() {
  const f = state.fleet, box = $('fleet');
  box.replaceChildren();
  box.hidden = $('fleetTitle').hidden = !(f && f.arrays);
  if (box.hidden) return;
  const t = state.thresholds;
  const usedPct = f.used / f.capacity * 100, freePct = f.free / f.capacity * 100;
  const level = freePct <= t.critical ? 'crit' : freePct <= t.warning ? 'warn' : '';
  const staleNote = f.stale ? ` · ${f.stale} with last-known data` : '';
  const tile = (label, value, note, cls, tip, extra, spark) => {
    const d = el('div', 'tile' + (cls ? ' ' + cls : ''));
    d.append(el('div', 'label', label), valueRow(value, spark));
    if (extra) d.append(extra);
    if (note) d.append(el('div', 'note', note));
    if (tip) d.title = tip;
    return d;
  };
  const meter = pct => { const m = el('div', 'meter'); const s = el('span'); s.style.width = Math.min(100, Math.max(0, pct)) + '%'; m.append(s); return m; };

  const tiles = [
    tile('Capacity', size(f.capacity), `${f.arrays} array${f.arrays === 1 ? '' : 's'} reporting${staleNote}`, '',
         'Usable capacity of every array that reported capacity' + (f.stale ? '; arrays that could not be read this round count with their last-known numbers.' : '.')),
    addReason(tile('Used', size(f.used), `${usedPct.toFixed(1)}% of capacity`, level,
         `Fleet used space. Amber when the fleet is at or below ${t.warning}% free, red at or below ${t.critical}%, the same levels as each array.`, meter(usedPct),
         fleetSpark(f.trend && f.trend.used, size, 'Fleet used space', `last ${state.forecastDays} days`)), freeReason(freePct)),
    addReason(tile('Free', size(f.free), `${freePct.toFixed(1)}% free`, level,
         `Fleet free space. Amber at or below ${t.warning}% free, red at or below ${t.critical}%, the same levels as each array.`), freeReason(freePct))
  ];

  if (f.growthArrays) {
    const g = f.growthPerDay;
    tiles.push(tile('Growth', `${signed(g)}/day`, `about ${signed(g * 30)} per 30 days`, '',
      `Sum of each array's used-space trend over the last ${state.forecastDays} days (${f.growthArrays} of ${f.arrays} arrays have enough history).` +
      (g > 0 ? ` At this rate the fleet's free space lasts about ${days(f.free / g)}.` : '')));
  } else {
    tiles.push(tile('Growth', '—', 'collecting history', '', `A trend needs at least ${state.forecastMinHours} h of capacity history per array.`));
  }

  if (f.reductionArrays && f.reductionUsed > 0) {
    const ratio = (f.reductionUsed + f.reductionSaved) / f.reductionUsed;
    tiles.push(tile('Data reduction', `${ratio.toFixed(2)} : 1`, `saves ${size(f.reductionSaved)}`, '',
      `Deduplication and compression across ${f.reductionArrays} array${f.reductionArrays === 1 ? '' : 's'}, weighted by used space. ` +
      'Collected with the detail data (every ' + state.detailMinutes + ' min or Collect Now).'));
  } else {
    tiles.push(tile('Data reduction', '—', 'collected with the detail data', ''));
  }

  if (f.soonest) {
    const d = f.soonest.days;
    const t = tile('Soonest full', d === 0 ? 'Full' : days(d), f.soonest.name, d <= 30 ? 'crit' : d <= 90 ? 'warn' : '',
      `The array whose used-space trend reaches 100% first${d ? `, about ${onDate(d)}` : ''}. Amber within 90 days, red within 30.`);
    addReason(t, d <= 30 ? `Red: full in ${d === 0 ? '0 days' : days(d)}, within 30 days.` : d <= 90 ? `Amber: full in ${days(d)}, within 90 days (red within 30).` : '');
    makeArrayPick(t, f.soonest.name);
    tiles.push(t);
  } else {
    tiles.push(tile('Soonest full', '—', f.growthArrays ? 'no array is growing' : 'collecting history', ''));
  }
  box.append(...tiles);
}

export function renderMeta() {
  const vols = state.tview === 'volumes';
  const n = vols ? state.vol.rows.length : state.rows.length;
  const shown = visibleRows().length;
  const tileOn = !vols && state.tileFilter;
  const filterCount = Object.keys(state.colFilters).length + (state.search ? 1 : 0) + (tileOn ? 1 : 0);
  // The array count lives in the table toolbar; the subtitle is about freshness.
  let s = state.generatedAt ? `Updated ${stamp(state.generatedAt)}` : 'Waiting for first collection';
  if (state.collecting) s += ' · refreshing…';
  if (state.refreshMinutes > 0) s += ` · auto-refresh every ${state.refreshMinutes} min`;
  $('sub').textContent = s;
  const nt = state.notify;
  $('legend').textContent = `Warning at ≤ ${state.thresholds.warning}% free · Critical at ≤ ${state.thresholds.critical}% free` +
    (nt && nt.enabled ? ` · Email alerts on (${nt.recipients} recipient${nt.recipients === 1 ? '' : 's'}, ${nt.level.toLowerCase()} and up)` +
      (nt.lastError ? ` · last email FAILED: ${nt.lastError}${nt.queued ? ` (${nt.queued} waiting)` : ''}` : nt.lastSent ? ` · last sent ${stamp(nt.lastSent)}` : '')
     : ' · Email alerts off');
  $('legend').classList.toggle('notify-error', !!(nt && nt.lastError));
  $('clearFilters').hidden = filterCount === 0;
  syncClearButtons();
  // Counts go in the view buttons. The selected view shows "shown / total" while anything narrows it (the global
  // filter included); the other shows its total. The toolbar keeps only the tile filter's name.
  const narrowed = filterCount > 0 || !!state.global;
  const countText = (total, isOn) => total == null ? '' : isOn && narrowed ? `${shown.toLocaleString()} / ${total.toLocaleString()}` : total.toLocaleString();
  const aTotal = state.rows.length, vTotal = state.vol.loaded ? state.vol.rows.length : null;
  $('countArrays').textContent = countText(aTotal, !vols);
  $('countVolumes').textContent = countText(vTotal, vols);
  $('countArrays').parentElement.title = `One row per array · ${!vols && narrowed ? `${shown} of ${aTotal} shown` : `${aTotal} arrays`}`;
  $('countVolumes').parentElement.title = 'One row per volume, across every array' +
    (vTotal == null ? '' : ` · ${vols && narrowed ? `${shown.toLocaleString()} of ${vTotal.toLocaleString()} shown` : `${vTotal.toLocaleString()} volumes`}`);
  $('tableCount').textContent = tileOn ? TILE_FILTERS[state.tileFilter].label : '';
  $('progress').classList.toggle('on', state.collecting);
  const b = $('refresh'); b.disabled = state.collecting; b.classList.toggle('busy', state.collecting);
}

// ----- Tab icon -----
// An embedded SVG (a stack of three drives) with a status dot reflecting the worst state in the fleet:
// red = an array is down or critical, amber = warning or stale data, grey = still checking, green = all good.

export const ICON_DOT = { ok: '#16a34a', warn: '#f59e0b', crit: '#ef4444', checking: '#98a2b3' };

export let iconState = null;

// The tab icon is InfoSight's (64px, from its favicon) with the fleet's status dot in the corner.
export const INFOSIGHT_ICON = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAFn0lEQVR42u2bW0xTdxzHP71wKeWmDNm42IIT2oOCuO1BLj6YLbtkGjHTaTZlzhmX+DqViywblzl1L8seNo0xJtM5jWLc5sOWsURaJJsXVOhpUQGBgqAod/HSyx6ADWi3aChtLf299XJyzufTc/n9/t9UIjlWYmcGl5QZXn4BfgF+AX4BfgHeVHKJlA3qNPa//DazAoOnf3/eBP6+aiEFQjbzQ2cD8GtnIyfNRt8WIJdKWa9Ko1CbzbzQWQDYAQkglUh89wwIkErZoEqnQMgiSTkCbhroplzUkxunYVW8xj0/gPvBZeSp0yjQZpOojATA2N9NmajjeJsBq93Oithk952B7tpRoFTGB+p08rVZqEfBxf47o+AiNrtnRhK5O8A3Ji4iX5uFKiQCAEPfHUrFKk6YjR4Dn3YBQePA546C1/fdplTUcdJF4GplJAsioqnsambYavEOAUFSGR8mZZCvySIhJByAur7blBqqqGg3PRW4/T++Oy90FoXabNar0pBLpVR2NfPa2cOeFRAsk7MpMYMd2kziFSPgV3q7KBV1nDKbsPPk4E1DveT9dZpT7aYJ788PnU2hkM17qoXIJf/2cMti1J67BIJlcjYnLWa7JpM4RRgAl3s7KTHoON3e8FTgY1VwtXLC6+SwKIq02axTLZgAPlYSJO4XoBgHHjsKXtvTSYlYxU/tDbji1pYSFkWRkMO6uanIJFLvugmef+0jhPBoAC713KLEUMXPHddcBr5TyGGtE/BHNiuHbl7hxsA99qS/6jkBY/Ar9Mc44yJwbfhz7BRyWJOQimxSG/zQZuVQ82V2Gatpvd/H6gTBOx6Dv3Rcm/JBCOHRFAs5rE4QHPr/hzYrB5tq+dJUTdv9ft8ahhZERLNTWMo78VpHcKuFA82X2W2qxjwN4B4VsDBiDsVCDqucgD+wWjjQVMtuUzXtwwO+NQylRcZQLOSQG6dxAB+2WjjQdIndpnN0uAHcrQLSI2MoFpaSG5/i8MwetlrY33iRPQ3nuDU8OO7ZPjI5PrJZn10B0UFKvnvpLVY6BX/MvsZL7DGdo/PB4ITPPklZwtb5r7Dlwhl+62x8dgV8mppD7qSFjfvWx+xrvMheU40D+Fgtj01GFRKB1W57ti+BOUHKCeDf3rjAVw01dD0YeqLtrW4Yld12EzzTcZ1tV35/qm3sbhDg1bmAnRkvAH8y5BcwE6MxpTzQ95bFnzQaKxSyeXE0Ghu0PPJ9AQGj0VjBuGisYeAupYYqans6fTkak7FBPZIJjiVEpv5uyow6jrUa3NIEeUzA8thkvs54/Z+EaHI05lPJkLNakyCgVkbOjGjMWTUO9rC2poITZtF3o7H/q88MZ/19wFTq+eBQVsaleNcZIJNIeDchldSIORTV/TEt4C8Eh7JNk8mWeYtRyAIYnxV4TIBMImXd3FSKhBxSwqKoMJtcDh6rCGO7JpPNSYtRyOQOI/NeU43nBBje+JjksCgAmod6Odpa7zLwuHHgwZPAbXY7Fe0mygxVXO277TkByWFRXB+8xy5Rz5HWOh7bpr6MFa8IZ4c2k02JGU7BT5qNlIo66qcAPmUBf95tJzIwmF1GPT+01GNxwfpdfEg4+ZosNiUuIsgJ+AmzkTIXgU9ZwJLKgy47iLkhEeRrs9iYuIggqcwB/HibSJmoQ+y/41vDkGoceOAkcKvdzvE2A2WiDmN/t281QmplJAXaLPLU6U7Bf2ytp1zUYxroxqc6wURlJAXabPLUaQQ4gNs42mqgXNTRMHDX91rhZTGJmN7cSoB0YvNpsds42lJPuVHPNTeCu11AVKDCAfxISx3lop4bg/dmzjBksds4fLOOcqOOxsEej88V0ypgfL5vsdn4vuUqXxj1XgHuFgGfj469EuCb6+dpGvIe8LGS+P84iT8Y8QvwC/AL8AuYsfU3zWUrbQ4tlxMAAAAASUVORK5CYII=';

export function iconSvg(dot) {
  return `<svg xmlns='http://www.w3.org/2000/svg' xmlns:xlink='http://www.w3.org/1999/xlink' viewBox='0 0 32 32'>` +
         `<image width='32' height='32' href='${INFOSIGHT_ICON}' xlink:href='${INFOSIGHT_ICON}'/>` +
         `<circle cx='25' cy='25' r='6' fill='${dot}' stroke='#ffffff' stroke-width='2'/></svg>`;
}

export function updateIcon() {
  const rows = state.rows;
  const level =
    rows.some(r => FAILED.has(r.Status) || rowSev(r) === 'critical') ? 'crit' :
    rows.some(r => rowSev(r) === 'warning' || r.Status === 'Stale')  ? 'warn' :
    (!rows.length || rows.some(r => r.Status === 'Checking'))         ? 'checking' : 'ok';
  if (level === iconState) return;
  iconState = level;
  $('favicon').href = 'data:image/svg+xml,' + encodeURIComponent(iconSvg(ICON_DOT[level]));
}

// ----- Events panel -----
// The status payload carries only a summary (count, latest, version). The list is fetched from /api/events
// when the panel is open and the version or the chosen range has changed.
