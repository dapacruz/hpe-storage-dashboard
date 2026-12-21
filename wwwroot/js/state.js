// The page state: one object every module reads and updates.

export const state = {
  rows: [], fleet: null, spikes: [], sparks: null, spikeFactor: 3, collecting: false, generatedAt: null, refreshMinutes: 0, lastPayload: null, forecastMinHours: 24,
  thresholds: { warning: 15, critical: 10 }, forecastDays: 30,
  sort: [{ key: 'name', dir: 1 }],     // ordered sort levels; default: Array ascending
  search: null,                        // table search { text, free, terms, error } (search.js)
  colFilters: {},                      // key -> { text, re, error }
  global: null,                        // global array filter { text, re, negate, error }: table, Alarms, Protection, Events, Logs, Performance
  hiddenCols: new Set(),               // table columns turned off in the Columns menu (saved in localStorage)
  colOrder: [],                        // table column keys in display order (saved in localStorage)
  tview: 'arrays',                     // table view: arrays | volumes (saved in localStorage)
  viewState: {},                       // the other view's sort, filters, columns and search while it's not shown
  vol: { version: null, loadedVersion: null, rows: [], byArray: new Map(), loaded: false, loading: false, error: null },
  volLimit: 200,                       // volume rows drawn; "Show more" adds another page
  rowByName: new Map(),
  tileFilter: null,                    // summary tile clicked to filter the table: online|down|warning|critical|alarms
  openFilter: null,                    // column key whose popover is open
  events: { summary: null, list: [], kinds: [], days: 1, open: false, loadedVersion: null, loadedDays: null, text: '' },
  // Active alarms panel: built from the status payload (each array's current alarms), so it needs no fetch of its own.
  alarms: { open: false, text: '', hideAcked: false },
  // Protection panel: counts and version from the status payload, collections fetched from /api/protection.
  // silenceDates: the server's today, default and latest until for the Silence dialog.
  protection: { summary: null, open: false, collections: [], errors: [], thresholds: null, silenceDates: null, loadedVersion: null },
  // Fleet array-log panel: range, view, text filter, fetched entries, expanded issues.
  alogs: { summary: null, open: false, days: 7, view: 'issues', text: '', entries: [], arrays: [], loadedKey: null, expanded: new Set() },
  // Performance heatmap panel: metric, range, coloring, row order, fetched data.
  perf: { open: false, view: 'heatmap', metric: 'latency', hours: 24, mode: 'normal', sort: 'name', highlight: [], log: false, split: false, text: '', data: null, loadedKey: null, version: 0 },
  detail: { name: null, pending: null, cache: {}, series: {}, hours: 24 },   // expanded row, fetched /api/detail and /api/perfseries data
  vdetail: null, vdetailHours: 24, vpending: null,                       // the expanded volume in the Volumes view (array|name)
  detailMinutes: 30,
  logsVersion: '',
  logView: { days: 1, text: '', focus: null, name: null }   // array-log card: range, text filter, focused issue
};
// The array-log card's range. Saved as hpeDashLogDays before it was renamed (too close to the Logs panel's
// hpeDashLogsDays): read from there until the card is next changed, which moves it.
try {
  const d = Number(localStorage.getItem('hpeDashDetailLogDays') ?? localStorage.getItem('hpeDashLogDays'));
  if ([1, 7, 30].includes(d)) state.logView.days = d;
} catch { /* ignore */ }
