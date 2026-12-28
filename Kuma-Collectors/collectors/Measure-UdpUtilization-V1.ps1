<#
.SYNOPSIS
Measure UDP port utilization.
.DESCRIPTION
Uses UDP ports and dynamic range to produce Capacity measurements.
.EXAMPLE
Get-Help .\Measure-UdpUtilization-V1.ps1 -Full
.NOTES
Name: Measure-UdpUtilization-V1.ps1
Component: Kuma-Collectors
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Collect-KumaHealth.ps1
Parameters: -MeasureOnly, -SelfTest . Defaults and requirements — MeasureOnly = off, SelfTest = off
Dependencies: Windows network inventory
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: UDP ports and dynamic range
Outputs: Capacity measurements
Logging: Collector output
ExitCodes: See worker output and scheduler result
SideEffects: Reads network state
Recovery: Run the built-in self-test before retrying
#>
param([switch]$MeasureOnly,[switch]$SelfTest)
$ErrorActionPreference = 'Stop'
function Get-UdpCapacity([string]$Family) {
    $range = @(netsh interface $Family show dynamicport udp)
    if ($LASTEXITCODE -ne 0) { throw "Cannot query $Family dynamic range" }
    $text = $range -join "`n"
    $start = [regex]::Match($text,'(?im)^\s*Start Port\s*:\s*(\d+)\s*$')
    $count = [regex]::Match($text,'(?im)^\s*Number of Ports\s*:\s*(\d+)\s*$')
    if (!$start.Success -or !$count.Success) { throw "Unrecognized $Family range output" }
    $lo = [int]$start.Groups[1].Value
    $n = [int]$count.Groups[1].Value
    $hi = $lo + $n - 1
    if ($lo -lt 1 -or $n -lt 1 -or $hi -gt 65535) { throw 'Invalid dynamic range' }
    $lines = @(netsh interface $Family show excludedportrange protocol=udp)
    if ($LASTEXITCODE -ne 0 -or ($lines -join "`n") -notmatch 'Port Exclusion Ranges') { throw "Cannot query $Family exclusions" }
    $excluded = [Collections.Generic.HashSet[int]]::new()
    foreach ($line in $lines) {
        if ($line -match '^\s*(\d+)\s+(\d+)\s*\*?\s*$') {
            $a = [math]::Max($lo,[int]$Matches[1])
            $b = [math]::Min($hi,[int]$Matches[2])
            for ($i=$a; $i -le $b; $i++) { [void]$excluded.Add($i) }
        }
    }
    if ($n -le $excluded.Count) { throw 'No usable dynamic ports' }
    [pscustomobject]@{Low=$lo; High=$hi; Capacity=$n-$excluded.Count; Excluded=$excluded}
}
function Get-UdpSample {
    $endpoints = @(Get-CimInstance -Namespace root/StandardCimv2 -ClassName MSFT_NetUDPEndpoint -Property LocalAddress,LocalPort,OwningProcess -ErrorAction Stop)
    $owners = @{}
    Get-Process -ErrorAction Stop | ForEach-Object { $owners[[int]$_.Id]=$_.ProcessName }
    foreach ($family in @('ipv4','ipv6')) {
        $range = Get-UdpCapacity $family
        $ports = [Collections.Generic.HashSet[int]]::new()
        $dockerPorts = [Collections.Generic.HashSet[int]]::new()
        $unknown = [Collections.Generic.HashSet[int]]::new()
        foreach ($ep in $endpoints) {
            if (($ep.LocalAddress -like '*:*') -ne ($family -eq 'ipv6')) { continue }
            $port = [int]$ep.LocalPort
            if ($port -lt $range.Low -or $port -gt $range.High -or $range.Excluded.Contains($port)) { continue }
            [void]$ports.Add($port)
            $owner = $owners[[int]$ep.OwningProcess]
            if ($owner -eq 'com.docker.backend') { [void]$dockerPorts.Add($port) }
            if (!$owner) { [void]$unknown.Add($port) }
        }
        [pscustomobject]@{Family=$family; Capacity=$range.Capacity; HostPorts=$ports.Count; DockerBackendPorts=$dockerPorts.Count; UnknownOwnerPorts=$unknown.Count; HostPercent=100.0*$ports.Count/$range.Capacity; DockerPercent=100.0*$dockerPorts.Count/$range.Capacity}
    }
}

function Get-UdpLevel([double]$Percent,[bool]$WasAlert) {
    if ($Percent -ge 70 -or ($WasAlert -and $Percent -ge 60)) { return 'ALERT' }
    if ($Percent -ge 60) { return 'WARNING' }
    return 'HEALTHY'
}
function Save-UdpState($State,[string]$Path) {
    $tmp = "$Path.$PID.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($tmp,($State | ConvertTo-Json -Depth 12))
        [IO.File]::Move($tmp,$Path,$true)
    } finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } }
}
function Update-UdpNotification($State,[string]$Level) {
    if (-not $State.ContainsKey('NotifiedLevel')) { $State.NotifiedLevel='HEALTHY' }
    if ($null -ne $State.PendingNotification) { return }
    if ($Level -ne $State.NotifiedLevel) {
        $State.PendingNotification=@{Level=$Level; Previous=$State.NotifiedLevel; Id="udp-utilization-$([guid]::NewGuid().ToString('N'))"; Sample=@($State.Sample); Utc=$State.Utc}
    }
}
function New-UdpPayload($Event,[switch]$Synthetic) {
    $color = switch ($Event.Level) { 'ALERT' {15158332} 'WARNING' {16753920} default {3066993} }
    $tick = [string][char]96
    $fields = @(
        foreach ($item in $Event.Sample) {
            $family = ([string]$item.Family).ToUpperInvariant()
            $value = "- Host: {0}{1:F2}% | {2}/{3}{0}`n- Docker Backend: {0}{4:F2}%{0}`n- Unknown Owner Ports: {0}{5}{0}" -f $tick,$item.HostPercent,$item.HostPorts,$item.Capacity,$item.DockerPercent,$item.UnknownOwnerPorts
            @{name=$family;value=$value;inline=$false}
        }
        @{name='Transition';value="${tick}$($Event.Previous) -> $($Event.Level)${tick}";inline=$true}
        @{name='Sample UTC';value="${tick}$($Event.Utc)${tick}";inline=$false}
    )
    $prefix=if ($Synthetic) {'TEST ONLY | '} else {''}
    $description=if ($Synthetic) {'Synthetic acceptance test. No production monitor change. Warning: 60%. Alert: 70%. Recovery: below 60%.'} else {'Dynamic UDP port occupancy estimate. Warning: 60%. Alert: 70%. Recovery: below 60%.'}
    return @{
        content=''; allowed_mentions=@{parse=@()}; username='UDP Port Monitor | PC'
        embeds=@(@{title="${prefix}UDP Port Utilization | $($Event.Level)";description=$description;color=$color;timestamp=([datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ'));footer=@{text='UDP Port Monitor | PC'};fields=$fields})
    }
}
function Send-UdpNotification($Event,[switch]$Synthetic) {
    . 'D:\Docker\Maintenance\Notification-ServiceAPI\Monitors\Common.ps1'
    $destination = Reveal $secrets.WindowsWebhook
    if ([string]::IsNullOrWhiteSpace($destination)) { throw 'UDP notification destination unavailable' }
    if (-not (Test-Path -LiteralPath $submit)) { throw 'ServiceAPI sender unavailable' }
    $payload=New-UdpPayload $Event -Synthetic:$Synthetic
    try {
        $result = & $submit -Source 'Windows Alerts' -PayloadJson (ConvertTo-Json -InputObject $payload -Depth 16 -Compress) -DestinationUrl $destination -EventId $Event.Id
    } catch { throw 'ServiceAPI UDP submission failed; retry retained.' }
    if ($null -eq $result -or $result.accepted -ne $true) { throw 'ServiceAPI did not accept UDP event' }
}
function Read-UdpState([string]$Path) {
    Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -DateKind String
}
function Test-UdpPushDue($State,[datetimeoffset]$Now) {
    $status=if ($State.Alert) {'down'} else {'up'}
    if ($State.LastKumaStatus -ne $status) { return $true }
    $ack=[datetimeoffset]::MinValue
    if (-not [datetimeoffset]::TryParse([string]$State.LastKumaAckUtc,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AssumeUniversal,[ref]$ack)) { return $true }
    $elapsed=($Now-$ack).TotalSeconds
    return ($elapsed -lt 0 -or $elapsed -ge 90)
}
if ($SelfTest) {
    $now=[datetimeoffset]::UtcNow
    $fixturePush=@{Alert=$false;LastKumaStatus='up';LastKumaAckUtc=$now.AddSeconds(-60).ToString('o')}
    if (Test-UdpPushDue $fixturePush $now) { throw '60-second push fixture failed' }
    $fixturePush.LastKumaAckUtc=$now.AddSeconds(-90).ToString('o')
    if (-not (Test-UdpPushDue $fixturePush $now)) { throw '90-second push fixture failed' }
    $fixturePush.LastKumaAckUtc=$now.ToString('o')
    $fixturePush.Alert=$true
    if (-not (Test-UdpPushDue $fixturePush $now)) { throw 'Alert push fixture failed' }
    $fixturePush.LastKumaStatus='down'
    $fixturePush.Alert=$false
    if (-not (Test-UdpPushDue $fixturePush $now)) { throw 'Recovery push fixture failed' }
    $fixturePush.LastKumaStatus='up'
    $fixturePush.LastKumaAckUtc='invalid'
    if (-not (Test-UdpPushDue $fixturePush $now)) { throw 'Missing receipt fixture failed' }
    Write-Host 'PASS: five push cadence fixtures'
    # Exercise the same persisted JSON round trip as production, not just an in-memory hashtable.
    $fixtureDir=Join-Path ([IO.Path]::GetTempPath()) ('udp-cadence-'+[guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($fixtureDir)
    try {
        $fixturePath=Join-Path $fixtureDir 'state.json'
        $fixtureNow=[datetimeoffset]::Parse('2026-11-29T00:00:00+03:00')
        $persisted=@{Alert=$false;LastKumaStatus='up';LastKumaAckUtc=$fixtureNow.UtcDateTime.ToString('o')}
        Save-UdpState $persisted $fixturePath
        $loaded=Read-UdpState $fixturePath
        if ($loaded.LastKumaAckUtc -isnot [string] -or $loaded.LastKumaAckUtc -cne $persisted.LastKumaAckUtc) { throw 'UTC receipt did not survive serialization' }
        if (Test-UdpPushDue $loaded $fixtureNow.AddSeconds(60)) { throw 'Persisted 60-second receipt must suppress push' }
        if (-not (Test-UdpPushDue $loaded $fixtureNow.AddSeconds(120))) { throw 'Persisted 120-second receipt must allow push' }
        $loaded.Alert=$true
        if (-not (Test-UdpPushDue $loaded $fixtureNow.AddSeconds(60))) { throw 'Persisted alert transition must push' }
        Write-Host 'PASS: persisted JSON UTC receipt, 60s suppression, 120s delivery and immediate alert fixtures'
    } finally { Remove-Item -LiteralPath $fixtureDir -Recurse -Force }


    foreach ($case in @(@{P=0;A=$false;L='HEALTHY'},@{P=59.99;A=$true;L='HEALTHY'},@{P=60;A=$false;L='WARNING'},@{P=69.99;A=$false;L='WARNING'},@{P=70;A=$false;L='ALERT'},@{P=60;A=$true;L='ALERT'})) {
        if ((Get-UdpLevel $case.P $case.A) -ne $case.L) { throw 'Level fixture failed' }
    }
    $fixture=@{Sample=@();Utc='fixture';NotifiedLevel='HEALTHY'}
    Update-UdpNotification $fixture 'HEALTHY'
    if ($fixture.PendingNotification) { throw 'Unexpected healthy notification' }
    Update-UdpNotification $fixture 'WARNING'
    $id=$fixture.PendingNotification.Id
    Update-UdpNotification $fixture 'ALERT'
    if ($fixture.PendingNotification.Id -ne $id) { throw 'Pending event not preserved' }
    $fixture.NotifiedLevel=$fixture.PendingNotification.Level
    $fixture.PendingNotification=$null
    Update-UdpNotification $fixture 'ALERT'
    if ($fixture.PendingNotification.Level -ne 'ALERT') { throw 'Escalation fixture failed' }
    $fixture.NotifiedLevel='ALERT'
    $fixture.PendingNotification=$null
    Update-UdpNotification $fixture 'HEALTHY'
    if ($fixture.PendingNotification.Level -ne 'HEALTHY') { throw 'Recovery fixture failed' }
    Write-Host 'PASS: six threshold and notification transition fixtures (no network requests)'
    foreach ($case in @(@{Level='WARNING';Color=16753920},@{Level='ALERT';Color=15158332},@{Level='HEALTHY';Color=3066993})) {
        $ev=@{Level=$case.Level;Previous='ALERT';Utc='2026-11-28T22:00:00Z';Sample=@(@{Family='ipv4';HostPercent=65;HostPorts=6500;Capacity=10000;DockerPercent=20;UnknownOwnerPorts=0},@{Family='ipv6';HostPercent=0;HostPorts=0;Capacity=10000;DockerPercent=0;UnknownOwnerPorts=0})}
        $p=New-UdpPayload $ev -Synthetic
        if ($p.username -cne 'UDP Port Monitor | PC' -or $p.content -ne '' -or $p.allowed_mentions.parse.Count -ne 0 -or $p.embeds[0].color -ne $case.Color -or $p.embeds[0].title -notlike 'TEST ONLY | *' -or $p.embeds[0].fields.Count -ne 4) {throw 'Payload fixture failed'}
        foreach ($field in $p.embeds[0].fields) {if ($field.value.Contains('```')) {throw 'Unexpected fenced field'}}
        foreach ($field in $p.embeds[0].fields[0..1]) {
            $lines = @($field.value -split "`n")
            if ($lines.Count -ne 3 -or $lines[0] -notmatch '^- Host: `[^`]+`$' -or $lines[1] -notmatch '^- Docker Backend: `[^`]+`$' -or $lines[2] -notmatch '^- Unknown Owner Ports: `[^`]+`$') {throw 'Inline bullet fixture failed'}
        }
        foreach ($field in $p.embeds[0].fields[2..3]) {if ($field.value -notmatch '^`[^`]+`$') {throw 'Inline value fixture failed'}}
    }
    Write-Host 'PASS: sender, color, inline bullet fields and no-mention payload fixtures'

    return
}
$sample = @(Get-UdpSample)
if ($MeasureOnly) { $sample | Format-Table -AutoSize; return }
$statePath=Join-Path $PSScriptRoot 'udp-utilization-state.json'
$lockPath=Join-Path $PSScriptRoot 'udp-utilization.lock'
$lock=[IO.File]::Open($lockPath,'OpenOrCreate','ReadWrite','None')
try {
    $state=@{Alert=$false;Peak4=0.0;Peak6=0.0}
    if (Test-Path -LiteralPath $statePath) { $state=Read-UdpState $statePath }
    $max=[double](($sample | Measure-Object HostPercent -Maximum).Maximum)
    $state.Level=Get-UdpLevel $max ([bool]$state.Alert)
    $state.Alert=$state.Level -eq 'ALERT'
    $state.Peak4=[math]::Max([double]$state.Peak4,[double]$sample[0].HostPercent)
    $state.Peak6=[math]::Max([double]$state.Peak6,[double]$sample[1].HostPercent)
    $state.Utc=[datetime]::UtcNow.ToString('o')
    $state.Sample=$sample
    Update-UdpNotification $state $state.Level
    Save-UdpState $state $statePath
    $failed=$false
    if ($state.PendingNotification) {
        try {
            Send-UdpNotification $state.PendingNotification
            $state.NotifiedLevel=$state.PendingNotification.Level
            $state.LastNotificationUtc=[datetime]::UtcNow.ToString('o')
            $state.PendingNotification=$null
            Save-UdpState $state $statePath
        } catch { $failed=$true }
    }
    $msg=($sample | ForEach-Object { '{0} host={1:F2}% ({2}/{3}), Docker backend={4:F2}%, unknown-owner ports={5}' -f $_.Family,$_.HostPercent,$_.HostPorts,$_.Capacity,$_.DockerPercent,$_.UnknownOwnerPorts }) -join ' | '
    $msg="$($state.Level): $msg"
    $tokenPath=Join-Path $PSScriptRoot 'udp-kuma-token.dpapi.xml'
    if ((Test-Path -LiteralPath $tokenPath) -and (Test-UdpPushDue $state ([datetimeoffset]::UtcNow))) {
        try {
            $secret=Import-Clixml -LiteralPath $tokenPath
            $token=[Net.NetworkCredential]::new('', $secret).Password
            if ($token -notmatch '^[A-Za-z0-9_-]+$') { throw 'Invalid UDP monitor token' }
            $status=if ($state.Alert) {'down'} else {'up'}
            $reply=Invoke-RestMethod -Uri "http://127.0.0.1:4301/api/push/${token}?status=$status&msg=$([uri]::EscapeDataString($msg))" -TimeoutSec 5
            if ($reply.ok -ne $true) { throw 'Not acknowledged' }
            $state.LastKumaAckUtc=[datetime]::UtcNow.ToString('o')
            $state.LastKumaStatus=$status
            Save-UdpState $state $statePath
        } catch { $failed=$true }
    }
    if ($failed) { throw 'UDP notification or Kuma delivery failed; pending notification retained where applicable' }
} finally { $lock.Dispose() }
