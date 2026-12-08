// Logs panel (fleet-wide array log entries).
import { $, days, el, escapeRe, eventWhen, ms, time } from './format.js';
import { state } from './state.js';
import { compileFilter, inScope, passes } from './filters.js';
import { renderRows } from './table.js';
import { calm } from './perf.js';
import { toggleDetail } from './detail.js';
import { load, scrollBehavior, setOn, showError } from './main.js';

export const SEV_ORDER = { critical: 0, warning: 1, notice: 2, info: 3 };

export const LOG_RENDER_LIMIT = 500;

export function renderLogsHead() {
  const a = state.alogs, sum = a.summary;
  const count = $('alogsCount');
  count.textContent = sum ? String(sum.last24h) : '0';
  count.title = 'Log entries in the last 24 hours, all arrays' + (sum && sum.critical ? ` (${sum.critical} critical)` : '');
  count.classList.toggle('crit', !!(sum && sum.critical));
  $('alogsSummary').textContent = !sum || !sum.last24h ? 'No critical, warning or notice entries in the last 24 hours'
    : `${sum.issues} issue${sum.issues === 1 ? '' : 's'} in the last 24 hours` +
      (sum.top ? ` · most widespread: ${sum.top.summary || '(no summary)'} (${sum.top.arrays} arra${sum.top.arrays === 1 ? 'y' : 'ys'})` : '');
  $('alogs').classList.toggle('open', a.open);
  $('alogsToggle').setAttribute('aria-expanded', String(a.open));
  for (const b of document.querySelectorAll('.alogs-tools button[data-days]')) setOn(b, Number(b.dataset.days) === a.days);
  for (const b of document.querySelectorAll('.alogs-tools button[data-view]')) setOn(b, b.dataset.view === a.view);
}

export async function loadLogs(force) {
  const a = state.alogs;
  const key = `${a.days}|${state.logsVersion}`;
  if (!force && a.loadedKey === key) return;    // fetched while closed too, so opening is instant
  try {
    const res = await fetch(`api/logs?days=${a.days}`, { cache: 'no-store', priority: force ? 'auto' : 'low' });
    if (!res.ok) throw new Error(`Server returned ${res.status}`);
    const d = await res.json();
    a.entries = d.entries || [];
    a.arrays = d.arrays || [];
    a.loadedKey = key;
  } catch (e) {
    a.entries = [];
    showError('Could not load array logs: ' + e.message);
  }
  renderLogsList();
}

export const logText = e => [e.a, e.s, e.m, e.x, e.c, e.g, e.y];

export const issueOf = e => e.m || e.x || '(no summary)';

export const rangeText = days => days === 1 ? 'the last 24 hours' : `the last ${days} days`;

export function openArrayLog(name, summary) {
  // Show the array's detail panel, with its log card on 30 days and filtered to this issue.
  state.logView.days = 30;
  state.logView.text = summary ? '^' + escapeRe(summary) + '$' : '';
  state.logView.focus = null;
  state.logView.name = name;
  if (state.detail.name !== name) toggleDetail(name); else renderRows();
  requestAnimationFrame(() => {
    const row = [...document.querySelectorAll('tr.row')].find(tr => tr.querySelector('a.array')?.firstChild?.textContent === name);
    if (row) row.scrollIntoView({ behavior: scrollBehavior(), block: 'start' });
  });
}

export function whoButton(name, summary) {
  const b = el('button', 'who', name);
  b.type = 'button';
  b.title = summary ? `Open ${name} with its log filtered to this issue` : `Open ${name}'s details`;
  b.addEventListener('click', ev => { ev.stopPropagation(); openArrayLog(name, summary); });
  return b;
}

export function renderLogsList() {
  const a = state.alogs;
  const box = $('alogsList');
  const tf = compileFilter(a.text);
  const input = $('alogsFilter');
  input.classList.toggle('invalid', !!(tf && tf.error));
  input.title = tf && tf.error ? 'Invalid regex, matching literally: ' + tf.error
                               : 'Matches array, message, details, category, target and severity. Prefix with ! to exclude.';
  const scoped = a.entries.filter(e => inScope(e.a));
  const shown = tf ? scoped.filter(e => passes(tf, logText(e))) : scoped;
  const arraysWith = new Set(shown.map(e => e.a));
  const notes = [];
  box.replaceChildren();

  if (!a.entries.length) {
    $('alogsInfo').textContent = a.arrays.length ? '' : 'Log entries are collected after each detail round, or press Collect Now.';
    box.append(el('div', 'events-empty', `No critical, warning or notice entries in ${rangeText(a.days)}.`));
    return;
  }
  if (!shown.length) {
    $('alogsInfo').textContent = '';
    box.append(el('div', 'events-empty', 'No entries match the filter.'));
    return;
  }

  if (a.view === 'issues') {
    const groups = new Map();
    for (const e of shown) {
      const k = issueOf(e);
      let g = groups.get(k);
      if (!g) groups.set(k, g = { key: k, count: 0, sev: 'info', first: Infinity, last: 0, arrays: new Map() });
      g.count++;
      if ((SEV_ORDER[e.s] ?? 9) < (SEV_ORDER[g.sev] ?? 9)) g.sev = e.s;
      g.first = Math.min(g.first, e.t); g.last = Math.max(g.last, e.t);
      let ga = g.arrays.get(e.a);
      if (!ga) g.arrays.set(e.a, ga = { name: e.a, count: 0, first: Infinity, last: 0, latest: null });
      ga.count++; ga.first = Math.min(ga.first, e.t);
      if (e.t >= ga.last) { ga.last = e.t; ga.latest = e; }
    }
    const list = [...groups.values()].sort((x, y) =>
      (SEV_ORDER[x.sev] ?? 9) - (SEV_ORDER[y.sev] ?? 9) || y.arrays.size - x.arrays.size || y.last - x.last);
    notes.push(`${list.length} issue${list.length === 1 ? '' : 's'} · ${shown.length} entr${shown.length === 1 ? 'y' : 'ies'} · ${arraysWith.size} arra${arraysWith.size === 1 ? 'y' : 'ys'} · ${rangeText(a.days)}`);

    for (const g of list) {
      const open = a.expanded.has(g.key);
      const wrap = el('div', 'issue' + (open ? ' open' : ''));
      const head = el('button', 'issue-head');
      head.type = 'button';
      head.setAttribute('aria-expanded', String(open));
      const meta = el('span', 'meta', `${g.count} × on ${g.arrays.size} arra${g.arrays.size === 1 ? 'y' : 'ys'} · first ${eventWhen(g.first)} · last ${eventWhen(g.last)}`);
      const chips = el('span', 'issue-chips');
      const byCount = [...g.arrays.values()].sort((x, y) => y.count - x.count || x.name.localeCompare(y.name));
      for (const ga of byCount) {
        const c = el('span', 'achip');
        c.append(ga.name + ' ', el('b', '', String(ga.count)));
        c.title = `${ga.count} on ${ga.name}, last ${eventWhen(ga.last)}`;
        chips.append(c);
      }
      head.append(el('span', 'chev', '▸'), el('span', 'dot ' + g.sev), el('span', 'what', g.key), meta, chips);
      head.addEventListener('click', () => {
        if (a.expanded.has(g.key)) a.expanded.delete(g.key); else a.expanded.add(g.key);
        renderLogsList();
      });
      wrap.append(head);

      if (open) {
        const body = el('div', 'issue-body');
        const table = el('table');
        const hr = el('tr');
        for (const [t, cls] of [['Array'], ['Entries', 'num'], ['First seen'], ['Last seen'], ['Latest details']]) hr.append(el('th', cls || '', t));
        const thead = el('thead');
        thead.append(hr);
        table.append(thead);
        const tb = el('tbody');
        for (const ga of byCount) {
          const tr = el('tr');
          const who = el('td'); who.append(whoButton(ga.name, g.key));
          const det = ga.latest;
          const detail = [det.x && det.x !== det.m ? det.x : null, det.g ? `${det.y ? det.y + ' ' : ''}${det.g}` : null].filter(Boolean).join(' · ');
          tr.append(who, el('td', 'num', String(ga.count)), el('td', 'when', eventWhen(ga.first)), el('td', 'when', eventWhen(ga.last)), el('td', '', detail || '—'));
          tb.append(tr);
        }
        table.append(tb);
        body.append(table);
        wrap.append(body);
      }
      box.append(wrap);
    }
  } else {
    notes.push(`${shown.length} entr${shown.length === 1 ? 'y' : 'ies'} · ${arraysWith.size} arra${arraysWith.size === 1 ? 'y' : 'ys'} · ${rangeText(a.days)}`);
    const ul = el('ul', 'events-list entries');
    const sorted = [...shown].sort((x, y) => y.t - x.t);
    for (const e of sorted.slice(0, LOG_RENDER_LIMIT)) {
      const li = el('li');
      const what = el('span', 'what');
      what.append(el('div', '', issueOf(e)));
      const sub = [e.x && e.x !== e.m ? e.x : null, e.c, e.g ? `${e.y ? e.y + ' ' : ''}${e.g}` : null].filter(Boolean).join(' · ');
      if (sub) what.append(el('div', 'sub', sub));
      li.append(el('span', 'when', eventWhen(e.t)), el('span', 'dot ' + (e.s || 'info')), whoButton(e.a, issueOf(e)), what);
      ul.append(li);
    }
    box.append(ul);
    if (sorted.length > LOG_RENDER_LIMIT) box.append(el('div', 'more', `Showing the newest ${LOG_RENDER_LIMIT} of ${sorted.length}. Narrow the filter or the range to see the rest.`));
  }

  const problems = a.arrays.filter(x => (x.stale || x.error) && inScope(x.name));
  if (problems.length) notes.push(`not refreshed in the last round: ${problems.map(x => x.name).join(', ')}`);
  if (a.arrays.some(x => x.truncated)) notes.push('some arrays hit the entry limit, so their oldest entries may be missing');
  $('alogsInfo').textContent = notes.join(' · ');
}

// ----- Performance heatmap -----
// One row per array, one cell per time slot (15 min over 24 h, 1 h over 7 d). "vs normal" colors each cell by
// how far it is above that array's own normal (median of its last 7 days), so a spike stands out even on a
// quiet array; values under a floor (1 ms, 200 IOPS, 20 MiB/s) never count as spikes, so a jump from 0.2 to
// 0.6 ms on an idle array stays calm. "absolute" uses one scale for every array.
