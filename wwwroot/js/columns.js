// Table columns for both views (Arrays, Volumes), CSV export, column order and visibility.
import { $, SEV_RANK, STATUS_LABEL, TIB, countedAlarms, durationText, el, forecastInfo, hwSev, iopsText, latText, onOff, pctText, qdText, rate, rowSev, size, tib, trendInfo } from './format.js';
import { state } from './state.js';
import { visibleRows } from './filters.js';
import { render } from './main.js';

// One entry per column, in the default order; a new column needs an entry here and its cell in table.js.
// measure (number columns): the value a number search compares (iops:>10000; see search.js), its kind and the
// unit a number without one is in; count, for Snapshots, is what a number without a unit compares instead;
// level, for Free %, is the capacity level that freepct:warning (ok, warning, critical) matches exactly.
// examples: field searches and what they find, offered in the search suggestions.
// sort: value to order by. text: what a regex filter on that column is tested against (what you see, plus
// the status/severity words so "critical" or "unreach" work on Status and Free %). csv: the CSV export's
// [header, value] pairs for it (see exportCsv); csvAlways: exported even while the column is hidden.
export const ARRAY_COLUMNS = [
  { key: 'status',   label: 'Status',
    sort: r => SEV_RANK[rowSev(r)] * 1000 + (r.FreePercent ?? 999), text: r => [STATUS_LABEL[r.Status] || r.Status, r.Status, r.Severity, r.DataStale ? 'stale' : '',
                r.AlarmCount ? `alarm ${r.AlarmSeverity}` : '', hwSev(r) !== 'ok' ? `hardware ${hwSev(r)}` : ''],
    csv: r => [['Status', (STATUS_LABEL[r.Status] || r.Status) + (r.DataStale ? ' (last-known data)' : '')],
               ['Message', r.Message || ''], ['Active alarms', r.AlarmCount || 0], ['Alarm severity', r.AlarmSeverity || ''],
               ['Hardware', r.Hardware ? hwSev(r) : ''],
               ['Hardware problems', r.Hardware && r.Hardware.Problems ? r.Hardware.Problems.map(p => `${p.Component}: ${p.Text}`).join('; ') : ''],
               ['Ping avg (ms)', r.PingMs ?? '']] },
  { key: 'name',     label: 'Array',    sort: r => r.Name.toLowerCase(),             text: r => [r.Name],
    csv: r => [['Array', r.Name], ['Console URL', r.ConsoleUrl || '']] },
  { key: 'ip',       label: 'Management IP', csvAlways: true, sort: r => ipKey(r.IpAddress),        text: r => [r.IpAddress || '—'],
    csv: r => [['Management IP', r.IpAddress || '']] },
  { key: 'model',    label: 'Model',    sort: r => (r.Model || '').toLowerCase(),     text: r => [r.Model || '—', r.Family],
    csv: r => [['Model', r.Model || ''], ['PowerShell ArrayType', r.Family || '']] },
  { key: 'group',    label: 'Group',    sort: r => (r.GroupName || '').toLowerCase(), text: r => [r.GroupName || '—'],
    csv: r => [['Group', r.GroupName || '']] },
  { key: 'version',  label: 'Version',  sort: r => versionKey(r.Version),         text: r => [r.Version || '—'],
    csv: r => [['Version', r.Version || '']] },
  { key: 'capacity', label: 'Capacity', num: true,
    measure: { kind: 'bytes', unit: 'TiB', get: r => r.CapacityBytes }, examples: [['capacity:>=500', '500 TiB or more']],
    sort: r => r.CapacityBytes ?? -1, text: r => [tib(r.CapacityBytes)],
    csv: r => [['Capacity (TiB)', r.CapacityBytes != null ? (r.CapacityBytes / TIB).toFixed(2) : '']] },
  { key: 'used',     label: 'Used',     num: true,
    measure: { kind: 'bytes', unit: 'TiB', get: r => r.UsedBytes }, examples: [['used:>200', 'over 200 TiB used']],
    sort: r => r.UsedBytes ?? -1, text: r => [tib(r.UsedBytes), trendInfo(r)?.text],
    csv: r => [['Used (TiB)', r.UsedBytes != null ? (r.UsedBytes / TIB).toFixed(2) : ''],
               ['Used change', trendInfo(r)?.text || '']] },
  { key: 'free',     label: 'Free',     num: true,
    measure: { kind: 'bytes', unit: 'TiB', get: r => r.FreeBytes }, examples: [['free:<50', 'under 50 TiB free']],
    sort: r => r.FreeBytes ?? -1, text: r => [tib(r.FreeBytes)],
    csv: r => [['Free (TiB)', r.FreeBytes != null ? (r.FreeBytes / TIB).toFixed(2) : '']] },
  { key: 'freePct',  label: 'Free %',   num: true,
    measure: { kind: 'percent', get: r => r.FreePercent, level: r => r.Status !== 'Checking' && r.FreePercent != null ? r.Severity : '' },
    examples: [['freepct:<20', 'under 20% free'], ['freepct:warning', 'at the warning level now'], ['freepct:critical', 'at the critical level now']],
    sort: r => r.FreePercent ?? 999, text: r => [pctText(r), r.Severity, forecastInfo(r)?.text],
    csv: r => [['Free %', r.FreePercent ?? ''], ['Capacity level', r.Severity && r.Status !== 'Checking' && r.FreePercent != null ? r.Severity : ''],
               ['Forecast', forecastInfo(r)?.text || '']] },
  { key: 'vols',     label: 'Volumes',  num: true,
    measure: { kind: 'count', get: r => volCountOf(r)?.count }, examples: [['vols:>100', 'over 100 volumes'], ['vols:offline', 'with offline volumes']],
    sort: r => volCountOf(r)?.count ?? -1, text: r => { const c = volCountOf(r); return c ? [String(c.count), c.offline ? `${c.offline} offline` : ''] : ['—']; },
    csv: r => [['Volumes', volCountOf(r)?.count ?? ''], ['Volumes offline', volCountOf(r)?.offline ?? '']] },
  { key: 'iops',     label: 'IOPS',     num: true,
    measure: { kind: 'count', get: r => sparkOf(r)?.iopsNow }, examples: [['iops:>10000', 'over 10,000 IOPS'], ['iops:<100', 'under 100 IOPS']],
    sort: r => sparkOf(r)?.iopsNow ?? -1, text: r => [sparkOf(r)?.iopsNow != null ? iopsText(sparkOf(r).iopsNow) : '—'],
    csv: r => [['IOPS', sparkOf(r)?.iopsNow != null ? Math.round(sparkOf(r).iopsNow) : '']] },
  { key: 'tp',       label: 'Throughput', num: true,
    measure: { kind: 'rate', unit: 'MiB', get: r => sparkOf(r)?.tpNow }, examples: [['tp:>500', 'over 500 MiB/s'], ['tp:>=1GiB', '1 GiB/s or more']],
    sort: r => sparkOf(r)?.tpNow ?? -1, text: r => [sparkOf(r)?.tpNow != null ? rate(sparkOf(r).tpNow) : '—'],
    csv: r => [['Throughput (MiB/s)', sparkOf(r)?.tpNow != null ? (sparkOf(r).tpNow / 1048576).toFixed(1) : '']] },
  { key: 'lat',      label: 'Latency',  num: true,
    measure: { kind: 'time', unit: 'ms', get: r => sparkOf(r)?.latNow }, examples: [['lat:>2', 'over 2 ms'], ['lat:<500us', 'under 0.5 ms']],
    sort: r => sparkOf(r)?.latNow ?? -1, text: r => [sparkOf(r)?.latNow != null ? latText(sparkOf(r).latNow) : '—'],
    csv: r => [['Latency (ms)', sparkOf(r)?.latNow != null ? (sparkOf(r).latNow / 1000).toFixed(2) : '']] },
  { key: 'qd',       label: 'Queue depth', num: true,
    measure: { kind: 'count', get: r => sparkOf(r)?.qdNow }, examples: [['qd:>=1', '1 or more outstanding I/Os']],
    sort: r => sparkOf(r)?.qdNow ?? -1, text: r => [qdText(sparkOf(r)?.qdNow)],
    csv: r => [['Queue depth', sparkOf(r)?.qdNow != null ? sparkOf(r).qdNow.toFixed(2) : '']] }
];

// Sorts addresses numerically (10.0.0.9 before 10.0.0.10); no address last, anything that isn't dotted-quad by text.
export const ipKey = ip => !ip ? '~' : /^\d+(\.\d+){3}$/.test(ip) ? ip.split('.').map(n => n.padStart(3, '0')).join('.') : ip.toLowerCase();

export const SPARK_COLS = new Set(['lat', 'iops', 'tp', 'qd']);

// NimbleOS versions look like 6.1.2.700-1069734-opt. The table shows the release (before the first '-'); it
// sorts by each number in turn, so 6.1.10 comes after 6.1.9, and arrays with no version last.
export const versionShort = v => v ? String(v).split('-')[0] : '—';
export const versionKey = v => v ? String(v).split('-')[0].split('.').map(n => String(parseInt(n, 10) || 0).padStart(6, '0')).join('.') : '~';

// Volume rows carry their own sparkline data; array rows look theirs up in the status payload.
export const sparkOf = r => r.isVolume ? r.spark : state.sparks ? state.sparks[r.Name] : null;

export const volCountOf = r => state.vol.byArray.get(r.Name) ??
  (r.VolumeCount != null ? { count: r.VolumeCount, offline: r.VolumeOffline || 0 } : null);

// ----- Volumes view -----
// The same table, one row per volume across every array. Rows come from /api/volumes (fetched in the
// background when the server has a newer round). Columns, filters, sort and the Columns menu work the same;
// each view keeps its own.
export const volOnline = v => v.Online === false ? 'offline' : v.Online === true ? 'online' : 'unknown';

export const GIBN = b => b == null ? '' : (b / 1073741824).toFixed(2);

export const VOL_COLUMNS = [
  { key: 'status', label: 'Status', sort: v => (v.Online === false ? 0 : 2) - (volStale(v) ? 1 : 0),
    text: v => [volOnline(v), volStale(v) ? 'stale last known' : ''],
    csv: v => [['Status', volOnline(v) + (volStale(v) ? ' (last-known data)' : '')]] },
  { key: 'name',   label: 'Volume', sort: v => v.Name.toLowerCase(), text: v => [v.Name],
    csv: v => [['Volume', v.Name]] },
  { key: 'array',  label: 'Array',  sort: v => v.Array.toLowerCase(), text: v => [v.Array],
    csv: v => [['Array', v.Array]] },
  { key: 'pool',   label: 'Pool',   sort: v => (v.Pool || '').toLowerCase(), text: v => [v.Pool || '—'],
    csv: v => [['Pool', v.Pool || '']] },
  { key: 'folder', label: 'Folder', sort: v => (v.Folder || '').toLowerCase(), text: v => [v.Folder || '—'],
    csv: v => [['Folder', v.Folder || '']] },
  { key: 'policy', label: 'Perf policy', sort: v => (v.Policy || '').toLowerCase(), text: v => [v.Policy || '—'],
    csv: v => [['Perf policy', v.Policy || '']] },
  { key: 'enc',    label: 'Encryption', sort: v => volEncryption(v) || '', text: v => [volEncryption(v) || '—'],
    csv: v => [['Encryption', volEncryption(v) || '']] },
  { key: 'serial', label: 'Serial number', sort: v => (v.Serial || '').toLowerCase(), text: v => [v.Serial || '—'],
    csv: v => [['Serial number', v.Serial || '']] },
  { key: 'volcoll', label: 'Volume collection', sort: v => (v.Collection || '').toLowerCase(), text: v => [v.Collection || '—'],
    csv: v => [['Volume collection', v.Collection || '']] },
  { key: 'partner', label: 'Replication partner', sort: v => (v.ReplicationPartner || '').toLowerCase(),
    text: v => [v.ReplicationPartner || '—', volReplication(v)],
    csv: v => [['Replication partner', v.ReplicationPartner || ''], ['Replication', volReplication(v)]] },
  // csvTail: in the All fields export these come after the details (where lag and protection were before they were
  // columns), in this order, so the other fields keep their places.
  { key: 'replicated', label: 'Replicated', csvTail: 3, sort: v => REPLICATED_RANK[volReplicated(v)] ?? -1,
    text: v => [REPLICATED_WORD[volReplicated(v)] || '—'],
    term: value => { const t = value.trim().toLowerCase(); return t === 'true' || t === 'false' ? { test: v => { const r = volReplicated(v); return !!r && (r !== 'no') === (t === 'true'); } } : null; },
    csv: v => [['Replicated', REPLICATED_WORD[volReplicated(v)] || '']] },
  // Protection, judged with its volume collection (see the Protection panel): lag is the collection's replication
  // lag (or missed snapshots' age), a volume lagging the rest of its collection its own.
  { key: 'protection', label: 'Protection', csvTail: 2, aliases: ['prot', 'protectionlevel'], sort: v => PROTECTION_RANK[volProtection(v)] ?? -1,
    text: v => v.ProtectionLevel === 'none' ? ['unprotected', 'no snapshot schedule'] : [volProtection(v) || '—'],
    csv: v => [['Protection level', volProtection(v) || '']] },
  { key: 'lag',        label: 'Replication lag', csvTail: 1, num: true, sort: v => v.ReplicationLag ?? -1,
    text: v => [v.ReplicationLag != null ? durationText(v.ReplicationLag) : '—'],
    measure: { kind: 'duration', unit: 'h', get: v => v.ReplicationLag, level: v => ['ok', 'warning', 'critical'].includes(v.ProtectionLevel) ? v.ProtectionLevel : '' },
    examples: [['lag:>6h', 'replicated over 6 hours ago'], ['lag:>2d', 'over 2 days'], ['lag:warning', 'at warning now'], ['lag:critical', 'at critical now']],
    csv: v => [['Replication lag (h)', v.ReplicationLag != null ? (v.ReplicationLag / 3600).toFixed(1) : '']] },
  { key: 'size',   label: 'Size',   num: true,
    measure: { kind: 'bytes', unit: 'GiB', get: v => v.SizeBytes }, examples: [['size:>=2TiB', '2 TiB or more'], ['size:<100', 'under 100 GiB']],
    sort: v => v.SizeBytes ?? -1, text: v => [sizeOrDash(v.SizeBytes)],
    csv: v => [['Size (GiB)', GIBN(v.SizeBytes)]] },
  { key: 'used',   label: 'Used',   num: true,
    measure: { kind: 'bytes', unit: 'GiB', get: v => volUsed(v) }, examples: [['used:>1TiB', 'over 1 TiB used']],
    sort: v => volUsed(v) ?? -1, text: v => [sizeOrDash(volUsed(v)), volUsedPct(v)],
    csv: v => [['Used (GiB)', GIBN(volUsed(v))], ['Total usage with snapshots (GiB)', GIBN(v.UsedBytes)]] },
  { key: 'free',   label: 'Free',   num: true,
    measure: { kind: 'bytes', unit: 'GiB', get: v => volFree(v) }, examples: [['free:<10', 'under 10 GiB free']],
    sort: v => volFree(v) ?? -1, text: v => [sizeOrDash(volFree(v))],
    csv: v => [['Free (GiB)', GIBN(volFree(v))]] },
  { key: 'freePct', label: 'Free %', num: true,
    measure: { kind: 'percent', get: v => volFreePct(v), level: v => volFreeSev(v) },
    examples: [['freepct:<20', 'under 20% free'], ['freepct:warning', 'at the warning level'], ['freepct:critical', 'at the critical level']],
    sort: v => volFreePct(v) ?? 999, text: v => [volFreePct(v) != null ? volFreePct(v).toFixed(1) + '%' : '—', volFreeSev(v)],
    csv: v => [['Free %', volFreePct(v) != null ? volFreePct(v).toFixed(1) : '']] },
  { key: 'snap',   label: 'Snapshots', num: true,
    measure: { kind: 'bytes', unit: 'GiB', get: v => v.SnapBytes, count: v => v.Snaps }, examples: [['snap:0', 'no snapshots'], ['snap:>100GiB', 'over 100 GiB of snapshots']],
    sort: v => v.SnapBytes ?? -1, text: v => [sizeOrDash(v.SnapBytes), v.Snaps != null ? `${v.Snaps} snapshots` : ''],
    csv: v => [['Snapshot usage (GiB)', GIBN(v.SnapBytes)], ['Snapshots', v.Snaps ?? '']] },
  { key: 'conns',  label: 'Connections', num: true,
    measure: { kind: 'count', get: v => v.Connections }, examples: [['conns:0', 'no connections'], ['conns:>10', 'over 10 connections']],
    sort: v => v.Connections ?? -1, text: v => [v.Connections ?? '—'],
    csv: v => [['Connections', v.Connections ?? '']] },
  { key: 'iops',   label: 'IOPS',     num: true,
    measure: { kind: 'count', get: v => v.spark.iopsNow }, examples: [['iops:>10000', 'over 10,000 IOPS'], ['iops:0', 'no I/O']],
    sort: v => v.spark.iopsNow ?? -1, text: v => [v.spark.iopsNow != null ? iopsText(v.spark.iopsNow) : '—'],
    csv: v => [['IOPS', v.spark.iopsNow != null ? Math.round(v.spark.iopsNow) : '']] },
  { key: 'tp',     label: 'Throughput', num: true,
    measure: { kind: 'rate', unit: 'MiB', get: v => v.spark.tpNow }, examples: [['tp:>500', 'over 500 MiB/s'], ['tp:>=1GiB', '1 GiB/s or more']],
    sort: v => v.spark.tpNow ?? -1, text: v => [v.spark.tpNow != null ? rate(v.spark.tpNow) : '—'],
    csv: v => [['Throughput (MiB/s)', v.spark.tpNow != null ? (v.spark.tpNow / 1048576).toFixed(1) : '']] },
  { key: 'lat',    label: 'Latency',  num: true,
    measure: { kind: 'time', unit: 'ms', get: v => v.spark.latNow }, examples: [['lat:>2', 'over 2 ms'], ['lat:<500us', 'under 0.5 ms']],
    sort: v => v.spark.latNow ?? -1, text: v => [v.spark.latNow != null ? latText(v.spark.latNow) : '—'],
    csv: v => [['Latency (ms)', v.spark.latNow != null ? (v.spark.latNow / 1000).toFixed(2) : '']] },
  { key: 'qd',     label: 'Queue depth', num: true,
    measure: { kind: 'count', get: v => v.spark.qdNow }, examples: [['qd:>=1', '1 or more outstanding I/Os']],
    sort: v => v.spark.qdNow ?? -1, text: v => [qdText(v.spark.qdNow)],
    csv: v => [['Queue depth', v.spark.qdNow != null ? v.spark.qdNow.toFixed(2) : '']] }
];

// Details that aren't columns but can be searched by name (desc:exchange; see search.js). aliases: extra names
// for the field. free: plain search text matches it too, as it does every column. csv: its fields in the
// All fields export (Message and hardware problems are already in Status's).
const alarmText = r => countedAlarms(r).map(a => `${a.Object ? a.Object + ': ' : ''}${a.Description || ''}`);
const ARRAY_FIELDS = [
  { key: 'message',  label: 'Message', text: r => [r.Message], free: true },
  { key: 'alarm',    label: 'Alarms', text: alarmText, csv: r => [['Alarms', alarmText(r).join('; ')]] },
  { key: 'hardware', label: 'Hardware problems', aliases: ['hw'],
    text: r => (r.Hardware?.Problems || []).map(p => `${p.Component}: ${p.Text}`) }
];
const VOL_FIELDS = [
  { key: 'description', label: 'Description', aliases: ['desc'], text: v => [v.Description], free: true,
    csv: v => [['Description', v.Description || '']] },
  { key: 'target',      label: 'Target IQN', aliases: ['iqn'], text: v => [v.Target], csv: v => [['Target IQN', v.Target || '']] },
  { key: 'compression', label: 'Compression', aliases: ['cmp'], text: v => [onOff(v.Compression)],
    csv: v => [['Compression', onOff(v.Compression) || '']] },
  { key: 'dedupe',      label: 'Deduplication', aliases: ['dedup'], text: v => [onOff(v.Dedupe)],
    csv: v => [['Deduplication', onOff(v.Dedupe) || '']] },
  { key: 'limit',       label: 'Volume limit', text: v => [v.LimitPercent != null ? v.LimitPercent + '%' : null],
    measure: { kind: 'percent', get: v => v.LimitPercent }, examples: [['limit:<100', 'limited below the full size']],
    csv: v => [['Volume limit (% of size)', v.LimitPercent ?? '']] }
];

// A volume's protection level in words, as the Protection panel says it: on time, warning, critical, not read,
// synchronous, new, can't be judged; unprotected (see GLOSSARY.md) for an online volume, not a replica, with no snapshot schedule: in
// a collection without one (the panel's "no snapshot schedule", which also finds it), or in no volume collection;
// null for the rest, which aren't judged (offline, replicas, or the array didn't say: no replication role means
// the volume's collection fields weren't read either).
const PROTECTION_WORD = { ok: 'on time', warning: 'warning', critical: 'critical', unread: 'not read', synchronous: 'synchronous', new: 'new', unjudged: "can't be judged", none: 'unprotected' };
export const volProtection = v => v.ProtectionLevel ? PROTECTION_WORD[v.ProtectionLevel] || v.ProtectionLevel
  : !v.Collection && v.ReplicationRole && v.Online !== false && volReplicated(v) !== 'replica' ? 'unprotected' : null;
// The Protection column's sort, worst first when descending: the panel's order (critical, warning, not read, then
// the judged levels), with unprotected after warning, as it's a standing gap rather than a reading problem.
const PROTECTION_RANK = { critical: 7, warning: 6, unprotected: 5, 'not read': 4, 'on time': 3, synchronous: 2, new: 1, "can't be judged": 0 };
// The Protection column's dot (see table.js); not read, new and can't be judged have none to show, as nothing is known to be wrong.
export const PROTECTION_DOT = { 'on time': 'ok', synchronous: 'ok', warning: 'warn', unprotected: 'warn', critical: 'crit' };

// Whether a volume replicates, from its replication role: 'yes' (to its partner), 'replica' (a copy from it),
// 'no', or null when the array didn't say. replicated:true finds yes and replica, replicated:false no.
export function volReplicated(v) {
  const r = v.ReplicationRole;
  return !r ? null : r.endsWith('_upstream') ? 'yes' : r.endsWith('_downstream') ? 'replica' : 'no';
}
const REPLICATED_WORD = { yes: 'Yes', replica: 'Replica', no: 'No' };
const REPLICATED_RANK = { no: 0, replica: 1, yes: 2 };

// The All fields export's last fields: what the details show that no column or field above has.
const VOL_CSV_MORE = v => [
  ['Read IOPS', v.ReadIops != null ? Math.round(v.ReadIops) : ''], ['Write IOPS', v.WriteIops != null ? Math.round(v.WriteIops) : ''],
  ['Read throughput (MiB/s)', v.ReadThroughput != null ? (v.ReadThroughput / 1048576).toFixed(1) : ''],
  ['Write throughput (MiB/s)', v.WriteThroughput != null ? (v.WriteThroughput / 1048576).toFixed(1) : ''],
  ['Read latency (ms)', v.ReadLatency != null ? (v.ReadLatency / 1000).toFixed(2) : ''],
  ['Write latency (ms)', v.WriteLatency != null ? (v.WriteLatency / 1000).toFixed(2) : '']
];

export const sizeOrDash = b => b == null ? '—' : size(b);

// A volume's encryption as the array UI words it: 'aes_256_xts' is AES-256-XTS.
export const volEncryption = v => !v.Encryption ? null : v.Encryption === 'none' ? 'None' : v.Encryption.replace(/_/g, '-').toUpperCase();

// Which way a volume replicates, from its replication role: 'periodic_snapshot_upstream' replicates to its
// partner, '..._downstream' is a replica from it. '' when it doesn't replicate (or the array didn't say).
export function volReplication(v) {
  const r = v.ReplicationRole || '';
  const sync = r.startsWith('synchronous');
  return r.endsWith('_upstream') ? (sync ? 'Synchronously replicates to the partner' : 'Replicates to the partner')
    : r.endsWith('_downstream') ? (sync ? 'Synchronous replica from the partner' : 'Replica from the partner') : '';
}

// Free space inside a volume: its size less the data written to it (uncompressed, as the host sees it). Older
// NimbleOS without that figure: size less Used without the snapshots.
export const volFree = v => {
  if (!(v.SizeBytes > 0)) return null;
  const written = volUsed(v);
  return written == null ? null : Math.max(0, v.SizeBytes - written);
};

export const volFreePct = v => { const f = volFree(v); return f == null ? null : f / v.SizeBytes * 100; };

export const volFreeSev = v => { const p = volFreePct(v); return p == null ? '' : p <= state.thresholds.critical ? 'critical' : p <= state.thresholds.warning ? 'warning' : 'ok'; };

// A volume's Used is its volume usage as the array UI shows it: the data written to it (uncompressed), without
// snapshots. Its % of size is what the UI shows as "% Used", and 100 less Free %. The array's Total Usage
// (UsedBytes, compressed, with snapshots) is in the tooltip and the details.
export function volUsed(v) {
  return v.WrittenBytes ?? (v.UsedBytes != null ? Math.max(0, v.UsedBytes - (v.SnapBytes || 0)) : null);
}
export const volUsedPct = v => { const u = volUsed(v); return v.SizeBytes > 0 && u != null ? `${(u / v.SizeBytes * 100).toFixed(0)}% used` : ''; };

// A volume is "last known" when its array couldn't be read this round, or its volume list is older than three
// rounds (the array answered but the volume lookup failed).
export const volStale = v => {
  const r = state.rowByName?.get(v.Array);
  const maxAge = Math.max(15, 3 * (state.refreshMinutes || 5)) * 60000;
  return (!!r && r.Status !== 'Up') || (v.At && Date.now() - v.At > maxAge);
};

// The active view's columns. Most table code works on these, so switching view swaps them.
export let COLUMNS = ARRAY_COLUMNS;

export let COL = Object.fromEntries(COLUMNS.map(c => [c.key, c]));

export const VIEWS = {
  // A browser with nothing saved shows the columns in the order they're defined (Default order goes back to
  // that), less defaultHidden. fields: details searchable by name besides the columns.
  arrays:  { columns: ARRAY_COLUMNS, fields: ARRAY_FIELDS, ls: '',    file: 'HPEArrays',  defaultHidden: ['model', 'group', 'version', 'ip'] },
  volumes: { columns: VOL_COLUMNS,   fields: VOL_FIELDS,   csvMore: VOL_CSV_MORE, ls: 'Vol', file: 'HPEVolumes',
             defaultHidden: ['pool', 'folder', 'policy', 'enc', 'serial', 'volcoll', 'partner', 'replicated', 'protection', 'lag', 'conns'] }
};

// Switches the column set the table, column menu and CSV export use.
export function useViewColumns(v) {
  COLUMNS = VIEWS[v].columns;
  COL = Object.fromEntries(COLUMNS.map(c => [c.key, c]));
}

export const lsKey = name => 'hpeDash' + VIEWS[state.tview].ls + name;

// ----- CSV export -----
// Exports the rows as the table has them, filtered and sorted. Shown columns: the visible columns, in their
// order. All fields: every column, hidden ones included, then the details that aren't columns. Values are
// written plainly for spreadsheets (numbers without units; the unit is in the header), and a few columns
// carry their related details as extra fields, e.g. Status adds alarm and hardware state.

export function csvCell(v) {
  const t = v === null || v === undefined ? '' : String(v);
  return /[",\r\n]/.test(t) ? '"' + t.replace(/"/g, '""') + '"' : t;
}

export function exportCsv(all = false) {
  const view = VIEWS[state.tview];
  const shown = orderedColumns().filter(c => all || c.csvAlways || !state.hiddenCols.has(c.key));
  const cols = all ? shown.filter(c => !c.csvTail) : shown;
  const tail = all ? shown.filter(c => c.csvTail).sort((a, b) => a.csvTail - b.csvTail).map(c => c.csv) : [];
  const extra = all ? [...view.fields.filter(f => f.csv).map(f => f.csv), ...tail, ...(view.csvMore ? [view.csvMore] : [])] : [];
  const rows = visibleRows();
  const checked = r => r.isVolume ? (r.At ? new Date(r.At).toLocaleString() : '') : (r.CheckedAt ? new Date(r.CheckedAt).toLocaleString() : '');
  const fieldsOf = r => cols.flatMap(c => c.csv(r)).concat(extra.flatMap(f => f(r)), [['Checked at', checked(r)]]);
  // The header comes from the first row's fields; with no rows, from an empty row of the view.
  const sample = rows[0] || (state.tview === 'volumes' ? { isVolume: true, Name: '', Array: '', spark: {} } : { Name: '' });
  const header = fieldsOf(sample).map(([h]) => h);
  const lines = [header.map(csvCell).join(',')];
  for (const r of rows) lines.push(fieldsOf(r).map(([, v]) => csvCell(v)).join(','));
  // A byte-order mark so Excel opens it as UTF-8; CRLF line endings for Windows tools.
  const blob = new Blob(['﻿' + lines.join('\r\n') + '\r\n'], { type: 'text/csv;charset=utf-8' });
  const d = new Date(), pad = n => String(n).padStart(2, '0');
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = `${view.file}${all ? '_AllFields' : ''}_${d.getFullYear()}${pad(d.getMonth() + 1)}${pad(d.getDate())}_${pad(d.getHours())}${pad(d.getMinutes())}.csv`;
  document.body.append(a); a.click(); a.remove();
  setTimeout(() => URL.revokeObjectURL(a.href), 2000);
}

// ----- Column chooser -----
// Hidden columns are kept in localStorage, so they survive reloads and browser restarts (per browser, and per
// address: http://localhost and http://servername count as different sites). Cells are tagged with their
// column key and hidden with one generated style rule per column, so rendering stays the same.
export const ALWAYS_SHOWN = new Set(['name']);

// Column order, also kept in localStorage. A saved order is checked against the current columns: unknown keys are
// dropped, and a column added in a newer version goes in after the column it follows by default.
export function loadColumnOrder() {   // called from init(), once state exists
  let saved = [];
  try { saved = JSON.parse(localStorage.getItem(lsKey('ColumnOrder')) || '[]'); } catch { /* storage unavailable */ }
  state.colOrder = normalizeOrder(Array.isArray(saved) ? saved : []);
}

// Fills the gaps in a list of column keys: a missing column goes in after the column it follows in $base.
export function fillOrder(keys, base) {
  const order = [...new Set(keys.filter(k => COL[k]))];
  base.forEach((k, i) => {
    if (order.includes(k)) return;
    const prev = i > 0 ? order.indexOf(base[i - 1]) : -1;
    order.splice(prev + 1, 0, k);
  });
  return order;
}

export const defaultOrder = () => COLUMNS.map(c => c.key);

export const normalizeOrder = keys => fillOrder(keys, defaultOrder());

export const orderedColumns = () => (state.colOrder.length ? state.colOrder : defaultOrder()).map(k => COL[k]);

export function setColumnOrder(keys) {
  state.colOrder = normalizeOrder(keys);
  const def = defaultOrder();
  const isDefault = state.colOrder.every((k, i) => k === def[i]);
  try { if (isDefault) localStorage.removeItem(lsKey('ColumnOrder')); else localStorage.setItem(lsKey('ColumnOrder'), JSON.stringify(state.colOrder)); } catch { /* ignore */ }
  render();
}

export function moveColumn(key, delta) {
  const order = [...state.colOrder], i = order.indexOf(key), j = i + delta;
  if (i < 0 || j < 0 || j >= order.length) return;
  order.splice(i, 1); order.splice(j, 0, key);
  setColumnOrder(order);
  renderColumnMenu();
  // Keep focus on the same arrow of the moved column, or the other arrow once it reaches the end.
  const row = $('cpopList').querySelector(`[data-key="${key}"]`);
  (row?.querySelector(delta < 0 ? 'button.up:not(:disabled)' : 'button.down:not(:disabled)') ?? row?.querySelector('button:not(:disabled)'))?.focus();
}

// Columns added after the first release of the column chooser.
const LATER_COLUMNS = new Set(['version', 'ip']);

// Columns that were first released shown and are now hidden by default. A browser that saved its choice while
// they were shown hides them once (they were shown because they came that way, not by choice); the key records
// that it's done, so showing them again afterwards sticks.
const NOW_HIDDEN = { key: 'HiddenDefaults1', columns: { volumes: ['enc', 'serial', 'volcoll', 'partner'] } };

export function loadHiddenColumns() {   // called from init(), once state exists
  try {
    const raw = localStorage.getItem(lsKey('HiddenColumns'));
    const saved = raw === null ? VIEWS[state.tview].defaultHidden : JSON.parse(raw);
    for (const k of saved) if (COL[k] && !ALWAYS_SHOWN.has(k)) state.hiddenCols.add(k);
    // A column added after the browser saved its choice starts as its default says (Version starts hidden),
    // rather than shown just because the saved list doesn't mention it. Saves from before this list was kept
    // count as having seen every column except the later ones.
    if (raw !== null) {
      const seenRaw = localStorage.getItem(lsKey('SeenColumns'));
      const seen = new Set(seenRaw ? JSON.parse(seenRaw) : COLUMNS.map(c => c.key).filter(k => !LATER_COLUMNS.has(k)));
      const late = VIEWS[state.tview].defaultHidden.filter(k => COL[k] && !seen.has(k));
      for (const k of late) state.hiddenCols.add(k);
      if (late.length) localStorage.setItem(lsKey('HiddenColumns'), JSON.stringify([...state.hiddenCols]));
      if (!localStorage.getItem(lsKey(NOW_HIDDEN.key))) {
        for (const k of NOW_HIDDEN.columns[state.tview] || []) if (COL[k]) state.hiddenCols.add(k);
        localStorage.setItem(lsKey('HiddenColumns'), JSON.stringify([...state.hiddenCols]));
      }
    }
    localStorage.setItem(lsKey(NOW_HIDDEN.key), '1');
    localStorage.setItem(lsKey('SeenColumns'), JSON.stringify(COLUMNS.map(c => c.key)));
  } catch { /* storage unavailable */ }
}

export function applyColumnVisibility() {
  let style = document.getElementById('colVisibility');
  if (!style) { style = document.createElement('style'); style.id = 'colVisibility'; document.head.append(style); }
  style.textContent = [...state.hiddenCols].map(k => `#head th[data-col="${k}"], #rows td[data-col="${k}"] { display: none; }`).join('\n');
  $('columnsBtn').textContent = state.hiddenCols.size ? `Columns (${COLUMNS.length - state.hiddenCols.size}/${COLUMNS.length})` : 'Columns';
}

export function setColumnHidden(key, hidden) {
  if (ALWAYS_SHOWN.has(key)) return;
  if (hidden) {
    state.hiddenCols.add(key);
    // A hidden column can't be seen to filter or sort, so its filter and sort level go with it.
    if (state.colFilters[key]) delete state.colFilters[key];
    state.sort = state.sort.filter(x => x.key !== key);
    if (!state.sort.length) state.sort = [{ key: 'name', dir: 1 }];
  } else {
    state.hiddenCols.delete(key);
  }
  try { localStorage.setItem(lsKey('HiddenColumns'), JSON.stringify([...state.hiddenCols])); } catch { /* ignore */ }
  applyColumnVisibility();
  render();
  renderColumnMenu();
}

// One row per column, in table order: drag handle, show/hide checkbox, and up/down buttons (the keyboard way to
// reorder). Rows can also be dragged into place.
export function renderColumnMenu() {
  const list = $('cpopList');
  list.replaceChildren();
  const cols = orderedColumns();
  cols.forEach((c, i) => {
    const row = el('div', 'crow');
    row.dataset.key = c.key;
    row.draggable = true;
    const grip = el('span', 'grip', '⠿');
    grip.setAttribute('aria-hidden', 'true');
    const label = el('label', ALWAYS_SHOWN.has(c.key) ? 'locked' : '');
    const box = document.createElement('input');
    box.type = 'checkbox';
    box.checked = !state.hiddenCols.has(c.key);
    box.disabled = ALWAYS_SHOWN.has(c.key);
    box.addEventListener('change', () => setColumnHidden(c.key, !box.checked));
    label.append(box, c.label + (ALWAYS_SHOWN.has(c.key) ? ' (always shown)' : ''));
    const arrow = (cls, text, delta, disabled) => {
      const b = el('button', 'ghost mv ' + cls, text);
      b.type = 'button';
      b.disabled = disabled;
      b.setAttribute('aria-label', `Move ${c.label} ${delta < 0 ? 'left' : 'right'}`);
      b.title = delta < 0 ? 'Move left (up this list)' : 'Move right (down this list)';
      b.addEventListener('click', () => moveColumn(c.key, delta));
      return b;
    };
    row.append(grip, label, arrow('up', '↑', -1, i === 0), arrow('down', '↓', 1, i === cols.length - 1));

    row.addEventListener('dragstart', e => {
      e.dataTransfer.effectAllowed = 'move';
      e.dataTransfer.setData('text/plain', c.key);
      row.classList.add('dragging');
    });
    row.addEventListener('dragend', () => { row.classList.remove('dragging'); list.querySelectorAll('.drop-before, .drop-after').forEach(x => x.classList.remove('drop-before', 'drop-after')); });
    row.addEventListener('dragover', e => {
      e.preventDefault();
      const after = e.offsetY > row.offsetHeight / 2;
      row.classList.toggle('drop-after', after); row.classList.toggle('drop-before', !after);
    });
    row.addEventListener('dragleave', () => row.classList.remove('drop-before', 'drop-after'));
    row.addEventListener('drop', e => {
      e.preventDefault();
      const from = e.dataTransfer.getData('text/plain');
      const after = row.classList.contains('drop-after');
      row.classList.remove('drop-before', 'drop-after');
      if (!from || from === c.key) return;
      const order = state.colOrder.filter(k => k !== from);
      order.splice(order.indexOf(c.key) + (after ? 1 : 0), 0, from);
      setColumnOrder(order);
      renderColumnMenu();
    });
    list.append(row);
  });
}

export function toggleColumnMenu(force) {
  const pop = $('cpop'), btn = $('columnsBtn');
  const isOpen = pop.matches(':popover-open');
  const open = force !== undefined ? force : !isOpen;
  if (!open) { if (isOpen) pop.hidePopover(); return; }
  renderColumnMenu();
  if (!isOpen) pop.showPopover();
  const r = btn.getBoundingClientRect();
  pop.style.left = Math.max(8, Math.min(r.right - pop.offsetWidth, window.innerWidth - pop.offsetWidth - 8)) + window.scrollX + 'px';
  pop.style.top = (r.bottom + window.scrollY + 6) + 'px';
  if (!isOpen) pop.querySelector('input')?.focus();    // the popover sits at the end of the page, so Tab alone wouldn't reach it
}
