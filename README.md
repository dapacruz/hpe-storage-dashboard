# HPE Storage Dashboard

Web dashboard for HPE Nimble/Alletra arrays: status, capacity, performance and volumes.

## Features

### Collection

* Every array in `HPEArrayMap.psd1` is read in the background every 5 minutes (`-RefreshMinutes`), up to 10 at a
  time (`-ThrottleLimit`). Page loads never wait on the arrays; **Refresh** starts a round on demand.
* Reachability is decided by ping, not a TCP probe (ThreatLocker can block pwsh's TCP connects). A reachable
  array that can't be read is retried (`-ConnectAttempts`), then shown as **Stale** with its last good numbers.
  Login rejections are never retried.
* Detail data (member arrays, volumes, data reduction, protection) is read every 30 minutes
  (`-DetailRefreshMinutes`), and the array logs (critical, warning and notice entries) after each detail round,
  each array in its own runspace with its own time limit.
* Everything is saved next to the script and reloaded at startup, so a restart shows the last known data at
  once and keeps its history: `cache.json`, `history.json` (capacity, 90 days), `perf.json` (array performance,
  30 days, every sample; `-PerfHistoryDays`), `volperf.json` (volume sparklines, 24 hours), `volused.json` (volume used space, 3-hour values over `-ForecastDays`, at most 90 days), `volhist.bin` (volume
  charts: 15-minute figures for 7 days, hourly for 30), `logs.json`,
  `events.json` (30 days), `summary-notes.json` (executive summary notes, and the fleet's daily figures for the fleet
  summary's month over month), `silences.json` (silenced protection alerts, `-SilenceFile`).

### Page

* **Status tiles**: Arrays, Online, Down, Warning, Critical, Alarms, Hardware. Clicking one filters the table.
* **Fleet capacity**: capacity, used, free, growth per day, data reduction, and the array that will fill soonest.
* **Fleet performance** (last 5 minutes): IOPS, throughput, latency (weighted by IOPS), queue depth, the array with
  the highest of each, and a Spikes tile.
* **Volume performance** (last 5 minutes): the volume with the highest IOPS, throughput, latency (at 50 IOPS or
  more) and queue depth, and how many online volumes have I/O. Clicking one shows that volume.
* **Panels** (collapsible):
  * **Alarms**: every array's alarms, acknowledged ones marked.
  * **Protection**: every volume collection an array owns (upstream; collections holding only downstream replicas
    are the partner's), with its array, replication partner (marked when paused or unreachable), replication lag or
    missed snapshots, level and impacted volumes, worst first; **Show volumes** lists the collection's volumes in
    the Volumes view. Its header counts the fleet's collections at warning and critical, and any Not read. See below.
    **Silence** on a collection stops its protection email for a while (see [Silences](#silences)); a silenced
    collection is marked `Silenced: <reason>, until <date>`, with **Unsilence**. Each array with unprotected volumes
    has a row listing them (amber, after the collections at warning and critical; its tooltip gives each one's
    reason, used data and whether it's connected), with **Show volumes**; the header adds how many there are. When
    this round couldn't read them (protection or the volume list not read), the last list read stays, marked stale
    with when it was read; an array whose volumes were never read is named under the list. Its filter box (regex,
    `!` to exclude) narrows the list, on top of the global filter, by array, collection, partner, level, reason,
    partner health and impacted volume names (`last known` finds stale rows; unprotected rows match by array, volume
    name, reason or `unprotected`); the header counts stay fleet-wide.
  * **Events**: the event timeline (see Email alerts below).
  * **Logs**: the arrays' log entries, grouped by issue or newest first.
  * **Performance**: a heatmap or line charts of every array against its normal for the hour, over 24 hours, 7 days
    or 30 days.
* **Table**, with an **Arrays** and a **Volumes** view:
  * Sort by any column (Ctrl+click for more levels), filter any column, and search all columns. Filters are
    case-insensitive regular expressions; a leading `!` means "not".
  * **Field search**: `field:text` in the search box searches one field, including details that aren't columns,
    e.g. `desc:exchange`, `!compression:on`, `volcoll:gold`, `desc:"two words"`. Field names are the column names
    (any unambiguous start works); press ↓ in the box for the list. Number fields compare numbers, with an
    optional unit: `iops:>10000`, `lat:>2` (ms), `tp:>=1GiB`, `size:>=2TiB` (volume sizes default to GiB, array
    sizes to TiB), `conns:0`, `snap:0` (no snapshots), `lag:>6h` (replication lag, in hours unless `m` or `d` is
    given). `freepct:warning` (or `ok`, `critical`) finds the level an array or volume is at now, not a forecast that
    mentions it; `lag:warning` likewise finds volumes whose protection is at warning. `protection:critical` (or
    `warning`, `"on time"`, `"not read"`, `synchronous`, `new`, `"can't be judged"`) searches a volume's protection level, its volume
    collection's, as the Protection panel words it (`protectionlevel:` works too); `protection:unprotected` finds
    unprotected volumes (see the [glossary](GLOSSARY.md)): online volumes, not replicas, in no volume collection or
    in one without a snapshot schedule that keeps snapshots (`protection:"no snapshot schedule"` finds the latter); volumes that aren't
    judged (offline, downstream replicas) have neither. `replicated:true` finds
    volumes that replicate (to their partner, or are a replica from it), `replicated:false` the rest; `yes`, `no`
    and `replica` work too. Suggestions offer field names as you type, then the values present or a number
    field's examples. Several terms must all match. Plain text still searches every column, hidden ones
    included (plus a volume's description or an array's message), so `critical` also finds volumes whose
    protection is critical. In a volume's details, the search button beside a value finds
    the volumes with the same value.
  * Show, hide and reorder columns with **Columns**; each view keeps its own choice. **Export CSV** saves the rows
    as filtered and sorted: **Shown columns** as the table shows them, or **All fields**: every column, hidden
    ones too, plus the details (for volumes: description, target IQN, settings and read/write figures).
  * Rows show sparklines for used space and performance, badges for alarms (`!`), hardware problems (`HW`) and
    spikes, and a copy button beside array and volume names.
* **Array details** (click a row): capacity chart and forecast, data reduction, volume vs snapshot usage, member
  arrays, hardware, top volumes, alarms, recent events, the array's logs, and 24-hour, 7-day or 30-day performance charts
  (IOPS, throughput, latency, queue depth; read and write).
* **Volume details** (click a row in the Volumes view): the volume's details (description, target IQN), capacity as
  the array shows it (with its volume limit, compression and deduplication), and the same 24-hour, 7-day or 30-day charts.
  Encryption, serial number, volume collection, replication partner, Replicated (Yes, Replica or No), Protection (the
  level, or unprotected) and Replication lag are columns, hidden until turned on in **Columns**; the partner comes from
  the volume's collection, and compression from its performance policy.
* **Global filter** (top of the page): narrows the table and every panel to the matching arrays. The tiles and
  fleet totals stay fleet-wide, so a filter left on never hides a problem from the summary.
* **Themes**: a color theme picker at the top of the page.
* **Queue depth** (in the tiles, table and charts) is calculated as IOPS × latency, because the arrays don't
  report it themselves.

### Protection: replication lag and missed snapshots

Each detail round reads every array's protection schedules (with `replicate_every` and `creation_time`), volume
collections (with `replication_type`, partner and `synchronous_replication_state`), for each schedule its newest
snapshot collection and newest replicated one, the replication partners, and each volume's own last replicated
snapshot.
Each replicating schedule is judged on its **replication lag**, the time since its newest replicated snapshot
collection was taken, against how often it replicates: its period × replicate-every (an hourly schedule that
replicates every 4th snapshot replicates every 4 hours). Only the days and hours the schedule runs count, in the
array's time zone: a schedule that runs 08:00 to 18:00 on weekdays isn't behind on Monday morning, and one whose
hours run past midnight keeps its runs after midnight with the evening before. On a daylight-saving change, a
time the clock skips has no run, and a time it repeats runs once, the first time.

Every schedule, replicating or not, is also judged for a **missed snapshot** by the same rule: the time since its
newest snapshot collection was taken, against its period (replicate-every doesn't apply), counting only its days
and hours. A schedule's level is the worse of the two, and a collection's level is its worst schedule's, so a
failing daily schedule isn't hidden by a working hourly one. An on-time collection shows its replication lag where
it replicates, its newest snapshot's age otherwise. A schedule with no period is left out. Judgements are as of
the last detail round.

| State | When |
| --- | --- |
| New (gray) | a schedule with no snapshot (or, replicating, no replica) yet isn't judged until its first expected run plus the warning margin, counted from its creation; then amber and red as usual. A collection whose schedules are all new is new. |
| Synchronous (green when in sync, gray otherwise) | a synchronous-replication collection isn't judged on replication lag: it shows Synchronous with the array's sync state (in sync, out of sync). Its schedules are still judged for missed snapshots, and a missed one makes it amber or red. |
| Not read (gray, faded) | the round couldn't read the array's protection (a failed request). Its collections keep the level they had when last read, marked stale, and the error is shown; a read failure is never a recovery. Kept across restarts (the cache file holds it). |
| Can't be judged (gray) | the collection has a snapshot schedule, but none could be judged (incomplete data, or protection cached by an older version): it keeps its last alert level, and nothing is emailed until it is judged; a baseline lists it at that level. |
| No snapshot schedule (gray) | the collection has no snapshot schedule that keeps snapshots (a synchronous one shows Synchronous instead). |

| Level | When | Parameter |
| --- | --- | --- |
| On time (green) | lag (replication, or a missed snapshot's) at most the warning point | |
| Warning (amber) | lag above 2 × the interval (replication, or the snapshot period); where that would reach critical (daily and weekly schedules), above halfway between the interval and critical, so every schedule warns first | `-ProtectionWarnFactor` (2) |
| Critical (red) | lag above 4 × the interval, or above 24 hours if that's sooner; 48 hours for schedules replicating every 12 hours or less often; never sooner than warning; or nothing taken at all by a schedule whose creation time isn't known | `-ProtectionCritFactor` (4), `-ProtectionCritHours` (24) |

So an hourly schedule is amber above 2 hours and red above 4; a 6-hourly one amber above 12 hours and red above 24;
an 8-hourly one amber above 16 and red above 24; a 12-hourly one amber above 24 and red above 48; a daily one amber
above 36 hours and red above 48; a weekly one amber above 10.5 days and red above 2 weeks. The 12- and 48-hour figures
are half and twice `-ProtectionCritHours`.

The Register script passes the three parameters on when given.

**Impacted volumes** are the volumes a collection's problem exposes: every online volume in a collection at warning
or critical, leaving out offline volumes and downstream replicas, plus any single volume whose own last replicated
snapshot (the volume's `last_replicated_snap`) lags the newest of the rest of its collection by more than its most
frequent replicating schedule's amber margin, even when the collection is on time. Such a volume is listed with its
own lag and searches as warning; the others carry the collection's lag and level. The Volumes view's `lag:` and
`protection:` fields search them.

**Replication partners** are read too (`paused`, `is_alive`). A collection whose partner is paused or unreachable
shows it, and when it is behind the partner is its reason: `behind: partner paused`, `behind: partner unreachable`.
When the partner is itself monitored by the dashboard (its group name matches), it is cross-checked: the panel says
when that array can't be read here, and a collection behind for no reported reason gives `behind: partner array
down`. Failing to read the partners leaves the array's protection Not read, like the rest.

**Unprotected volumes** (see the [glossary](GLOSSARY.md)) are online volumes, not downstream replicas, with no
snapshot schedule: in no volume collection, or in one without a schedule, connected or not. A schedule that keeps no
snapshots (`num_retain` 0) is no schedule: its collection's volumes are unprotected, and it isn't judged. The
Protection panel lists them per array; when a round can't read them (protection or the volume list not read), the
last list read is shown, marked stale. Each detail round compares them with the last judgement: a volume unprotected
now that wasn't (taken out of its collection, its collection's schedules deleted or set to keep no snapshots, a new
volume created without a schedule, one back online) is a `protection` event, emailed; one that has a snapshot
schedule again is recorded as Cleared, and emailed when its warning was (however long ago, as for a volume
collection). Each array's last list is also kept in the event file, so a restart without the cache file still finds
the changes. Volumes already unprotected when an array is first judged aren't emailed, and an array whose list
wasn't read this round is compared when it is again. The summaries' unprotected data counts the same volumes.

## What the colors mean

Amber means warning and red means critical. Hovering over anything colored, including a tile's sparkline, shows
why on the first line of the tooltip, for example `Amber: 3.88 ms is 3 ms or more (red at 10 ms)` or
`Amber: nimble04 latency at 4.2× normal (red at 5×, or latency of 10 ms or more)` or
`Amber: replicated 14h ago, schedule replicates every 6h (red at 24h)`, then the rule. The Protection panel's
gray states explain themselves the same way (`Not read: …`, `Synchronous: …`, `New: …`), and list each schedule's
judgement.

| Where | Amber | Red |
| --- | --- | --- |
| Free %: arrays, volumes and the fleet Used/Free tiles | ≤ 15% free (`-WarningPercent`) | ≤ 10% free (`-CriticalPercent`) |
| Latency: the fleet Latency tile and both Highest latency tiles | ≥ 3 ms | ≥ 10 ms |
| Forecast under an array's Free % bar | next level within 30 days | within 7 days |
| Soonest full tile | within 90 days | within 30 days |
| Spikes tile | any array spiking (≥ 3× normal, `-SpikeFactor`) | a spike at ≥ 5× normal, or latency ≥ 10 ms |
| Alarms tile, alarm badge | a warning alarm | a critical alarm |
| Hardware tile, HW badge | a warning hardware problem | a critical hardware problem |
| Down tile | (not used) | any array unreachable, login rejected or in error |
| Status pill | Stale (answers ping, can't be read) | Unreachable, Login failed, Error |
| Protection panel: an array's unprotected volumes | any online volume, not a replica, with no snapshot schedule | (not used) |
| Protection panel: a volume collection's dot and reason | replication lag (or a missed snapshot, against the snapshot period) above 2× its schedule's interval (`-ProtectionWarnFactor`), or halfway to red where that would reach it | above 4× (`-ProtectionCritFactor`) or 24 hours (`-ProtectionCritHours`), whichever is sooner; 48 hours when it replicates every 12 hours or less often; never before amber |

* **Rows** are tinted by the worst of the array's free space, alarms and hardware, with a colored bar at the
  left. A down array or an offline volume gets a red bar. Info alarms show a badge but don't tint the row.
* **Stale figures** (an array that couldn't be read this round) are gray italic.
* **Row sparklines** turn red while the array has a spike in that metric.
* **Performance heatmap**: shades start at 2× the array's normal for the hour, then 3× and 5×. An outline marks a
  slot that met the spike rule.
* **Tab icon**: its dot is red if any array is down or critical, amber if any is at warning or stale, gray while the first
  round is checking, and green otherwise.
* The 3 ms and 10 ms latency levels, and the 30/90-day and 7/30-day forecast levels, are fixed in the page.

## Executive summaries

### Fleet summary

The place to start: the whole fleet on one page, to see which arrays need a closer look, then an array's summary for
the detail. Open it from **Executive Summaries** (**Fleet overview**) or the **Summary** picker on any summary page
(`summary.html?fleet=1`).

* **Page 1**: tiles (capacity used, data reduction, items to act on, open support cases), **Needs attention** (red:
  act now, amber: plan within 6 months; each line names the arrays, the issue and what to do; NimbleOS updates are
  grouped by the release offered; each volume collection at warning (amber) or critical (red) is a line of its own,
  naming its array, the collection, why (behind on replication, with a paused or unreachable partner as the cause, or
  missed snapshots), its impacted volumes and what to do; a silenced one stays listed, marked `Silenced: <reason>,
  until <date>`, and one whose protection couldn't be read keeps its last judgement, marked `Stale: last judged
  <date>`) and a status grid of every array: capacity, performance, protection, NimbleOS,
  health, support cases and the recommendation. Array names link to their summaries.
* **Page 2**: month over month (see below), capacity used and capacity runway (days to full) per array, a
  performance table and latency chart, data reduction per array, and the NimbleOS versions in use.
* **Levels**: capacity is red when an array is full within 90 days or at `-CriticalPercent`, amber within 180 days or
  at `-WarningPercent`; performance amber from 3 ms average or 10 ms p95 latency or 80% CPU (red from 5 ms, 20 ms or
  90%); protection is the array's **protection level**: the worse of its share of data with no snapshot schedule
  (counting online volumes that aren't replicas; amber from 10%, red from 50%) and its worst volume collection
  (warning amber, critical red), e.g. `1 critical · 12% unprotected`, marked `(stale)` when its protection couldn't
  be read; n/a ("Replicas only", "Offline only") on an array holding nothing else; NimbleOS amber when a
  newer release is offered (not counting releases on HPE's denied list); health red when the array couldn't be read,
  has a critical alarm or a hardware problem. An InfoSight recommendation typed into an array's notes is listed too.
* **Month over month**: once a day the fleet's headline figures (capacity, used, saved, IOPS, throughput, unprotected
  data, attention items, arrays behind on NimbleOS, support cases) are kept in `summary-notes.json` for 400 days. The
  summary compares today with the day nearest 30 days ago (at least 21 days ago), so the comparison starts three
  weeks after upgrading. Unprotected data is compared only with days kept since it stopped counting offline volumes
  and replicas, so for the first weeks after that upgrade it shows no earlier figure.
* **One document**: **Include each array's summary** puts every array's summary after the overview, and the names
  jump to them (each links back). **Word (.docx)** downloads that document, and **Email fleet summary** in Executive
  Summaries (or **Email…** on the fleet page) sends it as one PDF or Word attachment; the PDF keeps the links.

### Array summaries

One summary per array, in the layout of the InfoSight executive summary: headline tiles (data reduction, capacity
saved, open support cases, recommendation), key findings, then numbered sections: 1. capacity and performance,
2. open support cases, 3. space savings, 4. data protection by application; and an appendix of charts.

* **View and print**: **Executive Summaries** in the Arrays table's bar lists every array with an **Open** link, and an
  array's details have an **Executive summary** link. The summary page (`summary.html?array=<name>`) prints on
  portrait pages with the charts on landscape pages; **Print / PDF** saves it as a PDF.
* **Word documents**: **Word (.docx)** on the summary page downloads it. The server writes the document itself (no
  Word or extra module needed); the charts are native Word charts.
* **Email**: in **Executive Summaries**, tick arrays and **Email selected**, or **Generate all and email**. One email
  holds a document per array, as **PDF** or **Word** (the **As** choice, remembered in the browser). **Email…** on a
  summary page sends that one. PDFs are the summary page printed by a headless Microsoft Edge or Google Chrome on the
  server (found where they are usually installed, or `-PdfBrowserPath`), so they match **Print / PDF**; without
  either, PDF is unavailable and Word is used. Emailing uses the alert settings
  (`-SmtpServer`, `-SmtpPort`, `-SmtpUseSsl`, `-SmtpCredentialPath`, `-MailFrom`), so it needs email alerts set up;
  the recipients default to `-MailTo` and can be changed before sending.
* **Monthly email**: `-SummaryEmailDay 1` (1-28) emails the fleet summary, with every array's summary after it as one
  document, once a month, on that day at
  `-SummaryEmailTime` (server clock, default 07:00), as `-SummaryEmailFormat` (Pdf, the default, or Word), to
  `-SummaryMailTo` or else `-MailTo`. If the dashboard isn't running then, it goes out when it next starts, up to 3 days
  late (after that the month is skipped); a failed send is retried every 30 minutes in that time. The month sent is
  kept in `summary-notes.json`, so a restart doesn't send it twice. The Executive Summaries dialog shows the schedule
  and the next date. `Register-HPEStorageDashboardTask.ps1` passes the same parameters.
* **Sections**: to ease readers in, any section can be left out (everything is shown by default). `-SummaryHide`
  takes a list (`-SummaryHide Protection,SupportCases`) of `Capacity`, `Performance`, `SpaceSavings`, `Protection`,
  `SupportCases`, `Recommendation`, `KeyFindings`, `Appendix`, `MonthOverMonth`, `NeedsAttention`, `NimbleOS`,
  `Health`. It is the default for the monthly email and for anyone who hasn't chosen. **Sections** on the summary page
  and **Sections shown** in Executive Summaries are checkboxes for the same list (ticked = shown); a choice is kept
  in the browser and applies to the page, **Word (.docx)**, the PDF and the email (**Use the server's default** forgets
  it). A link can say it too: `summary.html?fleet=1&hide=Protection` (an empty `hide=` shows everything). Leaving a
  section out also leaves out what is derived from it: its key findings, its fleet attention items (and the counts and
  tiles that follow), grid column, month over month rows and legend; later sections renumber. The fleet's figures kept
  for month over month stay complete, and the dashboard's own views are not affected. Hiding only keeps a section off the page, documents and email text: the figures are still in the `/api/summary` data, so it isn't an access control. Typed-in text (notes, extra
  findings, a recommendation's wording) is shown as typed.
* **Notes**: what the arrays can't report comes from InfoSight or the support portal, so it is typed in with **Edit
  notes** on the summary page, or click the support-case tile or section 2 text to edit in place: open support cases
  (default 0) and the section 2 text (blank = *No open support cases.*), InfoSight's recommendation and its detail
  (e.g. *Add capacity* / *Populate drive Bank B*), controller CPU %, and extra findings (one per line; the first
  sentence is bold). They are kept in `summary-notes.json` (`-SummaryNotesFile`) and used in the page, the Word
  document and the email. Without a recommendation, one is worked out: *Add capacity* at the warning level or when
  the forecast fills the array within 180 days, *Update NimbleOS* when the array's software update list (what the
  web UI's upgrade page shows) offers a newer release, or its members differ, otherwise *None needed*. If that list
  can't be read, an older NimbleOS than another monitored array counts instead. The tile's label says which kind it is:
  hardware, software or both (under *None needed*, "Hardware or software upgrade"). A typed-in recommendation is classified by its wording
  (NimbleOS, firmware, software or release is software; capacity, drives, shelves or controllers are hardware).

Where the figures come from:

| Section | Source |
| --- | --- |
| Space savings | The group's compression and deduplication savings; pre-savings = used + both savings. |
| Capacity and performance | Used/free, the growth forecast; performance = the last 30 days (`-SummaryDays`), weekdays 5 AM to 5 PM Pacific Time (IOPS, throughput, latency, queue depth = IOPS x latency; average and peak), and spikes. Until 30 days are collected, it says how many days it covers. |
| Data protection: replication status | The array's volume collections as the [Protection panel](#protection-replication-lag-and-missed-snapshots) judges them. The table's **Replication** column is the worst level of each application's volumes (a volume's is its collection's, or warning alone lagging the rest; `—` with none judged), and under the table a sentence says how many collections need attention, with a row for each one at warning or critical (or never read): partner, why, lag, impacted volumes, and its silence (reason and until date), since a silence stops email only. When the array's protection couldn't be read, each keeps its last judgement, marked stale (`*` in the column, `(stale)` in the rows, and a note with when it was judged). The Word document and the emails' table (Protection, as the fleet grid gives it) show the same. |
| Data protection by application | Each volume's performance policy's application category (the policy's name when unassigned), and its volume collection's snapshot schedules: frequency is the shortest interval, retention the longest (snapshots kept × interval, counting the schedule's hours and days), replicated when a schedule or the collection has a partner. Shares are of each application's used space, counting online volumes that aren't replicas (a replica is protected through its source, an offline volume serves no data); those left out are given under the table. Unprotected data is the [unprotected volumes](#protection-replication-lag-and-missed-snapshots)' share (no snapshot schedule: in no volume collection, or in one without a schedule that keeps snapshots), the same volumes the Protection panel lists. |
| Key findings: thin provisioning | The volumes' provisioned sizes against the array's capacity, and against capacity x the data reduction ratio. |
| Key findings: snapshot overhead | The group's snapshot and volume usage (after compression, before deduplication); the application with the most snapshot data and its usual retention. |
| Key findings: unconnected volumes | Online volumes with no host connections, and offline volumes, leaving out replicas on a replication destination. |
| Key findings: drives | The hardware scan: drives in use and spare, RAID rebuilds, drive problems and the most-worn SSD (SMART 177, 100 = new). |
| Key findings: NimbleOS | The array's software update list (`Get-NSSoftwareVersion`: installed, downloaded, available; withdrawn releases ignored), as of the array's last check with HPE. If it can't be read, the version against the newest one on any monitored array. Also group members on different versions. |
| Support cases, CPU, InfoSight recommendation | Typed-in notes. |

## Email alerts

Off unless both `-SmtpServer` and `-MailTo` are set (pass them to `Register-HPEStorageDashboardTask.ps1`). The
line under the tiles shows whether alerts are on, when the last email went, and any send error.

### What triggers an alert

After each collection round, every array is compared with the previous round. Each change is recorded as an
event in the Events panel; the ones below are also emailed.

| Kind | Event | Level |
| --- | --- | --- |
| `status` | Array becomes Unreachable, Login failed or Error (with the reason) | Critical |
| `status` | Array becomes Stale (answers ping but can't be read) | Warning |
| `status` | Array back Online | Cleared |
| `capacity` | Free space falls to the critical level (10% free, `-CriticalPercent`) | Critical |
| `capacity` | Free space falls to the warning level (15% free, `-WarningPercent`) | Warning |
| `capacity` | Free space improves to a better level | Cleared |
| `alarm` | New unacknowledged critical alarm | Critical |
| `alarm` | New unacknowledged warning alarm | Warning |
| `alarm` | Alarm cleared on the array | Cleared |
| `hardware` | New hardware problem: controller, power supply, fan, temperature, shelf, disk, RAID rebuild, SMART | Critical or Warning, by the problem's severity |
| `hardware` | Controller failover (the active controller changed) | Warning |
| `hardware` | Hardware problem cleared | Cleared |
| `performance` | Latency, IOPS or throughput spike: at least 3× (`-SpikeFactor`) the array's normal for that hour of day | Critical at 5× or more, or latency of 10 ms or more; otherwise Warning |
| `performance` | Spike back to normal (with its duration and peak) | Cleared |
| `protection` | A volume collection's level changes to warning or critical (on time → warning, warning → critical, critical → warning, ...), with its reason (e.g. `behind: partner paused`), its lag and its impacted volumes | Critical or Warning, by the new level |
| `protection` | A volume collection back on time | Cleared |
| `protection` | A volume collection at warning or critical loses its snapshot schedules (deleted, or set to keep no snapshots): not "back on time" but no longer judged; its volumes are alerted on as unprotected | Warning (sent with `-NotifyLevel Critical` too, after a critical) |
| `protection` | A volume becomes unprotected (taken out of its volume collection, its collection's schedules deleted or set to keep no snapshots, a new volume created without a schedule, one back online), with why | Warning |
| `protection` | An unprotected volume has a snapshot schedule again | Cleared |
| `protection` | Baseline email: the first time an array's protection is judged, every volume collection already at warning or critical, in one email (with `-NotifyLevel Critical`, the critical ones only) | Critical or Warning, by each one's level |

A spike also needs a meaningful absolute level: latency of at least 2 ms with at least 100 IOPS, IOPS at least
1,000 above normal, or throughput at least 100 MiB/s above normal. "Normal" is that array's median for the same
hour over the history kept (30 days).

Protection is judged on detail rounds (see [Protection](#protection-replication-lag-and-missed-snapshots)), and
emailed on changes only: a collection that stays at warning or critical is never emailed again, however long it
stays. A collection's level counts only as on time, warning or critical (new, synchronous and no schedule count as
on time). The **baseline email** brings existing problems to your attention once: it is sent the first time an
array's protection is judged with `protection` emailed (first start, an array added, or `protection` added to
`-NotifyKinds`), and marked in the event file once sent, so a restart doesn't send it again (one that couldn't be
sent before a restart is sent after it). That round's changes on the array
are recorded in the Events panel but left out of the email, since the baseline lists them.

### Silences

A **silence** stops protection email about one volume collection for a while, for a problem you already know about
(a partner being moved, a replication being rebuilt). Set it with **Silence** on the collection's row in the
Protection panel: a reason is required, and it runs to the end of a day you pick (today by default, the date when
you click Silence; at most 90 days on), in your browser's time zone. It stops email
only: the collection still shows in the panel (marked `Silenced: <reason>, until <date>`), in the counts and in
the summaries, and its changes are still recorded in the Events panel.

* While silenced, nothing about the collection is emailed, including going from warning to critical, and it is left
  out of a baseline email.
* Back on time, its **Cleared** is emailed (however long ago its problem began) when its warning or critical would
  have been emailed but for the silence (with `-NotifyLevel Critical`, only after a critical), and the silence ends,
  so a later problem alerts again.
* At the end of its day, the silence ends at the collection's next judgement (the
  next detail round); until then it still holds and shows. If the collection is still at warning or critical, one
  email says so (`volcoll-2: silence expired, still Warning (behind)`; a change that round is emailed as usual, its
  text ending `(silence expired)`), at the usual level (with `-NotifyLevel
  Critical`, only for a critical one); after that it is emailed on changes as usual. A collection whose protection
  can't be read (Not read) keeps its silence until it is read again.
* **Unsilence** ends it by hand; nothing is emailed then.
* A silenced collection that loses its snapshot schedules (deleted, or set to keep no snapshots) isn't late any more:
  the silence ends, and the warning saying so is emailed, as are its volumes, now unprotected. With `-NotifyLevel
  Critical`, that warning is emailed only after a critical (so the last email doesn't still say critical), and the
  volumes' warnings aren't.
* Setting a silence, and ending it by hand, on recovery or on its date with the collection on time, are recorded in
  the Events panel (info level, never emailed); an expiry on a collection still at warning or critical is the event
  above. A collection that is deleted or renamed loses its silence.

Silences are kept in `silences.json` next to the script (`-SilenceFile`), keyed by array, kind and collection, with
when each was set, so a restart keeps them. The page sets them through `POST /api/protection/silence` with a JSON
body `{ "array", "collection", "reason", "until": "yyyy-MM-dd", "untilAt" }`: `untilAt` is the end of that day where
it was picked (Unix seconds; the page sends its own); without it the silence runs to the end of that day on the
server, and without `until` to the end of the day 30 days on. `{ "array", "collection", "remove": true }` ends a
silence. A request with no reason, an end already past or more than 90 days ahead, an `untilAt` that isn't the end
of its `until` in any time zone, an unknown array or collection, or a removal with no silence to remove is answered
400.

### What is never emailed

* Anything about individual volumes (the Volumes view and volume tiles are for looking, not alerting), except a
  volume becoming unprotected and protected again.
* Unprotected volumes that were already unprotected when their array was first judged, and unprotected volumes
  that couldn't be read this round (no change until they're read again).
* Array log entries (the Logs panel).
* Capacity forecasts (days to full).
* Info-level events: alarms acknowledged, alarms that were already acknowledged when they appeared, and
  info-severity alarms.
* Protection reminders: a volume collection still at warning or critical after its change (or baseline) was
  emailed.
* Protection that can't be read (Not read): it's never a change, so neither a problem nor a recovery is emailed;
  the next round that reads it is compared with the level it had when last read.
* A silenced volume collection's problems (see [Silences](#silences)).

### How emails are sent

* **One email per collection round** at most, holding every new event at or above the level. The subject gives
  the counts and the most severe event, for example
  `[HPE arrays] 1 critical, 2 warnings - nimble03: Online -> Unreachable (...)`. The body is a table (time,
  level, array, kind, event) with a link to the dashboard (`-DashboardUrl`).
* **Level**: `-NotifyLevel Warning` (the default) sends warnings and criticals; `Critical` sends criticals only
  (and recoveries, and the warning that a collection last emailed as critical lost its snapshot schedules).
* **Kinds**: `-NotifyKinds` limits it to some of `status`, `capacity`, `alarm`, `hardware`, `performance`,
  `protection` (default: all).
* **Cleared** events are sent only for an array that was emailed about (warning or critical) in the last 24 hours,
  so a recovery is never news about something nobody was told. A volume collection's recovery is sent when its
  problem was emailed (a change or the baseline), however long ago; that is kept in the event file across restarts
  (see `docs/adr/0001-protection-recovery-emailed-per-collection.md`).
* **Repeats**: the same message for the same array isn't sent again within 60 minutes
  (`-NotifyRepeatMinutes`), so a flapping array doesn't flood the inbox. Protection is the exception: it is
  recorded on changes only (at most once per detail round), so each one is sent, and the last email always says how
  things are (a volume protected, unprotected and protected again within the hour sends all three).
* **Restarts**: the first round after a restart compares with the saved snapshot, so changes while the dashboard
  was stopped are reported. With no saved snapshot (first ever run, or a new array), nothing is reported until
  the second round. Protection also keeps each volume collection's last level in the event file, so it is compared
  with that when the snapshot is missing (or was saved by a run on other arrays), rather than reporting nothing or
  everything again. Those levels were judged with the thresholds of the run that kept them: a restart without the
  snapshot and with new `-Protection*` thresholds reports the collections the new thresholds move as changes.
* **Failures**: sending never holds up the dashboard. If the relay can't be reached or times out (60 seconds), the
  events wait and are retried 5 minutes later; up to 200 are kept (the oldest dropped first, baseline emails last).
  A protection problem dropped that way was never emailed, so its recovery isn't sent either. Failures are logged
  and shown on the page.
* **Relay**: port 25 by default (`-SmtpPort`), STARTTLS with `-SmtpUseSsl`, and a login with
  `-SmtpCredentialPath` (a DPAPI credential file created as the task's account). Sender defaults to
  `hpe-storage-dashboard@<this server's domain>` (`-MailFrom`).
* **Testing**: `-SendTestNotification` sends a test email at startup. The Register script doesn't pass it or
  `-NotifyRepeatMinutes`; add them to the task's arguments if needed.

## Layout

| Path | What it is |
| --- | --- |
| `Start-HPEStorageDashboard.ps1` | Entry point: parameters, credential, array inventory, the server loop. |
| `Register-HPEStorageDashboardTask.ps1` | Registers the server as a scheduled task. |
| `src\*.ps1` | The server's code, one file per area (see below). |
| `tools\Test-HPEStorageDashboard.ps1` | Checks syntax and file references without starting the dashboard. |
| `tools\Start-HPEStorageDemo.ps1` | Runs the dashboard against the recorded arrays in `tests\fixtures` (no toolkit or array needed); `-Replication` runs two partner arrays, to show replication faults. |
| `tools\Export-HPEStorageFixture.ps1` | Captures scrubbed sample responses from live arrays into `tests\fixtures`. |
| `shared\` | A copy of `Connect-HPEGroup.ps1` and `HPEArrayMap.psd1`, for setting up another workstation. |
| `tests\fixtures\` | Scrubbed sample array responses for testing without an array. |
| `tests\Test-HPEStorageDashboardFixtures.ps1` | Starts the dashboard against the fixtures and checks what it serves. |
| `tests\Connect-FixtureGroup.ps1` | Stands in for `Connect-HPEGroup.ps1` in that test: answers from a fixture folder. |
| `tests\Test-ProtectionSchedule.ps1` | Checks the schedule judgement behind replication lag and missed snapshots, with fixed times. |
| `tests\Test-UnprotectedVolumes.ps1` | Checks which volumes are judged unprotected, and how two judgements' lists differ. |
| `tests\Test-ProtectionNotify.ps1` | Checks which protection events go into an email: the repeat window, and a queue too long to send. |
| `tests\Test-SummaryProtection.ps1` | Checks which volumes the summary's data protection counts (online, not replicas). |
| `tests\Test-SummaryReplication.ps1` | Checks the summaries' replication status and the fleet grid's protection level and attention items. |
| `tests\stubs\` | An empty `HPEStorage` module, so the test also runs where the toolkit isn't installed. |
| `PSScriptAnalyzerSettings.psd1` | PowerShell analyzer rules (used by VS Code's PowerShell extension). |
| `jsconfig.json`, `types\` | Turns on VS Code's JavaScript checking for `wwwroot\js`. |
| `.vscode\` | Workspace settings: analyzer, formatting, line endings. |
| `wwwroot\index.html` | Page markup. |
| `wwwroot\css\dashboard.css` | Styles and themes. |
| `wwwroot\js\main.js` | Page entry point: render, polling, event wiring, start-up. |
| `wwwroot\js\state.js` | The page state object every module shares. |
| `wwwroot\js\ui.js` | Error banner, toggle buttons, scrolling to the table or an array's row. |
| `wwwroot\js\format.js` | Number/size/time formatting, severity helpers, sparklines, `$` and `el`. |
| `wwwroot\js\columns.js` | Column definitions for both views, CSV export, column order and visibility. |
| `wwwroot\js\filters.js` | Global filter, column and tile filters, the visible rows. |
| `wwwroot\js\search.js` | Table search: plain text and `field:text` terms, the suggestion list. |
| `wwwroot\js\table.js` | The Arrays/Volumes table, its header and sorting, and the view switch. |
| `wwwroot\js\tiles.js` | Status and fleet tiles, header line, tab icon. |
| `wwwroot\js\alarms.js`, `protection.js`, `events.js`, `logs.js` | The Alarms, Protection, Events and Logs panels. |
| `wwwroot\js\perf.js` | The Performance panel (heatmap and lines). |
| `wwwroot\js\detail.js` | An array's expanded details. |
| `wwwroot\js\volumedetail.js` | A volume's expanded details (Volumes view). |
| `wwwroot\js\summaries.js` | The Executive Summaries dialog: open, select and email. |
| `wwwroot\js\summarysections.js` | The sections list (ticked = shown) shared by the summary page and that dialog. |
| `wwwroot\js\summaryformat.js` | The PDF / Word choice for emailing summaries. |
| `wwwroot\summary.html`, `js\summary.js`, `css\summary.css` | The printable fleet and array summary pages, and an array's notes. |
| `wwwroot\img\` | HPE logo layers. |

`Connect-HPEGroup.ps1` and `HPEArrayMap.psd1` are shared with other HPE scripts and live in
`$HOME\Scripts\HPEStorage`. `shared\` holds a copy of each; the dashboard doesn't read
them from there.

The server reads `wwwroot` from disk and re-reads a file when it changes, so page edits show on the next
browser reload without restarting the task. PowerShell changes need a task restart.

Runtime data (`*.json`, `volhist.bin`, `cred.xml`, `logs\`) sits next to the script and is not part of the source.

## JavaScript modules

The page uses native ES modules (`<script type="module">`), so there is no build step. Each file imports what
it uses from the others and exports its own top-level names. A value another module needs to change goes
through a function in the module that owns it (for example `useViewColumns` in `columns.js`), because imported
bindings are read-only.

## PowerShell files

`Start-HPEStorageDashboard.ps1` dot-sources the files in `src` into its own script scope, in a fixed order. They
see its parameters and share its `$script:` variables, exactly as when everything was one file. Files that
set up state at load time (reading a history file, say) must load before anything that uses it.

| File | What it holds |
| --- | --- |
| `Logging.ps1` | The dashboard log, and `Get-ErrorLocation` for file:line in messages. |
| `Common.ps1` | Shared helpers: `Get-FieldValue` (a field that may be missing), `Save-FileAtomic` (temp file and swap), `Get-VolumeKey`, and which volumes protection judges (`Test-OnlineNonReplicaVolume`, `Test-ReplicaVolume`). |
| `Protection.ps1` | Judging replication lag and missed snapshots per schedule and volume collection, partner health, impacted volumes, unprotected volumes and each volume's protection (for `/api/volumes`), and the `/api/protection` data. |
| `Collector.ps1` | The script block the collection thread job runs: ping, connect, read each array. |
| `Capacity.ps1` | Capacity history and the days-to-full forecast. |
| `PerfHistory.ps1` | Per-array performance history. |
| `Volumes.ps1` | Per-volume history and the volume list. |
| `PerfAnalysis.ps1` | Spike detection, baselines, sparklines, heatmap, fleet trends. |
| `Collection.ps1` | The snapshot and starting a collection round. |
| `ArrayLogs.ps1` | Array log collection and its cache. |
| `CollectionResults.ps1` | Taking in a finished round, last-good data, the collection schedule. |
| `Fleet.ps1` | Fleet totals, the log summary and the `/api/status` payload. |
| `Events.ps1` | The event timeline and email notifications, including protection level changes and the baseline email. |
| `Silences.ps1` | Silences for protection alerts: kept in `silences.json`, set and removed through `/api/protection/silence`. |
| `Summary.ps1` | Executive summaries: the figures and findings, the typed-in notes, emailing them. |
| `SummaryDocx.ps1` | An executive summary as a Word document (OpenXML, with native charts). |
| `FleetSummary.ps1` | The fleet summary: every array's summary rolled up, month over month, and its Word document. |
| `Http.ps1` | HTTP responses, serving `wwwroot`, and request routing (`Invoke-DashboardRequest`). |

## Checking changes

Run `.\tools\Test-HPEStorageDashboard.ps1` before restarting the task. It parses every PowerShell file, checks
the dot-source list and that no function is defined twice, and checks the web page's file references.

Run `.\tests\Test-HPEStorageDashboardFixtures.ps1` after changing anything in `src`. It starts the dashboard on a
free port against the recorded arrays in `tests\fixtures` (no real array is contacted), waits for a collection,
and checks every array's row against its fixture, every route, and what happens when things go wrong: a failed
disk, a power supply fault, an open critical alarm, REST pages failing (and the fallbacks), and a rejected
login. It then runs a second dashboard that emails a fake SMTP relay inside the test, forces detail rounds
(as the Refresh button does) and switches faults on between them, checking that an alarm sends exactly one
alert email, and a third that drives one array's protection through fixture faults: a missed snapshot on one of a
collection's two schedules (`snapmissed`), replication from on time to warning to critical (`replbehind`,
`replcritical`), protection that can't be read (`protread`, and a failed snapshot collection request, `snaperror`,
rather than reading every snapshot collection) showing Not read with the last level kept and marked stale, and back,
with each step's replication status in the array's summary and the fleet summary (protection level, Needs attention,
and both Word documents still built); and restarts it to check the protection version survives a restart. A fourth runs one array with its monitored
partner: the partner paused (`partnerpaused`) or unreachable (`partnerdown`), the reason it's behind; impacted
volumes leaving out offline ones and a member reporting itself a replica (`replica`); one volume lagging the rest of
an on-time collection (`vollag`); and each volume's lag and protection level in `/api/volumes`. The fixtures also
hold a synchronous collection, checked to show as Synchronous and never judged on lag. A fifth emails protection
changes through the fake relay (the baseline email, changes only, `-NotifyLevel Critical`, `-NotifyKinds`), and a
sixth silences a collection: the silence route's refusals, the silence kept across a restart, no email while
silenced, Cleared on recovery, and one email when a silence expires. A seventh lists an array's unprotected
volumes and emails each change: one taken out of its collection (`unprotected`) and back, a new volume
(`newvolume`), a collection's schedules keeping no snapshots (`noretain`) and back; none for those already
unprotected, on unchanged rounds or after a restart; the last list kept, stale, with the volume list unread
(`volumefail`); and a change found after a restart without the cache file. It takes about a minute.

Run `.\tests\Test-UnprotectedVolumes.ps1` after changing which volumes count as unprotected, and
`.\tests\Test-ProtectionNotify.ps1` after changing which protection events are emailed. Every fixture dashboard's
log is also checked for steps the server caught and logged as failed (`Protection events failed` and the like), so
a failure that doesn't stop a round still fails the test.

Run `.\tests\Test-ProtectionSchedule.ps1` after changing how schedules are judged. It calls the judgement with
fixed times: a weekday schedule on Monday morning, hours past midnight, daylight-saving changes, replicate-every,
the threshold boundaries, the 24- and 48-hour caps, new schedules before their first expected run, and missed
snapshots.

Run `.\tests\Test-SummaryProtection.ps1` after changing the summary's data protection. It checks, on hand-made
volume lists, that only online volumes that aren't replicas are counted, the rest given under the table, and that
an array of replicas and offline volumes only has no shares of its own.

Run `.\tests\Test-SummaryReplication.ps1` after changing replication in the summaries. It checks, on hand-made judged
protection and silences, an array's volume collections worst first (silenced ones marked, Not read ones as last
judged and stale), the protection table's Replication column, and the fleet grid's protection level (the worse of the
unprotected share and the worst collection) with an attention item per collection at warning or critical.

## Deploying from a zip

A zip downloaded from the internet marks every file it extracts, and the execution policy then won't run the
scripts (the task fails before the dashboard can log anything). Unblock the zip before extracting it:
`Unblock-File -Path .\HPEStorageDashboard-*.zip`.

## Editing in VS Code

Open the app folder itself (File > Open Folder) so VS Code picks up `.vscode`, `jsconfig.json` and the analyzer
settings.

* **JavaScript**: problems in `wwwroot\js` show in the Problems panel as you type, including a name used without
  being imported, a misspelled function, or the wrong number of arguments. The project is kept at zero
  problems, so anything that appears is new.
* **PowerShell**: with Microsoft's PowerShell extension installed, the analyzer flags aliases, positional
  parameters, `$null` on the right of a comparison, casing and brace/indent style, using
  `PSScriptAnalyzerSettings.psd1`. Shift+Alt+F formats a file in the project's style; saving doesn't reformat.

## Adding an API route

Add a case to the `switch` in `Invoke-DashboardRequest` (`src\Http.ps1`). Keep the case short: put the work in a
function that returns the JSON (like `Get-EventsJson` or `Get-ArrayDetailJson`) and send it with
`Send-HttpResponse -ContentType $json`. Read `?days=` and `?hours=` with `Get-QueryDays` and `Get-QueryHours`.

## Adding a table column

Add an entry to `COLUMNS` (or `VOL_COLUMNS`) in `wwwroot\js\columns.js`, in the place it should appear by default; its `csv:` property gives the CSV export's value. Then add its cell to the `cells` object in `wwwroot\js\table.js`. If the value is new, add it to the row in `$newDashRow` (`src\Collector.ps1`) and, if it should survive a failed round, to `$LastGoodFields` (`src\CollectionResults.ps1`).
