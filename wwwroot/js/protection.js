// Protection panel.
// Every volume collection the arrays judge (from /api/protection), worst first: its array, partner (and its health:
// paused, unreachable), replication lag or missed snapshots, level (or Not read, Synchronous, new), and impacted
// volumes. The status payload carries the counts and a version; the list is fetched when the version changes.
// The header counts the whole fleet (like the tiles); the list follows the global filter and its own filter box, and
// is drawn only while the panel is open (opening it draws it from what was already fetched). Each row can be silenced
// (its email stopped, with a reason, until a date; see the Silence dialog) and a silenced row says so and can be
// unsilenced.
// Each array with unprotected volumes (online, not replicas, no snapshot schedule; see GLOSSARY.md) has a row listing
// them, after the collections at warning and critical.
import { $, FAILED, STATUS_LABEL, addReason, durationText, el, size } from './format.js';
import { searchFor } from './search.js';
import { showVolumesFor } from './table.js';
import { state } from './state.js';
import { compileFilter, inScope, passes } from './filters.js';
import { openArrayDetail } from './detail.js';
import { showError } from './ui.js';

const LEVEL = {
  critical: { dot: 'crit', color: 'Red', word: 'critical' },
  warning: { dot: 'warn', color: 'Amber', word: 'warning' },
  unread: { dot: '', color: '', word: 'not read' },
  ok: { dot: 'ok', color: '', word: 'on time' },
  synchronous: { dot: 'ok', color: '', word: 'synchronous' },
  new: { dot: '', color: '', word: 'new, not judged yet' },
  unjudged: { dot: '', color: '', word: "can't be judged" },
  none: { dot: '', color: '', word: 'no snapshot schedule' }
};

// A synchronous collection's partner state, as the array words it (in_sync -> in sync).
const SYNC = { in_sync: 'in sync', out_of_sync: 'out of sync', unknown: 'state unknown', not_applicable: 'state not applicable' };
const syncText = c => SYNC[c.syncState] || (c.syncState ? String(c.syncState).replace(/_/g, ' ') : 'state not reported');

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

// A paused or unreachable partner, as the array reports it ('' when healthy or not reported), and the cross-check
// when the dashboard monitors the partner: "partner paused", "partner array-x unreachable from here".
function partnerText(c) {
  const h = c.partnerHealth;
  if (!h) return '';
  const own = h.paused ? 'partner paused' : h.alive === false ? 'partner unreachable' : '';
  const here = h.array && FAILED.has(h.arrayStatus) ? `partner ${h.array} can't be read here (${STATUS_LABEL[h.arrayStatus] || h.arrayStatus})` : '';
  return [own, here].filter(Boolean).join('; ');
}

// The impacted volumes, as one line: "Impacted: vol-1, vol-2 (vol-3 replicated 30h ago, the rest sooner)".
function impactedText(c) {
  const list = c.impacted || [];
  if (!list.length) return '';
  const shown = list.slice(0, 6).map(v => v.outlier ? `${v.name} (replicated ${v.lag != null ? durationText(v.lag) + ' ago' : 'never'}, behind the rest)` : v.name);
  return `Impacted: ${shown.join(', ')}${list.length > 6 ? ` and ${list.length - 6} more` : ''}`;
}

// Whether a volume collection is late: at warning or critical.
const late = c => c.level === 'critical' || c.level === 'warning';

// What a collection's line says.
export function protectionText(c) {
  switch (c.level) {
    case 'none': return 'no snapshot schedule';
    case 'new': return 'new schedule, not judged until its first snapshot is due';
    case 'unjudged': return "snapshot schedules can't be judged";
    case 'synchronous': return `synchronous replication to ${c.partner || 'its partner'}, ${syncText(c)} (not judged on lag)`;
    case 'unread': return `protection couldn't be read; last ${(LEVEL[c.lastLevel] || LEVEL.none).word} (stale)`;
  }
  const what = late(c) && c.problem === 'snapshots' ? 'missed snapshots: ' : '';
  const partner = partnerText(c);
  return (partner && late(c) && c.problem !== 'snapshots' ? `behind, ${partner}: ` : what) + judgementText(c) +
    (partner && !(late(c) && c.problem !== 'snapshots') ? ` (${partner})` : '');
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
  if (c.level === 'unjudged') return "Can't be judged: it has a snapshot schedule, but what was read about it isn't enough to judge it; no alert and no \"cleared\" until it is.";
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
  const unprotectedCount = sum && sum.unprotected ? ` · ${sum.unprotected} unprotected volume${sum.unprotected === 1 ? '' : 's'}` : '';
  $('protSummary').textContent = (!sum || !sum.total ? 'No volume collections judged yet'
    : parts.length ? `${parts.join(' · ')} of ${sum.total} volume collections` : `${sum.total} volume collections, protection on time`) + unprotectedCount;
  $('prot').classList.toggle('open', state.protection.open);
  $('protToggle').setAttribute('aria-expanded', String(state.protection.open));
  if (state.protection.open) renderProtectionList();
}


// A button styled as a link (Show volumes, Silence, Unsilence).
function linkButton(text, title, onClick, cls = '') {
  const b = el('button', 'linkbtn' + (cls ? ' ' + cls : ''), text);
  b.type = 'button';
  b.title = title;
  b.addEventListener('click', () => onClick(b));
  return b;
}

// A row's array name, which opens the array's details.
function arrayButton(array) {
  const who = el('button', 'who', array);
  who.type = 'button';
  who.title = `Open ${array}'s details`;
  who.addEventListener('click', () => openArrayDetail(array));
  return who;
}

// A row's colored dot, named for screen readers.
function levelDot(cls, label) {
  const dot = el('span', 'dot ' + cls);
  dot.setAttribute('role', 'img'); dot.setAttribute('aria-label', label);
  return dot;
}

// What the panel's filter box matches in each kind of row.
const collectionFields = c => [c.array, c.name, c.partner, (LEVEL[c.level] || LEVEL.none).word, protectionText(c), protectionReason(c),
  partnerText(c), ...(c.impacted || []).map(v => v.name), c.stale ? 'last known' : ''];
const unprotectedFields = a => [a.array, 'unprotected', 'no snapshot schedule', ...a.volumes.flatMap(v => [v.name, v.reason]), ...(a.stale ? ['not read', 'last known'] : [])];

export function renderProtectionList() {
  const ul = $('protList'), info = $('protInfo');
  ul.replaceChildren(); info.replaceChildren();
  const tf = compileFilter(state.protection.text);
  const input = $('protFilter');
  input.classList.toggle('invalid', !!(tf && tf.error));
  input.title = tf && tf.error ? 'Invalid regex, matching literally: ' + tf.error
                               : 'Matches array, volume collection, partner, level, reason, partner health and impacted or unprotected volume names; "last known" matches stale rows. Prefix with ! to exclude.';
  const all = state.protection.collections;
  const scoped = all.filter(c => inScope(c.array));    // the server sends them worst first
  const list = tf ? scoped.filter(c => passes(tf, collectionFields(c))) : scoped;
  const arrays = state.protection.unprotected.filter(a => inScope(a.array));
  const scopedUnprotected = arrays.filter(a => a.volumes.length);
  const unprotected = tf ? scopedUnprotected.filter(a => passes(tf, unprotectedFields(a))) : scopedUnprotected;
  if (!list.length && !unprotected.length) {
    const why = tf && (scoped.length || scopedUnprotected.length) ? 'No volume collections match the filter.'
              : state.global && all.length ? 'No volume collections on the filtered arrays.' : 'No volume collections judged yet.';
    ul.append(el('li', 'events-empty', why));
  }
  // Unprotected volumes go after the collections at warning and critical (a standing gap, not a late schedule).
  ul.append(...list.filter(late).map(collectionRow), ...unprotected.map(unprotectedRow), ...list.filter(c => !late(c)).map(collectionRow));
  const failed = state.protection.errors.filter(e => inScope(e.array));
  const unknown = arrays.filter(a => !a.known);
  info.textContent = [
    failed.length ? `Couldn't read protection from ${failed.map(e => e.array).join(', ')}.` : '',
    unknown.length ? `Unprotected volumes not known yet on ${unknown.map(a => a.array).join(', ')}: no volume list has been read.` : ''
  ].filter(Boolean).join(' ');
}

// One volume collection's row.
function collectionRow(c) {
  const lv = LEVEL[c.level] || LEVEL.none;
  const li = el('li');
  li.title = [scheduleLines(c), protectionRule(state.protection.thresholds)].filter(Boolean).join('\n\n');
  addReason(li, protectionReason(c));
  if (c.stale) li.classList.add('stale');
  const what = el('span', 'what');
  const line = el('div');
  line.append(el('span', 'obj', c.name), c.partner ? ` → ${c.partner}` : '');
  const health = partnerText(c);
  if (health) line.append(el('span', 'partner-bad', ` (${health})`));
  what.append(line, el('div', 'sub ' + lv.dot, protectionReason(c) || protectionText(c)));
  // Silenced: still listed and colored, marked so, with Unsilence; otherwise a Silence button.
  if (c.silence) {
    li.classList.add('silenced');
    const row = el('div', 'sub silenced', silenceText(c.silence));
    row.title = `Email about ${c.name} is silenced (set ${new Date(c.silence.set * 1000).toLocaleString()}). It still shows here, in the counts and in the summaries.`;
    row.append(linkButton('Unsilence', `Email about ${c.name}'s protection again`, b => unsilence(c, b), 'silence-btn'));
    what.append(row);
  } else {
    line.append(linkButton('Silence', `Stop email about ${c.name}'s protection for a while, with a reason`, () => openSilenceDialog(c), 'silence-btn'));
  }
  const impacted = impactedText(c);
  if (impacted) {
    // The impacted volumes, and a link to the collection's volumes in the Volumes view.
    const row = el('div', 'sub impacted', impacted + ' ');
    row.title = (c.impacted || []).map(v => `${v.name}: ${v.lag != null ? `replicated ${durationText(v.lag)} ago` : 'never replicated'}${v.outlier ? ', behind the rest of its collection' : ''}`).join('\n');
    row.append(linkButton('Show volumes', `Show ${c.name}'s volumes in the Volumes view`, () => { showVolumesFor(c.array); searchFor('volcoll', c.name); }));
    what.append(row);
  }
  // Synchronous isn't judged: green only while the array reports it in sync.
  const when = c.level === 'unread' ? 'not read'
    : c.level === 'synchronous' ? 'sync'
    : c.lag == null ? (late(c) ? 'never' : '—') : `${durationText(c.lag)} ago`;
  li.append(el('span', 'when', when), levelDot(c.level === 'synchronous' && c.syncState !== 'in_sync' ? '' : lv.dot, lv.word), arrayButton(c.array), what);
  return li;
}


// Why a volume is unprotected (the server's words, as its email gives them), and its used data:
// "vol-3: in no volume collection, 1.20 TiB used, not connected".
const unprotectedText = v => `${v.name}: ${v.reason}${v.usedBytes != null ? `, ${size(v.usedBytes)} used` : ''}${v.connections === 0 ? ', not connected' : ''}`;

// One array's unprotected volumes: "3 unprotected volumes (no snapshot schedule): vol-1, vol-2, vol-3", with a link
// to them in the Volumes view. As last known (stale) when this round couldn't tell them.
function unprotectedRow(a) {
  const li = el('li');
  const n = a.volumes.length;
  li.title = a.volumes.map(unprotectedText).join('\n');
  addReason(li, `Amber: ${n} volume${n === 1 ? ' has' : 's have'} no snapshot schedule, so no snapshots or replication protect ${n === 1 ? 'it' : 'them'}.`);
  if (a.stale) li.classList.add('stale');
  const what = el('span', 'what');
  const line = el('div');
  line.append(el('span', 'obj', `${n} unprotected volume${n === 1 ? '' : 's'}`), ' (no snapshot schedule)');
  const names = a.volumes.slice(0, 8).map(v => v.name).join(', ') + (n > 8 ? ` and ${n - 8} more` : '');
  const row = el('div', 'sub impacted', names + ' ');
  row.append(linkButton('Show volumes', `Show ${a.array}'s unprotected volumes in the Volumes view`, () => { showVolumesFor(a.array); searchFor('protection', 'unprotected'); }));
  what.append(line, row);
  if (a.stale) what.append(el('div', 'sub', `couldn't be read this round; as last read${a.asOf ? ` at ${new Date(a.asOf * 1000).toLocaleString()}` : ''} (stale)`));
  li.append(el('span', 'when', a.stale ? 'not read' : 'no schedule'), levelDot('warn', 'unprotected'), arrayButton(a.array), what);
  return li;
}

// A yyyy-mm-dd date as this browser writes dates (1/20/2027), the same day wherever the browser is.
const dayText = ymd => { const [y, m, d] = ymd.split('-').map(Number); return new Date(y, m - 1, d).toLocaleDateString(); };

// "Silenced: Partner array being moved, until 1/20/2027": the day asked for, as the server keeps it.
export const silenceText = s => `Silenced: ${s.reason}, until ${s.untilDate ? dayText(s.untilDate) : new Date(s.until * 1000).toLocaleDateString()}`;

// A date input's value (yyyy-mm-dd, this browser's calendar) for today plus some days.
function dateValue(days) {
  const d = new Date();
  d.setDate(d.getDate() + days);
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
}

// The collection the Silence dialog is for.
let silencing = null;

// Sends a silence request (set, or remove: true) to the server; throws with its answer when refused.
async function postSilence(body) {
  const res = await fetch('api/protection/silence', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
  if (!res.ok) throw new Error(await res.text() || `Server returned ${res.status}`);
  return res.json();
}

// Opens the Silence dialog for a collection: reason empty, until today (the date when it's opened; at most 90 days on).
function openSilenceDialog(c) {
  silencing = c;
  const dlg = /** @type {HTMLDialogElement} */ ($('silDialog'));
  $('silWhat').textContent = `${c.name} on ${c.array}${c.partner ? ` (replicating to ${c.partner})` : ''}: ${protectionText(c)}.`;
  const reason = /** @type {HTMLInputElement} */ ($('silReason'));
  const until = /** @type {HTMLInputElement} */ ($('silUntil'));
  reason.value = '';
  until.min = dateValue(0);
  until.max = dateValue(90);
  until.value = dateValue(0);
  $('silStatus').textContent = '';
  $('silStatus').className = 'sumstatus';
  dlg.showModal();
  reason.focus();
}

// Ends a collection's silence and redraws the list.
async function unsilence(c, button) {
  button.disabled = true;
  try {
    await postSilence({ array: c.array, collection: c.name, remove: true });
    await loadProtection(true);
  } catch (e) {
    button.disabled = false;
    showError(`Could not unsilence ${c.name}: ${e.message}`);
  }
}

// Wires up the Silence dialog: close, Cancel, a click on the backdrop, and saving (a reason is required).
export function initSilenceDialog() {
  const dlg = /** @type {HTMLDialogElement} */ ($('silDialog'));
  const close = () => dlg.close();
  $('silClose').addEventListener('click', close);
  $('silCancel').addEventListener('click', close);
  dlg.addEventListener('click', e => {
    const box = dlg.getBoundingClientRect();
    if (e.target === dlg && (e.clientX < box.left || e.clientX > box.right || e.clientY < box.top || e.clientY > box.bottom)) dlg.close();
  });
  $('silForm').addEventListener('submit', async e => {
    e.preventDefault();
    const c = silencing;
    if (!c) return;
    const reason = /** @type {HTMLInputElement} */ ($('silReason')).value.trim();
    const status = $('silStatus');
    if (!reason) { status.textContent = 'A reason is needed.'; status.className = 'sumstatus bad'; return; }
    const save = /** @type {HTMLButtonElement} */ ($('silSave'));
    save.disabled = true;
    try {
      // The day picked, and the end of it here: the silence runs to the end of that day where it was set.
      const day = /** @type {HTMLInputElement} */ ($('silUntil')).value;
      const [y, m, d] = day.split('-').map(Number);
      const untilAt = Math.floor(new Date(y, m - 1, d, 23, 59, 59).getTime() / 1000);
      await postSilence({ array: c.array, collection: c.name, reason, until: day, untilAt });
      dlg.close();
      await loadProtection(true);
    } catch (err) {
      status.textContent = err.message;
      status.className = 'sumstatus bad';
    } finally {
      save.disabled = false;
    }
  });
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
    p.unprotected = d.unprotected || [];
    p.loadedVersion = version;
  } catch (e) {
    p.collections = []; p.errors = []; p.unprotected = [];
    showError('Could not load protection: ' + e.message);
  }
  if (p.open) renderProtectionList();
}
