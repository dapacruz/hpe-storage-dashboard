// Protection panel.
// Every volume collection the arrays judge (from /api/protection), worst first: its array, partner, replication lag
// or missed snapshots, and level (or Not read, Synchronous, new). The status payload carries the counts and a version; the list is fetched when the version changes.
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
  unread: { dot: '', color: '', word: 'not read' },
  ok: { dot: 'ok', color: '', word: 'on time' },
  synchronous: { dot: 'ok', color: '', word: 'synchronous' },
  new: { dot: '', color: '', word: 'new, not judged yet' },
  none: { dot: '', color: '', word: 'no snapshot schedule' }
};

// A synchronous collection's partner state, as the array words it (in_sync -> in sync).
const SYNC = { in_sync: 'in sync', out_of_sync: 'out of sync', unknown: 'state unknown', not_applicable: 'state not applicable' };
const syncText = c => SYNC[c.syncState] || (c.syncState ? String(c.syncState).replace(/_/g, ' ') : 'state not reported');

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

// What a judgement says: "replicated 14h ago, schedule replicates every 6h", or for missed snapshots,
// "last snapshot 3h ago, schedule takes one every 1h".
function judgementText(j) {
  if (j.problem === 'snapshots') {
    const when = j.lag == null ? 'no snapshot taken yet' : `last snapshot ${durationText(j.lag)} ago`;
    return `${when}, schedule takes one every ${durationText(j.interval)}`;
  }
  const when = j.lag == null ? 'never replicated' : `replicated ${durationText(j.lag)} ago`;
  return `${when}, schedule replicates every ${durationText(j.interval)}`;
}

// What a collection's line says.
export function protectionText(c) {
  switch (c.level) {
    case 'none': return 'no snapshot schedule';
    case 'new': return 'new schedule, not judged until its first snapshot is due';
    case 'synchronous': return `synchronous replication to ${c.partner || 'its partner'}, ${syncText(c)} (not judged on lag)`;
    case 'unread': return `protection couldn't be read; last ${(LEVEL[c.lastLevel] || LEVEL.none).word} (stale)`;
  }
  const late = c.level === 'warning' || c.level === 'critical';
  const what = late && c.problem === 'snapshots' ? 'missed snapshots: ' : '';
  return what + judgementText(c);
}

// Why a collection is amber or red, first in its tooltip (empty when it isn't colored):
// "Amber: replicated 14h ago, schedule replicates every 6h (red at 24h)".
export function protectionReason(c) {
  if (c.level === 'critical') return `Red: ${protectionText(c)}.`;
  if (c.level === 'warning') return `Amber: ${protectionText(c)} (red at ${durationText(c.critAt)}).`;
  if (c.level === 'unread') {
    const when = c.judgedAt ? ` at ${new Date(c.judgedAt * 1000).toLocaleString()}` : '';
    return `Not read: ${c.error || "this round couldn't read the array's protection"}. Last judged ${(LEVEL[c.lastLevel] || LEVEL.none).word}${when}; no alert and no "cleared" until it's read again.`;
  }
  if (c.level === 'synchronous') return `Synchronous: replicates every write to ${c.partner || 'its partner'} (${syncText(c)}), so it isn't judged on replication lag; its snapshot schedules still are.`;
  if (c.level === 'new') return 'New: no snapshot yet, and none was due long enough ago to judge (first expected run plus the amber margin).';
  return '';
}

// Each schedule, one line apiece, under the reason in the tooltip: "sched-1h: on time (last snapshot 20m ago, ...)".
const scheduleLines = c => (c.schedules || []).map(s => {
  const parts = [s.snapshot, s.replication].filter(Boolean).map(j => judgementText(j));
  return `${s.name}: ${(LEVEL[s.level] || LEVEL.none).word} (${parts.join('; ')})`;
}).join('\n');

// The rule, under the reason in each collection's tooltip.
const protectionRule = t => t
  ? `Each schedule is judged on its newest snapshot (missed snapshots) and, when it replicates, its newest replica (replication lag); a collection takes its worst schedule's level. Replication lag, counting only the days and hours the schedule runs: amber above ${t.warnFactor}× the schedule's replication interval (period × replicate-every) or halfway to red if that's sooner, red above ${t.critFactor}× or ${t.critHours} hours, whichever is sooner (${2 * t.critHours} hours for schedules replicating every ${t.critHours / 2} hours or less often; never before amber).`
  : '';

export function renderProtectionHead() {
  const sum = state.protection.summary;
  const count = $('protCount');
  const bad = sum ? sum.critical + sum.warning : 0;
  count.textContent = String(bad);
  count.className = 'count' + (sum && sum.critical ? ' crit' : bad ? ' warn' : '');
  count.title = 'Volume collections at warning or critical, all arrays';
  const parts = sum ? [['critical', sum.critical], ['warning', sum.warning], ['not read', sum.unread || 0]].filter(([, n]) => n).map(([k, n]) => `${n} ${k}`) : [];
  $('protSummary').textContent = !sum || !sum.total ? 'No volume collections judged yet'
    : parts.length ? `${parts.join(' · ')} of ${sum.total} volume collections` : `${sum.total} volume collections, protection on time`;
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
    li.title = [scheduleLines(c), protectionRule(state.protection.thresholds)].filter(Boolean).join('\n\n');
    addReason(li, protectionReason(c));
    if (c.stale) li.classList.add('stale');
    const who = el('button', 'who', c.array);
    who.type = 'button';
    who.title = `Open ${c.array}'s details`;
    who.addEventListener('click', () => openArrayDetail(c.array));
    const what = el('span', 'what');
    const line = el('div');
    line.append(el('span', 'obj', c.name), c.partner ? ` → ${c.partner}` : '');
    what.append(line, el('div', 'sub ' + lv.dot, protectionReason(c) || protectionText(c)));
    // Synchronous isn't judged: green only while the array reports it in sync.
    const dot = el('span', 'dot ' + (c.level === 'synchronous' && c.syncState !== 'in_sync' ? '' : lv.dot));
    dot.setAttribute('role', 'img'); dot.setAttribute('aria-label', lv.word);
    const when = c.level === 'unread' ? 'not read'
      : c.level === 'synchronous' ? 'sync'
      : c.lag == null ? (c.level === 'critical' || c.level === 'warning' ? 'never' : '—') : `${durationText(c.lag)} ago`;
    li.append(el('span', 'when', when), dot, who, what);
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
