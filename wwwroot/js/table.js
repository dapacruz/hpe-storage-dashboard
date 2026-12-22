// The Arrays/Volumes table: rows, the view switch, fit-to-width, copy buttons and row sparklines.
import { cancelPrefetch, prefetchVolumeSeries, refreshVolumeSeries, toggleVolumeDetail, volumeDetailRow, volumeKey } from './volumedetail.js';
import { $, addQd, alarmTip, durationText, el, exactFilterText, forecastInfo, freeReason, GIB, hwSev, hwTip, iopsText, latText, lost, ms, pctText, PILL_CLASS, qdText, rate, rowSev, sevOf, signed, size, sparkline, stamp, STATUS_LABEL, svgEl, tib, time, trendInfo } from './format.js';
import { state } from './state.js';
import { COL, COLUMNS, SPARK_COLS, VIEWS, applyColumnVisibility, loadColumnOrder, loadHiddenColumns, orderedColumns, sizeOrDash, sparkOf, toggleColumnMenu, versionShort, useViewColumns, volCountOf, volEncryption, volFree, volFreePct, volProtection, volReplicated, volReplication, volUsed, PROTECTION_DOT, volFreeSev, volStale, volUsedPct } from './columns.js';
import { closeFilterPopover, describe, openAtPress, setColumnFilter, toggleFilterPopover, visibleRows } from './filters.js';
import { SPIKE_LABEL, renderMeta, renderVolumePerf, spikeTip, spikesFor } from './tiles.js';
import { detailRow, toggleDetail } from './detail.js';
import { render } from './main.js';
import { scrollToArrayRow, scrollToTable, setOn } from './ui.js';
import { syncSearch } from './search.js';

// ----- Sorting -----

export function onHeaderClick(key, additive) {
  const i = state.sort.findIndex(s => s.key === key);
  if (additive) {
    if (i >= 0) state.sort[i].dir *= -1;           // already a level: flip it in place
    else state.sort.push({ key, dir: 1 });          // new level appended in click order
  } else {
    const dir = (i >= 0 && state.sort.length === 1) ? -state.sort[0].dir : 1;
    state.sort = [{ key, dir }];                    // plain click: this column only
  }
  render();
}

export function compareRows(a, b) {
  for (const s of state.sort) {
    const x = COL[s.key].sort(a), y = COL[s.key].sort(b);
    if (x < y) return -s.dir;
    if (x > y) return s.dir;
  }
  return a.Name.localeCompare(b.Name) || (a.Array || '').localeCompare(b.Array || '');
}

// ----- Header -----

const FUNNEL = '<svg viewBox="0 0 16 16" width="12" height="12" aria-hidden="true">' +
               '<path d="M1.5 2.5h13l-5 6v5l-3 1.5v-6.5z" fill="currentColor"/></svg>';

export function renderHead() {
  const head = $('head');
  head.replaceChildren();
  const multi = state.sort.length > 1;
  for (const c of orderedColumns()) {
    const level = state.sort.findIndex(s => s.key === c.key);
    const filtered = !!state.colFilters[c.key];
    const th = el('th', [c.num ? 'num' : '', SPARK_COLS.has(c.key) ? 'rspark' : '', level >= 0 ? 'sorted' : '', filtered ? 'filtered' : ''].join(' ').trim());
    th.title = 'Click to sort · Ctrl+click to add as another sort level';
    th.setAttribute('aria-sort', level < 0 ? 'none' : state.sort[level].dir > 0 ? 'ascending' : 'descending');

    const inner = el('span', 'th-inner');
    const sortBtn = el('button', 'th-sort');    // clicks reach the header's handler; Enter/Space work from the keyboard
    sortBtn.type = 'button';
    sortBtn.append(el('span', 'th-label', c.label));
    sortBtn.append(el('span', 'arrow', level >= 0 && state.sort[level].dir < 0 ? '▼' : '▲'));
    if (multi && level >= 0) sortBtn.append(el('span', 'prio', String(level + 1)));
    inner.append(sortBtn);

    const fb = el('button', 'fbtn' + (filtered ? ' active' : ''));
    fb.type = 'button';
    fb.dataset.key = c.key;
    fb.title = filtered ? `Filter: ${describe(state.colFilters[c.key])}` : `Filter ${c.label}`;
    fb.setAttribute('aria-label', fb.title);
    fb.innerHTML = FUNNEL;
    fb.addEventListener('pointerdown', () => { fb.openAtPress = state.openFilter === c.key; });
    fb.addEventListener('click', e => { e.stopPropagation(); toggleFilterPopover(c.key, th, openAtPress(fb) ?? state.openFilter === c.key); });
    inner.append(fb);

    th.append(inner);
    th.addEventListener('click', e => onHeaderClick(c.key, e.ctrlKey || e.metaKey));
    th.dataset.col = c.key;
    head.append(th);
  }
}

export function statusPill(r) {
  const p = el('span', 'pill ' + (PILL_CLASS[r.Status] || 'error'), STATUS_LABEL[r.Status] || r.Status);
  if (r.CheckedAt) {
    const bits = [`Checked ${time(r.CheckedAt)}`];
    if (r.PingSent > 0) bits.push(`ping ${r.PingReplies}/${r.PingSent} replies` + (r.PingMs !== null && r.PingMs !== undefined ? `, avg ${ms(r.PingMs)}` : ''));
    if (r.Attempts > 1) bits.push(`${r.Attempts} attempts`);
    bits.push(`${r.Seconds} s`);
    p.title = bits.join(' · ');
  }
  return p;
}

// Expanded details open and close with the same timing as the Alarms/Events/Logs panels, but moved rather than
// resized: the details are laid out once at full height, then the rows under them slide down off them
// (transform). Resizing the row instead re-laid out the whole table every
// frame, which with 200 volume rows was choppy. Only a row just clicked open animates; a re-render (new data,
// the next poll) shows open details as they are.
export const rowAnim = { opening: null };

// Opening a row's details waits for their data, so they slide open at full height rather than to a "Loading" line
// that then jumps; after 5 seconds they open anyway and fill in when it lands. Used by toggleDetail and
// toggleVolumeDetail.
export const untilLoaded = load => Promise.race([load, new Promise(r => setTimeout(r, 5000))]);
const motionOn = () => document.documentElement.classList.contains('motion');
const SLIDE_MS = 400;
const EASE_OPEN = 'cubic-bezier(.25, .8, .25, 1)';
const EASE_CLOSE = 'cubic-bezier(.75, 0, .75, .2)';   // the open curve backwards: tall details close as fast as they open

// Plays the slide for the open details row: from hidden to shown (open) or back (close). Only transforms move,
// which the browser runs off the main thread, so the slide stays smooth even while the page is busy drawing
// the details. The rows under the details have a solid background while they slide, so they cover the part of
// the details not yet revealed.
function slide(detailTr, opening, done) {
  const h = detailTr.getBoundingClientRect().height;
  const easing = opening ? EASE_OPEN : EASE_CLOSE;
  const body = detailTr.parentElement;
  body.classList.add('sliding');
  const moves = [];
  const limit = window.innerHeight + h;          // only rows that can be on screen need to move
  const top = detailTr.getBoundingClientRect().bottom;
  const up = `translateY(${-h}px)`;
  for (let r = detailTr.nextElementSibling; r; r = r.nextElementSibling) {
    if (r.getBoundingClientRect().top - top > limit) break;
    moves.push(r.animate({ transform: opening ? [up, 'none'] : ['none', up] }, { duration: SLIDE_MS, easing, fill: opening ? 'none' : 'forwards' }));
  }
  const end = () => { body.classList.remove('sliding'); if (done) done(); };
  if (!moves.length) { end(); return; }
  moves[0].finished.then(end, end);
}

export function wrapDetails(tr, key) {
  const td = tr.firstElementChild;
  const wrap = el('div', 'xwrap');
  wrap.append(...td.childNodes);
  td.append(wrap);
  if (rowAnim.opening === key) {
    rowAnim.opening = null;
    // After the row is in the page (renderRows appends it), so its height is known.
    if (motionOn()) requestAnimationFrame(() => { if (tr.isConnected) slide(tr, true); });
  }
  return tr;
}

// Closes the open details with the slide, then calls done (which re-renders without them).
export function closeDetails(done) {
  const tr = document.querySelector('#rows tr.detail-row');
  if (!tr || !motionOn()) { done(); return; }
  slide(tr, false, done);
}

export function renderRows() {
  const body = $('rows');
  // Inputs inside the table (the log card's filters) are rebuilt on each render; keep focus and caret.
  const ae = document.activeElement;
  const keep = ae && ae.dataset && ae.dataset.keep ? { key: ae.dataset.keep, start: ae.selectionStart, end: ae.selectionEnd } : null;
  body.replaceChildren();
  if (keep) queueMicrotask(() => {
    const again = body.querySelector(`[data-keep="${keep.key}"]`);
    if (!again) return;
    again.focus();
    try { if (keep.start !== null) again.setSelectionRange(keep.start, keep.end); } catch { /* number inputs */ }
  });
  if (state.tview === 'volumes') { renderVolumeRows(); return; }
  const rows = visibleRows();

  if (!rows.length) {
    const tr = el('tr');
    const td = el('td', 'empty', state.rows.length ? 'No arrays match the current filters.' : 'No arrays.');
    td.colSpan = COLUMNS.length; tr.append(td); body.append(tr); return;
  }

  for (const r of rows) {
    const sev = sevOf(r);
    const expanded = state.detail.name === r.Name;
    const tr = el('tr', 'row sev-' + rowSev(r) + (r.DataStale ? ' data-stale' : '') + (expanded ? ' expanded' : '') +
                        (state.detail.pending === r.Name ? ' loading' : ''));
    tr.title = expanded ? 'Click to close details' : 'Click for details';
    tr.addEventListener('click', e => {
      if (e.target.closest('a, button, .alarm') || window.getSelection().toString()) return;
      toggleDetail(r.Name);
    });

    const cells = {};
    const st = el('td');
    const rowBtn = el('button', 'rowtoggle');
    rowBtn.type = 'button';
    rowBtn.setAttribute('aria-expanded', String(expanded));
    rowBtn.setAttribute('aria-label', `${STATUS_LABEL[r.Status] || r.Status}: ${expanded ? 'hide' : 'show'} details for ${r.Name}`);
    rowBtn.addEventListener('click', () => toggleDetail(r.Name));
    rowBtn.append(statusPill(r));
    st.append(rowBtn);
    if (r.PingMs !== null && r.PingMs !== undefined) {
      const n = lost(r);
      st.append(el('div', 'rtt', `${ms(r.PingMs)} avg` + (n ? ` · ${n} lost` : '')));
    }
    cells.status = st;

    // The name and its badges sit on one line that can be cut short to fit the width (the badges stay whole).
    const nameCell = el('td', 'name-cell shrink');
    const nameLine = el('div', 'nameline clip');
    const a = el('a', 'array');
    a.href = r.ConsoleUrl; a.target = '_blank'; a.rel = 'noopener noreferrer';
    a.title = `${r.Name}\nOpen admin console`;
    a.append(el('span', 'aname', r.Name), el('span', 'ext', '↗'));
    const group = el('span', 'namegroup');
    group.append(a, copyButton(r.Name));
    nameLine.append(group);
    nameCell.append(nameLine);
    if (r.AlarmCount > 0) {
      const badge = el('span', 'alarm ' + (r.AlarmSeverity || 'info'), '!');
      if (r.AlarmCount > 1) badge.append(el('span', 'n', String(r.AlarmCount)));
      badge.title = alarmTip(r);
      badge.setAttribute('aria-label', `${r.AlarmCount} active alarm${r.AlarmCount === 1 ? '' : 's'}`);
      nameLine.append(badge);
    }
    if (hwSev(r) !== 'ok') {
      const hb = el('span', 'hwbadge ' + hwSev(r), 'HW');
      const n = r.Hardware.Problems.length;
      if (n > 1) hb.append(el('span', 'n', String(n)));
      hb.title = hwTip(r);
      hb.setAttribute('aria-label', `${n} hardware problem${n === 1 ? '' : 's'}`);
      nameLine.append(hb);
    }
    const sp = spikesFor(r.Name);
    if (sp.length) {
      const b = el('span', 'spikebadge', '⚡ ' + sp.map(x => SPIKE_LABEL[x.metric].toLowerCase()).join(', '));
      b.title = spikeTip(sp);
      b.setAttribute('aria-label', 'Performance spike: ' + b.title);
      nameLine.append(b);
    }
    const notes = [];
    if (r.DataStale && r.LastSuccessAt) notes.push(`Showing data from ${stamp(r.LastSuccessAt)}`);
    if (r.Message) notes.push(r.Message);
    if (r.AlarmError) notes.push(r.AlarmError);
    if (r.HardwareError) notes.push(r.HardwareError);
    if (notes.length) { const m = el('div', 'msg', notes.join(' · ')); m.title = m.textContent; nameCell.append(m); }
    cells.name = nameCell;

    const model = el('td');
    const chip = el('span', 'fam', r.Model || '—');
    chip.title = r.Family ? `PowerShell ArrayType: ${r.Family}` : '';
    model.append(chip);
    cells.model = model;
    const gc = el('td', 'dim shrink');
    gc.append(el('div', 'clip', r.GroupName || '—'));
    if (r.GroupName) gc.title = r.GroupName;
    cells.group = gc;
    const verCell = el('td', 'dim shrink');
    verCell.append(el('div', 'clip', versionShort(r.Version)));
    if (r.Version) verCell.title = `NimbleOS ${r.Version}`;
    cells.version = verCell;
    const ipCell = el('td', 'dim shrink');
    if (r.IpAddress) {
      const ig = el('div', 'arraygroup');
      ig.append(el('span', 'clip', r.IpAddress), copyButton(r.IpAddress));
      ipCell.append(ig);
    }
    else ipCell.append(el('div', 'clip', '—'));
    cells.ip = ipCell;
    cells.capacity = el('td', 'num dim', tib(r.CapacityBytes));
    const usedCell = el('td', 'num dim', tib(r.UsedBytes));
    const ti = trendInfo(r);
    if (ti) {
      const trend = el('div', 'trend');
      trend.title = ti.tip;
      trend.append(sparkline(r.Trend.Points));
      if (ti.text) trend.append(el('span', 'change' + (ti.cls ? ' ' + ti.cls : ''), ti.text));
      usedCell.append(trend);
    }
    cells.used = usedCell;
    cells.free = el('td', 'num dim', tib(r.FreeBytes));

    const fc = el('td', 'num freecell cap-' + sev);
    if (r.FreePercent !== null && r.FreePercent !== undefined) {
      const line = el('div', 'freeline');
      if (sev === 'warning' || sev === 'critical') line.append(el('span', 'chip ' + sev, sev));
      const bar = el('div', 'bar'); const fill = el('span');
      fill.style.width = Math.min(100, Math.max(0, 100 - r.FreePercent)) + '%';
      bar.title = [freeReason(r.FreePercent), `${(100 - r.FreePercent).toFixed(1)}% used`,
                   `Amber at or below ${state.thresholds.warning}% free, red at or below ${state.thresholds.critical}%.`].filter(Boolean).join('\n');
      bar.append(fill);
      line.append(bar, el('span', 'pct', pctText(r)));
      fc.append(line);
      const fi = forecastInfo(r);
      if (fi) {
        const note = el('div', 'forecast' + (fi.cls ? ' ' + fi.cls : ''), fi.text);
        note.title = fi.tip;
        fc.append(note);
      }
    } else {
      fc.append(el('span', 'muted', '—'));
    }
    cells.freePct = fc;
    // Volumes: the count links to the Volumes view filtered to this array.
    const vc = el('td', 'num dim'), cnt = volCountOf(r);
    if (cnt) {
      const b = el('button', 'linkbtn plain', cnt.count.toLocaleString());
      b.type = 'button';
      b.title = `Show ${r.Name}'s ${cnt.count} volumes`;
      b.addEventListener('click', () => showVolumesFor(r.Name));
      vc.append(b);
      // Offline isn't flagged: volumes are taken offline on purpose while they're decommissioned.
      if (cnt.offline) vc.append(el('div', 'cellsub', `${cnt.offline} offline`));
    } else vc.append(el('span', 'muted', '—'));
    cells.vols = vc;
    cells.lat = rowSparkCell(r, 'lat'); cells.iops = rowSparkCell(r, 'iops'); cells.tp = rowSparkCell(r, 'tp'); cells.qd = rowSparkCell(r, 'qd');
    // One cell per column key; tag each with its column and put them in the chosen order.
    for (const [k, td] of Object.entries(cells)) td.dataset.col = k;
    tr.replaceChildren(...orderedColumns().map(c => cells[c.key]));
    if (expanded) {
      const shown = [...tr.children].filter(td => !state.hiddenCols.has(td.dataset.col));
      shown[0]?.classList.add('xfirst'); shown.at(-1)?.classList.add('xlast');
    }
    body.append(tr);
    if (expanded) body.append(wrapDetails(detailRow(r), 'a|' + r.Name));
  }
  equalizeValueWidths();
}

// ----- Volumes view rows -----
// Drawn a page at a time (sorted and filtered across all of them first), so 1,600 volumes with three
// sparklines each don't all go into the page at once.
export const VOL_PAGE = 200;

export function renderVolumeRows() {
  const body = $('rows');
  const rows = visibleRows();
  if (!rows.length) {
    const tr = el('tr');
    const msg = state.vol.error ? `Couldn't load volumes: ${state.vol.error}`
      : !state.vol.loaded ? 'Loading volumes…'
      : state.vol.rows.length ? 'No volumes match the current filters.'
      : state.vol.serverError ? `No volumes: ${state.vol.serverError}`
      : 'No volumes yet: they arrive with the next collection round.';
    const td = el('td', 'empty', msg);
    td.colSpan = COLUMNS.length; tr.append(td); body.append(tr); return;
  }
  for (const v of rows.slice(0, state.volLimit)) {
    const stale = volStale(v), off = v.Online === false;
    const expanded = state.vdetail === volumeKey(v);
    const tr = el('tr', 'row vrow sev-' + (off ? 'critical' : 'ok') + (stale ? ' data-stale' : '') + (expanded ? ' expanded' : '') +
                        (state.vpending === volumeKey(v) ? ' loading' : ''));
    tr.dataset.vkey = volumeKey(v);
    tr.addEventListener('mouseenter', () => prefetchVolumeSeries(v));
    tr.addEventListener('mouseleave', cancelPrefetch);
    tr.title = expanded ? 'Click to close details' : 'Click for details';
    tr.addEventListener('click', e => {
      if (e.target.closest('a, button') || window.getSelection().toString()) return;
      toggleVolumeDetail(v);
    });
    const cells = {};
    const st = el('td');
    const pill = el('span', 'pill ' + (off ? 'down' : stale ? 'stale' : v.Online === true ? 'up' : 'checking'),
      off ? 'Offline' : stale ? 'Last known' : v.Online === true ? 'Online' : 'Unknown');
    pill.title = stale ? `${v.Array} couldn't be read this round; showing what it reported at ${stamp(v.At)}` : `Read ${stamp(v.At)}`;
    // The status is also the keyboard way to open the details, as in the Arrays view.
    const rowBtn = el('button', 'rowtoggle');
    rowBtn.type = 'button';
    rowBtn.setAttribute('aria-expanded', String(expanded));
    rowBtn.setAttribute('aria-label', `${expanded ? 'Hide' : 'Show'} details for volume ${v.Name}`);
    rowBtn.addEventListener('click', () => toggleVolumeDetail(v));
    rowBtn.append(pill);
    st.append(rowBtn); cells.status = st;
    const nc = el('td', 'name-cell shrink');
    nc.title = v.Name;
    const g = el('div', 'namegroup clip');
    g.append(el('span', 'vname', v.Name), copyButton(v.Name));
    nc.append(g); cells.name = nc;
    const ac = el('td', 'shrink');
    const ab = el('button', 'linkbtn plain', v.Array);
    ab.type = 'button'; ab.title = `Show ${v.Array} in the Arrays view`;
    ab.addEventListener('click', () => showArray(v.Array));
    const ag = el('div', 'arraygroup');                 // not .namegroup: that one carries the row's ▸ marker
    ag.append(ab, copyButton(v.Array));
    ac.append(ag); cells.array = ac;
    const textCell = t => { const td = el('td', 'dim shrink'); td.append(el('div', 'clip', t || '—')); if (t) td.title = t; return td; };
    cells.pool = textCell(v.Pool); cells.folder = textCell(v.Folder); cells.policy = textCell(v.Policy);
    cells.enc = el('td', 'dim', volEncryption(v) || '—'); cells.serial = textCell(v.Serial); cells.volcoll = textCell(v.Collection);
    cells.partner = textCell(v.ReplicationPartner);
    const repl = volReplication(v);
    if (repl) cells.partner.title = repl + (v.ReplicationPartner ? `: ${v.ReplicationPartner}` : ' (partner not known)');
    const rd = volReplicated(v);
    cells.replicated = el('td', 'dim', { yes: 'Yes', replica: 'Replica', no: 'No' }[rd] || '—');
    if (rd && rd !== 'no') {
      cells.replicated.append(el('div', 'cellsub', `${rd === 'yes' ? 'to' : 'from'} ${v.ReplicationPartner || 'an unknown partner'}`));
      cells.replicated.title = repl;
    }
    const prot = volProtection(v);
    cells.protection = el('td', 'dim');
    if (prot) cells.protection.append(el('span', 'dot ' + (PROTECTION_DOT[prot] || '')), ' ', prot);
    else cells.protection.append(el('span', 'muted', '—'));
    cells.protection.title = prot === 'unprotected' ? (v.Collection ? 'Its volume collection has no snapshot schedule' : 'In no volume collection') + ': no snapshots or replication'
      : prot === 'not read' ? 'Its volume collection\'s protection couldn\'t be read this round; see the Protection panel'
      : prot ? 'Judged with its volume collection; see the Protection panel'
      : 'Not judged: offline, a downstream replica, or the array didn\'t say (its volume collection, or the collection\'s schedules, weren\'t read)';
    cells.lag = el('td', 'num dim', v.ReplicationLag != null ? durationText(v.ReplicationLag) : '—');
    if (v.ReplicationLag != null) cells.lag.title = 'Time since the newest replicated snapshot (or, where it doesn\'t replicate, the newest snapshot)';
    cells.size = el('td', 'num dim', sizeOrDash(v.SizeBytes));
    // Value, % of size and 24 h change in one right-aligned block, with the sparkline to its left (like the
    // performance columns), so every row has them in the same place.
    const uc = el('td', 'num dim');
    const usedText = el('div', 'usedtext', sizeOrDash(volUsed(v)));
    const pct = volUsedPct(v);
    if (pct) usedText.append(el('div', 'cellsub', pct));
    uc.title = 'Volume usage: data written to the volume, as the array shows it' +
      (v.UsedBytes != null ? `\nTotal usage with snapshots: ${size(v.UsedBytes)}` : '');
    const ut = v.UsedTrend;
    if (ut) {
      const pts = ut.Points, now = pts[pts.length - 1];
      const ys = pts.map(p => p[1]);
      const spanH = Math.round((now[0] - pts[0][0]) / 3600);
      // Change over the last 24 h (or the history there is, if shorter): amber at >= 1% of the volume's size,
      // red at >= 3%, and at least 1 GiB, so growth stands out and small volumes' noise doesn't. After a gap in the
      // history the base can be much older than 24 h: the label then says how long, and nothing is highlighted.
      const base = [...pts].reverse().find(p => p[0] <= now[0] - 86400) || pts[0];
      const delta = now[1] - base[1], hours = Math.round((now[0] - base[0]) / 3600);
      const over = hours >= 24 && hours <= 36 ? '24 h' : hours >= 48 ? Math.round(hours / 24) + ' d' : hours + ' h';
      const pct = v.SizeBytes > 0 ? delta / v.SizeBytes : 0;
      const cls = delta >= GIB && hours <= 36 ? (pct >= 0.03 ? 'soon' : pct >= 0.01 ? 'near' : '') : '';
      const tip = `Used space over the last ${spanH >= 48 ? Math.round(spanH / 24) + ' d' : spanH + ' h'}: ${size(Math.min(...ys))} to ${size(Math.max(...ys))}\n` +
        `Last ${over}: ${signed(delta)}${v.SizeBytes > 0 ? ` (${(pct * 100).toFixed(1)}% of its size)` : ''}\n` +
        'Highlighted when the 24 h change is at least 1 GiB and 1% of the volume\'s size; red at 3%.';
      const spark = sparkline(pts);
      spark.style.cursor = 'help';
      const sparkTip = svgEl('title', {});
      sparkTip.textContent = tip;
      spark.append(sparkTip);
      usedText.append(el('div', 'cellsub change' + (cls ? ' ' + cls : ''), `${signed(delta)} / ${over}`));
      usedText.lastChild.title = tip;
      const line = el('div', 'usedline');
      line.append(spark, usedText);
      uc.append(line);
    } else uc.append(usedText);
    cells.used = uc;
    cells.free = el('td', 'num dim', sizeOrDash(volFree(v)));
    cells.free.title = v.WrittenBytes != null ? 'Size less the data written to the volume' : 'Size less Used, without snapshots';
    // Free %: the arrays' bar and colors, at the same thresholds, without the warning/critical chips.
    const fsev = volFreeSev(v), fp = volFreePct(v);
    const fc = el('td', 'num freecell vfree cap-' + (fsev || 'ok'));
    if (fp != null) {
      const line = el('div', 'freeline');
      const bar = el('div', 'bar'), fill = el('span');
      fill.style.width = Math.min(100, Math.max(0, 100 - fp)) + '%';
      bar.title = [freeReason(fp), `${(100 - fp).toFixed(1)}% used`,
                   `Amber at or below ${state.thresholds.warning}% free, red at or below ${state.thresholds.critical}%.`].filter(Boolean).join('\n');
      bar.append(fill);
      line.append(bar, el('span', 'pct', fp.toFixed(1) + '%'));
      fc.append(line);
    } else fc.append(el('span', 'muted', '—'));
    cells.freePct = fc;
    const sc = el('td', 'num dim', sizeOrDash(v.SnapBytes));
    if (v.Snaps != null) sc.append(el('div', 'cellsub', `${v.Snaps} snapshot${v.Snaps === 1 ? '' : 's'}`));
    cells.snap = sc;
    cells.conns = el('td', 'num dim', v.Connections ?? '—');
    cells.lat = rowSparkCell(v, 'lat'); cells.iops = rowSparkCell(v, 'iops'); cells.tp = rowSparkCell(v, 'tp'); cells.qd = rowSparkCell(v, 'qd');
    for (const [k, td] of Object.entries(cells)) td.dataset.col = k;
    tr.replaceChildren(...orderedColumns().map(c => cells[c.key]));
    if (expanded) {
      const shown = [...tr.children].filter(td => !state.hiddenCols.has(td.dataset.col));
      shown[0]?.classList.add('xfirst'); shown.at(-1)?.classList.add('xlast');
    }
    body.append(tr);
    if (expanded) body.append(wrapDetails(volumeDetailRow(v), 'v|' + volumeKey(v)));
  }
  if (rows.length > state.volLimit) {
    const tr = el('tr', 'more'), td = el('td');
    td.colSpan = COLUMNS.length;
    const b = el('button', 'ghost', `Show ${Math.min(VOL_PAGE, rows.length - state.volLimit)} more`);
    b.type = 'button';
    b.addEventListener('click', () => { state.volLimit += VOL_PAGE; renderRows(); });
    td.append(`Showing ${state.volLimit.toLocaleString()} of ${rows.length.toLocaleString()} volumes, in the current sort order`, b);
    tr.append(td); body.append(tr);
  }
  equalizeValueWidths();
}

export async function loadVolumes(force) {
  const vol = state.vol;
  if (vol.loading || (!force && vol.loaded && vol.loadedVersion === vol.version)) return;
  vol.loading = true;
  try {
    // The first load feeds the Volume performance tiles, so it isn't held back; later refreshes are low priority.
    const res = await fetch('api/volumes', { cache: 'no-store', priority: !vol.loaded ? 'auto' : 'low' });
    if (!res.ok) throw new Error(`server returned ${res.status}: ${(await res.text()).slice(0, 300)}`);
    const text = await res.text();
    let d;
    try { d = JSON.parse(text); }
    catch (e) { throw new Error(`the server's volume list isn't valid JSON (${e.message}); starts: ${text.slice(0, 120)}`); }
    vol.rows = d.volumes.map(x => {
      const iops = x.ri == null ? null : x.ri + (x.wi || 0);
      const tp = x.rt == null ? null : x.rt + (x.wt || 0);
      const lat = iops > 0 ? ((x.rl || 0) * x.ri + (x.wl || 0) * (x.wi || 0)) / iops : null;
      const sr = x.s || [[], [], []];
      // Each point's real time: the window's last slot is the server's current one, so a null at the end (no reading
      // in the latest slots) doesn't shift the rest.
      const un = (x.u || []).length;
      const used = (x.u || []).map((b, i) => b == null ? null : [d.usedSlot - (un - 1) + i, b]).filter(Boolean);
      return { isVolume: true, Name: x.n, Array: x.a, Pool: x.pool, Folder: x.folder, Policy: x.pp, Online: x.on,
               SizeBytes: x.size, UsedBytes: x.used, WrittenBytes: x.wr, SnapBytes: x.snap, Snaps: x.snaps, Connections: x.conns, At: x.at * 1000,
               Encryption: x.enc, Serial: x.sn, Collection: x.vc, ReplicationRole: x.rr, ReplicationPartner: x.rp,
               Description: x.desc, Target: x.tgt, Compression: x.cmp, Dedupe: x.dd, LimitPercent: x.lim,
               ReplicationLag: x.lag, ProtectionLevel: x.pl, UsedTrend: used.length > 1 ? { Points: used.map(([i, b]) => [i * d.usedSlotSeconds, b * d.usedUnit]), SlotSeconds: d.usedSlotSeconds } : null,
               ReadIops: x.ri, WriteIops: x.wi, ReadThroughput: x.rt, WriteThroughput: x.wt, ReadLatency: x.rl, WriteLatency: x.wl,
               spark: addQd({ iops: sr[0], tp: sr[1], lat: sr[2], iopsNow: iops, tpNow: tp, latNow: lat }) };
    });
    vol.byArray = new Map();
    for (const v of vol.rows) {
      const c = vol.byArray.get(v.Array) || { count: 0, offline: 0 };
      c.count++; if (v.Online === false) c.offline++;
      vol.byArray.set(v.Array, c);
    }
    vol.loadedVersion = d.version; vol.loaded = true; vol.error = null;
  } catch (e) {
    vol.error = e.message;
  } finally {
    vol.loading = false;
  }
  renderRows(); renderMeta(); renderVolumePerf(); refreshVolumeSeries();
}

// Switch the table between arrays and volumes. Each view keeps its own sort, filters, search, hidden columns and
// column order; the hidden columns and order are saved per view in this browser.
export function setTableView(v) {
  if (!VIEWS[v] || v === state.tview) return;
  state.viewState[state.tview] = { sort: state.sort, colFilters: state.colFilters, hiddenCols: state.hiddenCols,
                                   colOrder: state.colOrder, searchText: $('filter').value };
  closeFilterPopover();
  toggleColumnMenu(false);
  state.tview = v;
  useViewColumns(v);
  const saved = state.viewState[v];
  if (saved) {
    state.sort = saved.sort; state.colFilters = saved.colFilters; state.hiddenCols = saved.hiddenCols; state.colOrder = saved.colOrder;
  } else {
    state.sort = [{ key: 'name', dir: 1 }]; state.colFilters = {}; state.hiddenCols = new Set();
    loadHiddenColumns(); loadColumnOrder();
  }
  $('filter').value = saved?.searchText || '';
  syncSearch();
  state.volLimit = VOL_PAGE;
  try { localStorage.setItem('hpeDashTableView', v); } catch { /* ignore */ }
  for (const b of document.querySelectorAll('.viewswitch button')) setOn(b, b.dataset.tview === v);
  $('tableTitle').textContent = v === 'volumes' ? 'Volumes' : 'Arrays';
  $('summariesBtn').hidden = v !== 'arrays';    // executive summaries are per array
  applyColumnVisibility();
  render();
  if (v === 'volumes') loadVolumes(false);
}

export function showVolumesFor(name) {
  setTableView('volumes');
  setColumnFilter('array', exactFilterText(name));
  state.volLimit = VOL_PAGE;
  renderRows();
  scrollToTable();
}

export async function showArray(name) {
  setTableView('arrays');
  if (state.detail.name !== name) await toggleDetail(name);
  scrollToArrayRow(name, { block: 'center', orTable: true });
}

// Fit to width, when the table is wider than its box: first the compact layout (tighter padding, wrapping header
// labels), then the text columns (td.shrink) are capped, widest first, down to 90 px each, with their text cut
// by … (full text on hover). Numbers and charts are never cut. If it still doesn't fit, updateFitNote says which
// columns are off-screen.
export const FIT_MIN = { name: 180, array: 150 };    // other text columns: 90 px

// Caps for cut columns: one line for the text, two for an array's message (the full text is in its tooltip).
export function fitRules(caps) {
  return caps.map(([key, w]) => {
    const px = Math.floor(w) - 16;    // 16 = compact cell padding
    return `#rows td[data-col="${key}"] > .clip { max-width: ${px}px; }\n` +
           `#rows td[data-col="${key}"] > .msg { max-width: ${px}px; display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 2; overflow: hidden; }`;
  }).join('\n');
}

export function fitColumns() {
  let style = document.getElementById('fitStyle');
  if (!style) { style = document.createElement('style'); style.id = 'fitStyle'; document.head.append(style); }
  style.textContent = '';
  const sc = $('tableScroll'), table = sc.querySelector('table');
  table.classList.remove('tight');
  if (sc.scrollWidth <= sc.clientWidth) return;
  table.classList.add('tight');
  const over = sc.scrollWidth - sc.clientWidth;
  if (over <= 0) return;
  const firstRow = $('rows').querySelector('tr.row');
  if (!firstRow) return;
  const cols = [...firstRow.querySelectorAll('td.shrink')].filter(td => td.offsetParent !== null)
    .map(td => ({ key: td.dataset.col, w: td.getBoundingClientRect().width }));
  if (!cols.length) return;
  // An array's name keeps its floor for the name itself; its badges (alarms, HW, spikes) come on top.
  let badges = 0;
  for (const line of $('rows').querySelectorAll('td[data-col="name"] > .nameline')) {
    const g = line.querySelector('.namegroup');
    if (g) badges = Math.max(badges, line.getBoundingClientRect().width - g.getBoundingClientRect().width);
  }
  const floor = c => c.key === 'name' && state.tview === 'arrays' ? 130 + badges : FIT_MIN[c.key] ?? 90;
  const width = (c, cap) => Math.min(c.w, Math.max(cap, floor(c)));
  const cut = cap => cols.reduce((n, c) => n + c.w - width(c, cap), 0);
  // If even the floors can't make it fit: the Arrays view still cuts to the floors (its names stay readable and a
  // few more columns come into view); the Volumes view leaves its names whole, since cutting them doesn't bring
  // enough of its columns into view to be worth it. Either way the note offers scrolling or hiding columns.
  if (cut(0) < over) {
    if (state.tview === 'volumes') return;
    style.textContent = fitRules(cols.filter(c => c.w > floor(c)).map(c => [c.key, floor(c)]));
    return;
  }
  // The highest cap that frees enough width.
  let lo = 0, hi = Math.max(...cols.map(c => c.w));
  for (let i = 0; i < 24 && hi - lo > 1; i++) { const mid = (lo + hi) / 2; if (cut(mid) >= over) lo = mid; else hi = mid; }
  style.textContent = fitRules(cols.filter(c => c.w > width(c, lo)).map(c => [c.key, width(c, lo)]));
}

// Which chosen columns are cut off at the current width, and whether there's more to scroll to either side.
export function updateFitNote() {
  const sc = $('tableScroll'), wrap = $('scrollwrap'), note = $('fitNote');
  // Expanded details stay inside the visible part of a table wider than the screen (see .detail-row CSS).
  sc.style.setProperty('--scroll-w', sc.clientWidth + 'px');
  const box = sc.getBoundingClientRect();
  const off = [...document.querySelectorAll('#head th')].filter(th => {
    if (th.offsetParent === null) return false;                 // hidden column
    const r = th.getBoundingClientRect();
    return r.right > box.right + 1 || r.left < box.left - 1;
  });
  const max = sc.scrollWidth - sc.clientWidth;
  wrap.classList.toggle('more-left', sc.scrollLeft > 1);
  wrap.classList.toggle('more-right', sc.scrollLeft < max - 1);
  if (!off.length) { note.hidden = true; return; }
  const names = off.map(th => COL[th.dataset.col]?.label).filter(Boolean);
  const atEnd = sc.scrollLeft >= max - 1;
  note.textContent = atEnd ? `← ${names.length} column${names.length === 1 ? '' : 's'} off-screen`
                           : `${names.length} column${names.length === 1 ? '' : 's'} off-screen →`;
  note.title = `Not enough width for: ${names.join(', ')}.\nClick to scroll to them, or hide some columns in the Columns menu.`;
  note.hidden = false;
}

export function equalizeValueWidths() {
  const body = $('rows');
  for (const sel of ['td[data-col="lat"] .rsval', 'td[data-col="iops"] .rsval', 'td[data-col="tp"] .rsval', 'td[data-col="used"] .change', 'td[data-col="used"] .usedtext']) {
    const els = [...body.querySelectorAll(sel)];
    for (const e of els) e.style.width = '';
    const w = Math.max(0, ...els.map(e => e.getBoundingClientRect().width));
    if (w) for (const e of els) e.style.width = Math.ceil(w) + 'px';
  }
  fitColumns();
  updateFitNote();
}

// Copy button next to the array name. navigator.clipboard only exists on secure pages (https, or
// http://localhost), so when the dashboard is opened by server name over http it falls back to the older
// copy command through a hidden text box.
export const COPY_ICON = '<svg viewBox="0 0 16 16" width="13" height="13" aria-hidden="true"><rect x="5" y="5" width="9" height="9" rx="1.5" fill="none" stroke="currentColor" stroke-width="1.5"/><path d="M3.5 11H3a1.5 1.5 0 0 1-1.5-1.5v-6A1.5 1.5 0 0 1 3 2h6a1.5 1.5 0 0 1 1.5 1.5V4" fill="none" stroke="currentColor" stroke-width="1.5"/></svg>';

export const CHECK_ICON = '<svg viewBox="0 0 16 16" width="13" height="13" aria-hidden="true"><path d="M3 8.5l3.2 3L13 4.5" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/></svg>';

export async function copyText(text) {
  if (navigator.clipboard && window.isSecureContext) {
    try { await navigator.clipboard.writeText(text); return true; } catch { /* fall through */ }
  }
  const ta = document.createElement('textarea');
  ta.value = text; ta.setAttribute('readonly', ''); ta.style.position = 'fixed'; ta.style.opacity = '0';
  document.body.append(ta); ta.select();
  let ok = false;
  try { ok = document.execCommand('copy'); } catch { ok = false; }
  ta.remove();
  return ok;
}

export function copyButton(text) {
  const b = el('button', 'copy');
  b.type = 'button';
  b.title = `Copy ${text}`;
  b.setAttribute('aria-label', `Copy ${text}`);
  b.innerHTML = COPY_ICON;
  b.addEventListener('click', async ev => {
    ev.stopPropagation();
    const ok = await copyText(text);
    b.innerHTML = ok ? CHECK_ICON : COPY_ICON;
    b.classList.toggle('done', ok);
    b.title = ok ? 'Copied' : 'Copy failed: select the name and press Ctrl+C';
    clearTimeout(b._t);
    b._t = setTimeout(() => { b.innerHTML = COPY_ICON; b.classList.remove('done'); b.title = `Copy ${text}`; }, 1500);
  });
  return b;
}

// Per-row performance sparklines (last 24 hours, 20-minute averages) with the latest value. The scale
// starts at 0 and reaches at least 2x the array's normal for this hour (and at least 1 ms, 200 IOPS or 10 MiB/s), so an
// ordinary wobble stays small and only a real jump fills the height. Red while the array has an active spike
// in that metric.
export const ROW_SPARK = {
  lat:  { series: 'lat',  now: 'latNow',  normal: 'latNormal',  floor: 1000, fmt: v => latText(v),  metric: 'latency', label: 'Latency' },
  iops: { series: 'iops', now: 'iopsNow', normal: 'iopsNormal', floor: 200,  fmt: v => iopsText(v), metric: 'iops',    label: 'IOPS' },
  tp:   { series: 'tp',   now: 'tpNow',   normal: 'tpNormal',   floor: 10 * 1048576, fmt: v => rate(v), metric: 'throughput', label: 'Throughput' },
  qd:   { series: 'qd',   now: 'qdNow',   normal: 'qdNormal',   floor: 2, fmt: v => qdText(v), metric: 'qd', label: 'Queue depth (outstanding I/Os, derived: IOPS × latency)' }
};

export function rowSparkCell(r, key) {
  const c = ROW_SPARK[key], sp = sparkOf(r);
  const td = el('td', 'num rspark');
  if (!sp) { td.append(el('span', 'muted', '—')); return td; }
  const vals = sp[c.series] || [];
  const known = vals.filter(v => v != null);
  const spike = r.isVolume ? null : spikesFor(r.Name).find(x => x.metric === c.metric);
  const spiking = !!spike;
  const top = Math.max(c.floor, ...known, (sp[c.normal] ?? 0) * 2) * 1.05;
  const w = 72, h = 22;
  const svg = svgEl('svg', { class: 'spark rs' + (spiking ? ' hot' : ''), width: w, height: h, viewBox: `0 0 ${w} ${h}`, 'aria-hidden': 'true' });
  if (known.length >= 2) {
    const x = i => (i / Math.max(1, vals.length - 1)) * w;
    const y = v => h - 1.5 - (v / top) * (h - 3);
    let line = '', run = [], areas = '';
    const flush = () => { if (run.length > 1) areas += `M${run[0][0]},${h}L` + run.map(([a, b]) => `${a},${b}`).join('L') + `L${run[run.length - 1][0]},${h}Z`; run = []; };
    let on = false;
    vals.forEach((v, i) => {
      if (v == null) { on = false; flush(); return; }
      const px = x(i).toFixed(1), py = y(v).toFixed(1);
      line += (on ? 'L' : 'M') + px + ',' + py; on = true; run.push([px, py]);
    });
    flush();
    svg.append(svgEl('path', { class: 'area', d: areas }), svgEl('path', { class: 'line', d: line }));
    const li = vals.length - 1 - [...vals].reverse().findIndex(v => v != null);
    svg.append(svgEl('circle', { class: 'dot', cx: x(li).toFixed(1), cy: y(vals[li]).toFixed(1), r: 1.8 }));
  }
  const now = sp[c.now];
  const wrap = el('div', 'rsline');
  wrap.append(svg, el('span', 'rsval' + (spiking ? ' hot' : ''), now == null ? (c.metric === 'latency' && sp.iopsNow === 0 ? 'no I/O' : '—') : c.fmt(now)));
  td.append(wrap);
  const lo = known.length ? Math.min(...known) : null, hi = known.length ? Math.max(...known) : null;
  td.title = (spike && spike.normal > 0 ? `Red: spike at ${((spike.value ?? spike.peak) / spike.normal).toFixed(1)}× normal.\n` : spike ? 'Red: spike in progress.\n' : '') +
    `${c.label}, last 24 hours (20-minute averages)` +
    (known.length ? `\nlow ${c.fmt(lo)} · high ${c.fmt(hi)}` : '\nno values yet') +
    (now != null ? `\nlatest ${c.fmt(now)}` : '') +
    (sp[c.normal] != null ? `\nnormal for this hour ~${c.fmt(sp[c.normal])}` : '') +
    (r.isVolume ? '' : '\nRed while the array has a spike in this metric.') +
    `\nScale: 0 to at least 2× normal, so small wobbles stay small.`;
  return td;
}
