#Requires -Version 7.1

<#
.SYNOPSIS
Checks the replication status the summaries show: an array's volume collections from the fleet's judged protection
(worst first, silenced ones marked, Not read ones as last judged and marked stale), and the fleet status grid's
protection level (the worse of the unprotected share and the worst collection) with its Needs attention items.

.DESCRIPTION
Dot-sources src\Common.ps1, defines the functions under test and the helpers they call from src\Summary.ps1 and
src\FleetSummary.ps1 (taken from the files, not dot-sourced, as they need the whole server's settings), and calls them
on hand-made judged protection (as Get-FleetProtection returns it) and silences. One line per problem; exits with 1
if it found any.

.EXAMPLE
.\tests\Test-SummaryReplication.ps1
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$source = Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'src'
. (Join-Path -Path $source -ChildPath 'Common.ps1')

$wanted = @{
    'Summary.ps1'      = 'Format-SummaryNumber', 'Format-SummarySize', 'Format-SummaryShare', 'Format-SummaryCoverage', 'Format-SummaryUnprotectedVolumes', 'Format-SummaryDuration', 'Join-SummaryList', 'Get-SummaryNothingToProtect',
                         'Get-SummaryVolumeReplication', 'Get-SummaryReplicationStatus', 'Get-SummaryAppName', 'Get-RetentionBucket', 'Get-SummaryProtection',
                         'Get-SummaryReplication'
    'FleetSummary.ps1' = @('Get-FleetProtectionStatus')
}
foreach ($file in $wanted.Keys) {
    $path = Join-Path -Path $source -ChildPath $file
    $ast  = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
    foreach ($name in $wanted[$file]) {
        $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
        if ($null -eq $fn) { throw "No function $name in $path." }
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
$invariant          = [cultureinfo]::InvariantCulture
$volumeLatest       = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
$FleetUnprotectedWarn = 10
$FleetUnprotectedCrit = 50

# Silences, as src\Silences.ps1 keeps them.
$silences = @{}
function Get-Silence {
    param([string]$Array, [string]$Kind, [string]$Subject)
    $silences["$Array|$Kind|$Subject"]
}

$problems = [System.Collections.Generic.List[string]]::new()
$checks   = 0
function Assert-That {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) { $script:problems.Add($Message) }
}

$judgedAt = 1800000000
function New-Collection {
    param([string]$Array = 'array-a', [string]$Name, [string]$Level, [string]$Reason, $Lag, $Interval = 21600, [string[]]$Impacted = @(), [bool]$Stale = $false, [string]$LastLevel)
    [ordered]@{
        array = $Array; name = $Name; partner = 'dr-group'; level = $Level; reason = $Reason; lag = $Lag; interval = $Interval
        problem = $(if ($Level -in 'warning', 'critical') { 'replication' }); judgedLag = $Lag; warnAt = 2 * $Interval; critAt = 86400
        impacted = @($Impacted | ForEach-Object -Process { [ordered]@{ name = $_; lag = $Lag; outlier = $false } })
        synchronous = $Level -eq 'synchronous'; judgedAt = $script:judgedAt; stale = $Stale; lastLevel = $(if ($LastLevel) { $LastLevel } else { $null })
    }
}
function New-Fleet {
    param([object[]]$Collections, [object[]]$Errors = @())
    [ordered]@{ collections = @($Collections); errors = @($Errors); unprotected = @() }
}

# ----- An array's replication status ---------------------------------------------------------------------------
# Worst first, as the fleet lists them; another array's collections left out; a silenced one marked.
$silences['array-a|protection|vc-warn'] = [pscustomobject]@{ reason = 'Partner move'; until = $judgedAt + 86400 * 10; untilDate = '2027-01-24'; set = $judgedAt - 3600 }
$fleet = New-Fleet -Collections @(
    New-Collection -Name 'vc-crit' -Level 'critical' -Reason 'behind: partner paused' -Lag (30 * 3600) -Impacted 'vol-1', 'vol-2'
    New-Collection -Name 'vc-warn' -Level 'warning' -Reason 'behind' -Lag (14 * 3600) -Impacted 'vol-3'
    New-Collection -Array 'array-b' -Name 'vc-other' -Level 'critical' -Reason 'behind' -Lag (40 * 3600)
    New-Collection -Name 'vc-ok' -Level 'ok' -Lag 3600
    New-Collection -Name 'vc-sync' -Level 'synchronous' -Lag $null
)
$r = Get-SummaryReplication -Name 'array-a' -Fleet $fleet
Assert-That -Condition $r.available -Message "array-a: replication isn't available: $($r.reason)"
Assert-That -Condition ((@($r.collections.name) -join ',') -eq 'vc-crit,vc-warn,vc-ok,vc-sync') -Message "array-a: lists $(@($r.collections.name) -join ','); expected vc-crit,vc-warn,vc-ok,vc-sync"
Assert-That -Condition ($r.level -eq 'crit' -and $r.counts.critical -eq 1 -and $r.counts.warning -eq 1 -and $r.counts.total -eq 4 -and $r.counts.silenced -eq 1) -Message "array-a: level $($r.level), counts $($r.counts | ConvertTo-Json -Compress); expected crit, 1 critical, 1 warning, 4, 1 silenced"
Assert-That -Condition ($r.text -eq '2 of 4 volume collections need attention: 1 critical and 1 warning.') -Message "array-a: text '$($r.text)'"
Assert-That -Condition (-not $r.stale -and $null -eq $r.note) -Message "array-a: stale $($r.stale), note '$($r.note)'"
$c = @($r.collections)
Assert-That -Condition ($c[0].status -eq 'Critical' -and $c[0].tone -eq 'crit' -and $c[0].lagText -eq '30h' -and $c[0].intervalText -eq '6 hours' -and $c[0].impacted -eq 2 -and $c[0].reason -eq 'behind: partner paused' -and $null -eq $c[0].silence) -Message "array-a: vc-crit is $($c[0] | ConvertTo-Json -Compress)"
Assert-That -Condition ($c[1].status -eq 'Warning' -and $c[1].tone -eq 'warn' -and $c[1].silence.reason -eq 'Partner move' -and $c[1].silence.untilDate -eq '2027-01-24') -Message "array-a: vc-warn is $($c[1] | ConvertTo-Json -Compress)"
Assert-That -Condition ($c[2].status -eq 'On time' -and $c[2].tone -eq 'ok' -and $c[3].status -eq 'Synchronous' -and $c[3].tone -eq 'ok' -and $null -eq $c[3].lagText) -Message "array-a: vc-ok / vc-sync are '$($c[2].status)' ($($c[2].tone)) / '$($c[3].status)' ($($c[3].tone)), lag '$($c[3].lagText)'"

# Not read this round: each collection keeps its last judgement, marked stale, with a note saying when it was judged.
$fleet = New-Fleet -Collections @(
    New-Collection -Name 'vc-was-crit' -Level 'unread' -LastLevel 'critical' -Reason 'behind' -Lag (30 * 3600) -Stale $true -Impacted 'vol-1'
    New-Collection -Name 'vc-was-ok' -Level 'unread' -LastLevel 'ok' -Lag 3600 -Stale $true
) -Errors @([ordered]@{ array = 'array-a'; error = 'Snapshot collections could not be read.' })
$r = Get-SummaryReplication -Name 'array-a' -Fleet $fleet
$c = @($r.collections)
Assert-That -Condition ($r.available -and $r.level -eq 'crit' -and $r.stale -and $r.note -like 'Stale: *as last judged on *') -Message "unread: available $($r.available), level $($r.level), stale $($r.stale), note '$($r.note)'"
Assert-That -Condition ($c.Count -eq 2 -and $c[0].status -eq 'Critical' -and $c[0].stale -and $c[1].status -eq 'On time' -and $c[1].stale) -Message "unread: collections $($c | ConvertTo-Json -Compress)"

# An array not read in the last collection at all: what was judged before is stale too.
$fleet = New-Fleet -Collections @(New-Collection -Name 'vc-ok' -Level 'ok' -Lag 3600)
$r = Get-SummaryReplication -Name 'array-a' -Fleet $fleet -Stale
Assert-That -Condition ($r.stale -and @($r.collections)[0].stale -and $r.note) -Message "array down: stale $($r.stale), note '$($r.note)'"
Assert-That -Condition ($r.level -eq 'ok' -and $r.text -eq 'No volume collection needs attention (1 on time).') -Message "array down: level $($r.level), text '$($r.text)'"

# Never judged: protection unreadable from the start, or not read yet.
$r = Get-SummaryReplication -Name 'array-a' -Fleet (New-Fleet -Collections @() -Errors @([ordered]@{ array = 'array-a'; error = 'Volume collections could not be read.' }))
Assert-That -Condition (-not $r.available -and $r.reason -like '*couldn''t be read yet (Volume collections could not be read)*') -Message "never read: available $($r.available), reason '$($r.reason)'"
$r = Get-SummaryReplication -Name 'array-a' -Fleet (New-Fleet -Collections @())
Assert-That -Condition (-not $r.available -and $r.reason -like '*isn''t known yet*') -Message "not read yet: available $($r.available), reason '$($r.reason)'"

# A collection with no online volume of its own (memberCount 0) isn't reported: the array has none to show, and is known.
$emptyVc = New-Collection -Name 'vc-empty' -Level 'none'; $emptyVc.memberCount = 0
$r = Get-SummaryReplication -Name 'array-a' -Fleet (New-Fleet -Collections @($emptyVc))
Assert-That -Condition ($r.available -and @($r.collections).Count -eq 0 -and $r.text -like 'No volumes to replicate*') -Message "only an empty collection: available $($r.available), $(@($r.collections).Count) collections, expected none"
$usedVc = New-Collection -Name 'vc-used' -Level 'ok'; $usedVc.memberCount = 2
$r = Get-SummaryReplication -Name 'array-a' -Fleet (New-Fleet -Collections @($emptyVc, $usedVc))
Assert-That -Condition (@($r.collections).Count -eq 1 -and $r.collections[0].name -eq 'vc-used') -Message "an empty and a used collection: '$(@($r.collections | ForEach-Object name) -join ',')', expected vc-used"

# An array whose volumes are all replicas or offline (-NothingToProtect) reports no collection, whatever was judged.
$r = Get-SummaryReplication -Name 'array-a' -Fleet (New-Fleet -Collections @($usedVc)) -NothingToProtect
Assert-That -Condition ($r.available -and @($r.collections).Count -eq 0 -and $r.text -like 'No volumes to replicate*') -Message "nothing to protect: available $($r.available), $(@($r.collections).Count) collections, expected none"

# ----- The fleet status grid's protection level, and its Needs attention items ---------------------------------
# An array's summary as far as these read it: its unprotected share, and its replication.
function New-Summary {
    param([double]$Unprotected = 0, [int]$UnprotectedVolumes = 0, [object[]]$Collections = @(), [switch]$Stale, [switch]$NotRead)
    $protection = if ($NotRead) { [ordered]@{ available = $false; reason = 'No volume list has been collected from this array yet.' } }
        else { [ordered]@{ available = $true; all = [ordered]@{ unprotected = $Unprotected; unprotectedVolumes = $UnprotectedVolumes }; excluded = [ordered]@{ replicas = 0; offline = 0 } } }
    $protection.replication = Get-SummaryReplication -Name 'array-a' -Fleet (New-Fleet -Collections $Collections) -Stale:$Stale
    [ordered]@{ array = 'array-a'; group = 'group-a'; protection = $protection }
}
$behind = { param([string]$Level, [string]$Reason = 'behind', [string]$Name = 'vc-1') New-Collection -Name $Name -Level $Level -Reason $Reason -Lag $(if ($Level -eq 'critical') { 30 * 3600 } else { 14 * 3600 }) -Impacted 'vol-1', 'vol-2' }

foreach ($case in @(
        @{ Name = 'all protected'; Summary = (New-Summary -Collections @(& $behind 'ok')); Level = 'ok'; Text = 'All protected'; Items = 0 }
        @{ Name = 'share only'; Summary = (New-Summary -Unprotected 12 -UnprotectedVolumes 3 -Collections @(& $behind 'ok')); Level = 'warn'; Text = '12% unprotected'; Items = 1 }
        @{ Name = 'a critical collection'; Summary = (New-Summary -Unprotected 12 -UnprotectedVolumes 3 -Collections @(& $behind 'critical')); Level = 'crit'; Text = '1 critical · 12% unprotected'; Items = 2 }
        @{ Name = 'collections only'; Summary = (New-Summary -Collections @((& $behind 'warning'), (& $behind 'warning' -Name 'vc-2'), (& $behind 'critical' -Name 'vc-3'))); Level = 'crit'; Text = '1 critical · 2 warning'; Items = 3 }
        @{ Name = 'half unprotected, a warning'; Summary = (New-Summary -Unprotected 60 -UnprotectedVolumes 9 -Collections @(& $behind 'warning')); Level = 'crit'; Text = '1 warning · 60% unprotected'; Items = 2 }
        @{ Name = 'no volume list, a warning'; Summary = (New-Summary -NotRead -Collections @(& $behind 'warning')); Level = 'warn'; Text = '1 warning'; Items = 1 }
        @{ Name = 'no volume list, on time'; Summary = (New-Summary -NotRead -Collections @(& $behind 'ok')); Level = 'ok'; Text = 'Collections on time'; Items = 0 }
        @{ Name = 'replication never read'; Summary = (& { $x = New-Summary; $x.protection.replication = Get-SummaryReplication -Name 'array-a' -Fleet (New-Fleet -Collections @() -Errors @([ordered]@{ array = 'array-a'; error = 'Volume collections could not be read.' })); $x }); Level = 'ok'; Text = 'None unprotected · replication not read'; Items = 0 }
        @{ Name = 'nothing read'; Summary = (New-Summary -NotRead); Level = 'na'; Text = 'Not read'; Items = 0 }
        @{ Name = 'stale'; Summary = (New-Summary -Stale -Collections @(& $behind 'warning')); Level = 'warn'; Text = '1 warning (stale)'; Items = 1 }
    )) {
    $st = Get-FleetProtectionStatus -Summary $case.Summary
    Assert-That -Condition ($st.level -eq $case.Level -and $st.text -eq $case.Text -and @($st.items).Count -eq $case.Items) -Message "fleet, $($case.Name): $($st.level) '$($st.text)' with $(@($st.items).Count) item(s); expected $($case.Level) '$($case.Text)' with $($case.Items)"
    foreach ($i in @($st.items)) {
        Assert-That -Condition ($i.level -in 'warn', 'crit' -and $i.area -eq 'protection' -and $i.arrays[0].name -eq 'array-a' -and $i.issue -and $i.action) -Message "fleet, $($case.Name): incomplete item $($i | ConvertTo-Json -Compress -Depth 4)"
    }
}

# A collection's item names it and what to do, worst first; the partner's state is the cause; silenced and stale
# ones stay listed, marked.
$silences.Clear()
$silences['array-a|protection|vc-paused'] = [pscustomobject]@{ reason = 'Partner move'; until = $judgedAt + 86400 * 10; untilDate = '2027-01-24'; set = $judgedAt - 3600 }
$st = Get-FleetProtectionStatus -Summary (New-Summary -Collections @(
        (& $behind 'warning' 'missed snapshots' 'vc-snaps'), (& $behind 'critical' 'behind: partner paused' 'vc-paused'), (& $behind 'warning' 'behind: partner unreachable' 'vc-link')))
$items = @($st.items)
Assert-That -Condition ((@($items | ForEach-Object -Process { $_.collection }) -join ',') -eq 'vc-paused,vc-snaps,vc-link') -Message "fleet items are for $(@($items | ForEach-Object -Process { $_.collection }) -join ','); expected vc-paused,vc-snaps,vc-link"
$paused = $items[0]
Assert-That -Condition ($paused.level -eq 'crit' -and $paused.issue -like 'Volume collection vc-paused is behind on replication to dr-group: last replicated 30h ago*every 6 hours*partner is paused*2 impacted volumes*' -and $paused.action -eq 'Resume replication to dr-group') -Message "fleet, paused: '$($paused.issue)' -> '$($paused.action)'"
Assert-That -Condition ($paused.note -eq 'Silenced: Partner move, until 24 Jan 2027.') -Message "fleet, paused: note '$($paused.note)'"
Assert-That -Condition ($items[1].issue -like 'Volume collection vc-snaps missed snapshots*' -and $items[1].action -like '*snapshot schedule*' -and $null -eq $items[1].note) -Message "fleet, missed: '$($items[1].issue)' -> '$($items[1].action)', note '$($items[1].note)'"
Assert-That -Condition ($items[2].action -eq 'Check the replication link to dr-group') -Message "fleet, unreachable: '$($items[2].action)'"
$st = Get-FleetProtectionStatus -Summary (New-Summary -Stale -Collections @(& $behind 'warning'))
Assert-That -Condition (@($st.items)[0].note -like 'Stale: last judged *') -Message "fleet, stale: note '$(@($st.items)[0].note)'"

# ----- The protection table's Replication column ---------------------------------------------------------------
# Each application's replication: its volumes' worst level (a volume's is its collection's, or warning alone lagging
# the rest; one whose protection wasn't read shows its collection's last level, stale), "—" with none judged.
$fleet = New-Fleet -Collections @(
    New-Collection -Name 'vc-sql' -Level 'critical' -Reason 'behind' -Lag (30 * 3600)
    New-Collection -Name 'vc-web' -Level 'ok' -Lag 3600
    New-Collection -Array 'array-b' -Name 'vc-web' -Level 'critical' -Reason 'behind' -Lag (30 * 3600)
)
$judgedVolumes = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($v in @(
        @('array-a', 'sql-1', 'critical', 'vc-sql'), @('array-a', 'web-1', 'ok', 'vc-web'), @('array-a', 'web-2', 'warning', 'vc-web'),
        @('array-a', 'web-3', 'ok', 'vc-web'), @('array-b', 'file-1', 'critical', 'vc-web')
    )) { $judgedVolumes[(Get-VolumeKey -Array $v[0] -Name $v[1])] = [pscustomobject]@{ Lag = 3600; Level = $v[2]; Collection = $v[3] } }
$levels = Get-SummaryVolumeReplication -Name 'array-a' -Fleet $fleet -VolumeProtection $judgedVolumes
Assert-That -Condition ($levels.Count -eq 4 -and $levels['SQL-1'].level -eq 'critical' -and $levels['web-2'].level -eq 'warning' -and -not $levels.ContainsKey('file-1')) -Message "volume levels: $($levels | ConvertTo-Json -Compress)"

function New-Volume {
    param([string]$Name, [string]$App, [double]$Every = 3600)
    [ordered]@{
        Name = $Name; UsedBytes = 10GB; Online = $true; ReplicationRole = 'no_replication'; Policy = $App
        SnapEvery = $Every; SnapRetain = $(if ($Every) { 86400 } else { 0 }); SnapReplicated = $true; ReplicationPartner = 'dr-group'
    }
}
$volumeLatest['array-a'] = [pscustomobject]@{ At = $judgedAt; Volumes = @(
        New-Volume -Name 'sql-1' -App 'SQL'
        New-Volume -Name 'web-1' -App 'Web'
        New-Volume -Name 'web-3' -App 'Web'
        New-Volume -Name 'files-1' -App 'Files' -Every 0
    )
}
$p = Get-SummaryProtection -Name 'array-a' -VolumeLevel $levels
$byApp = @{}; foreach ($a in $p.apps) { $byApp[$a.name] = $a.replication }
Assert-That -Condition ($byApp['SQL'].status -eq 'Critical' -and $byApp['SQL'].tone -eq 'crit' -and $byApp['Web'].status -eq 'On time' -and $byApp['Files'].status -eq '—' -and $byApp['Files'].tone -eq 'na') -Message "apps' replication: $($byApp | ConvertTo-Json -Compress)"
Assert-That -Condition ($p.all.replication.status -eq 'Critical' -and -not $p.all.replication.stale) -Message "all data's replication: $($p.all.replication | ConvertTo-Json -Compress)"
$p = Get-SummaryProtection -Name 'array-a'
Assert-That -Condition ($null -eq $p.all.replication) -Message 'Without volume levels, the table has a replication column'

$fleet = New-Fleet -Collections @(New-Collection -Name 'vc-sql' -Level 'unread' -LastLevel 'warning' -Lag (14 * 3600) -Stale $true)
$judgedVolumes[(Get-VolumeKey -Array 'array-a' -Name 'sql-1')] = [pscustomobject]@{ Lag = 3600; Level = 'unread'; Collection = 'vc-sql' }
$levels = Get-SummaryVolumeReplication -Name 'array-a' -Fleet $fleet -VolumeProtection $judgedVolumes
$p = Get-SummaryProtection -Name 'array-a' -VolumeLevel $levels
$sql = @($p.apps | Where-Object -FilterScript { $_.name -eq 'SQL' })[0].replication
Assert-That -Condition ($sql.status -eq 'Warning' -and $sql.stale) -Message "unread: SQL's replication is $($sql | ConvertTo-Json -Compress); expected Warning, stale"

if ($problems.Count) {
    $problems | ForEach-Object -Process { Write-Host "FAIL: $_" }
    exit 1
}
Write-Host "OK: $checks summary replication checks."
