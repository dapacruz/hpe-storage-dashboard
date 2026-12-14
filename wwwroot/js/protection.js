// Protection panel.
// Every volume collection the arrays judge (from /api/protection), worst first: its array, partner, replication lag
// and level. The status payload carries the counts and a version; the list is fetched when the version changes.
// The header counts the whole fleet (like the tiles); the list follows the global filter, and is drawn only while
// the panel is open (opening it draws it from what was already fetched).
import { $, addReason, el } from './format.js';
import { state } from './state.js';
import { inScope } from './filters.js';
import { openArrayDetail } from './detail.js';
import { showError } from './ui.js';

const LEVEL = {
  critical: { dot: 'crit', color: 'Red', word: 'critical' },
  warning: { dot: 'warn', color: 'Amber', word: 'warning' },
  ok: { dot: 'ok', color: '', word: 'on time' },
  none: { dot: '', color: '', word: 'not replicated' }
};

// A length of time in seconds, short: 45m, 6h 20m, 14h, 3d 4h.
export function durationText(s) {
  const m = Math.round(s / 60);
  if (m < 60) return `${m}m`;
  const h = Math.floor(m / 60), mm = m % 60;
  if (h < 10) return mm ? `${h}h ${mm}m` : `${h}h`;
  if (h < 48) return `${Math.round(m / 60)}h`;
  const d = Math.floor(h / 24), hh = h % 24;
  return hh ? `${d}d ${hh}h` : `${d}d`;
}

// What a collection's line says: "replicated 14h ago, schedule replicates every 6h".
export function protectionText(c) {
  if (c.level === 'none') return 'not replicated (no schedule of this collection replicates)';
  const when = c.lag == null ? 'never replicated' : `replicated ${durationText(c.lag)} ago`;
  return `${when}, schedule replicates every ${durationText(c.interval)}`;
}

// Why a collection is amber or red, first in its tooltip (empty when it isn't colored):
// "Amber: replicated 14h ago, schedule replicates every 6h (red at 24h)".
export function protectionReason(c) {
  if (c.level === 'critical') return `Red: ${protectionText(c)}.`;
  if (c.level === 'warning') return `Amber: ${protectionText(c)} (red at ${durationText(c.critAt)}).`;
  return '';
}

// The rule, under the reason in each collection's tooltip.
const protectionRule = t => t
  ? `Replication lag, counting only the days and hours the schedule runs: amber above ${t.warnFactor}× the schedule's replication interval (period × replicate-every) or halfway to red if that's sooner, red above ${t.critFactor}× or ${t.critHours} hours, whichever is sooner (${2 * t.critHours} hours for schedules replicating every ${t.critHours / 2} hours or less often; never before amber).`
  : '';

export function renderProtectionHead() {
  const sum = state.protection.summary;
  const count = $('protCount');
  const bad = sum ? sum.critical + sum.warning : 0;
  count.textContent = String(bad);
  count.className = 'count' + (sum && sum.critical ? ' crit' : bad ? ' warn' : '');
  count.title = 'Volume collections at warning or critical, all arrays';
  const parts = sum ? [['critical', sum.critical], ['warning', sum.warning]].filter(([, n]) => n).map(([k, n]) => `${n} ${k}`) : [];
  $('protSummary').textContent = !sum || !sum.total ? 'No volume collections judged yet'
    : parts.length ? `${parts.join(' · ')} of ${sum.total} volume collections` : `${sum.total} volume collections, replication on time`;
  $('prot').classList.toggle('open', state.protection.open);
  $('protToggle').setAttribute('aria-expanded', String(state.protection.open));
  if (state.protection.open) renderProtectionList();
}

export function renderProtectionList() {
  const ul = $('protList'), info = $('protInfo');
  ul.replaceChildren(); info.replaceChildren();
  const all = state.protection.collections;
  const list = all.filter(c => inScope(c.array));    // the server sends them worst first
  if (!list.length) {
    ul.append(el('li', 'events-empty', state.global && all.length ? 'No volume collections on the filtered arrays.' : 'No volume collections judged yet.'));
  }
  for (const c of list) {
    const lv = LEVEL[c.level] || LEVEL.none;
    const li = el('li');
    li.title = protectionRule(state.protection.thresholds);
    addReason(li, protectionReason(c));
    const who = el('button', 'who', c.array);
    who.type = 'button';
    who.title = `Open ${c.array}'s details`;
    who.addEventListener('click', () => openArrayDetail(c.array));
    const what = el('span', 'what');
    const line = el('div');
    line.append(el('span', 'obj', c.name), c.partner ? ` → ${c.partner}` : '');
    what.append(line, el('div', 'sub ' + lv.dot, protectionReason(c) || protectionText(c)));
    const dot = el('span', 'dot ' + lv.dot);
    dot.setAttribute('role', 'img'); dot.setAttribute('aria-label', lv.word);
    li.append(el('span', 'when', c.lag == null ? (c.level === 'none' ? '—' : 'never') : `${durationText(c.lag)} ago`), dot, who, what);
    ul.append(li);
  }
  const failed = state.protection.errors.filter(e => inScope(e.array));
  if (failed.length) info.textContent = `Couldn't read protection from ${failed.map(e => e.array).join(', ')}.`;
}

export async function loadProtection(force) {
  const p = state.protection;
  const version = p.summary ? p.summary.version : '';
  if (!force && p.loadedVersion === version) return;
  try {
    const res = await fetch('api/protection', { cache: 'no-store', priority: force ? 'auto' : 'low' });
    if (!res.ok) throw new Error(`Server returned ${res.status}`);
    const d = await res.json();
    p.collections = d.collections || [];
    p.errors = d.errors || [];
    p.thresholds = d.thresholds || null;
    p.loadedVersion = version;
  } catch (e) {
    p.collections = []; p.errors = [];
    showError('Could not load protection: ' + e.message);
  }
  if (p.open) renderProtectionList();
}
