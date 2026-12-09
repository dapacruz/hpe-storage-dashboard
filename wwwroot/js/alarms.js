// Alarms panel.
import { $, el, stamp } from './format.js';
import { state } from './state.js';
import { compileFilter, inScope, passes } from './filters.js';
import { openArrayDetail } from './detail.js';
import { setOn } from './ui.js';

// ----- Alarms panel -----
// Every array's active alarms in one list, most severe first, newest first within a severity. The header counts the
// whole fleet (like the tiles); the list follows the global filter and its own filter box. An array that couldn't be
// read this round keeps the alarms from its last successful read, marked "last known".
export const ALARM_RANK = { critical: 0, warning: 1, info: 2 };

export const ALARM_LEVEL = { critical: 'crit', warning: 'warn', info: 'info' };

export const alarmSev = a => (a.Severity || 'info').toLowerCase();

export function allAlarms(rows) {
  const out = [];
  for (const r of rows) for (const a of r.Alarms || []) out.push({ array: r.Name, stale: !!r.DataStale, a });
  return out;
}

export function renderAlarmsHead() {
  const all = allAlarms(state.rows);
  const open = all.filter(x => !x.a.Acknowledged);
  const total = all.length;
  const by = { critical: 0, warning: 0, info: 0 };
  for (const x of open) { const k = alarmSev(x.a); by[k in by ? k : 'info']++; }
  const acked = total - open.length;
  const arrays = new Set(all.map(x => x.array)).size;
  const count = $('alarmsCount');
  count.textContent = String(total);
  count.className = 'count' + (by.critical ? ' crit' : by.warning ? ' warn' : '');
  count.title = 'Active alarms, all arrays, acknowledged included';
  const parts = [['critical', by.critical], ['warning', by.warning], ['info', by.info]].filter(([, n]) => n).map(([k, n]) => `${n} ${k}`);
  if (acked) parts.push(`${acked} acknowledged`);
  $('alarmsSummary').textContent = total ? `${parts.join(' · ')} on ${arrays} arra${arrays === 1 ? 'y' : 'ys'}` : 'No active alarms';
  $('alarms').classList.toggle('open', state.alarms.open);
  $('alarmsToggle').setAttribute('aria-expanded', String(state.alarms.open));
  if (state.alarms.open) renderAlarmsList();
}

export function renderAlarmsList() {
  const ul = $('alarmsList'), info = $('alarmsInfo');
  ul.replaceChildren(); info.replaceChildren();
  const tf = compileFilter(state.alarms.text);
  const input = $('alarmsFilter');
  input.classList.toggle('invalid', !!(tf && tf.error));
  input.title = tf && tf.error ? 'Invalid regex, matching literally: ' + tf.error
                               : 'Matches array, severity, category, object and description; "acknowledged" and "last known" match those alarms. Prefix with ! to exclude.';
  setOn($('alarmsHideAcked'), state.alarms.hideAcked);
  const rows = state.rows.filter(r => inScope(r.Name));
  const inScopeAll = allAlarms(rows);
  const scoped = state.alarms.hideAcked ? inScopeAll.filter(x => !x.a.Acknowledged) : inScopeAll;
  const hiddenAcked = inScopeAll.length - scoped.length;
  const list = (tf ? scoped.filter(x => passes(tf, [x.array, alarmSev(x.a), x.a.Category, x.a.Object, x.a.Description,
                                                    x.a.Acknowledged ? 'acknowledged' : '', x.stale ? 'last known' : '']))
                   : scoped)
    .sort((x, y) => (ALARM_RANK[alarmSev(x.a)] ?? 9) - (ALARM_RANK[alarmSev(y.a)] ?? 9) ||
                    (x.a.Acknowledged ? 1 : 0) - (y.a.Acknowledged ? 1 : 0) ||
                    String(y.a.Onset || '').localeCompare(String(x.a.Onset || '')) || x.array.localeCompare(y.array));

  if (!list.length) {
    const why = tf && scoped.length ? ' match the filter' : hiddenAcked ? ' that are unacknowledged'
              : state.global && allAlarms(state.rows).length ? ' on the filtered arrays' : '';
    ul.append(el('li', 'events-empty', why ? `No active alarms${why}.` : 'No active alarms.'));
  }
  for (const x of list) {
    const a = x.a, sev = alarmSev(a);
    const li = el('li', [x.stale ? 'stale' : '', a.Acknowledged ? 'acked' : ''].join(' ').trim());
    const who = el('button', 'who', x.array);
    who.type = 'button';
    who.title = `Open ${x.array}'s details`;
    who.addEventListener('click', () => openArrayDetail(x.array));
    const what = el('span', 'what');
    const line = el('div');
    if (a.Object) line.append(el('span', 'obj', a.Object + ': '));
    line.append(a.Description || '(no description)');
    if (a.Acknowledged) line.append(el('span', 'ack', '✓ Acknowledged'));
    what.append(line);
    const sub = [sev, a.Category, x.stale ? 'last known: the array could not be read this round' : null].filter(Boolean).join(' · ');
    what.append(el('div', 'sub', sub));
    const dot = el('span', 'dot ' + (ALARM_LEVEL[sev] || 'info'));
    dot.setAttribute('role', 'img'); dot.setAttribute('aria-label', sev);
    li.append(el('span', 'when', a.Onset ? stamp(a.Onset) : '—'), dot, who, what);
    ul.append(li);
  }

  // Arrays whose alarms couldn't be read, and arrays with more alarms than the 50 each array sends.
  const notes = [];
  if (hiddenAcked) notes.push(`${hiddenAcked} acknowledged alarm${hiddenAcked === 1 ? '' : 's'} hidden.`);
  const failed = rows.filter(r => r.AlarmError).map(r => r.Name);
  if (failed.length) notes.push(`Couldn't read alarms from ${failed.join(', ')}.`);
  for (const r of rows) {
    const total = r.AlarmTotal ?? r.AlarmCount ?? 0;
    if (total > (r.Alarms || []).length) notes.push(`${r.Name}: showing ${(r.Alarms || []).length} of ${total} alarms.`);
  }
  info.textContent = notes.join(' ');
}
