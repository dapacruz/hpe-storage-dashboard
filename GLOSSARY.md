# HPE Storage Dashboard

A read-only view of a fleet of HPE Nimble/Alletra arrays: their health, capacity, performance and data protection.

## Data protection

**Volume collection**:
A group of volumes on one array that share snapshot and replication schedules. The unit that protection is judged and alerted on (except unprotected volumes, alerted on one by one).
_Avoid_: Protection group, consistency group, volcoll (except as the search field)

**Upstream array**:
The array that owns a volume collection and sends its snapshots to a replication partner. The one whose view decides protection status.
_Avoid_: Source, primary

**Replication partner**:
The array a volume collection replicates to. It may or may not be monitored by the dashboard.
_Avoid_: Target, destination, DR array

**Replication lag**:
The time since a schedule's last replicated snapshot was taken, judged against how often that schedule replicates. A volume collection's lag is its worst schedule's.
_Avoid_: Replication delay, RPO (a target, not a measurement)

**Missed snapshot**:
A schedule whose newest snapshot is older than the schedule allows, given its days and hours.
_Avoid_: Stale snapshot (Stale already means an array that answers ping but can't be read)

**Impacted volume**:
An online volume, not a downstream replica, exposed by its volume collection's problem: in a collection at warning or critical (behind on replication or a missed snapshot), or alone in lagging the rest of its collection (its own last replicated snapshot well behind theirs) while the collection is on time.
_Avoid_: Affected volume

**Unprotected volume**:
An online volume, not a downstream replica, with no snapshot schedule: in no volume collection, or in one without a schedule (a schedule that keeps no snapshots is none). Connected or not. The summary's unprotected data is these volumes' share of the used data of online volumes that aren't replicas; offline volumes and replicas aren't counted either way. A volume becoming unprotected, and protected again, is alerted on its own (the one alert about a single volume); those unprotected when their array is first judged are not.
_Avoid_: Unscheduled volume, orphan (that's an unconnected volume)

**Protection level**:
An array's protection judgement: the worse of its share of unprotected data and its worst volume collection's level. A volume's is its volume collection's level (warning for one lagging the rest of an on-time collection).
_Avoid_: Protection score, compliance

## Alerting

**Silence**:
A time-limited, reasoned instruction not to email about one subject (for now, one volume collection's protection). It stops email only; the problem still shows everywhere else.
_Avoid_: Mute, snooze, acknowledge (acknowledge is the array's own alarm action)

**Baseline email**:
The one email, sent the first time an array's protection is judged (with protection emailed), listing every volume collection on it already at warning or critical. After it, protection emails go out on changes only.
_Avoid_: Initial report, digest
