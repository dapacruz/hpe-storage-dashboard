// Formatting, severity helpers, sparklines and small DOM helpers shared by every part of the page.
import { state } from './state.js';

export const TIB = 1099511627776;

export const SEV_RANK = { down: 0, critical: 1, warning: 2, ok: 3, checking: 4 };

export const STATUS_LABEL = { Up: 'Online', Stale: 'Stale', Down: 'Unreachable', LoginFailed: 'Login failed', Error: 'Error', Checking: 'Checking' };

export const PILL_CLASS   = { Up: 'up', Stale: 'stale', Down: 'down', LoginFailed: 'loginfailed', Error: 'error', Checking: 'checking' };

export const REACHABLE    = new Set(['Up', 'Stale']);

// A chart range in words: 24 -> "24 hours", 168 -> "7 days", 720 -> "30 days".
export const rangeText = hours => hours === 24 ? '24 hours' : `${Math.round(hours / 24)} days`;

export const FAILED       = new Set(['Down', 'LoginFailed', 'Error']);

export const tib = b => (b === null || b === undefined) ? '—' : (b / TIB).toFixed(2);

export const pctText = r => (r.FreePercent === null || r.FreePercent === undefined) ? '—' : r.FreePercent.toFixed(1) + '%';

export const sevOf = r => r.Status === 'Checking' ? 'checking' : (r.Severity || 'down');

// Row highlight = the worse of capacity severity and the most severe active alarm. Down/checking rows keep
// their own look; info alarms show a badge but don't tint the row.
export const RANK = { ok: 0, warning: 1, critical: 2 };

export const hwSev = r => (r.Hardware && r.Hardware.Status) || 'ok';

export const rowSev = r => {
  const cap = sevOf(r);
  if (cap === 'down' || cap === 'checking') return cap;
  const alarm = (r.AlarmSeverity === 'critical' || r.AlarmSeverity === 'warning') ? r.AlarmSeverity : 'ok';
  const hw = hwSev(r);
  return [cap, alarm, hw].reduce((a, b) => RANK[b] > RANK[a] ? b : a);
};

export const hwTip = r => {
  const h = r.Hardware;
  if (!h || !h.Problems || !h.Problems.length) return '';
  const lines = h.Problems.slice(0, 10).map(p => `${p.Severity.toUpperCase()} · ${p.Component}: ${p.Text}`);
  if (h.Problems.length > 10) lines.push(`+${h.Problems.length - 10} more (see the Hardware card)`);
  if (r.DataStale) lines.push('(as of last successful read)');
  return lines.join('\n');
};

// Alarms that count toward the badge, tile and alarm filter: unacknowledged ones, or all of them when the server was
// started with -IncludeAcknowledgedAlarms. (Rows from older servers have no Counted flag: they listed only counted alarms.)
export const countedAlarms = r => (r.Alarms || []).filter(a => a.Counted !== false);

export const alarmTip = r => {
  const lines = countedAlarms(r).slice(0, 10).map(a =>
    `${(a.Severity || 'info').toUpperCase()}${a.Category ? ' · ' + a.Category : ''}${a.Onset ? ' · ' + stamp(a.Onset) : ''} · ` +
    `${a.Object ? a.Object + ': ' : ''}${a.Description || '(no description)'}${a.Acknowledged ? ' (acknowledged)' : ''}`);
  if (r.AlarmCount > lines.length) lines.push(`+${r.AlarmCount - lines.length} more`);
  const acked = (r.AlarmTotal || 0) - (r.AlarmCount || 0);
  if (acked > 0) lines.push(`+${acked} acknowledged (see the Alarms panel)`);
  if (r.DataStale) lines.push('(alarms as of last successful read)');
  return lines.join('\n');
};

export const time = iso => iso ? new Date(iso).toLocaleTimeString() : '';

export const ms = v => (v < 10 ? v.toFixed(1) : Math.round(v)) + ' ms';

export const lost = r => (r.PingSent > 0 && r.PingReplies < r.PingSent) ? r.PingSent - r.PingReplies : 0;

export const GIB = 1073741824;

export const size = b => Math.abs(b) >= TIB ? (b / TIB).toFixed(2) + ' TiB'
               : Math.abs(b) >= GIB ? (b / GIB).toFixed(1) + ' GiB' : Math.round(b / 1048576) + ' MiB';

export const signed = b => (b > 0 ? '+' : b < 0 ? '−' : '±') + size(Math.abs(b));

export const SVGNS = 'http://www.w3.org/2000/svg';

export const svgEl = (tag, attrs) => { const e = document.createElementNS(SVGNS, tag); for (const k in attrs) e.setAttribute(k, attrs[k]); return e; };

// Tiny used-space line. Scaled to its own min..max so small changes are visible; the tooltip gives the range.
export function sparkline(points, w = 84, h = 20) {
  const pad = 2;
  const svg = svgEl('svg', { class: 'spark', width: w, height: h, viewBox: `0 0 ${w} ${h}`, 'aria-hidden': 'true' });
  if (!points || points.length < 2) return svg;
  const t0 = points[0][0], t1 = points[points.length - 1][0];
  const ys = points.map(p => p[1]), lo = Math.min(...ys), hi = Math.max(...ys);
  const x = t => pad + (t1 === t0 ? 0 : (t - t0) / (t1 - t0)) * (w - 2 * pad);
  const y = v => hi === lo ? h / 2 : pad + (1 - (v - lo) / (hi - lo)) * (h - 2 * pad);
  const pts = points.map(p => `${x(p[0]).toFixed(1)},${y(p[1]).toFixed(1)}`);
  svg.append(
    svgEl('polygon', { class: 'area', points: `${pts.join(' ')} ${x(t1).toFixed(1)},${h} ${x(t0).toFixed(1)},${h}` }),
    svgEl('polyline', { class: 'line', points: pts.join(' ') }),
    svgEl('circle', { class: 'dot', cx: x(t1).toFixed(1), cy: y(ys[ys.length - 1]).toFixed(1), r: 1.8 }));
  return svg;
}

// Change text under Used: the 7-day change, or the 24-hour change when that alone is >= 1% of capacity
// (amber; >= 3% red), so sudden jumps stand out.
export function trendInfo(r) {
  const tr = r.Trend;
  if (!tr || !tr.Points || tr.Points.length < 2) return null;
  const cap = r.CapacityBytes || tr.Capacity || 0;
  const over = (c, full) => c.Full ? full : `${c.Hours} h`;
  const day = tr.Day, week = tr.Week;
  let text = '', cls = '';
  if (day && cap && day.Bytes >= cap * 0.01) {
    text = `${signed(day.Bytes)} / ${over(day, '24 h')}`;
    cls = day.Bytes >= cap * 0.03 ? 'soon' : 'near';
  } else if (week) {
    text = `${signed(week.Bytes)} / ${over(week, '7 d')}`;
  }
  const ys = tr.Points.map(p => p[1]);
  const spanH = (tr.Points[tr.Points.length - 1][0] - tr.Points[0][0]) / 3600;
  const tip = [
    `Used space over the last ${spanH >= 48 ? Math.round(spanH / 24) + ' d' : spanH.toFixed(1) + ' h'}: ` +
      `${size(Math.min(...ys))} to ${size(Math.max(...ys))}`,
    day  ? `Last 24 h: ${signed(day.Bytes)}${day.Full ? '' : ` (only ${day.Hours} h of history)`}` : null,
    week ? `Last 7 d: ${signed(week.Bytes)}${week.Full ? '' : ` (only ${week.Hours} h of history)`}` : null,
    cap  ? `Highlighted when 24 h growth is ≥ 1% of capacity (${size(cap * 0.01)}); red at ≥ 3%.` : null
  ].filter(Boolean).join('\n');
  return { text, cls, tip };
}

export const days = d => d < 1 ? 'under 1 d' : d > 365 ? 'over 1 yr' : `~${Math.round(d)} d`;

export const onDate = d => new Date(Date.now() + d * 86400000).toLocaleDateString();

// The next capacity level this array will cross, e.g. "Critical in ~41 d", plus a tooltip with all three.
export function forecastInfo(r) {
  const f = r.Forecast;
  if (!f || r.FreePercent === null || r.FreePercent === undefined) return null;
  const t = state.thresholds;
  const span = (f.WindowHours !== undefined && f.WindowHours < 48) ? `${f.WindowHours} h` : `${f.WindowDays} d`;
  const basis = `${f.Points} sample${f.Points === 1 ? '' : 's'} over ${span}`;
  if (f.State === 'collecting') {
    return { text: 'trend: collecting', cls: '',
             tip: `Collecting capacity history (${basis}). A forecast needs at least 6 samples spanning ${state.forecastMinHours} h.` };
  }
  const growth = `Growth ${f.GrowthPerDay >= 0 ? '+' : '−'}${size(Math.abs(f.GrowthPerDay))}/day (${basis})`;
  if (f.State === 'flat') return { text: 'not growing', cls: '', tip: growth };

  const lines = [
    ['Warning', `≤ ${t.warning}% free`, f.DaysToWarning],
    ['Critical', `≤ ${t.critical}% free`, f.DaysToCritical],
    ['Full', '0% free', f.DaysToFull]
  ].map(([name, what, d]) => `${name} (${what}): ${d === 0 ? 'already reached' : `${days(d)}, about ${onDate(d)}`}`);

  const [label, d] = r.FreePercent > t.warning ? ['Warning', f.DaysToWarning]
                   : r.FreePercent > t.critical ? ['Critical', f.DaysToCritical] : ['Full', f.DaysToFull];
  const cls = d <= 7 ? 'soon' : d <= 30 ? 'near' : '';
  const why = cls === 'soon' ? `Red: ${label.toLowerCase()} level in ${days(d)}, within 7 days.`
            : cls === 'near' ? `Amber: ${label.toLowerCase()} level in ${days(d)}, within 30 days (red within 7).` : '';
  return { text: `${label} in ${days(d)}`, cls,
           tip: [why, growth, ...lines, 'Amber when the next level is within 30 days, red within 7.'].filter(Boolean).join('\n') };
}

export const stamp = iso => {
  const d = new Date(iso);
  return d.toDateString() === new Date().toDateString() ? d.toLocaleTimeString() : d.toLocaleString();
};

/** Element by id. Typed loosely (any) so inputs, selects and buttons can be used without casts. @returns {any} */
export const $ = id => document.getElementById(id);

/** @returns {any} A new element; loosely typed, like $. */
export function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined && text !== null) e.textContent = text;
  return e;
}

// Performance formatting. The array reports throughput in bytes/s and latency in microseconds.
// Queue depth: the arrays don't report it, so it's derived by Little's Law, average outstanding I/Os =
// IOPS × latency in seconds (latency is in µs). With the IOPS-weighted latency this is the sum over reads and writes.
export const qdOf = (iops, latUs) => iops == null || latUs == null ? null : iops * latUs / 1e6;

export const qdText = n => n == null ? '—' : n < 10 ? n.toFixed(n < 1 ? 2 : 1) : Math.round(n).toLocaleString();

export function addQd(sp) {
  if (!sp || sp.qd) return sp;
  sp.qd = (sp.iops || []).map((v, i) => qdOf(v, sp.lat?.[i]));
  sp.qdNow = sp.iopsNow === 0 ? 0 : qdOf(sp.iopsNow, sp.latNow);
  sp.qdNormal = qdOf(sp.iopsNormal, sp.latNormal);
  return sp;
}

export const iopsText = n => n >= 10000 ? (n / 1000).toFixed(1) + 'k' : Math.round(n).toLocaleString();

export const rate = b => b >= 1073741824 ? (b / 1073741824).toFixed(2) + ' GiB/s' : b >= 1048576 ? (b / 1048576).toFixed(1) + ' MiB/s'
                : (b / 1024).toFixed(0) + ' KiB/s';

export const latText = us => us == null ? '—' : (us / 1000).toFixed(us < 10000 ? 2 : 1) + ' ms';

export const eventWhen = t => stamp(new Date(t * 1000).toISOString());

export const arrows = s => s.replace(/ -> /g, ' → ');

export const escapeRe = s => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

// An array's name without its domain (array1.example.com -> array1), for tight spaces. IP addresses are kept whole.
export const shortName = name => {
  const s = String(name);
  return /^\d{1,3}(\.\d{1,3}){3}$/.test(s) || s.includes(':') ? s : s.replace(/\..*$/, '');
};

// A filter that matches exactly this text (an array, volume or log summary), not names that contain it.
export const exactFilterText = s => '^' + escapeRe(s) + '$';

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

export const onOff = b => b == null ? null : b ? 'On' : 'Off';

// Latency colour: amber at 3 ms, red at 10 ms (microseconds in).
export const latCls = us => us == null ? '' : us >= 10000 ? 'crit' : us >= 3000 ? 'warn' : '';

// Why a value is amber or red, put first in its tooltips (an empty string when it isn't colored).
export const latReason = us => us == null ? ''
  : us >= 10000 ? `Red: ${latText(us)} is 10 ms or more.`
  : us >= 3000 ? `Amber: ${latText(us)} is 3 ms or more (red at 10 ms).` : '';

export const freeReason = pct => {
  const t = state.thresholds;
  return pct == null ? ''
    : pct <= t.critical ? `Red: ${pct.toFixed(1)}% free is at or below ${t.critical}%.`
    : pct <= t.warning ? `Amber: ${pct.toFixed(1)}% free is at or below ${t.warning}% (red at ${t.critical}%).` : '';
};

// Adds the reason to the top of a tile's or cell's tooltip and of any sparkline tooltip inside it, which is
// what shows when the pointer is over the sparkline.
export function addReason(node, reason) {
  if (!reason) return node;
  node.title = node.title ? `${reason}\n${node.title}` : reason;
  for (const t of node.querySelectorAll('svg > title')) t.textContent = `${reason}\n${t.textContent}`;
  return node;
}
