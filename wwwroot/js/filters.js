// Global filter, table search and column filters, tile filters, and the rows they leave visible.
import { $, FAILED, REACHABLE, el, hwSev } from './format.js';
import { state } from './state.js';
import { COL, COLUMNS, SPARK_COLS, orderedColumns } from './columns.js';
import { VOL_PAGE, renderRows, setTableView } from './table.js';
import { renderFleet, renderFleetPerf, renderMeta, renderTiles } from './tiles.js';
import { renderAlarmsList } from './alarms.js';
import { renderEventsList } from './events.js';
import { renderLogsList } from './logs.js';
import { renderPerfMap } from './perf.js';
import { render } from './main.js';

// ----- Global array filter -----
// Narrows the table, Alarms, Events, Logs and Performance to arrays whose name, group, model or PowerShell ArrayType
// matches (regex, ! = not). The tiles and fleet totals stay fleet-wide, so a filter left on never hides a
// problem from the summary. Saved in this browser like the column choice, and shown in a bar under the
// tiles whenever it's on, with a one-click clear.
export function inScope(name) {
  if (!state.global) return true;
  const r = state.rows.find(x => x.Name === name);
  return passes(state.global, r ? [r.Name, r.GroupName, r.Model, r.Family] : [name]);
}

// Every filter box gets a Clear filter button beside it, shown while the box has text. (The table's search box
// is covered by the table's own Clear filters button.) Boxes rebuilt on render, like an array's log filter, are
// registered again and the old ones drop out.
export const clearButtons = new Set();

export function withClearButton(input) {
  const b = el('button', 'ghost clearbox', 'Clear filter');
  b.type = 'button';
  b.title = 'Clear this filter';
  b.addEventListener('click', () => {
    input.value = '';
    input.dispatchEvent(new Event('input', { bubbles: true }));
    syncClearButtons();
  });
  // Left of the box, as the table's Clear filters sits.
  (input.closest('search') || input).before(b);
  input.addEventListener('input', syncClearButtons);
  input.addEventListener('keydown', () => queueMicrotask(syncClearButtons));    // after the box's own Escape handling
  clearButtons.add([input, b]);
  b.hidden = !input.value;
}

export function syncClearButtons() {
  for (const pair of clearButtons) {
    const [input, b] = pair;
    if (!input.isConnected) { clearButtons.delete(pair); continue; }
    b.hidden = !input.value;
  }
}

export function setGlobalFilter(text, fromInput) {
  state.global = compileFilter(text);
  const input = $('globalFilter');
  if (!fromInput) input.value = text;
  input.classList.toggle('active', !!state.global);
  input.classList.toggle('invalid', !!state.global?.error);
  try { localStorage.setItem('hpeDashGlobalFilter', text || ''); } catch { /* ignore */ }
  renderScopebar();
  renderRows(); renderMeta();
  if (state.alarms.open) renderAlarmsList();
  renderEventsList();
  if (state.alogs.open) renderLogsList();
  if (state.perf.open && state.perf.data) renderPerfMap();
}

export function renderScopebar() {
  const bar = $('scopebar');
  bar.replaceChildren();
  if (!state.global) { bar.hidden = true; return; }
  const n = state.rows.filter(r => inScope(r.Name)).length;
  const x = el('button', 'ghost x', 'Clear');
  x.type = 'button';
  x.addEventListener('click', () => setGlobalFilter(''));
  bar.append('Showing ', el('b', '', `${n} of ${state.rows.length}`), ' arrays everywhere · filter ', el('b', '', describe(state.global)),
    state.global.error ? ` (invalid regex, matching literally)` : '', ' · tiles and fleet totals still cover all arrays', x);
  bar.hidden = false;
}

// Case-insensitive regex. A leading ! negates the filter (rows that do NOT match); \! matches a literal !.
// An incomplete/invalid pattern (e.g. "nimble0[" mid-typing) is matched literally, so the table doesn't
// flicker to empty, and the error is reported back to the caller. A bare "!" is treated as no filter yet.
export function compileFilter(text) {
  if (!text) return null;
  const negate  = text.startsWith('!');
  const pattern = negate ? text.slice(1) : text;
  if (!pattern) return null;
  try {
    return { text, negate, re: new RegExp(pattern, 'i'), error: null };
  } catch (err) {
    return { text, negate, re: new RegExp(pattern.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'i'), error: err.message };
  }
}

export const matches = (re, values) => values.some(v => re.test(v === null || v === undefined ? '' : String(v)));

// A negated filter passes a row only when none of the values match.
export const passes = (f, values) => f.negate ? !matches(f.re, values) : matches(f.re, values);

export const describe = f => (f.negate ? 'NOT ' : '') + `/${f.negate ? f.text.slice(1) : f.text}/i`;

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

export const FUNNEL = '<svg viewBox="0 0 16 16" width="12" height="12" aria-hidden="true">' +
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

// ----- Column filter popover -----

export function toggleFilterPopover(key, th, wasOpen = state.openFilter === key) {
  if (wasOpen) { closeFilterPopover(); return; }
  state.openFilter = key;
  const pop = $('fpop'), input = $('fpopInput');
  $('fpopTitle').textContent = 'Filter ' + COL[key].label;
  input.value = state.colFilters[key]?.text || '';
  showFilterError(state.colFilters[key]?.error);
  if (!pop.matches(':popover-open')) pop.showPopover();

  const rect = th.getBoundingClientRect();
  const width = pop.offsetWidth;
  const left = Math.max(8, Math.min(rect.left, window.innerWidth - width - 8));
  pop.style.left = (left + window.scrollX) + 'px';
  pop.style.top = (rect.bottom + window.scrollY + 4) + 'px';
  input.focus();
  input.select();
}

export function closeFilterPopover() {
  state.openFilter = null;
  const pop = $('fpop');
  if (pop.matches(':popover-open')) pop.hidePopover();
}

// The popovers close themselves on Esc or a click elsewhere (light dismiss). That happens on pointerdown/up, before
// the button's click handler runs, so a button remembers at pointerdown whether its popover was open; otherwise a
// click meant to close it would reopen it.
export function openAtPress(btn) {
  const was = btn.openAtPress;
  btn.openAtPress = undefined;
  return was;
}

// Keep state in step however a popover closes, and put focus back on its button after Enter or Esc.
export function wirePopovers() {
  const fpop = $('fpop'), cpop = $('cpop'), cbtn = $('columnsBtn');
  for (const pop of [fpop, cpop]) {
    pop.addEventListener('keydown', e => { if (e.key === 'Escape' || (e.key === 'Enter' && pop === fpop)) pop.returnFocus = true; });
  }
  fpop.addEventListener('toggle', () => {
    if (fpop.matches(':popover-open')) return;
    const key = state.openFilter;
    state.openFilter = null;
    if (fpop.returnFocus && key) document.querySelector(`button.fbtn[data-key="${key}"]`)?.focus();
    fpop.returnFocus = false;
  });
  cpop.addEventListener('toggle', () => {
    const open = cpop.matches(':popover-open');
    cbtn.setAttribute('aria-expanded', String(open));
    if (!open && cpop.returnFocus) cbtn.focus();
    cpop.returnFocus = false;
  });
  cbtn.addEventListener('pointerdown', () => { cbtn.openAtPress = cpop.matches(':popover-open'); });
}

export function showFilterError(msg) {
  const err = $('fpopErr');
  $('fpopInput').classList.toggle('invalid', !!msg);
  err.hidden = !msg;
  err.textContent = msg ? 'Invalid regex, matching literally: ' + msg : '';
}

export function setColumnFilter(key, text) {
  const f = compileFilter(text);
  if (f) state.colFilters[key] = f; else delete state.colFilters[key];
  if (state.openFilter === key) showFilterError(f?.error);
  state.volLimit = VOL_PAGE;
  renderHead(); renderRows(); renderMeta();
  if (key === 'name' && state.tview === 'arrays') { renderFleet(); renderFleetPerf(); }
}

// ----- Body -----

// Summary tiles that filter the table when clicked. Each uses the same test as its count.
export const TILE_FILTERS = {
  online:   { label: 'Online',   test: r => REACHABLE.has(r.Status) },
  down:     { label: 'Down',     test: r => FAILED.has(r.Status) },
  warning:  { label: 'Warning',  test: r => r.Severity === 'warning' },
  critical: { label: 'Critical', test: r => r.Severity === 'critical' },
  alarms:   { label: 'Alarms',   test: r => r.AlarmCount > 0 },
  spikes:   { label: 'Spikes',   test: r => state.spikes.some(x => x.array === r.Name) },
  hardware: { label: 'Hardware', test: r => hwSev(r) !== 'ok' }
};

export function setTileFilter(key) {
  setTableView('arrays');
  state.tileFilter = state.tileFilter === key ? null : key;   // clicking the active tile again clears it
  // A single array picked from a fleet tile would hide everything else, so a status tile replaces it.
  if (state.tileFilter && /^\^.*\$$/.test(state.colFilters.name?.text || '') && state.colFilters.name.picked) {
    delete state.colFilters.name;
    renderHead(); renderFleet(); renderFleetPerf();
  }
  renderTiles(); renderFleetPerf(); renderRows(); renderMeta();
}

export function visibleRows() {
  const active = Object.entries(state.colFilters);
  const vols = state.tview === 'volumes';
  const tile = !vols && state.tileFilter ? TILE_FILTERS[state.tileFilter] : null;   // the status tiles filter arrays
  state.rowByName = new Map(state.rows.map(r => [r.Name, r]));
  return (vols ? state.vol.rows : state.rows)
    .filter(r => !tile || tile.test(r))
    .filter(r => inScope(vols ? r.Array : r.Name))
    .filter(r => active.every(([key, f]) => passes(f, COL[key].text(r))))
    .filter(r => !state.search || passes(state.search, COLUMNS.flatMap(c => c.text(r))))
    .sort(compareRows);
}
