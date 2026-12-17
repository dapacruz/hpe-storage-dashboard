// Table search. Plain text is one regex matched against every column (and the few details marked free, such as a
// volume's description), as it always was. A field term searches one field, a column or a detail that isn't a
// column: desc:exchange, !compression:on (rows that don't match), desc:"two words". A number field also takes a
// comparison of its value, with an optional unit: iops:>10000, lat:>2 (ms), size:>=2TiB, conns:0, lag:>6h. Field names are
// the column keys, their labels without spaces, and a few aliases; any unambiguous start of one works (descr:).
// Every term must match. A list under the box suggests field names as they're typed, then the values present (or
// a number field's examples).
import { $, el, escapeRe } from './format.js';
import { state } from './state.js';
import { VIEWS } from './columns.js';
import { compileFilter, passes } from './filters.js';
import { VOL_PAGE, renderRows } from './table.js';
import { renderMeta } from './tiles.js';

const slug = s => s.toLowerCase().replace(/[^a-z0-9]+/g, '');

// The searchable fields of a view: its columns, then its search-only details. names[0] is the one suggested.
const fieldCache = new Map();
export function searchFields(view = state.tview) {
  if (!fieldCache.has(view)) {
    const v = VIEWS[view];
    fieldCache.set(view, [...v.columns, ...v.fields].map(f => ({
      key: f.key, label: f.label, text: f.text, term: f.term, measure: f.measure, examples: f.examples || [], free: !!f.free, column: v.columns.includes(f),
      names: [...new Set([f.key.toLowerCase(), ...(f.aliases || []), slug(f.label)])]
    })));
  }
  return fieldCache.get(view);
}

// Edit distance, for "did you mean".
function distance(a, b) {
  const d = Array.from({ length: b.length + 1 }, (_, i) => i);
  for (let i = 1; i <= a.length; i++) {
    let prev = d[0]; d[0] = i;
    for (let j = 1; j <= b.length; j++) {
      const t = d[j];
      d[j] = Math.min(d[j] + 1, d[j - 1] + 1, prev + (a[i - 1] === b[j - 1] ? 0 : 1));
      prev = t;
    }
  }
  return d[b.length];
}

// A typed field name: a column key first, then any name, then the start of one.
export function resolveField(name, fields = searchFields()) {
  const n = name.toLowerCase();
  const byKey = fields.find(f => f.key.toLowerCase() === n);
  if (byKey) return { field: byKey };
  const exact = fields.filter(f => f.names.includes(n));
  if (exact.length === 1) return { field: exact[0] };
  const starts = exact.length ? exact : fields.filter(f => f.names.some(x => x.startsWith(n)));
  if (starts.length === 1) return { field: starts[0] };
  if (starts.length) return { error: `"${name}:" could be ${starts.map(f => f.names[0] + ':').join(', ')}` };
  let best = null, bestD = 3;
  for (const f of fields) for (const x of f.names) { const dd = distance(n, x); if (dd < bestD) { bestD = dd; best = f; } }
  return { error: `No field "${name}"` + (best ? `: did you mean ${best.names[0]}:?` : '. Press ↓ in the search box for the list.') };
}

// Splits the text at spaces outside quotes, keeping each piece's place in the text.
function tokenize(text) {
  const out = [];
  let i = 0;
  while (i < text.length) {
    while (i < text.length && /\s/.test(text[i])) i++;
    if (i >= text.length) break;
    const start = i;
    let quoted = false;
    while (i < text.length && (quoted || !/\s/.test(text[i]))) { if (text[i] === '"') quoted = !quoted; i++; }
    out.push({ raw: text.slice(start, i), start, end: i });
  }
  return out;
}

const FIELD_TERM = /^(!?)([a-z][a-z0-9_]*):(.*)$/is;

// ----- Number comparisons -----
// A number field's value: a comparison (> >= < <=), or a number alone (equal, to the decimals typed: size:2TiB
// finds 2.00 TiB), with an optional unit. Without a unit the number is in the field's unit: GiB for a volume's
// sizes, TiB for an array's, MiB/s for throughput, ms for latency. Binary units throughout (1 KiB = 1024 bytes);
// KB, MB, GB and TB are read as their binary twins, as the arrays' own UI does.
const KIB = 1024;
const byteUnits = Object.fromEntries([['b'], ['k', 'kb', 'kib'], ['m', 'mb', 'mib'], ['g', 'gb', 'gib'], ['t', 'tb', 'tib'], ['p', 'pb', 'pib']]
  .flatMap((names, power) => names.map(n => [n, KIB ** power])));
const UNITS = {
  bytes: byteUnits,
  rate: byteUnits,                                  // per second: MiB/s, MB/s and MBps are all MiB
  time: { us: 1, µs: 1, ms: 1000, s: 1e6 },         // latency is kept in microseconds
  count: { '': 1, k: 1000 },
  percent: { '': 1, '%': 1 },
  duration: { s: 1, m: 60, min: 60, h: 3600, d: 86400, w: 604800 }    // replication lag is kept in seconds
};
const UNIT_HELP = {
  bytes: u => `in ${u} unless a unit is given (MiB, GiB, TiB)`,
  rate: () => 'in MiB/s unless a unit is given (KiB, MiB, GiB)',
  time: () => 'in ms unless a unit is given (us, ms, s)',
  count: () => 'k for thousands',
  percent: () => 'in %',
  duration: () => 'in hours unless a unit is given (m, h, d)'
};
const COMPARE = /^(>=|<=|>|<|=)?\s*(\d+(?:\.\d+)?|\.\d+)\s*([a-zµ%]*)(?:\/s|ps)?$/i;

// A value typed for a number field: { test } when it's a comparison, { error } when it is one but its unit isn't
// known, null when it isn't one at all (then it's matched as text, e.g. freepct:critical).
export function numberTerm(value, field) {
  const m = field.measure, x = COMPARE.exec(value.trim());
  if (!m || !x) return null;
  const [, op = '=', num, unitText] = x;
  const unit = unitText.toLowerCase();
  let get = m.get, factor;
  if (!unit && m.count) { get = m.count; factor = 1; }   // Snapshots: a number alone counts them
  else {
    factor = unit ? UNITS[m.kind][unit] : (m.unit ? UNITS[m.kind][m.unit.toLowerCase()] : 1);
    if (factor == null) return { error: `${field.names[0]}: "${unitText}" isn't a unit here; ${field.label} is ${UNIT_HELP[m.kind](m.unit)}` };
  }
  const target = Number(num) * factor;
  const decimals = (num.split('.')[1] || '').length, scale = 10 ** decimals;
  const compare = {
    '>': v => v > target, '>=': v => v >= target, '<': v => v < target, '<=': v => v <= target,
    '=': v => Math.round(v / factor * scale) === Math.round(Number(num) * scale)
  }[op];
  return { test: r => { const v = get(r); return v != null && Number.isFinite(Number(v)) && compare(Number(v)); } };
}
// A level typed for a field that has one (freepct:warning, or its start: freepct:crit; lag:warning): rows at that
// level now, not rows whose forecast merely mentions it ("Warning in 12 days").
const LEVELS = ['ok', 'warning', 'critical'];
export function levelTerm(value, field) {
  const v = value.trim().toLowerCase();
  const level = field.measure?.level && v && LEVELS.find(x => x.startsWith(v));
  return level ? { test: r => field.measure.level(r) === level } : null;
}
const unquote = s => s.startsWith('"') ? s.slice(1, s.endsWith('"') && s.length > 1 ? -1 : undefined) : s;

// The search as typed: { text, free, terms, error }, or null when there's nothing to filter by. Text without any
// field term stays one regex, inner spaces and all, as before field terms existed (spaces around it are dropped). A term naming no field is
// reported and searched as plain text.
export function parseSearch(text, view = state.tview) {
  if (!text || !text.trim()) return null;
  const fields = searchFields(view);
  const tokens = tokenize(text);
  const terms = [], free = [], errors = [];
  let fieldTerms = 0;
  for (const t of tokens) {
    const m = FIELD_TERM.exec(t.raw);
    if (!m) { free.push(t.raw); continue; }
    const r = resolveField(m[2], fields);
    if (!r.field) { errors.push(r.error); free.push(t.raw); continue; }
    fieldTerms++;
    const value = unquote(m[3]);
    const n = r.field.term?.(value) || levelTerm(value, r.field) || numberTerm(value, r.field);
    if (n?.test) { terms.push({ field: r.field, test: n.test, negate: !!m[1], start: t.start, end: t.end }); continue; }
    if (n?.error) errors.push(n.error);
    const f = compileFilter(value);
    if (!f) continue;                               // "desc:" while typing: no filter yet
    if (m[1]) f.negate = !f.negate;
    if (f.error) errors.push(`${r.field.names[0]}: invalid regex, matching literally: ${f.error}`);
    terms.push({ field: r.field, filter: f, start: t.start, end: t.end });
  }
  const freeFilter = compileFilter(fieldTerms || errors.length ? free.join(' ') : text.trim());
  if (freeFilter?.error) errors.push('Invalid regex, matching literally: ' + freeFilter.error);
  if (!freeFilter && !terms.length) return errors.length ? { text, free: null, terms, error: errors.join(' · ') } : null;
  return { text, free: freeFilter, terms, error: errors.length ? errors.join(' · ') : null };
}

export function searchPasses(q, r) {
  if (q.free && !passes(q.free, searchFields().filter(f => f.column || f.free).flatMap(f => f.text(r)))) return false;
  return q.terms.every(t => t.test ? t.test(r) !== t.negate : passes(t.filter, t.field.text(r)));
}

// ----- The search box -----

const describeFields = () => {
  const fields = searchFields();
  const cols = fields.filter(f => f.column).map(f => f.names[0]);
  const more = fields.filter(f => !f.column).map(f => f.names[0]);
  const freeExtra = fields.filter(f => !f.column && f.free).map(f => f.label.toLowerCase());
  return 'Plain text: a case-insensitive regex across all columns' + (freeExtra.length ? ` and the ${freeExtra.join(', ')}` : '') + '.\n' +
    'field:text searches one field, e.g. ' + (state.tview === 'volumes' ? 'desc:exchange' : 'version:6.1') +
    '; quote text with spaces; several terms must all match.\n' +
    'Number fields compare: ' + (state.tview === 'volumes' ? 'iops:>10000, lat:>2 (ms), size:>=2TiB, conns:0' : 'iops:>10000, lat:>2 (ms), free:<50 (TiB)') + '.\n' +
    'Prefix with ! to exclude: !text, !field:text.\n' +
    `Columns: ${cols.join(', ')}.\n` + (more.length ? `Details: ${more.join(', ')}.\n` : '') + 'Press ↓ for the field list.';
};

// Reads the box's text into state.search, and shows its errors and the field help on the box (for the current
// view: switching views calls this too).
export function syncSearch() {
  const box = $('filter');
  state.search = parseSearch(box.value);
  box.classList.toggle('invalid', !!state.search?.error);
  box.title = (state.search?.error ? state.search.error + '\n\n' : '') + describeFields();
  box.placeholder = state.tview === 'volumes' ? 'Search, or field:text, e.g. desc:exchange…' : 'Search, or field:text, e.g. version:6.1…';
}

// Applies the box's text: the table and the count follow.
export function applySearch() {
  syncSearch();
  state.volLimit = VOL_PAGE;
  renderRows(); renderMeta();
}

// The text that searches a field for one value: exact (anchored) only when the value is part of another of the
// field's values, so volcoll-1 doesn't also find volcoll-10. Quoted when it has spaces.
export function termFor(field, value) {
  const others = distinctValues(field).map(x => x.value.toLowerCase());
  const low = value.toLowerCase();
  let v = escapeRe(value);
  if (others.some(o => o !== low && o.includes(low))) v = '^' + v + '$';
  return `${field.names[0]}:${/\s/.test(v) ? `"${v}"` : v}`;
}

// Searches one field for a value, as clicking a detail's search button does: replaces any term on that field,
// keeps the rest.
export function searchFor(key, value) {
  const field = searchFields().find(f => f.key === key);
  if (!field) return;
  const box = $('filter');
  const q = parseSearch(box.value);
  let text = box.value;
  for (const t of [...(q?.terms || [])].reverse()) if (t.field === field) text = text.slice(0, t.start) + text.slice(t.end);
  text = (text.trim().replace(/\s+/g, ' ') + ' ' + termFor(field, value)).trim();
  box.value = text;
  applySearch();
  box.classList.add('flash');
  setTimeout(() => box.classList.remove('flash'), 900);
}

// The values a field holds across the view's rows, most common first.
function distinctValues(field) {
  const rows = state.tview === 'volumes' ? state.vol.rows : state.rows;
  const counts = new Map();
  for (const r of rows) {
    const t = field.text(r)[0];
    if (t == null || t === '' || t === '—') continue;
    const s = String(t);
    counts.set(s, (counts.get(s) || 0) + 1);
  }
  return [...counts].map(([value, count]) => ({ value, count }))
    .sort((a, b) => b.count - a.count || a.value.localeCompare(b.value));
}

// ----- Suggestions -----
// A list under the box (a manual popover, so the card's clipping doesn't cut it off and focus stays in the box).
// While a field name is typed it offers matching fields; after "name:" the values present. ↓/↑ move, Enter or
// Tab picks, Esc closes; nothing is picked unless chosen, so Enter alone never changes the search.

let items = [], active = -1, forced = false;

function tokenAtCaret(box) {
  const caret = box.selectionStart ?? box.value.length;
  const t = tokenize(box.value).find(x => x.start <= caret && caret <= x.end);
  return t || { raw: '', start: caret, end: caret };
}

function suggestionsFor(box) {
  const tok = tokenAtCaret(box);
  const m = FIELD_TERM.exec(tok.raw);
  if (m) {
    const r = resolveField(m[2]);
    if (!r.field) return { note: r.error };
    const meas = r.field.measure;
    if (meas) {
      // A number field: how to compare it, a problem with what's typed so far, and its examples.
      const problem = numberTerm(unquote(m[3]), r.field)?.error;
      const how = meas.count ? 'a number alone counts snapshots; with a unit (GiB, TiB) it compares snapshot usage'
                             : UNIT_HELP[meas.kind](meas.unit);
      return {
        note: problem || `Compare with > >= < <= or a number alone; ${how}.` +
          (meas.level ? ' ok, warning or critical: the level it is at now.' : '') + ' Text works too.',
        list: r.field.examples.map(([term, what]) => ({ label: term, hint: what, apply: () => replaceToken(box, tok, m[1] + term + ' ') }))
      };
    }
    const typed = unquote(m[3]).replace(/^!/, '').toLowerCase();
    const list = distinctValues(r.field).filter(x => x.value.toLowerCase().includes(typed)).slice(0, 10);
    return {
      note: list.length ? null : `No ${r.field.label.toLowerCase()} value contains "${typed}"`,
      list: list.map(x => ({
        label: x.value, hint: `${x.count} row${x.count === 1 ? '' : 's'}`,
        apply: () => replaceToken(box, tok, m[1] + termFor(r.field, x.value) + ' ')
      }))
    };
  }
  const w = /^(!?)([a-z][a-z0-9_]*)?$/i.exec(tok.raw);
  if (!w || (!w[2] && !forced)) return null;
  const n = (w[2] || '').toLowerCase();
  const list = searchFields().filter(f => !n || f.names.some(x => x.startsWith(n)));
  if (!list.length) return null;
  return {
    note: n ? null : 'Search one field: pick it, then type or pick a value',
    list: list.slice(0, forced && !n ? 50 : 8).map(f => ({
      label: f.names[0] + ':', hint: f.label + (f.column ? '' : ' (detail)'),
      apply: () => { replaceToken(box, tok, w[1] + f.names[0] + ':'); forced = false; }
    }))
  };
}

function replaceToken(box, tok, text) {
  box.value = box.value.slice(0, tok.start) + text + box.value.slice(tok.end);
  const caret = tok.start + text.length;
  box.setSelectionRange(caret, caret);
  applySearch();
}

function hideSuggestions() {
  const pop = $('searchSuggest');
  if (pop.matches(':popover-open')) pop.hidePopover();
  $('filter').setAttribute('aria-expanded', 'false');
  $('filter').removeAttribute('aria-activedescendant');
  items = []; active = -1; forced = false;
}

function showSuggestions(box) {
  const s = document.activeElement === box ? suggestionsFor(box) : null;
  if (!s || (!s.note && !s.list?.length)) { hideSuggestions(); return; }
  const pop = $('searchSuggest');
  pop.replaceChildren();
  items = s.list || [];
  active = -1;
  if (s.note) pop.append(el('div', 'suggest-note', s.note));
  items.forEach((it, i) => {
    const row = el('div', 'suggest-item');
    row.id = 'suggest-' + i;
    row.setAttribute('role', 'option');
    row.append(el('span', 'suggest-label', it.label), el('span', 'suggest-hint', it.hint));
    row.addEventListener('pointerdown', e => { e.preventDefault(); it.apply(); showSuggestions(box); });
    pop.append(row);
  });
  if (!pop.matches(':popover-open')) pop.showPopover();
  const r = box.getBoundingClientRect();
  pop.style.left = (r.left + window.scrollX) + 'px';
  pop.style.top = (r.bottom + window.scrollY + 4) + 'px';
  pop.style.minWidth = r.width + 'px';
  box.setAttribute('aria-expanded', 'true');
}

function highlight(i) {
  const rows = [...$('searchSuggest').querySelectorAll('.suggest-item')];
  active = (i + rows.length) % rows.length;
  rows.forEach((row, k) => row.setAttribute('aria-selected', String(k === active)));
  rows[active].scrollIntoView({ block: 'nearest' });
  $('filter').setAttribute('aria-activedescendant', rows[active].id);
}

export function wireSearchBox() {
  const box = $('filter');
  syncSearch();
  const open = () => $('searchSuggest').matches(':popover-open');
  box.addEventListener('keydown', e => {
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
      if (!open() || !items.length) { forced = true; showSuggestions(box); if (items.length) highlight(0); }
      else highlight(active + (e.key === 'ArrowDown' ? 1 : -1));
      e.preventDefault();
    } else if ((e.key === 'Enter' || e.key === 'Tab') && open() && active >= 0) {
      e.preventDefault();
      items[active].apply();
      showSuggestions(box);
    } else if (e.key === 'Escape' && open()) {
      e.stopImmediatePropagation();                 // the box's own Escape clears it: the first one only closes the list
      e.preventDefault();
      hideSuggestions();
    }
  });
  box.addEventListener('input', () => { applySearch(); showSuggestions(box); });
  box.addEventListener('click', () => showSuggestions(box));
  box.addEventListener('keyup', e => { if (['ArrowLeft', 'ArrowRight', 'Home', 'End'].includes(e.key)) showSuggestions(box); });
  box.addEventListener('blur', hideSuggestions);
  box.addEventListener('keydown', e => { if (e.key === 'Escape') { box.value = ''; applySearch(); } });
  window.addEventListener('resize', hideSuggestions);
}
