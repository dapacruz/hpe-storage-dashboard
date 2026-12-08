// Events panel.
import { $, arrows, days, el, escapeRe, eventWhen } from './format.js';
import { state } from './state.js';
import { compileFilter, inScope, passes, setColumnFilter } from './filters.js';
import { load, scrollBehavior, setOn, showError } from './main.js';

export function renderEventsHead() {
  const sum = state.events.summary;
  $('eventsCount').textContent = sum ? String(sum.last24h) : '0';
  $('eventsCount').title = 'Events in the last 24 hours';
  $('eventsSummary').textContent = sum && sum.latest
    ? `Latest ${eventWhen(sum.latest.t)} · ${sum.latest.array}: ${arrows(sum.latest.text)}`
    : 'No events yet';
  $('events').classList.toggle('open', state.events.open);
  $('eventsToggle').setAttribute('aria-expanded', String(state.events.open));
  for (const b of document.querySelectorAll('#events .events-tools button[data-days]')) setOn(b, Number(b.dataset.days) === state.events.days);
}

export function renderEventsList() {
  const ul = $('eventsList');
  ul.replaceChildren();
  const tf = compileFilter(state.events.text);
  const input = $('eventsFilter');
  input.classList.toggle('invalid', !!(tf && tf.error));
  input.title = tf && tf.error ? 'Invalid regex, matching literally: ' + tf.error
                               : 'Matches array, kind (status, capacity, alarm, hardware, performance), level and text. Prefix with ! to exclude.';
  const LEVEL_WORD = { crit: 'critical', warn: 'warning', ok: 'ok cleared recovered', info: 'info' };
  const scoped = state.events.list.filter(e => inScope(e.array));
  const list = tf ? scoped.filter(e => passes(tf, [e.array, e.kind, e.level, LEVEL_WORD[e.level], e.text])) : scoped;
  if (!list.length) {
    const why = tf && scoped.length ? ' matching the filter' : state.global && state.events.list.length ? ' for the filtered arrays' : '';
    ul.append(el('li', 'events-empty', `No events${why} in the last ${state.events.days === 1 ? '24 hours' : state.events.days + ' days'}.`));
    return;
  }
  for (const e of list) {
    const li = el('li');
    const who = el('button', 'who', e.array);
    who.type = 'button';
    who.title = 'Show only this array in the table';
    who.addEventListener('click', () => {
      setColumnFilter('name', '^' + escapeRe(e.array) + '$');
      document.querySelector('.card table').scrollIntoView({ behavior: scrollBehavior(), block: 'start' });
    });
    const what = el('span', 'what', arrows(e.text));
    what.title = `${e.kind} event`;
    li.append(el('span', 'when', eventWhen(e.t)), el('span', 'dot ' + e.level), who, what);
    ul.append(li);
  }
}

export async function loadEvents(force) {
  const ev = state.events;
  const version = ev.summary ? ev.summary.version : '0';
  // Fetched whether or not the panel is open, so opening it shows the list at once instead of waiting on the server.
  if (!force && ev.loadedVersion === version && ev.loadedDays === ev.days) return;
  try {
    const res = await fetch(`api/events?days=${ev.days}`, { cache: 'no-store', priority: force ? 'auto' : 'low' });
    if (!res.ok) throw new Error(`Server returned ${res.status}`);
    const d = await res.json();
    ev.list = d.events || [];
    ev.loadedVersion = version; ev.loadedDays = ev.days;
  } catch (e) {
    ev.list = [];
    showError('Could not load events: ' + e.message);
  }
  renderEventsList();
}

// ----- Fleet array-log panel -----
// Every array's kept log entries in one place. "By issue" groups entries by their message and shows which
// arrays report it (with count, first and last seen per array); "All entries" lists them newest first.
// Clicking an array name opens its detail panel with its log card filtered to that issue.
