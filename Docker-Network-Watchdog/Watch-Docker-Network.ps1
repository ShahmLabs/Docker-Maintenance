<#
.SYNOPSIS
Check Docker availability and attempt bounded recovery.
.DESCRIPTION
Uses Engine and network state to produce health and recovery events.
Distinguishes media working sets and download bursts from memory stalls.
.EXAMPLE
Get-Help .\Watch-Docker-Network.ps1 -Full
.NOTES
Name: Watch-Docker-Network.ps1
Component: Docker-Network-Watchdog
Maintainer: HomeLab
Execution: PowerShell 7
Trigger: Scheduled network watchdog
Parameters: -Mode Run or Audit . Defaults and requirements — Mode = 'Run'
Dependencies: PowerShell 7.5, Docker and WUD lock
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Engine and network state
Outputs: Health and recovery events
Logging: smart-watchdog.log
ExitCodes: See worker output and scheduler result
SideEffects: Run mode may recover services and send alerts
Recovery: Check the engine and network in Audit mode
#>
# Smart Docker Watchdog V4: engine priority, bounded adaptive retries, dedicated notification destination.
#Requires -Version 7.5
[CmdletBinding()]
param([ValidateSet('Run','Audit')][string]$Mode='Run')
# WUD-MANAGED-INTERLOCK-V1
$__wudGuardHandle = $null
try {
    $__wudGuardHandle = [IO.File]::Open('D:\Docker\Maintenance\WUD-Custom-Updates\managed-update.lock','OpenOrCreate','ReadWrite','None')
} catch [IO.IOException] {
    Write-Output 'DEFERRED: managed Docker operation owns recovery lock'
    return
}
try {
$ErrorActionPreference='Stop'
$PSNativeCommandUseErrorActionPreference=$false
$root=Split-Path -Parent $PSCommandPath
$docker='C:\Program Files\Docker\Docker\resources\bin\docker.exe'
$statePath=Join-Path $root 'smart-watchdog-v2-state.json'
$logPath=Join-Path $root 'smart-watchdog.log'
$pausePath=Join-Path $root 'engine-recovery.pause'
$overridePath=Join-Path $root 'allow-disruptive-engine-restart.flag'
$tsIP = $env:TAILSCALE_IP
if (!$tsIP) {
    $config = Join-Path $root '.env'
    if (Test-Path -LiteralPath $config) {
        $tsIP = (Get-Content -LiteralPath $config | Where-Object { $_ -like 'TAILSCALE_IP=*' }) -replace '^TAILSCALE_IP=', ''
    }
}
if (!$tsIP -or $tsIP -notmatch '^\d{1,3}(\.\d{1,3}){3}$' -or ![ipaddress]::TryParse($tsIP, [ref]$null)) {
    throw 'Configure TAILSCALE_IP with the local IPv4 address'
}
$serviceAPI='D:\Docker\Maintenance\Notification-ServiceAPI\Submit-UnifiedEvent.ps1'
$discordConfig=Join-Path $root 'watchdog-webhook.dpapi'
$protected=@('qbittorrent','nextcloud-aio-nextcloud','nextcloud-aio-database')
# Only these containers can be restarted by THIS watchdog. Never auto-restart protected data workloads.
$noAutoStart=@('artex-mcp-rea','artex-scopesentry','artex-gsc')
$httpServices=@(
    @{Container='local-uptime-kuma'; Inside='http://127.0.0.1:4301/'; Outside='http://127.0.0.1:4301/'},
    @{Container='wud'; Inside='http://127.0.0.1:10432/'; Outside='http://127.0.0.1:4302/'}
)
$healthAllowlist=@('open-webui','kavita','seerr')
$tsPorts=@(
    @{Container='private-coredns'; Transport='TCP'; Port=53},
    @{Container='private-coredns'; Transport='UDP'; Port=53},
    @{Container='local-nginx-proxy-manager'; Transport='TCP'; Port=80},
    @{Container='local-nginx-proxy-manager'; Transport='TCP'; Port=443},
    @{Container='rustdesk-hbbs'; Transport='TCP'; Port=21115},
    @{Container='rustdesk-hbbs'; Transport='TCP'; Port=21116},
    @{Container='rustdesk-hbbs'; Transport='UDP'; Port=21116},
    @{Container='rustdesk-hbbr'; Transport='TCP'; Port=21117}
)
function Log([string]$message) {
    $line='{0} {1}' -f (Get-Date -Format o),$message
    if ($Mode -eq 'Audit') { Write-Host $line; return }
    Add-Content -LiteralPath $logPath -Value $line -Encoding utf8
    if ((Get-Item $logPath).Length -gt 4MB) {
        $tail=@(Get-Content $logPath -Tail 1200)
        Set-Content $logPath -Value $tail -Encoding utf8
    }
}
# NOV24-RECOVERY-V1
function Bounded([string]$file,[string[]]$arguments,[int]$seconds=35) {
    $p=$null
    try {
        $si=[Diagnostics.ProcessStartInfo]::new($file)
        $si.UseShellExecute=$false; $si.CreateNoWindow=$true
        $si.RedirectStandardOutput=$true; $si.RedirectStandardError=$true
        foreach($a in $arguments){$si.ArgumentList.Add($a)}
        $p=[Diagnostics.Process]::Start($si)
        $o=$p.StandardOutput.ReadToEndAsync(); $e=$p.StandardError.ReadToEndAsync()
        if(-not $p.WaitForExit($seconds*1000)){try{$p.Kill()}catch{};return [pscustomobject]@{OK=$false;Text='timeout'}}
        return [pscustomobject]@{OK=($p.ExitCode -eq 0);Text=($o.GetAwaiter().GetResult()+"`n"+$e.GetAwaiter().GetResult()).Trim()}
    } catch {return [pscustomobject]@{OK=$false;Text=$_.Exception.Message}} finally {if($p){$p.Dispose()}}
}
function Docker([string[]]$ArgsList,[int]$seconds=35) {
    return Bounded $docker (@('--context','desktop-linux')+$ArgsList) $seconds
}
function Test-DesktopStopped {
    $r=Bounded "$env:SystemRoot\System32\wsl.exe" @('--list','--verbose') 10
    if(-not $r.OK){return $false}
    $text=$r.Text.Replace([string][char]0,'')
    return ($text -match '(?m)^\s*\*?\s*docker-desktop\s+Stopped\s+2\s*$')
}
function Probe([string]$url) {
    try {
        $http=& curl.exe --noproxy '*' -k -s --connect-timeout 2 --max-time 5 -o NUL -w '%{http_code}' $url 2>$null
        return ($LASTEXITCODE -eq 0 -and "$http" -match '^\d{3}$' -and [int]$http -ge 200 -and [int]$http -lt 500)
    } catch { return $false }
}
function InternalProbe([string]$name,[string]$url) {
    $js='const u=process.argv[1];const r=require("http").get(u,{timeout:5000},x=>{x.resume();process.exit(x.statusCode>=200&&x.statusCode<500?0:1)});r.on("timeout",()=>r.destroy());r.on("error",()=>process.exit(1));'
    $r=Docker @('exec',$name,'node','-e',$js,$url)
    return $r.OK
}
# Query the same CIM providers directly to avoid reloading NetTCPIP every minute.
function Listening([string]$transport,[int]$port) {
    try {
        if ($transport -eq 'UDP') {
            return (@(Get-CimInstance -Namespace root/StandardCimv2 -ClassName MSFT_NetUDPEndpoint -Filter "LocalAddress='$tsIP' AND LocalPort=$port" -ErrorAction SilentlyContinue).Count -gt 0)
        }
        return (@(Get-CimInstance -Namespace root/StandardCimv2 -ClassName MSFT_NetTCPConnection -Filter "LocalAddress='$tsIP' AND LocalPort=$port AND State=2" -ErrorAction SilentlyContinue).Count -gt 0)
    } catch { return $false }
}
function SaveState {
    if ($Mode -eq 'Audit') { return }
    $temp="$statePath.tmp"
    $state | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $temp -Encoding utf8
    [IO.File]::Move($temp,$statePath,$true)
}
function CountFailure([string]$key,[bool]$failed) {
    if (-not $state.Failures.ContainsKey($key)) { $state.Failures[$key]=0 }
    if ($failed) { $state.Failures[$key]=[int]$state.Failures[$key]+1 }
    else { $state.Failures[$key]=0 }
    return [int]$state.Failures[$key]
}
# UTC state timestamps must remain strings across JSON reloads.
function Read-StateUtc([object]$value) {
    if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) { throw 'Missing or non-string UTC state timestamp' }
    if ($value -notmatch '(?:Z|[+-]\d{2}:\d{2})$') { throw 'State timestamp lacks explicit UTC offset' }
    return [datetimeoffset]::Parse($value,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::None).UtcDateTime
}
function Get-EngineStartupDeadline([datetime]$bootUtc,[object]$lastReady,[Nullable[datetime]]$desktopStartUtc) {
    $deadline=$bootUtc.AddMinutes(10)
    if ($lastReady -and (Read-StateUtc $lastReady) -ge $bootUtc) { return $deadline }
    if ($null -eq $desktopStartUtc -or $desktopStartUtc -lt $bootUtc) { return $deadline }
    $desktopDeadline=$desktopStartUtc.AddMinutes(5)
    $bootLimit=$bootUtc.AddMinutes(25)
    if ($desktopDeadline -gt $bootLimit) { $desktopDeadline=$bootLimit }
    if ($desktopDeadline -gt $deadline) { return $desktopDeadline }
    return $deadline
}

function Allowed([string]$key) {
    if (-not $state.Recoveries.ContainsKey($key)) { $state.Recoveries[$key]=@{Last='';History=@();Consecutive=0;HealthySince='';HealthyLast=''} }
    $entry=$state.Recoveries[$key]
    # Existing V3 history is retained, not interpreted as an ongoing failure streak.
    if (-not $entry.ContainsKey('Consecutive')) { $entry.Consecutive=0 }
    if ([int]$entry.Consecutive -le 0) { return $true }
    try {
        $delay=@(30,60,120,300)[[math]::Min(3,([int]$entry.Consecutive-1))]
        return ([datetime]::UtcNow -ge (Read-StateUtc $entry.Last).AddSeconds($delay))
    } catch { Log "BACKOFF invalid timestamp for $key; recovery blocked"; return $false }
}
function Record([string]$key) {
    if (-not $state.Recoveries.ContainsKey($key)) { $state.Recoveries[$key]=@{Last='';History=@();Consecutive=0} }
    $entry=$state.Recoveries[$key]
    $entry.Last=[datetime]::UtcNow.ToString('o')
    $entry.History=@(@($entry.History)+@($entry.Last) | Select-Object -Last 100)
    $entry.Consecutive=[math]::Min(1000,([int]$entry.Consecutive+1))
    $entry.HealthySince=''; $entry.HealthyLast=''
    SaveState
}
function Observe-RecoveryHealth([string]$key,[bool]$healthy) {
    if (-not $state.Recoveries.ContainsKey($key)) { return }
    $entry=$state.Recoveries[$key]
    if ([int]$entry.Consecutive -le 0) { return }
    if (-not $healthy) { $entry.HealthySince='';$entry.HealthyLast='';return }
    $now=[datetime]::UtcNow
    try {
        if (-not $entry.HealthySince -or -not $entry.HealthyLast -or ($now-(Read-StateUtc $entry.HealthyLast)).TotalSeconds -gt 150) { $entry.HealthySince=$now.ToString('o') }
        $entry.HealthyLast=$now.ToString('o')
        if (($now-(Read-StateUtc $entry.HealthySince)).TotalSeconds -ge 300) {
            $entry.Consecutive=0; $entry.HealthySince='';$entry.HealthyLast=''; Log "BACKOFF RESET $key after five minutes verified health"
        }
    } catch { $entry.HealthySince=$now.ToString('o'); $entry.HealthyLast=$now.ToString('o') }
}
function Notify([string]$title,[string]$details,[object[]]$fields=@(),[int]$color=16763904) {
    if ($Mode -eq 'Audit') { return }
    $secret=$null; $destination=$null
    try {
        if (-not (Test-Path $serviceAPI) -or -not (Test-Path $discordConfig)) { Log 'NOTIFY deferred: dedicated route or ServiceAPI missing'; return }
        $secret=(Get-Content -LiteralPath $discordConfig -Raw).Trim() | ConvertTo-SecureString -ErrorAction Stop
        $destination=[Net.NetworkCredential]::new('', $secret).Password
        if ($destination -notmatch '^https://(?:discord\.com|discordapp\.com)/api/webhooks/\d+/[A-Za-z0-9_-]+$') { throw 'Invalid dedicated destination' }
        if ($fields.Count -eq 0) {
            $fields=@(@{name='Recovery details';value=$details;inline=$false})
            $details='Automatic watchdog event'
        }
        $payload=@{username='Docker Smart Watchdog | PC';allowed_mentions=@{parse=@()};embeds=@(@{title=$title;description=$details;fields=$fields;color=$color;timestamp=[datetime]::UtcNow.ToString('o')})} | ConvertTo-Json -Depth 8
        & $serviceAPI -Source 'Docker Network' -PayloadJson $payload -DestinationUrl $destination | Out-Null
        Log 'NOTIFY submitted to dedicated watchdog route'
        $script:MemoryNotifySubmitted=$true
    } catch { Log 'NOTIFY ERROR dedicated route or ServiceAPI submission failed' }
    finally { if ($secret) { $secret.Dispose() }; $destination=$null }
}
# MEMORY-OBSERVATION-V4.4: sustained incidents, immediate OOM, independent of recovery decisions.
function Measure-MemoryLevel($entry,[double]$percent,[long]$maxCount,[long]$oomCount,[long]$now,[switch]$Media) {
    $gap=($now-[long]$entry.Last -gt 150 -or $now -lt [long]$entry.Last)
    $deltaMax=0; $deltaOom=0
    if ([long]$entry.Last -gt 0) {
        $deltaMax=[math]::Max(0,($maxCount-[long]$entry.Max))
        $deltaOom=[math]::Max(0,($oomCount-[long]$entry.Oom))
    }
    $limitPressure=$deltaMax -gt 0 -and (!$Media -or $percent -ge 85)
    $signal=($percent -ge 85 -or $limitPressure)
    if ($gap -or -not $signal) { $entry.WarnSince=0 }
    if ($gap -or $percent -lt 95) { $entry.CritSince=0 }
    if ($signal -and -not $entry.WarnSince) { $entry.WarnSince=$now }
    if ($percent -ge 95 -and -not $entry.CritSince) { $entry.CritSince=$now }
    if ($signal -or $deltaOom -gt 0) { $entry.LastPressure=$now }
    if ($entry.Level -in @('Warning','Critical') -and -not $entry.LastPressure) { $entry.LastPressure=$now }
    $level=if ($percent -ge 70) {'Local'} else {'Normal'}
    if ($entry.WarnSince -and ($now-$entry.WarnSince) -ge 300) { $level='Warning' }
    if (($entry.CritSince -and ($now-$entry.CritSince) -ge 120) -or $deltaOom -gt 0) { $level='Critical' }
    if ($percent -ge 70 -or $limitPressure -or $deltaOom -gt 0 -or $gap) { $entry.ClearSince=0 }
    elseif (-not $entry.ClearSince) { $entry.ClearSince=$now }
    if ($Media -and ($deltaOom -gt 0 -or $percent -ge 95)) { $entry.LastCritical=$now }
    $quiet=($entry.ClearSince -and ($now-$entry.ClearSince) -ge 600 -and ($now-[long]$entry.LastPressure) -ge 1800)
    if (-not $quiet) {
        if ($entry.Level -eq 'Critical' -and (!$Media -or $percent -ge 95 -or ($now-[long]$entry.LastCritical) -lt 600)) { $level='Critical' }
        elseif ($Media -and $entry.Level -eq 'Critical' -and $level -ne 'Critical') { $level='Warning' }
        elseif ($entry.Level -eq 'Warning' -and $level -notin @('Warning','Critical')) { $level='Warning' }
    }
    $entry.Last=$now; $entry.Max=$maxCount; $entry.Oom=$oomCount
    return @{Level=$level;MaxDelta=$deltaMax;OomDelta=$deltaOom}
}
function New-MemoryEntry { return @{Last=0;Max=0;Oom=0;WarnSince=0;CritSince=0;ClearSince=0;Level='Normal';PendingOom=0;PendingMax=0;LastPressure=0;LastNotice=0} }
function Get-MemoryRecoveryDisplay($entry,$result,[long]$now) {
    if ($result.Level -ne 'Warning' -or $entry.Level -ne 'Warning' -or -not $entry.ClearSince -or -not $entry.LastPressure -or $entry.WarnSince -or $entry.CritSince -or $result.MaxDelta -gt 0 -or $result.OomDelta -gt 0 -or $entry.PendingOom -gt 0) { return }
    $quietSeconds=[math]::Max(0,($now-[long]$entry.LastPressure))
    $clearSeconds=[math]::Max(0,($now-[long]$entry.ClearSince))
    $remaining=[math]::Max(0,[math]::Max(1800-$quietSeconds,600-$clearSeconds))
    return @{QuietMinutes=[math]::Min(30,[math]::Floor($quietSeconds/60));ClearMinutes=[math]::Min(10,[math]::Floor($clearSeconds/60));RemainingMinutes=[math]::Ceiling($remaining/60)}
}
function Get-VmPagingSample([string]$text,$previous,[long]$now) {
    $boot=[regex]::Match($text,'(?im)^([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})\r?$')
    $swapIn=[regex]::Match($text,'(?m)^pswpin (\d+)\r?$')
    $swapOut=[regex]::Match($text,'(?m)^pswpout (\d+)\r?$')
    if (-not ($boot.Success -and $swapIn.Success -and $swapOut.Success)) { return }
    $sample=@{Boot=$boot.Groups[1].Value; At=$now; In=[long]$swapIn.Groups[1].Value; Out=[long]$swapOut.Groups[1].Value}
    $rate=$null
    if ($null -ne $previous -and $sample.Boot -eq $previous.Boot) {
        $seconds=$now-[long]$previous.At
        if ($seconds -gt 0 -and $seconds -le 150 -and $sample.In -ge $previous.In -and $sample.Out -ge $previous.Out) {
            $rate=@{In=($sample.In-$previous.In)/$seconds; Out=($sample.Out-$previous.Out)/$seconds}
        }
    }
    return @{Sample=$sample;Rate=$rate}
}
function Get-AwacWhisperIntent {
    $python='C:\Program Files\HomeLab\AWAC\Runtime\Scripts\python.exe'
    $query=@"
import json, sys
sys.path.insert(0, r'C:\Program Files\HomeLab\AWAC\Controller')
from win_pipe import client

def request(pipe, action):
    reply = client(pipe, {'action':action}, timeout=2)
    if reply.get('ok') is not True:
        raise RuntimeError('AWAC status unavailable')
    return reply['result']

first = request('AWAC-Production','status')
storage = request('AWAC-Production','native-storage-status')
telemetry = request('AWAC-Telemetry','telemetry')
last = request('AWAC-Production','status')
if first != last or first.get('ready') is not True or first.get('target') is not None or first.get('fault') is not False:
    raise RuntimeError('AWAC mode is changing or unavailable')
print(json.dumps({'mode':first['mode'],'lease':telemetry['Training lease'],'whisper':storage['gates']['whisper']}))
"@
    $reply=Bounded $python @('-I','-B','-c',$query) 10
    if ($reply.OK) { try { return $reply.Text | ConvertFrom-Json -AsHashtable } catch { return } }
}

function Get-AwacWhisperWorkerHealth($worker,$intent,$previous,[long]$now) {
    if ($worker.Name -ceq '/local-whispersubs-gpu-worker' -and $worker.Id -cmatch '^[a-f0-9]{64}$' -and $worker.State.OOMKilled -eq $true) {
        return @{Id=$worker.Id;State='OOM killed';GraceUntil=0}
    }
    $labels=$worker.Config.Labels
    if ($worker.Name -cne '/local-whispersubs-gpu-worker' -or $worker.Id -cnotmatch '^[a-f0-9]{64}$' -or
        $worker.Image -cne 'sha256:65c532408f179bb9b4f7e226550c5a55e1bb05ff4409e138cf8c4aa381e63342' -or
        $labels['com.docker.compose.project'] -cne 'whispersubs-worker' -or $labels['com.docker.compose.service'] -cne 'whisper-subs-worker' -or
        $worker.NetworkSettings.Networks.Count -ne 1 -or -not $worker.NetworkSettings.Networks.Contains('awac-whisper-private') -or
        $worker.HostConfig.PortBindings.Count -gt 0) { return @{State='Unverified identity'} }
    $result=@{Id=$worker.Id;State='Unavailable';GraceUntil=0}
    if ($worker.State.Status -cne 'exited' -or $worker.State.OOMKilled -ne $false -or $null -eq $intent) { return $result }
    if ($intent.mode -ceq 'normal' -and $intent.lease -ceq 'None recorded' -and $intent.whisper.closed -eq $true -and $intent.whisper.active -eq 0) {
        $receipt='C:\ProgramData\HomeLab\AWAC\gaming-whispersubs-pause.json'
        if (Test-Path -LiteralPath $receipt) {
            try {
                $hold=Get-Content -LiteralPath $receipt -Raw | ConvertFrom-Json -AsHashtable
                $sample=Get-Content -LiteralPath 'C:\ProgramData\HomeLab\AWAC\gaming-pressure.json' -Raw | ConvertFrom-Json -AsHashtable
                if ($hold.worker -ceq $worker.Id -and $sample.at -le $now -and ($now-$sample.at) -le 360 -and $sample.stage -in @('Whisper paused','Recovering')) {
                    $result.State='AWAC memory relief'
                    return $result
                }
            } catch { return $result }
        }
    }
    if ($intent.mode -ceq 'training' -and $intent.lease -ceq 'Held' -and $intent.whisper.closed -eq $true -and $intent.whisper.active -eq 0) {
        $result.State='Intentionally stopped for AWAC training'
        return $result
    }
    if ($intent.mode -cin @('maintenance','normal') -and $intent.lease -ceq 'None recorded' -and $previous.Id -ceq $worker.Id) {
        if ($previous.State -ceq 'Intentionally stopped for AWAC training') { $result.GraceUntil=$now+120 }
        elseif ($previous.State -ceq 'AWAC recovery grace') { $result.GraceUntil=[long]$previous.GraceUntil }
        if ($now -lt $result.GraceUntil) { $result.State='AWAC recovery grace' }
    }
    return $result
}

function Get-MediaTraffic($memory,$listing,$now) {
    $id=[regex]::Match($listing,'(?m)^([a-f0-9]{64})\|qbittorrent\r?$').Groups[1].Value
    if (!$id) { return $false }
    $net=Docker @('exec',$id,'cat','/proc/net/dev') 3
    if (!$net.OK) { return $false }
    $rx=[long]0
    foreach ($m in [regex]::Matches($net.Text,'(?m)^\s*eth\d+:\s+(\d+)')) { $rx += [long]$m.Groups[1].Value }
    $last=$memory.TorrentSample
    $memory.TorrentSample=@{Id=$id; At=$now; Rx=$rx}
    if (!$last -or $last.Id -ne $id) { return $false }
    $elapsed=$now-[long]$last.At
    return ($elapsed -gt 0 -and $elapsed -le 150 -and ($rx-[long]$last.Rx) -ge 64KB*$elapsed)
}
function Get-MediaPressure($lines,$entry,$now,$downloading) {
    $cache=[regex]::Match(($lines -join [char]10),'(?m)^inactive_file (\d+)$')
    $stall=[regex]::Match(($lines -join [char]10),'(?m)^full avg10=([\d.]+) ')
    if (!$cache.Success -or !$stall.Success) { return }
    $psi=[double]::Parse($stall.Groups[1].Value,[cultureinfo]::InvariantCulture)
    $used=[math]::Max(0L,[long]$lines[0]-[long]$cache.Groups[1].Value)
    $work=100.0*$used/[long]$lines[1]
    if ($work -lt 85 -or $now-[long]$entry.Last -gt 150 -or !$entry.HotSince) { $entry.HotSince=$now }
    $grace=if ($downloading) { 1800 } else { 600 }
    # Cache and isolated reclaim events alone do not imply a distressed service.
    $score=if ($psi -ge 5) { 95 } elseif ($psi -ge 1) { 85 } elseif ($work -ge 85 -and
        ($now-$entry.HotSince) -ge $grace) { 85 } else { 0 }
    return @{Score=$score; Working=$work; Stall=$psi; Downloading=$downloading}
}
function Invoke-MemoryObservation {
    if ($Mode -ne 'Run') { return }
    $memoryPath=Join-Path $root 'memory-observation-v1.json'
    $request=Join-Path $root 'memory-report.request'
    $memory=@{Entries=@{}}
    if (Test-Path -LiteralPath $memoryPath) {
        $memory=Get-Content -LiteralPath $memoryPath -Raw | ConvertFrom-Json -AsHashtable -DateKind String
        if (-not $memory.ContainsKey('Entries')) { throw 'Memory state invalid' }
    }
    $now=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $listing=Docker @('ps','--no-trunc','--format','{{.ID}}|{{.Names}}') 5
    if (-not $listing.OK) { throw 'Memory inventory unavailable' }
    $targets=@('open-webui','local-uptime-kuma','seerr','local-prowlarr','local-sonarr','local-radarr','local-lidarr','local-audiobookshelf','kavita','local-whispersubs-gpu-worker','local-whispersubs-chunk-proxy')
    $rows=@(); $missing=@(); $changes=@(); $active=@(); $criticalActive=@(); $seen=@{}; $recovering=@{}
    $downloading=Get-MediaTraffic $memory $listing.Text $now
    $timer=[Diagnostics.Stopwatch]::StartNew()
    foreach ($line in ($listing.Text -split '\r?\n')) {
        if ($line -notmatch '^([a-f0-9]{64})\|([a-zA-Z0-9_.-]+)$') { continue }
        $id=$Matches[1]; $name=$Matches[2]
        if ($name -notin $targets) { continue }
        $seen[$name]=$true
        if ($timer.Elapsed.TotalSeconds -gt 35) { $missing+=$name; continue }
        $media=$name -in @('local-radarr','local-sonarr','local-lidarr','local-prowlarr','seerr')
        $probe=@('exec',$id,'cat','/sys/fs/cgroup/memory.current','/sys/fs/cgroup/memory.max','/sys/fs/cgroup/memory.events')
        if ($media) { $probe+=@('/sys/fs/cgroup/memory.stat','/sys/fs/cgroup/memory.pressure') }
        $r=Docker $probe 3
        if ($media -and !$r.OK) { $r=Docker ($probe[0..5]) 3 }
        $lines=@($r.Text -split '\r?\n')
        if (-not $r.OK -or $lines.Count -lt 4 -or $lines[0] -notmatch '^\d+$' -or $lines[1] -notmatch '^\d+$' -or [long]$lines[1] -le 0) { $missing+=$name; continue }
        $maxLine=@($lines | Where-Object {$_ -match '^max \d+$'})
        $oomLine=@($lines | Where-Object {$_ -match '^oom_kill \d+$'})
        if ($maxLine.Count -ne 1 -or $oomLine.Count -ne 1) { $missing+=$name; continue }
        $maxCount=[long]($maxLine[0].Split(' ')[1]); $oomCount=[long]($oomLine[0].Split(' ')[1])
        $pct=100.0*[long]$lines[0]/[long]$lines[1]
        # Identity changes establish a new counter baseline; never infer a delta across recreation.
        if (-not $memory.Entries.ContainsKey($name) -or $memory.Entries[$name].Id -ne $id) { $memory.Entries[$name]=New-MemoryEntry; $memory.Entries[$name].Id=$id }
        $entry=$memory.Entries[$name]
        if (-not $entry.ContainsKey('LastNotice') -and $entry.Level -in @('Warning','Critical')) { $entry.LastNotice=$now }
        $context=if ($media) { Get-MediaPressure $lines $entry $now $downloading }
        $score=if ($context) { $context.Score } else { $pct }
        $result=Measure-MemoryLevel $entry $score $maxCount $oomCount $now -Media:([bool]$context)
        $entry.PendingOom=[long]$entry.PendingOom+$result.OomDelta
        $entry.PendingMax=[long]$entry.PendingMax+$result.MaxDelta
        if ($entry.PendingOom -gt 0) { $result.Level='Critical' }
        $row='{0} | `{1:N0}/{2:N0} MiB ({3:N1}%)`' -f $name,([long]$lines[0]/1MB),([long]$lines[1]/1MB),$pct
        $recovery=Get-MemoryRecoveryDisplay $entry $result $now
        if ($null -ne $recovery) { $recovering[$name]=$recovery }
        $rows+=@{Name=$name;Percent=$pct;UsedMiB=([long]$lines[0]/1MB);LimitMiB=([long]$lines[1]/1MB);Level=$result.Level;Context=$context}
        if ($pct -ge 70 -or $result.MaxDelta -gt 0 -or $result.OomDelta -gt 0) { Log "MEMORY $name utilization=$([math]::Round($pct,1)) maxDelta=$($result.MaxDelta) oomKillDelta=$($result.OomDelta)" }
        if ($result.Level -in @('Warning','Critical')) { $active+=$name }
        if ($result.Level -eq 'Critical') { $criticalActive+=$name }
        if (($result.Level -ne $entry.Level -and ($result.Level -in @('Warning','Critical') -or $entry.Level -in @('Warning','Critical'))) -or $entry.PendingOom -gt 0 -or ($result.Level -in @('Warning','Critical') -and (!$context -or $result.Level -eq 'Critical') -and ($now-[long]$entry.LastNotice) -ge 3600)) {
            $changes+=@{Name=$name;Level=$result.Level;Entry=$entry;Text="$row | $($result.Level) | new limit encounters=$($entry.PendingMax), OOM kills=$($entry.PendingOom)"}
        } elseif ($result.Level -notin @('Warning','Critical') -and -not $entry.WarnSince) { $entry.PendingMax=0 }
    }
    $whisper='local-whispersubs-gpu-worker'
    $script:WhisperHealth=$null
    if (-not $seen.ContainsKey($whisper)) {
        $worker=Docker @('inspect','--type','container',$whisper,'--format','{{json .}}') 5
        if ($worker.OK) {
            $rawWorker=$worker.Text | ConvertFrom-Json -AsHashtable
            $intent=if ($rawWorker.State.Status -ceq 'exited' -and $rawWorker.State.OOMKilled -eq $false) { Get-AwacWhisperIntent }
            $script:WhisperHealth=Get-AwacWhisperWorkerHealth $rawWorker $intent $memory.WhisperHealth $now
        }
        $memory.WhisperHealth=$script:WhisperHealth
        if ($script:WhisperHealth.State -ceq 'OOM killed') {
            $criticalActive+=$whisper
            $active+=$whisper
            Log 'MEMORY local-whispersubs-gpu-worker stopped with Docker OOMKilled=true'
        }
    } else {
        $memory.WhisperHealth=$null
        $memory.NotifiedWhisperOomId=$null
    }
    foreach ($name in $targets) {
        if ($seen.ContainsKey($name)) { continue }
        if ($name -ceq $whisper -and $script:WhisperHealth.State -cin @('Intentionally stopped for AWAC training','AWAC recovery grace','AWAC memory relief','OOM killed')) { continue }
        $missing+=$name
    }
    $vm=Bounded "$env:SystemRoot\System32\wsl.exe" @('-d','docker-desktop','-u','root','--','sh','-c','cat /proc/meminfo /proc/pressure/memory || exit; grep -E "^(pswpin|pswpout) " /proc/vmstat 2>/dev/null; sed -n "s/^full /io_full /p" /proc/pressure/io 2>/dev/null; cat /proc/sys/kernel/random/boot_id 2>/dev/null; exit 0') 5
    $vmText='Unavailable'; $vmOK=$false; $ioFull=$null; $swapRate=$null
    if ($vm.OK) {
        if ($vm.Text -match '(?m)^io_full avg10=([0-9.]+)') { $ioFull=[double]::Parse($Matches[1],[Globalization.CultureInfo]::InvariantCulture) }
        $paging=Get-VmPagingSample $vm.Text $memory.VmPaging $now
        if ($null -ne $paging) { $memory.VmPaging=$paging.Sample; $swapRate=$paging.Rate }
    }
    if ($vm.OK -and $vm.Text -match '(?m)^MemTotal:\s+(\d+)') {
        $total=[long]$Matches[1]; $available=$null; $swapTotal=$null; $swapFree=$null; $psi=$null
        if ($vm.Text -match '(?m)^MemAvailable:\s+(\d+)') {$available=[long]$Matches[1]}
        if ($vm.Text -match '(?m)^SwapTotal:\s+(\d+)') {$swapTotal=[long]$Matches[1]}
        if ($vm.Text -match '(?m)^SwapFree:\s+(\d+)') {$swapFree=[long]$Matches[1]}
        if ($vm.Text -match '(?m)^full avg10=([0-9.]+)') {$psi=[double]::Parse($Matches[1],[Globalization.CultureInfo]::InvariantCulture)}
        if ($total -gt 0 -and $null -ne $available -and $null -ne $swapTotal -and $null -ne $swapFree -and $null -ne $psi) {
            $vmOK=$true
            $swapPct=if ($swapTotal -gt 0) {100.0*($swapTotal-$swapFree)/$swapTotal} else {0}
            $vmText='Available: `{0:N2}/{1:N2} GiB` | Swap: `{2:N1}%` | Full PSI avg10: `{3:N2}%`' -f ($available/1MB),($total/1MB),$swapPct,$psi
            # Swap occupancy and available RAM are telemetry, not independent incident triggers.
            $pressureScore=if ($psi -ge 5) {95} elseif ($psi -ge 1) {90} else {0}
            if (-not $memory.Entries.ContainsKey('__vm')) { $memory.Entries.__vm=New-MemoryEntry }
            $entry=$memory.Entries.__vm
            if (-not $entry.ContainsKey('LastNotice') -and $entry.Level -in @('Warning','Critical')) { $entry.LastNotice=$now }
            $r=Measure-MemoryLevel $entry $pressureScore 0 0 $now
            $recovery=Get-MemoryRecoveryDisplay $entry $r $now
            if ($null -ne $recovery) { $recovering['WSL']=$recovery }
            if ($r.Level -in @('Warning','Critical')) {$active+='WSL'}
            if ($r.Level -eq 'Critical') {$criticalActive+='WSL'}
            if (($r.Level -ne $entry.Level -and ($r.Level -in @('Warning','Critical') -or $entry.Level -in @('Warning','Critical'))) -or ($r.Level -in @('Warning','Critical') -and ($now-[long]$entry.LastNotice) -ge 3600)) { $changes+=@{Name='WSL';Level=$r.Level;Entry=$entry;Text="$vmText | $($r.Level)"} }
        }
    }
    if (-not $memory.LastDailyNotice) { $memory.LastDailyNotice=$now }
    $daily=(($now-[long]$memory.LastDailyNotice) -ge 86400)
    # Persist evidence before notification. A failed submission keeps the transition pending.
    $temp="$memoryPath.tmp"
    $memory | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $temp -Encoding utf8
    [IO.File]::Move($temp,$memoryPath,$true)
    $requested=Test-Path -LiteralPath $request
    $newWorkerOom=($script:WhisperHealth.State -ceq 'OOM killed' -and $memory.NotifiedWhisperOomId -cne $script:WhisperHealth.Id)
    if ($changes.Count -gt 0 -or $requested -or $daily -or $newWorkerOom) {
        $critical=($criticalActive.Count -gt 0 -or @($changes | Where-Object Level -EQ 'Critical').Count -gt 0)
        $currentActive=@($active | Where-Object { -not $recovering.ContainsKey($_) })
        $color=if ($critical) {15548997} elseif ($currentActive.Count -or $missing.Count -or -not $vmOK) {16763904} elseif ($recovering.Count) {3447003} else {5763719}
        $description=if ($critical) {'Unresolved critical memory incident'} elseif ($currentActive.Count -or $missing.Count -or -not $vmOK) {'Memory pressure or incomplete monitoring coverage'} elseif ($recovering.Count) {'Recovering from previous memory pressure'} else {'Actual cgroup memory and WSL pressure observations'}
        $fields=@()
        if ($vmOK) {
            $fields+=@{name='WSL available memory';value=('`{0:N2} / {1:N2} GiB`' -f ($available/1MB),($total/1MB));inline=$true}
            $fields+=@{name='WSL swap';value=('`{0:N1}%`' -f $swapPct);inline=$true}
            $fields+=@{name=[string][char]0x200B;value=('**'+[string][char]0x200B+'**');inline=$true}
        } else { $fields+=@{name='WSL memory';value='Unavailable';inline=$false} }
        $fields+=@{name='Monitoring coverage';value=('`{0}/{1}`' -f $rows.Count,$targets.Count);inline=$true}
        $fields+=@{name='WSL full PSI (10s)';value=$(if ($vmOK) { ('`{0:N2}%`' -f $psi) } else { 'Unavailable' });inline=$true}
        $fields+=@{name='WSL swap in/out';value=$(if ($null -ne $swapRate) { ('`{0:N1} / {1:N1} pages/s`' -f $swapRate.In,$swapRate.Out) } else { 'Unavailable' });inline=$true}
        $fields+=@{name='WSL full I/O PSI (10s)';value=$(if ($null -ne $ioFull) { ('`{0:N2}%`' -f $ioFull) } else { 'Unavailable' });inline=$true}
        if ($script:WhisperHealth.State) { $fields+=@{name='Whisper GPU worker';value=$script:WhisperHealth.State;inline=$false} }
        $fields+=@{name='Incident status';value=('Active: `{0}` | Recovering: `{1}` | Critical: `{2}` | Missing probes: `{3}`' -f $currentActive.Count,$recovering.Count,$criticalActive.Count,$missing.Count);inline=$false}
        if ($rows.Count -and ($requested -or $daily)) {
        $displayRows=@(foreach ($item in ($rows | Sort-Object @{Expression='Percent';Descending=$true},@{Expression='Name';Descending=$false})) {
            $filled=[int][math]::Floor([math]::Min(100,[math]::Max(0,$item.Percent))/10)
            $bar=('█' * $filled)+('░' * (10-$filled))
            $label=if ($recovering.ContainsKey($item.Name)) { ' | Recovering' } elseif ($item.Level -in @('Warning','Critical')) { ' | '+$item.Level } else { '' }
            '**{0}**{1}' -f $item.Name,$label
            '`{0} {1,6:N1}% | {2:N0}/{3:N0} MiB`' -f $bar,$item.Percent,$item.UsedMiB,$item.LimitMiB
        })
        # Six containers per field; keep each name and measurement together.
        for ($i=0; $i -lt $displayRows.Count; $i+=12) {
            $end=[math]::Min($i+11,$displayRows.Count-1)
            $heading=if ($i -eq 0) {'Container memory (highest first)'} else {'Container memory (continued)'}
            $fields+=@{name=$heading;value=($displayRows[$i..$end] -join "`n");inline=$false}
        }
        }
        if ($missing.Count) { $fields+=@{name='Unavailable probe details';value=($missing -join ', ');inline=$false} }
        if ($recovering.Count) {
            $recoveryLines=@(foreach ($name in ($recovering.Keys | Sort-Object)) {
                $info=$recovering[$name]
                '{0} | Quiet: `{1}/30m` | Healthy: `{2}/10m` | `~{3}m left`' -f $name,$info.QuietMinutes,$info.ClearMinutes,$info.RemainingMinutes
            })
            for ($i=0; $i -lt $recoveryLines.Count; $i+=5) {
                $end=[math]::Min($i+4,$recoveryLines.Count-1)
                $fields+=@{name='Recovery progress';value=($recoveryLines[$i..$end] -join "`n");inline=$false}
            }
        }
        foreach ($change in $changes) {
            $transition=if ($change.Entry.Level -eq $change.Level) { 'Ongoing | '+$change.Level } else { '{0} → {1}' -f $change.Entry.Level,$change.Level }
            if ($recovering.ContainsKey($change.Name)) { $transition='Recovering (warning retained)' }
            $value=('Status: `{0}`' -f $transition)
            if ($change.Name -eq 'WSL') { $value+="`n"+$vmText }
            else {
                $measurement=@($rows | Where-Object Name -EQ $change.Name)[0]
                $value+="`n"+('Memory: `{0:N0}/{1:N0} MiB ({2:N1}%)`' -f $measurement.UsedMiB,$measurement.LimitMiB,$measurement.Percent)
                if ($measurement.Context) {
                    $value+=[string][char]10+('Working set: {0:N1}% | Full PSI: {1:N2}% | qBit receiving: {2}' -f $measurement.Context.Working,$measurement.Context.Stall,$measurement.Context.Downloading)
                }
                $value+="`n"+('New limit encounters: `{0}` | OOM kills: `{1}`' -f $change.Entry.PendingMax,$change.Entry.PendingOom)
            }
            $fields+=@{name=('Pressure change | '+$change.Name);value=$value;inline=$false}
        }
        $script:MemoryNotifySubmitted=$false
        Notify 'Docker | Memory Health' $description $fields $color
        if ($script:MemoryNotifySubmitted) {
            if ($newWorkerOom) { $memory.NotifiedWhisperOomId=$script:WhisperHealth.Id }
            foreach ($change in $changes) { $change.Entry.Level=$change.Level; $change.Entry.PendingOom=0; $change.Entry.PendingMax=0; $change.Entry.LastNotice=$now }
            if ($daily -or $requested) { $memory.LastDailyNotice=$now }
            $memory | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $temp -Encoding utf8
            [IO.File]::Move($temp,$memoryPath,$true)
            if ($requested) { Remove-Item -LiteralPath $request -Force }
            Log 'MEMORY report submitted via ServiceAPI; Discord delivery not asserted'
        }
    }
}

function Target([string]$name,[string]$action,[string]$reason) {
    if ($name -cin $noAutoStart) { return }
    if ($Mode -ne 'Run' -or (Test-Path $pausePath) -or $bootGrace -or $script:EngineActionIssued) { return }
    if ($name -in $protected) { Log "BLOCKED protected target $name"; return }
    $key="target:$name"
    if ($script:TargetIssued.ContainsKey($name)) { return }
    if (-not (Allowed $key)) { Log "BACKOFF $name $reason"; return }
    $script:TargetIssued[$name]=$true
    Record $key
    Log "RECOVERY $action ${name}: $reason"
    $argsList=if ($action -eq 'start') { @('start',$name) } else { @('restart','--time','30',$name) }
    $result=Docker $argsList
    Log "RECOVERY RESULT $name success=$($result.OK) $($result.Text)"
    Notify 'Docker | Targeted Recovery' "$action $name because $reason"
}
function EngineRecovery([string]$reason,[bool]$engineDown) {
    if ($Mode -ne 'Run' -or (Test-Path $pausePath) -or $bootGrace -or $script:EngineActionIssued) { return }
    if (-not (Allowed 'engine')) { Log "ENGINE BACKOFF $reason"; return }
    $runningProtected=@(); $cold=$false
    if ($engineDown) {
        $cold=Test-DesktopStopped
        if ($cold) { Start-Sleep -Seconds 5; $cold=Test-DesktopStopped }
        $recheck=Docker @('ps','--format','{{.Names}}') 10
        if ($recheck.OK) { Log 'ENGINE recovered during authorization; no restart'; return }
        if (-not $cold) { $runningProtected=@('unknown: Docker VM not confirmed stopped') }
        else { Log 'ENGINE cold recovery authorized: Docker distribution stopped twice and API unavailable' }
    } else {
        foreach ($name in $protected) {
            $r=Docker @('inspect','--format','{{.State.Running}}',$name)
            if (-not $r.OK -or $r.Text.Trim() -ne 'false') { $runningProtected+= $name }
        }
    }
    if ($runningProtected.Count -gt 0 -and -not (Test-Path $overridePath)) {
        Log "ENGINE BLOCKED protected=$($runningProtected -join ', ') reason=$reason"
        if ((CountFailure 'engine-block-notify' $true) -eq 1) { Notify 'Docker | Engine Recovery Deferred' "Protected workloads prevent a full restart. $reason" }
        return
    }
    if ((Test-Path $pausePath) -or $script:EngineActionIssued) { return }
    if ($reason -like 'CoreDNS*' -and ((Test-Path (Join-Path $root 'coredns-recovery.pause')) -or -not (Test-DnsTail))) { return }
    $null=CountFailure 'engine-block-notify' $false
    $script:EngineActionIssued=$true
    Record 'engine'
    $state.Recoveries.engine.Kind=if ($engineDown) {'outage'} else {'live'}
    if (-not $state.EnginePending.Started) { $state.EnginePending=@{Started=[datetime]::UtcNow.ToString('o');Alerted=$false} }
    SaveState
    $action=if ($cold -and @(Get-Process 'Docker Desktop' -ErrorAction SilentlyContinue).Count -eq 0) {'start'} else {'restart'}
    Log "ENGINE INITIATED action=$action reason=$reason"
    $r=Docker @('desktop',$action,'--detach','--timeout','25')
    Log "ENGINE COMMAND result=$($r.OK) $($r.Text); awaiting functional verification"
    Notify 'Docker | Full Recovery' $reason
}
function Test-EngineReady {
    $engine=Docker @('version','--format','{{.Server.Version}}') 10
    if (-not $engine.OK -or $engine.Text -notmatch '^\d+\.\d+') { return $false }
    return ((Docker @('ps','--format','{{.Names}}') 10).OK)
}
function Invoke-EnginePriority([switch]$AlreadyReady) {
    if ($AlreadyReady -or (Test-EngineReady)) {
        $null=CountFailure 'engine-down' $false
        $state.LastEngineReadyUtc=[datetime]::UtcNow.ToString('o')
        if ($state.EnginePending.Started) {
            Log 'ENGINE VERIFIED API and container listing operational'
            $state.EnginePending=@{}
            if ($state.DnsCycle.Boot) {
                $state.DnsCycle.EngineDeadline=[datetime]::UtcNow.AddMinutes(5).ToString('o')
                Set-DnsPhase 'AfterEngine' 0
            }
        }
        if ($state.Recoveries.ContainsKey('engine') -and $state.Recoveries.engine.Kind -eq 'outage') { Observe-RecoveryHealth 'engine' $true }
        return $true
    }
    Observe-RecoveryHealth 'engine' $false
    Observe-RecoveryHealth 'target:private-coredns' $false
    Observe-RecoveryHealth 'dns-cycle' $false
    $n=CountFailure 'engine-down' $true
    if ($n -eq 1) { $null=CountFailure 'engine-block-notify' $false }
    Log "ENGINE PRIORITY unavailable streak=$n; DNS dependency checks deferred"
    if ($bootGrace) {
        Log "ENGINE STARTUP waiting for Docker API until at most $($engineStartupDeadline.ToString('o'))"
    }
    if ($Mode -eq 'Run' -and -not $bootGrace -and -not (Test-Path $pausePath)) {
        # A confirmed stopped distribution may recover on the first failed API check.
        # Unknown/running VM remains fail-closed unless the existing override permits it.
        $cold=Test-DesktopStopped
        while (-not $cold -and $n -lt 3) {
            Log 'ENGINE fast recheck in 20 seconds'
            SaveState
            Start-Sleep -Seconds 20
            if (Test-Path $pausePath) { break }
            if (Test-EngineReady) { Log 'ENGINE recovered during fast recheck'; return (Invoke-EnginePriority -AlreadyReady) }
            $n=CountFailure 'engine-down' $true
            $cold=Test-DesktopStopped
        }
        if (-not (Test-Path $pausePath) -and ($cold -or $n -ge 3)) { EngineRecovery 'Docker API unavailable; engine recovery takes priority over DNS' $true }
    }
    if ($state.EnginePending.Started -and -not $state.EnginePending.Alerted -and ([datetime]::UtcNow-(Read-StateUtc $state.EnginePending.Started)).TotalMinutes -ge 5) {
        $state.EnginePending.Alerted=$true; SaveState
        Notify 'Docker | Engine Recovery Deferred' 'Docker API still unavailable five minutes after recovery initiation. Guarded retries continue.'
    }
    $state.LastCheckUtc=[datetime]::UtcNow.ToString('o');SaveState
    return $false
}
# COREDNS-READINESS-V1: persistent, minute-based checks under existing WUD and watchdog locks.
function Test-DnsTail {
    return (@(Get-CimInstance -Namespace root/StandardCimv2 -ClassName MSFT_NetIPAddress -Filter "AddressFamily=2 AND AddressState=4 AND IPAddress='$tsIP'" -ErrorAction SilentlyContinue).Count -gt 0 -and (Get-Service Tailscale -ErrorAction SilentlyContinue).Status -eq 'Running')
}
function Test-DnsAnswer {
    # Direct UDP-preferred and explicit TCP queries, independent of the Windows DNS cache.
    # Require published UDP and TCP bindings as well as the expected A answer.
    if (-not (Test-DnsTail)) { return $false }
    if (-not (Listening 'UDP' 53) -or -not (Listening 'TCP' 53)) { return $false }
    foreach ($tcp in @($false,$true)) {
        try {
            $params=@{Name='kuma.lab.home.arpa';Server=$tsIP;Type='A';DnsOnly=$true;NoHostsFile=$true;QuickTimeout=$true;ErrorAction='Stop'}
            if ($tcp) { $params.TcpOnly=$true }
            $answers=@(Resolve-DnsName @params | Where-Object { $_.Type -eq 'A' -and $_.IPAddress -eq $tsIP })
            if (-not $answers.Count) { return $false }
        } catch { return $false }
    }
    return $true
}
function Test-DnsEngine {
    $r=Docker @('version','--format','{{.Server.Version}}')
    return ($r.OK -and $r.Text -match '^\d+\.\d+')
}
function Wait-DnsReady([int]$seconds=60) {
    $clock=[Diagnostics.Stopwatch]::StartNew()
    do {
        if (Test-DnsAnswer) { return $true }
        if ((Test-Path $pausePath) -or (Test-Path (Join-Path $root 'coredns-recovery.pause')) -or -not (Test-DnsTail)) { return $false }
        if ($clock.Elapsed.TotalSeconds -ge $seconds) { break }
        Start-Sleep -Seconds 5
    } while ($true)
    return $false
}
function Invoke-DnsTarget {
    if ($Mode -ne 'Run' -or (Test-Path $pausePath) -or -not (Test-DnsTail) -or -not (Test-DnsEngine)) { return $false }
    if (Test-DnsAnswer) { return $true }
    $r=Docker @('inspect','--format','{{.State.Running}}|{{.HostConfig.RestartPolicy.Name}}','private-coredns')
    if (-not $r.OK -or $r.Text.Trim() -notmatch '^(true|false)\|unless-stopped$') { Log 'DNS target missing or restart policy changed; no action'; return $false }
    $action=if ($r.Text.Trim().StartsWith('true|')) { 'restart' } else { 'start' }
    # An intentionally stopped container cannot be reliably distinguished from a crash.
    # Honor a separate explicit stop/pause marker; existing global pause also applies.
    if (Test-Path (Join-Path $root 'coredns-recovery.pause')) { return $false }
    $argsList=if ($action -eq 'start') { @('start','private-coredns') } else { @('restart','--time','15','private-coredns') }
    Log "DNS TARGET $action private-coredns"
    $result=Docker $argsList
    Log "DNS TARGET RESULT success=$($result.OK) $($result.Text)"
    return (Wait-DnsReady 60)
}
function Set-DnsPhase([string]$phase,[int]$delay=0) {
    $state.DnsCycle.Phase=$phase
    $state.DnsCycle.NextUtc=[datetime]::UtcNow.AddSeconds($delay).ToString('o')
    SaveState
}
function Complete-DnsCycle([bool]$ok,[string]$why) {
    Log "DNS CYCLE success=$ok $why"
    if ($ok) { $state.DnsCycle.Attempts=0; $state.DnsCycle.EngineDeadline=''; Observe-RecoveryHealth 'target:private-coredns' $true; Observe-RecoveryHealth 'dns-cycle' $true; Set-DnsPhase 'Healthy' 60 }
    else {
        Observe-RecoveryHealth 'target:private-coredns' $false
        Record 'dns-cycle'
        $delay=@(30,60,120,300)[[math]::Min(3,([int]$state.Recoveries['dns-cycle'].Consecutive-1))]
        Set-DnsPhase 'Failed' $delay
        Notify 'Docker | Private DNS Recovery Failed' $why
    }
}
function Invoke-DnsCycle {
    $script:DnsEngineAttempted=$false
    $script:DnsOwnsEngineRecovery=$false
    if ($Mode -eq 'Audit') { Log "DNS AUDIT answer=$(Test-DnsAnswer)"; return }
    $now=[datetime]::UtcNow
    $boot=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')
    # The existing interactive task is the session anchor. Explorer restart does not reset it.
    $sameBoot=$false
    if ($state.DnsCycle.Boot) { $sameBoot=((Read-StateUtc $state.DnsCycle.Boot) -eq (Read-StateUtc $boot)) }
    if (-not $sameBoot -or -not $state.DnsCycle.Phase) {
        $state.DnsCycle=@{Boot=$boot;Phase='Startup';Attempts=0;NextUtc=$now.AddMinutes(3).ToString('o');EngineDeadline=''}
        SaveState
    }
    $d=$state.DnsCycle
    if ((Test-Path $pausePath) -or (Test-Path (Join-Path $root 'coredns-recovery.pause'))) { Log 'DNS PAUSED'; return }
    if (-not (Test-DnsTail)) { Observe-RecoveryHealth 'target:private-coredns' $false; Observe-RecoveryHealth 'dns-cycle' $false; Log 'DNS DEFERRED: Tailscale not ready'; return }
    if ($d.Phase -in @('Startup','Retry','Recover','AfterEngine')) { $script:DnsOwnsEngineRecovery=$true }
    if ($now.AddSeconds(5) -lt (Read-StateUtc $d.NextUtc)) { return }
    if (Test-DnsAnswer) { if ($d.Phase -ne 'Healthy') { Complete-DnsCycle $true 'Expected A answer and published bindings verified' } else { Observe-RecoveryHealth 'target:private-coredns' $true; Observe-RecoveryHealth 'dns-cycle' $true; Set-DnsPhase 'Healthy' 60 }; return }
    Observe-RecoveryHealth 'target:private-coredns' $false
    Observe-RecoveryHealth 'dns-cycle' $false
    if ($d.Phase -eq 'Healthy') { $d.Attempts=0; Set-DnsPhase 'Retry' 0; $script:DnsOwnsEngineRecovery=$true }
    elseif ($d.Phase -eq 'Failed') { Set-DnsPhase 'Recover' 0; $script:DnsOwnsEngineRecovery=$true }
    if ($d.Phase -in @('Startup','Retry')) {
        $d.Attempts=[int]$d.Attempts+1
        Log "DNS READINESS failed attempt=$($d.Attempts)/8"
        if ($d.Attempts -lt 8) { Set-DnsPhase 'Retry' 60; return }
        Set-DnsPhase 'Recover' 0
    }
    if ($d.Phase -eq 'AfterEngine') {
        if (-not (Test-DnsEngine)) {
            if ($now -ge (Read-StateUtc $d.EngineDeadline)) { Complete-DnsCycle $false 'Docker did not become ready within five minutes' }
            else { Set-DnsPhase 'AfterEngine' 60 }
            return
        }
        if ($bootGrace) { Set-DnsPhase 'AfterEngine' 60; return }
        Start-Sleep -Seconds 15
        if ((Test-Path $pausePath) -or (Test-Path (Join-Path $root 'coredns-recovery.pause')) -or -not (Test-DnsTail)) { Set-DnsPhase 'AfterEngine' 60; return }
        Record 'target:private-coredns'
        if (Invoke-DnsTarget) { Complete-DnsCycle $true 'Recovered after Docker recovery and final CoreDNS attempt' }
        else { Complete-DnsCycle $false 'Final CoreDNS attempt failed after Docker recovery' }
        return
    }
    if ($d.Phase -ne 'Recover') { return }
    # Original ten-minute boot grace applies to disruptive actions, not readiness probes.
    if ($bootGrace) { Set-DnsPhase 'Recover' 60; return }
    $engineOK=Test-DnsEngine
    if (-not $engineOK) { Log 'DNS recovery deferred: engine unavailable'; Set-DnsPhase 'Recover' 60; return }
    if ($engineOK) {
        $identity=Docker @('inspect','--format','{{.State.Running}}|{{.HostConfig.RestartPolicy.Name}}','private-coredns')
        if (-not $identity.OK -or $identity.Text.Trim() -notmatch '^(true|false)\|unless-stopped$') { Complete-DnsCycle $false 'CoreDNS missing or restart policy changed; no escalation'; return }
        if (-not (Allowed 'target:private-coredns')) { Set-DnsPhase 'Recover' 60; Log 'DNS target adaptive backoff active'; return }
        Record 'target:private-coredns'
        if (Invoke-DnsTarget) { Complete-DnsCycle $true 'CoreDNS recovered on first attempt'; return }
        Start-Sleep -Seconds 15
        if ((Test-Path $pausePath) -or (Test-Path (Join-Path $root 'coredns-recovery.pause')) -or -not (Test-DnsTail)) { Set-DnsPhase 'Recover' 60; return }
        if (Invoke-DnsTarget) { Complete-DnsCycle $true 'CoreDNS recovered on second attempt'; return }
    }
    if ((Test-Path $pausePath) -or (Test-Path (Join-Path $root 'coredns-recovery.pause')) -or -not (Test-DnsTail)) { Set-DnsPhase 'Recover' 60; return }
    if (Test-DnsAnswer) { Complete-DnsCycle $true 'Recovered before engine escalation'; return }
    $engineOK=Test-DnsEngine
    $before=if ($state.Recoveries.ContainsKey('engine')) { [string]$state.Recoveries.engine.Last } else { '' }
    # EngineRecovery retains protected workload, pause, adaptive backoff and explicit override checks.
    if (-not $engineOK) { Set-DnsPhase 'Recover' 60; return }
    EngineRecovery 'CoreDNS readiness and targeted recovery failed' (-not $engineOK)
    $after=if ($state.Recoveries.ContainsKey('engine')) { [string]$state.Recoveries.engine.Last } else { '' }
    if ($after -and $after -ne $before) {
        $script:DnsEngineAttempted=$true
        $d.EngineDeadline=[datetime]::UtcNow.AddMinutes(5).ToString('o')
        Set-DnsPhase 'AfterEngine' 60
    } elseif (Test-DnsAnswer) { Complete-DnsCycle $true 'Recovered without engine restart' }
    else { Complete-DnsCycle $false 'Engine escalation blocked by safety policy or adaptive backoff' }
}

if (-not (Test-Path $docker)) { throw "Docker CLI missing: $docker" }
$mutex=[Threading.Mutex]::new($false,'Local\DockerSmartWatchdogPC')
$hasLock=$false
try {
    try { $hasLock=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $hasLock=$true }
    if (-not $hasLock) { Log 'Another watchdog instance is active'; return }
    $state=@{DnsCycle=@{};EnginePending=@{};LastGeneralUtc='';Version=2;Failures=@{};Recoveries=@{};LastCheckUtc='';TailIPSeen=0;LastEngineReadyUtc=''}
    if (Test-Path $statePath) {
        try {
            $saved=Get-Content $statePath -Raw | ConvertFrom-Json -AsHashtable -DateKind String
            foreach ($key in @($state.Keys)) { if ($saved.ContainsKey($key) -and $null -ne $saved[$key]) { $state[$key]=$saved[$key] } }
        } catch { Log "STATE INVALID $($_.Exception.Message)"; throw }
    }
    $bootUtc=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime()
    $desktopStartUtc=Get-Process -Name 'Docker Desktop','com.docker.backend' -ErrorAction SilentlyContinue |
        ForEach-Object { if ($_.StartTime) { $_.StartTime.ToUniversalTime() } } |
        Where-Object { $_ -ge $bootUtc } | Sort-Object | Select-Object -First 1
    $engineStartupDeadline=Get-EngineStartupDeadline $bootUtc $state.LastEngineReadyUtc $desktopStartUtc
    $bootGrace=([datetime]::UtcNow -lt $engineStartupDeadline)
    $paused=Test-Path $pausePath
    $script:EngineActionIssued=$false
    $script:TargetIssued=@{}
    $reportRequest=Join-Path $root 'operational-report.request'
    $reportRequested=($Mode -eq 'Run' -and (Test-Path -LiteralPath $reportRequest))
    if (-not (Invoke-EnginePriority)) { return }
    Invoke-DnsCycle
    if ($script:EngineActionIssued) { SaveState; return }
    try { Invoke-MemoryObservation } catch { Log 'MEMORY observation failed; recovery policy unchanged' }
    if ($Mode -eq 'Run' -and $state.LastGeneralUtc -and -not $reportRequested) {
        if (([datetime]::UtcNow - (Read-StateUtc $state.LastGeneralUtc)).TotalSeconds -lt 110) { SaveState; return }
    }
    $state.LastGeneralUtc=[datetime]::UtcNow.ToString('o')
    $iface=@(Get-CimInstance -Namespace root/StandardCimv2 -ClassName MSFT_NetIPAddress -Filter "AddressFamily=2 AND AddressState=4 AND IPAddress='$tsIP'" -ErrorAction SilentlyContinue)
    $tsReady=($iface.Count -gt 0)
    if ($tsReady) { $state.TailIPSeen=[math]::Min(5,([int]$state.TailIPSeen+1)) }
    else { $state.TailIPSeen=0 }
    $tsStable=($state.TailIPSeen -ge 3)
    Log "STATUS engine=OK tailscale=$tsReady stable=$tsStable bootGrace=$bootGrace pause=$paused"
    # Local service probes, independent of Tailscale.
    $bothForwardBroken=0
    $targetHealth=@{}
    foreach ($svc in $httpServices) {
        $name=$svc.Container
        $status=Docker @('inspect','--format','{{.State.Running}}',$name)
        if (-not $status.OK) { $targetHealth[$name]=$false; Log "MISSING $name"; continue }
        if ($status.Text.Trim() -ne 'true') {
            $targetHealth[$name]=$false
            $n=CountFailure "stopped:$name" $true
            Log "STOPPED $name streak=$n"
            if ($n -ge 3) { Target $name 'start' 'stopped three checks' }
            continue
        }
        $null=CountFailure "stopped:$name" $false
        $inside=InternalProbe $name $svc.Inside
        $outside=Probe $svc.Outside
        $targetHealth[$name]=($inside -and $outside)
        Log "$name internal=$inside published=$outside"
        $n=CountFailure "internal:$name" (-not $inside)
        if ($n -ge 3) { Target $name 'restart' 'internal HTTP failed three checks' }
        $f=CountFailure "localport:$name" ($inside -and -not $outside)
        if ($inside -and -not $outside) { $bothForwardBroken++ }
        if ($f -eq 3) { Target $name 'restart' 'internal HTTP healthy but localhost publication failed three checks' }
    }
    foreach ($name in $healthAllowlist) {
        $r=Docker @('inspect','--format','{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}',$name)
        $targetHealth[$name]=($r.OK -and $r.Text.Trim() -eq 'healthy')
        $n=CountFailure "unhealthy:$name" ($r.OK -and $r.Text.Trim() -eq 'unhealthy')
        if ($n -ge 3) { Target $name 'restart' 'Docker HEALTHCHECK unhealthy three times' }
    }
    # Tailnet-dependent ports. Missing Tailscale address may NEVER trigger a container restart.
    $bad=@()
    foreach ($entry in $tsPorts) {
        $key="$($entry.Container)/$($entry.Transport)/$($entry.Port)"
        $ok=$tsReady -and (Listening $entry.Transport $entry.Port)
        if ($entry.Container -ne 'private-coredns') {
            if (-not $targetHealth.ContainsKey($entry.Container)) { $targetHealth[$entry.Container]=$true }
            $targetHealth[$entry.Container]=($targetHealth[$entry.Container] -and $ok -and $tsStable)
        }
        Log "TAILPORT $key listening=$ok"
        if (-not $ok) { $bad+= $entry }
    }
    if (-not $tsReady) {
        Log 'TAILSCALE address absent: recovery of tailnet-bound ports suppressed'
        $missingCount=CountFailure 'tailnet-missing' $true
        if ($missingCount -eq 3) { Notify 'Docker | Tailscale Address Missing' "Docker recovery of Tailscale-bound published ports is suspended while $tsIP is absent." }
        # Reset tailscale-port streaks so loss of interface is not counted as container failure.
        foreach ($entry in $tsPorts) { $null=CountFailure "tailport:$($entry.Container)" $false }
    } else {
        $null=CountFailure 'tailnet-missing' $false
        $badGroups=@($bad | Group-Object Container)
        $affected=@($badGroups | ForEach-Object Name)
        if ($bad.Count -eq 0) { Log 'TAILSCALE published port bindings healthy' }
        # If multiple different containers simultaneously lose their bindings, suspect the
        # Docker host proxy. Never churn the whole stack in one scan.
        $systemWide=($affected.Count -ge 3)
        $f=CountFailure 'tailnet-global' ($systemWide -and $tsStable)
        if ($systemWide) { Log "TAILNET global problem containers=$($affected -join ', ') streak=$f" }
        foreach ($group in $badGroups) {
            $name=$group.Name
            $n=CountFailure "tailport:$name" $tsStable
            $summary=($group.Group | ForEach-Object {"$($_.Transport)/$($_.Port)"}) -join ','
            Log "TAILNET MISSING ${name}: $summary streak=$n"
            # UDP listener reporting can differ by Windows/Docker version. Require a missing
            # TCP listener before automatically restarting its container.
            $tcpMissing=@($group.Group | Where-Object Transport -EQ 'TCP').Count -gt 0
            if ($name -ne 'private-coredns' -and -not $systemWide -and $tsStable -and $n -ge 3 -and $tcpMissing) {
                $status=Docker @('inspect','--format','{{.State.Running}}',$name)
                if ($status.OK) {
                    $action=if ($status.Text.Trim() -eq 'true') {'restart'} else {'start'}
                    Target $name $action "Tailscale address stable, missing published port(s): $summary"
                }
            }
        }
        foreach ($entry in $tsPorts) {
            if ($entry.Container -notin $affected) { $null=CountFailure "tailport:$($entry.Container)" $false }
        }
        if ($f -eq 3) { Notify 'Docker | Multiple Tailscale Ports Missing' "Simultaneous publication failure in: $($affected -join ', '). Full restart requires an explicit override when protected workloads exist." }
        if ($f -ge 5 -and -not $script:DnsOwnsEngineRecovery) { EngineRecovery 'Three or more tailnet-bound containers have missing published ports after repeated checks' $false }
    }
    # A global localhost publication failure also uses the protected engine policy.
    $allLocalFailed=($bothForwardBroken -eq $httpServices.Count)
    foreach ($key in $targetHealth.Keys) { Observe-RecoveryHealth "target:$key" ($targetHealth[$key] -and -not $script:TargetIssued.ContainsKey($key)) }
    if ($state.Recoveries.ContainsKey('engine') -and $state.Recoveries.engine.Kind -eq 'live') {
        Observe-RecoveryHealth 'engine' ($state.DnsCycle.Phase -eq 'Healthy' -and $tsStable -and $bad.Count -eq 0 -and -not ($targetHealth.Values -contains $false) -and -not $script:EngineActionIssued)
    }
    if ($state.DnsCycle.Phase -eq 'Healthy' -and $tsStable -and $bad.Count -eq 0 -and -not $allLocalFailed) { $null=CountFailure 'engine-block-notify' $false }
    $localStreak=CountFailure 'local-global' $allLocalFailed
    if ($localStreak -ge 5 -and -not $script:DnsOwnsEngineRecovery) { EngineRecovery 'Both local Windows published ports failed repeatedly while internal HTTP worked' $false }
    $state.LastCheckUtc=[datetime]::UtcNow.ToString('o')
    SaveState
    # One-shot real operational report; only after a completed production scan.
    if ($reportRequested -and -not $script:EngineActionIssued) {
        $requestId=([IO.File]::ReadAllText($reportRequest)).Trim()
        if ($requestId -match '^[0-9a-f]{32}$') {
            $dnsOK=$false
            if ($tsReady) { $dnsOK=Test-DnsAnswer }
            $listing=Docker @('ps','-a','--no-trunc','--format','{{.ID}}|{{.Names}}|{{.State}}|{{.Status}}') 15
            $lines=@($listing.Text -split '\r?\n' | Where-Object { $_ -match '\|' })
            $running=@($lines | Where-Object { $_ -match '\|running\|' }).Count
            $unhealthy=@($lines | Where-Object { $_ -match '\(unhealthy\)' }).Count
            $expectedStops=@($lines | Where-Object {
                $parts=$_ -split '\|',4
                $parts[2] -ceq 'exited' -and $parts[1] -cin $noAutoStart
            }).Count
            if ($listing.OK -and $script:WhisperHealth.Id -and $script:WhisperHealth.State -cin @('Intentionally stopped for AWAC training','AWAC recovery grace')) {
                $workerPrefix=$script:WhisperHealth.Id+'|local-whispersubs-gpu-worker|exited|'
                $expectedStops+=@($lines | Where-Object { $_.StartsWith($workerPrefix,[StringComparison]::Ordinal) }).Count
            }
            $healthy=($listing.OK -and $lines.Count -gt 0 -and ($running+$expectedStops) -eq $lines.Count -and $unhealthy -eq 0 -and $tsReady -and $dnsOK -and $bad.Count -eq 0 -and $targetHealth.Count -gt 0 -and -not ($targetHealth.Values -contains $false) -and -not $paused)
            $color=if ($healthy) {5763719} else {16763904}
            $summary=if ($listing.OK) { "$running/$($lines.Count) running | $expectedStops stopped as expected | $unhealthy unhealthy | $($bad.Count) missing bindings" } else { 'Container listing unavailable' }
            $fields=@(
                @{name='Docker engine';value='`Available`';inline=$true},
                @{name='Tailscale';value= $(if ($tsReady) {'`Available`'} else {'`Unavailable`'});inline=$true},
                @{name='Private DNS';value= $(if ($dnsOK) {'`Verified`'} else {'`Not verified`'});inline=$true},
                @{name='Monitored services';value= $(@($targetHealth.Keys | Sort-Object | ForEach-Object { $label=if ($targetHealth[$_]) {'OK'} else {'FAILED'}; '- '+$_+' | `'+$label+'`' }) -join "`n");inline=$false},
                @{name='Running containers';value= $(if ($listing.OK) {'`'+$running+'/'+$lines.Count+'`'} else {'`Unknown`'});inline=$true},
                @{name='Unhealthy containers';value= $(if ($listing.OK) {'`'+$unhealthy+'`'} else {'`Unknown`'});inline=$true},
                @{name='Missing bindings';value=('`'+$bad.Count+'`');inline=$true},
                @{name='Recovery policy';value= $(if ($paused) {'`Paused`'} else {'`Enabled`'});inline=$true},
                @{name='Report ID';value=('`'+$requestId+'`');inline=$false}
            )
            if ($targetHealth.Count -eq 0) { $fields[3].value='No service results available' }
            # Consume before submitting to avoid duplicate messages after an ambiguous transport failure.
            [IO.File]::Move($reportRequest,(Join-Path $root "operational-report.$requestId.consumed"))
            Log "OPERATIONAL REPORT $requestId submitting actual scan results"
            Notify 'Docker | Operational Health' $summary $fields $color
            Log "OPERATIONAL REPORT $requestId submission attempted; delivery requires receipt verification"
        } else { Log 'OPERATIONAL REPORT invalid request ignored' }
    }
} catch {
    try { Log "WATCHDOG ERROR $($_.Exception.ToString())" } catch {}
    throw
} finally {
    if ($hasLock) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}

} finally {
    if ($null -ne $__wudGuardHandle) { $__wudGuardHandle.Dispose() }
}

