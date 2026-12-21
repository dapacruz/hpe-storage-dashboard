# A protection recovery is emailed whenever its problem was

Protection alerts follow the existing email rules except one: a volume collection's recovery (Cleared) is emailed whenever its warning or critical was emailed (as a change or in the baseline email), however long ago, not only when its array was emailed about in the last 24 hours as for the other kinds. Who was emailed is kept per volume collection in the event file, so it survives restarts, and forgotten once the recovery is emailed or the collection is gone.

Protection problems last days or weeks (a replication left behind, a paused partner), and after the baseline email a collection that stays bad is never emailed again. Under the 24-hour rule almost every recovery would go unreported, so the admin would never hear that a problem they were told about was fixed. Issue #6 asked for the existing rules; we kept this one exception on purpose.

Silences (issue #7) keep it: a silenced collection's problems count as emailed when the level would have emailed them, so its recovery is emailed though nothing about the problem was.

Unprotected volumes (issue #8) follow it too: a volume protected again is emailed whenever its becoming unprotected was, kept per volume in the event file (emailedVolumes) and forgotten once it is no longer unprotected.

Protection events also skip the repeat window (`-NotifyRepeatMinutes`): they are recorded on changes only, so holding one back left the last email saying the opposite of the truth (a volume protected, unprotected and protected again within the hour lost its last two emails). And an event dropped from a queue too long to send is taken back out of what was emailed, so its recovery isn't sent for a problem nobody was told about.
