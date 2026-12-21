// Entry point: render, polling, event wiring and start-up.
import { $, addQd } from './format.js';
import { state } from './state.js';
import { applyColumnVisibility, defaultOrder, exportCsv, loadColumnOrder, loadHiddenColumns, lsKey, renderColumnMenu, setColumnOrder, toggleColumnMenu } from './columns.js';
import { closeFilterPopover, compileFilter, openAtPress, renderScopebar, setColumnFilter, setGlobalFilter, wirePopovers, withClearButton } from './filters.js';
import { fitColumns, loadVolumes, renderHead, renderRows, setTableView, updateFitNote } from './table.js';
import { renderFleet, renderFleetPerf, renderMeta, renderTiles, renderVolumePerf, updateIcon } from './tiles.js';
import { renderAlarmsHead, renderAlarmsList } from './alarms.js';
import { initSilenceDialog, loadProtection, renderProtectionHead, renderProtectionList } from './protection.js';
import { loadEvents, renderEventsHead, renderEventsList } from './events.js';
import { loadLogs, renderLogsHead, renderLogsList } from './logs.js';
import { loadPerfMap, renderPerfHead, renderPerfMap, savePerfPrefs } from './perf.js';
import { loadDetail, loadPerfSeries } from './detail.js';
import { scrollBehavior, showError } from './ui.js';
import { syncSearch, wireSearchBox } from './search.js';
import { initSummaries } from './summaries.js';

export function render() { renderScopebar(); renderHead(); renderTiles(); renderFleet(); renderFleetPerf(); renderVolumePerf(); renderRows(); renderMeta(); updateIcon(); renderAlarmsHead(); renderProtectionHead(); renderEventsHead(); renderLogsHead(); renderPerfHead(); }

// ----- Data -----
// The server always answers instantly from its latest snapshot, so the page renders immediately and then
// polls: every 3 s while a background collection is running, every 30 s otherwise. Renders only when the
// payload actually changed, so hover state and open filters aren't disturbed by idle polls.

export let pollTimer = null;

export let inFlight = false;

export async function load(force) {
  if (inFlight) return;
  inFlight = true;
  clearTimeout(pollTimer);
  if (force) state.lastPayload = null;   // always apply the answer to a Refresh, even if nothing changed
  try {
    // Routine polls are low priority so they don't compete with a request the user just made; the first load isn't.
    const res = await fetch('api/status' + (force ? '?refresh=1' : ''), { cache: 'no-store', priority: state.lastPayload === null ? 'auto' : 'low' });
    const text = await res.text();
    if (!res.ok) throw new Error(`Server returned ${res.status}: ${text}`);
    if (text !== state.lastPayload) {
      const d = JSON.parse(text);
      state.lastPayload = text;
      state.rows = d.arrays; state.thresholds = d.thresholds; state.refreshMinutes = d.refreshMinutes;
      state.generatedAt = d.generatedAt; state.collecting = d.collecting;
      if (d.forecast) { state.forecastMinHours = d.forecast.minimumHours; state.forecastDays = d.forecast.days; }
      state.fleet = d.fleet || null;
      state.events.summary = d.events || null;
      state.protection.summary = d.protection || null;
      if (d.detailMinutes) state.detailMinutes = d.detailMinutes;
      state.logsVersion = `${d.logsVersion}|${d.logsCollecting}`;
      state.alogs.summary = d.logSummary || null;
      if (d.perfVersion !== undefined) state.perf.version = d.perfVersion;
      if (d.volumeVersion !== undefined) state.vol.version = d.volumeVersion;
      state.vol.serverError = d.volumeError || null;
      state.spikes = d.spikes || [];
      state.notify = d.notify || null;
      state.sparks = d.sparks || null;
      if (state.sparks) for (const sp of Object.values(state.sparks)) addQd(sp);
      if (d.spikeFactor) state.spikeFactor = d.spikeFactor;
      showError(d.error || '');
      render();
      loadEvents(false);
      loadProtection(false);
      loadLogs(false);
      loadPerfMap(false);
      loadVolumes(false);    // in the background, so the Volumes view and the arrays' volume counts are ready
      if (state.detail.name) { loadDetail(state.detail.name, false); loadPerfSeries(state.detail.name, false); }
    }
  } catch (e) {
    showError('Dashboard server unreachable: ' + e.message);
  } finally {
    inFlight = false;
    pollTimer = setTimeout(() => load(false), state.collecting ? 3000 : 30000);
  }
}

export function wireEvents() {
  $('refresh').addEventListener('click', () => { state.collecting = true; renderMeta(); load(true); });
  initSummaries();

  const theme = $('theme');
  theme.value = document.documentElement.dataset.theme || '';
  if (theme.value !== (document.documentElement.dataset.theme || '')) { delete document.documentElement.dataset.theme; theme.value = ''; }
  theme.addEventListener('change', () => {
    if (theme.value) document.documentElement.dataset.theme = theme.value; else delete document.documentElement.dataset.theme;
    try { if (theme.value) localStorage.setItem('hpeDashTheme', theme.value); else localStorage.removeItem('hpeDashTheme'); } catch { /* ignore */ }
    if (state.perf.open && state.perf.data) renderPerfMap();    // the Lines view's colors are computed from the theme
  });

  try { state.alarms.open = localStorage.getItem('hpeDashAlarmsOpen') === '1'; } catch { /* storage unavailable */ }
  $('alarmsToggle').addEventListener('click', () => {
    state.alarms.open = !state.alarms.open;
    try { localStorage.setItem('hpeDashAlarmsOpen', state.alarms.open ? '1' : '0'); } catch { /* ignore */ }
    renderAlarmsHead();
  });
  try { state.alarms.hideAcked = localStorage.getItem('hpeDashAlarmsHideAcked') === '1'; } catch { /* storage unavailable */ }
  $('alarmsHideAcked').addEventListener('click', () => {
    state.alarms.hideAcked = !state.alarms.hideAcked;
    try { localStorage.setItem('hpeDashAlarmsHideAcked', state.alarms.hideAcked ? '1' : '0'); } catch { /* ignore */ }
    renderAlarmsList();
  });
  const af = $('alarmsFilter');
  af.addEventListener('input', () => { state.alarms.text = af.value; renderAlarmsList(); });
  af.addEventListener('keydown', e => { if (e.key === 'Escape') { af.value = ''; state.alarms.text = ''; renderAlarmsList(); } });

  try { state.protection.open = localStorage.getItem('hpeDashProtectionOpen') === '1'; } catch { /* storage unavailable */ }
  $('protToggle').addEventListener('click', () => {
    state.protection.open = !state.protection.open;
    try { localStorage.setItem('hpeDashProtectionOpen', state.protection.open ? '1' : '0'); } catch { /* ignore */ }
    renderProtectionHead();
  });
  const prf = $('protFilter');
  prf.addEventListener('input', () => { state.protection.text = prf.value; renderProtectionList(); });
  prf.addEventListener('keydown', e => { if (e.key === 'Escape') { prf.value = ''; state.protection.text = ''; renderProtectionList(); } });
  initSilenceDialog();

  try { state.events.open = localStorage.getItem('hpeDashEventsOpen') === '1'; } catch { /* storage unavailable */ }
  $('eventsToggle').addEventListener('click', () => {
    state.events.open = !state.events.open;
    try { localStorage.setItem('hpeDashEventsOpen', state.events.open ? '1' : '0'); } catch { /* ignore */ }
    renderEventsHead();
    loadEvents(false);    // already loaded in the background; only fetches if the server has newer events
  });
  for (const b of document.querySelectorAll('#events .events-tools button[data-days]')) {
    b.addEventListener('click', () => { state.events.days = Number(b.dataset.days); renderEventsHead(); loadEvents(true); });
  }

  try {
    state.alogs.open = localStorage.getItem('hpeDashLogsOpen') === '1';
    const d = Number(localStorage.getItem('hpeDashLogsDays')); if ([1, 7, 30].includes(d)) state.alogs.days = d;
    const v = localStorage.getItem('hpeDashLogsView'); if (v === 'issues' || v === 'entries') state.alogs.view = v;
  } catch { /* storage unavailable */ }
  const saveLogPrefs = () => {
    try {
      localStorage.setItem('hpeDashLogsOpen', state.alogs.open ? '1' : '0');
      localStorage.setItem('hpeDashLogsDays', String(state.alogs.days));
      localStorage.setItem('hpeDashLogsView', state.alogs.view);
    } catch { /* ignore */ }
  };
  $('alogsToggle').addEventListener('click', () => {
    state.alogs.open = !state.alogs.open;
    saveLogPrefs(); renderLogsHead(); loadLogs(false);
  });
  for (const b of document.querySelectorAll('.alogs-tools button[data-days]')) {
    b.addEventListener('click', () => { state.alogs.days = Number(b.dataset.days); saveLogPrefs(); renderLogsHead(); loadLogs(true); });
  }
  for (const b of document.querySelectorAll('.alogs-tools button[data-view]')) {
    b.addEventListener('click', () => { state.alogs.view = b.dataset.view; saveLogPrefs(); renderLogsHead(); renderLogsList(); });
  }
  const logFilter = $('alogsFilter');
  logFilter.addEventListener('input', () => { state.alogs.text = logFilter.value; renderLogsList(); });
  logFilter.addEventListener('keydown', e => { if (e.key === 'Escape') { logFilter.value = ''; state.alogs.text = ''; renderLogsList(); } });

  try {
    const saved = JSON.parse(localStorage.getItem('hpeDashPerf') || '{}');
    for (const k of ['open', 'view', 'metric', 'hours', 'mode', 'sort', 'highlight', 'log', 'split']) if (saved[k] !== undefined) state.perf[k] = saved[k];
  } catch { /* storage unavailable */ }
  $('pmapToggle').addEventListener('click', () => {
    state.perf.open = !state.perf.open;
    savePerfPrefs(); renderPerfHead(); loadPerfMap(false);
  });
  for (const b of document.querySelectorAll('.pmap-tools button')) {
    b.addEventListener('click', () => {
      const d = b.dataset, p = state.perf;
      if (d.view) p.view = d.view;
      if (d.toggle) p[d.toggle] = !p[d.toggle];
      if (d.metric) p.metric = d.metric;
      if (d.hours) p.hours = Number(d.hours);
      if (d.mode) p.mode = d.mode;
      if (d.sort) p.sort = d.sort;
      savePerfPrefs(); renderPerfHead();
      if (d.metric || d.hours) loadPerfMap(true); else renderPerfMap();
    });
  }

  const ef = $('eventsFilter');
  ef.addEventListener('input', () => { state.events.text = ef.value; renderEventsList(); });
  ef.addEventListener('keydown', e => { if (e.key === 'Escape') { ef.value = ''; state.events.text = ''; renderEventsList(); } });
  const pf = $('pmapFilter');
  const applyPerfFilter = () => {
    const tf = compileFilter(state.perf.text);
    pf.classList.toggle('invalid', !!(tf && tf.error));
    pf.title = tf && tf.error ? 'Invalid regex, matching literally: ' + tf.error : 'Matches array name, group, model and PowerShell ArrayType. Prefix with ! to exclude.';
    if (state.perf.data) renderPerfMap();
  };
  pf.addEventListener('input', () => { state.perf.text = pf.value; applyPerfFilter(); });
  pf.addEventListener('keydown', e => { if (e.key === 'Escape') { pf.value = ''; state.perf.text = ''; applyPerfFilter(); } });

  for (const id of ['globalFilter', 'alarmsFilter', 'protFilter', 'eventsFilter', 'alogsFilter', 'pmapFilter']) withClearButton($(id));
  const gf = $('globalFilter');
  gf.addEventListener('input', () => setGlobalFilter(gf.value, true));
  gf.addEventListener('keydown', e => { if (e.key === 'Escape') setGlobalFilter(''); });
  try { const saved = localStorage.getItem('hpeDashGlobalFilter'); if (saved) setGlobalFilter(saved); } catch { /* ignore */ }

  const search = $('filter');
  wireSearchBox();

  const input = $('fpopInput');
  input.addEventListener('input', () => setColumnFilter(state.openFilter, input.value));
  input.addEventListener('keydown', e => { if (e.key === 'Enter') closeFilterPopover(); });   // Esc: closed by the browser
  $('fpopClear').addEventListener('click', () => {
    input.value = '';
    setColumnFilter(state.openFilter, '');
    closeFilterPopover();
  });

  $('clearFilters').addEventListener('click', () => {
    state.colFilters = {};
    state.tileFilter = null;
    search.value = ''; syncSearch();
    closeFilterPopover();
    render();
  });

  for (const b of document.querySelectorAll('.viewswitch button')) b.addEventListener('click', () => setTableView(b.dataset.tview));

  const tsc = $('tableScroll');
  tsc.addEventListener('scroll', updateFitNote, { passive: true });
  let lastWidth = 0;
  new ResizeObserver(() => {
    if (tsc.clientWidth !== lastWidth) { lastWidth = tsc.clientWidth; fitColumns(); }
    updateFitNote();
  }).observe(tsc);
  $('fitNote').addEventListener('click', () => {
    const atEnd = tsc.scrollLeft >= tsc.scrollWidth - tsc.clientWidth - 1;
    tsc.scrollTo({ left: atEnd ? 0 : tsc.scrollWidth, behavior: scrollBehavior() });
  });

  $('columnsBtn').addEventListener('click', e => {
    e.stopPropagation();
    const was = openAtPress($('columnsBtn'));
    toggleColumnMenu(was === undefined ? undefined : !was);
  });
  // Export CSV opens a menu: the shown columns, or all fields (every column and the details).
  const xbtn = $('exportCsv'), xpop = $('xpop');
  xbtn.addEventListener('pointerdown', () => { xbtn.openAtPress = xpop.matches(':popover-open'); });
  xbtn.addEventListener('click', e => {
    e.stopPropagation();
    const was = openAtPress(xbtn) ?? xpop.matches(':popover-open');
    if (was) { xpop.hidePopover(); return; }
    $('xpopAllNote').textContent = state.tview === 'volumes'
      ? 'Every column, hidden ones too, plus description, target IQN, settings and read/write figures'
      : 'Every column, hidden ones too, plus the active alarms';
    xpop.showPopover();
    const r = xbtn.getBoundingClientRect();
    xpop.style.left = Math.max(8, Math.min(r.right - xpop.offsetWidth, window.innerWidth - xpop.offsetWidth - 8)) + window.scrollX + 'px';
    xpop.style.top = (r.bottom + window.scrollY + 6) + 'px';
    xpop.querySelector('button').focus();
  });
  xpop.addEventListener('toggle', () => {
    const open = xpop.matches(':popover-open');
    xbtn.setAttribute('aria-expanded', String(open));
    if (!open && xpop.contains(document.activeElement)) xbtn.focus();
  });
  xpop.addEventListener('keydown', e => {
    if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp') return;
    const items = [...xpop.querySelectorAll('button')], i = items.indexOf(/** @type {HTMLButtonElement} */ (document.activeElement));
    items[(i + (e.key === 'ArrowDown' ? 1 : -1) + items.length) % items.length].focus();
    e.preventDefault();
  });
  for (const b of xpop.querySelectorAll('button')) {
    b.addEventListener('click', () => { xbtn.focus(); xpop.hidePopover(); exportCsv(/** @type {HTMLElement} */ (b).dataset.csv === 'all'); });
  }
  $('cpopOrder').addEventListener('click', () => { setColumnOrder(defaultOrder()); renderColumnMenu(); });
  $('cpopAll').addEventListener('click', () => {
    for (const k of [...state.hiddenCols]) state.hiddenCols.delete(k);
    try { localStorage.setItem(lsKey('HiddenColumns'), '[]'); } catch { /* ignore */ }
    applyColumnVisibility(); render(); renderColumnMenu();
  });
  loadHiddenColumns();
  loadColumnOrder();
  applyColumnVisibility();
  try { if (localStorage.getItem('hpeDashTableView') === 'volumes') setTableView('volumes'); } catch { /* ignore */ }

  wirePopovers();
  window.addEventListener('resize', closeFilterPopover);
}

export function init() {
  wireEvents();
  render();
  load(false);
  loadVolumes(true);     // alongside the status, not after it: the Volume performance tiles need the list
  // Turn on the open/close animations only once the first layout is on screen.
  requestAnimationFrame(() => requestAnimationFrame(() => document.documentElement.classList.add('ready', 'motion')));
}
init();
