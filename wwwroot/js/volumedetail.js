// A volume's expanded details in the Volumes view: everything the columns show (so a hidden column's value is
// still here) and more: where it lives and its settings, capacity, the last 5 minutes' performance and its
// history (the same stacked charts as an array's: IOPS, throughput, latency and queue depth, read and write,
// 24 hours, 7 days or 30 days, from /api/volumeseries).
import { durationText, el, iopsText, latText, onOff, qdOf, qdText, rate, size, stamp } from './format.js';
import { state } from './state.js';
import { COLUMNS, volEncryption, volFree, volFreePct, volFreeSev, volProtection, volReplication, volStale, volUsed } from './columns.js';
import { closeDetails, renderRows, rowAnim, showArray, untilLoaded } from './table.js';
import { bigChart, dcard, kv, perfSeriesCard } from './detail.js';

// The server's key for a volume (Get-VolumeKey in Volumes.ps1).
export const volumeKey = v => `${v.Array}|${v.Name}`;

// Chart data per volume and range, fetched when a volume is opened or its range switched.
const seriesCache = new Map();
const seriesKey = (v, hours) => `${volumeKey(v)}|${hours}`;

const inFlight = new Map();
export function loadVolumeSeries(v, hours) {
  const k = seriesKey(v, hours);
  if (inFlight.has(k)) return inFlight.get(k);
  const p = fetchVolumeSeries(v, hours, k).finally(() => inFlight.delete(k));
  inFlight.set(k, p);
  return p;
}

// Hovering a volume row fetches its charts ahead of a click, so the details usually open at once.
let hoverTimer = 0;
export function prefetchVolumeSeries(v) {
  clearTimeout(hoverTimer);
  if (seriesCache.has(seriesKey(v, state.vdetailHours))) return;
  hoverTimer = setTimeout(() => loadVolumeSeries(v, state.vdetailHours), 150);
}
export const cancelPrefetch = () => clearTimeout(hoverTimer);

async function fetchVolumeSeries(v, hours, k) {
  try {
    const res = await fetch(`api/volumeseries?array=${encodeURIComponent(v.Array)}&name=${encodeURIComponent(v.Name)}&hours=${hours}`,
                            { cache: 'no-store' });
    if (res.status === 404) seriesCache.set(k, { data: { points: [] }, error: null });
    else if (!res.ok) throw new Error(`Server returned ${res.status}: ${await res.text()}`);
    else seriesCache.set(k, { data: await res.json(), error: null });
  } catch (e) {
    seriesCache.set(k, { data: null, error: e.message });
  }
  if (state.vdetail === volumeKey(v)) renderRows();
}

let opening = 0;
export async function toggleVolumeDetail(v) {
  const key = volumeKey(v);
  if (state.vdetail === key) {
    closeDetails(() => { if (state.vdetail === key) { state.vdetail = null; renderRows(); } });
    return;
  }
  // Fetch the charts first (see untilLoaded). The row shows it's loading meanwhile (usually not at all: hovering
  // the row has already fetched them).
  const ticket = ++opening;
  const cached = seriesCache.has(seriesKey(v, state.vdetailHours));
  const load = loadVolumeSeries(v, state.vdetailHours);
  if (!cached) {
    // Marks the row in place: re-rendering 200 rows just to show this would itself be the lag.
    state.vpending = key;
    document.querySelector(`#rows tr[data-vkey="${CSS.escape(key)}"]`)?.classList.add('loading');
    await untilLoaded(load);
    if (state.vpending === key) state.vpending = null;
    if (ticket !== opening) return;
  }
  state.vdetail = key;
  rowAnim.opening = 'v|' + key;
  renderRows();
}

// The open volume's charts follow new data: called when the volume list is reloaded.
export function refreshVolumeSeries() {
  if (!state.vdetail) return;
  const v = state.vol.rows.find(x => volumeKey(x) === state.vdetail);
  if (v) loadVolumeSeries(v, state.vdetailHours);
}

// The history is 15- or 30-minute averages, so its last point rarely equals the table's figures, which are the
// latest reading. That reading is added as the charts' last point, so the right edge matches the row; its
// tooltip says it's the latest reading and gives its own time.
function withLatest(cached, v) {
  const pts = cached?.data?.points;
  if (!pts?.length || v.ReadIops == null || v.Online === false || !v.At) return cached;
  const at = v.At / 1000;
  const t = Math.max(at, pts[pts.length - 1][0]);
  const p = [t, v.ReadIops, v.WriteIops ?? 0, v.ReadThroughput, v.WriteThroughput ?? 0, v.ReadLatency, v.WriteLatency];
  return { ...cached, data: { ...cached.data, points: [...pts, p], latest: { at }, end: Math.max(cached.data.end, t) } };
}

export function volumeDetailRow(v) {
  const tr = el('tr', 'detail-row vdetail-row');
  const td = el('td');
  td.colSpan = COLUMNS.length;
  tr.append(td);
  const wrap = el('div', 'detail');
  const at = v.At;

  // Performance history: the arrays' stacked charts.
  const perf = perfSeriesCard({
    hours: state.vdetailHours,
    setHours: h => { state.vdetailHours = h; loadVolumeSeries(v, h); },
    cached: withLatest(seriesCache.get(seriesKey(v, state.vdetailHours)), v),
    empty: 'Collecting: the volume\'s history fills in as rounds run (15-minute points for 24 hours, 30-minute for 7 days, 2-hour for 30 days).'
  });
  // The latest reading, as in the table's IOPS, Throughput, Latency and Queue depth columns, read and write apart.
  const rw = (fmt, all, r, w) => all == null ? null : `${fmt(all)} · R ${fmt(r)} · W ${fmt(w)}`;
  const num = fmt => n => n == null ? '—' : fmt(n);
  const s = v.spark;
  const now = kv([
    ['IOPS', rw(num(iopsText), s.iopsNow, v.ReadIops, v.WriteIops)],
    ['Throughput', rw(num(rate), s.tpNow, v.ReadThroughput, v.WriteThroughput)],
    ['Latency', rw(latText, s.latNow, v.ReadLatency, v.WriteLatency)],
    ['Queue depth', rw(qdText, s.qdNow, qdOf(v.ReadIops, v.ReadLatency), qdOf(v.WriteIops, v.WriteLatency))]
  ]);
  perf.querySelector('.phist-head').after(el('div', 'sub', 'Last 5 minutes'), now);

  // Capacity
  const cap = dcard('Capacity', 'cap-' + (volFreeSev(v) || 'ok'));
  const fp = volFreePct(v);
  if (fp != null) {
    const bar = el('div', 'bar vcap');
    const fill = el('span');
    fill.style.width = Math.min(100, Math.max(0, 100 - fp)) + '%';
    bar.append(fill);
    cap.append(bar);
  }
  // Used space over time, like an array's: the table's sparkline, larger. Its points are offsets from the start
  // of the kept history, so they're anchored to end at the latest reading for the date labels.
  const ut = v.UsedTrend;
  if (ut) {
    const last = ut.Points[ut.Points.length - 1][0];
    const end = v.At ? v.At / 1000 : Date.now() / 1000;
    const chart = bigChart(ut.Points.map(([t, b]) => [t - last + end, b]));
    if (chart) cap.append(el('div', 'sub', 'Volume usage over time'), chart);
  }
  const free = volFree(v);
  const used = volUsed(v);
  cap.append(kv([
    ['Size', v.SizeBytes != null ? size(v.SizeBytes) : '—'],
    ['Volume limit', v.LimitPercent != null ? `${v.LimitPercent}% of size` +
      (v.LimitPercent < 100 && v.SizeBytes > 0 ? ` (${size(v.SizeBytes * v.LimitPercent / 100)})` : '') : null,
     ['limit', v.LimitPercent != null ? v.LimitPercent + '%' : null]],
    ['Volume usage', used != null ? `${size(used)}${v.SizeBytes > 0 ? ` (${(used / v.SizeBytes * 100).toFixed(0)}% used)` : ''}` : '—'],
    ['Free', free != null ? `${size(free)} (${fp.toFixed(1)}%)` : '—'],
    ['Snapshot usage', v.SnapBytes != null ? size(v.SnapBytes) : null],
    ['Snapshots', v.Snaps ?? null],
    ['Total usage', v.UsedBytes != null ? size(v.UsedBytes) : '—'],
    ['Compression', onOff(v.Compression), ['compression', onOff(v.Compression)]],
    ['Deduplication', onOff(v.Dedupe), ['dedupe', onOff(v.Dedupe)]]
  ]));
  cap.append(el('div', 'sub', 'As the array shows them: volume and snapshot usage before compression; total usage ' +
    'is what the volume and its snapshots take up on the array, after compression.'));

  // Where it lives
  const about = dcard('Volume');
  const arrayLink = el('button', 'linkbtn plain', v.Array);
  arrayLink.type = 'button';
  arrayLink.title = `Show ${v.Array} in the Arrays view`;
  arrayLink.addEventListener('click', () => showArray(v.Array));
  const dl = kv([
    ['State', (v.Online === false ? 'Offline' : v.Online === true ? 'Online' : 'Unknown') +
      (volStale(v) ? ' (last known: the array wasn\'t read this round)' : '')],
    ['Description', v.Description, ['description', v.Description]],
    ['Pool', v.Pool, ['pool', v.Pool]], ['Folder', v.Folder, ['folder', v.Folder]],
    ['Performance policy', v.Policy, ['policy', v.Policy]],
    ['Encryption', volEncryption(v), ['enc', volEncryption(v)]],
    ['Serial number', v.Serial, ['serial', v.Serial]],
    ['Volume collection', v.Collection, ['volcoll', v.Collection]],
    ['Replication', v.ReplicationRole === 'no_replication' ? 'None' : volReplication(v)],
    ['Replication partner', v.ReplicationPartner, ['partner', v.ReplicationPartner]],
    ['Protection', volProtection(v) && (volProtection(v) + (v.ReplicationLag != null ? `, lag ${durationText(v.ReplicationLag)}` : '')),
      ['protection', volProtection(v)]],
    ['Connections', v.Connections ?? null],
    [v.Target?.startsWith('iqn.') ? 'Target IQN' : 'Target', v.Target, ['target', v.Target]],
    ['Read', at ? stamp(at) : null]
  ]);
  const arrayRow = [el('dt', '', 'Array'), el('dd')];
  arrayRow[1].append(arrayLink);
  dl.prepend(...arrayRow);
  about.append(dl);
  // Volume top left, Capacity top right, Performance history across the bottom.
  wrap.append(about, cap, perf);

  td.append(wrap);
  return tr;
}
