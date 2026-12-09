# Test fixtures

Scrubbed sample responses from real arrays, replayed by tests so collection can be exercised without an array.
One folder per array, named for its stand-in name (`array1`, `array2`, ...).

Create them with `tools\Export-HPEStorageFixture.ps1 -ArrayNameOrIPAddress <array>`. It logs in the way the
dashboard does, sends only GET requests, and scrubs everything before writing it.

| File | What it is |
| --- | --- |
| `group.json`, `arrays.json`, `alarms.json` | `Get-NSGroup`, `Get-NSArray`, `Get-NSAlarm`. |
| `rest-<resource>-<startRow>.json` | One page of `<resource>/detail` (controllers, shelves, disks, volumes, volume collections, performance policies, events by severity), with its `data`, `startRow`, `endRow` and `totalRows` wrapper. `volumes-fields` is the short field list the dashboard asks for first. |
| `volumes.json`, `events.json` | A few volumes and events read through `Get-NSVolume` and `Get-NSEvent`, the dashboard's fallback path. |
| `manifest.json` | What was captured, how many rows were kept, and any call that failed. |
| `review-kept-strings.txt` | Every distinct string the scrubber kept as it was. |

The `volume_collections` and `performance_policies` pages were written by hand, and `volumes-fields` remade from
the `volumes` page, when the dashboard started reading them; `manifest.json` notes which. A new capture replaces them.

`dashboard-events.json` (beside the folders) isn't array data: it is a made-up event timeline the test seeds
into the dashboard's `-EventFile`, so the Events panel has entries. Each event names a fixture folder and how many
seconds before the test it happened.

Before committing a folder, read `review-kept-strings.txt` and skim the events files. Names, serial numbers,
addresses, the arrays' internal ids and free text are replaced with stand-ins (the same real value always gets the same one, so rows still
join), but a name that appears only inside a message, such as a user who logged in, can't be recognised. Pass
those to `-AlsoReplace` and run it again with `-Force`.
