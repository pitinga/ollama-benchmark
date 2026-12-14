#requires -Version 7.2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../adaptive/Metadata.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Checkpoint.ps1')
$script:checks=0
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"};$script:checks++}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$root=Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
try {
    if ($PSVersionTable.PSVersion -ge [version]'7.5.0') {
        $timestamp='2026-12-07T17:44:03.8928297Z'
        $raw=Get-AdaptiveJsonBytes ([ordered]@{StartedUtc=$timestamp;Nested=@{Utc=$timestamp}})
        $parsed=ConvertFrom-AdaptiveJson ([Text.Encoding]::UTF8.GetString($raw))
        Assert-Equal ($parsed.StartedUtc -is [string]) $true 'ISO timestamp remains a string'
        Assert-Equal $parsed.StartedUtc $timestamp 'exact UTC timestamp'
        Assert-Equal (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $parsed)) (Get-AdaptiveSha256 $raw) 'timestamp roundtrip preserves digest'
    }
    $script:disposedLocks=[Collections.Generic.List[string]]::new()
    $badLock=[pscustomobject]@{Label='first'}
    $badLock|Add-Member ScriptMethod Dispose {$script:disposedLocks.Add($this.Label);throw 'fixture disposal failure'}
    $goodLock=[pscustomobject]@{Label='second'}
    $goodLock|Add-Member ScriptMethod Dispose {$script:disposedLocks.Add($this.Label)}
    Assert-Throws {Exit-AdaptiveCampaignLocks @($badLock,$goodLock)} 'cleanup failure visible'
    Assert-Equal ($script:disposedLocks -join ',') 'first,second' 'all campaign handles attempted after failure'
    $script:disposedLocks.Clear()
    $primary=[InvalidOperationException]::new('primary failure')
    $aggregate=$null
    try {Exit-AdaptiveCampaignLocks @($badLock,$goodLock) -PrimaryException $primary} catch {$aggregate=$_.Exception}
    Assert-Equal ($aggregate -is [AggregateException]) $true 'cleanup failure aggregates original error'
    Assert-Equal $aggregate.InnerExceptions.Count 2 'both primary and cleanup errors retained'
    Assert-Equal $aggregate.InnerExceptions[0].Message 'primary failure' 'primary failure preserved'
    Assert-Equal ($script:disposedLocks -join ',') 'first,second' 'cleanup attempts all locks with primary error'
    $identity=[ordered]@{Protocol='3.8';Hardware=@{CPU='mock'};OllamaVersion='0.40.21';CatalogSha256=('a'*64);SourceSha256=('b'*64);Workload=@{Version=1};RuntimeProfile=@{Mode='mock'}}
    $store=New-AdaptiveCampaignStore $root $identity
    $c=@{Name='test:1b';Digest=('c'*64)}
    $p=[ordered]@{Id='ctx';Context=2048;Gpu=0;Threads=8}
    $script:calls=0
    $measure={param($candidate,$probe);$script:calls++;[ordered]@{Id=$probe.Id;Context=$probe.Context;Status='OK';Samples=@(@{Rate=10})}}
    $script:AdaptiveOperationLogPath=Join-Path $root 'session.jsonl'
    $one=Invoke-AdaptiveCheckpointedProbe $store $c $p $measure
    $two=Invoke-AdaptiveCheckpointedProbe $store $c $p $measure
    Assert-Equal $script:calls 1 'checkpoint reused'
    $events=@(Get-Content -LiteralPath $script:AdaptiveOperationLogPath|ForEach-Object {ConvertFrom-AdaptiveJson $_})
    Assert-Equal ($events.Event -join ',') 'PROBE_STARTED,PROBE_FINISHED,PROBE_REUSED' 'durable start finish and reuse records'
    Assert-Equal $events[1].Fields.Key $events[2].Fields.Key 'same checkpoint identity logged'
    Assert-Equal $events[1].Fields.SampleCount 1 'sample count recorded'
    # Capture the exact original checkpoint key before changing the probe.
    $originalKey=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes (Get-AdaptiveProbeCheckpointIdentity $store $c $p))
    Assert-Equal $originalKey $events[1].Fields.Key 'original checkpoint identity'
    $originalPath=Join-Path (Join-Path $store.Directory 'probes') "$originalKey.json"
    $script:AdaptiveOperationLogPath=$null
    Assert-Equal $two.Samples[0].Rate 10 'checkpoint evidence'
    Assert-Equal ($null -ne $two.ElapsedSec) $true 'elapsed time preserved'
    Assert-Equal $two.ElapsedSec $one.ElapsedSec 'replay does not replace elapsed time'
    $p.Threads=4
    $null=Invoke-AdaptiveCheckpointedProbe $store $c $p $measure
    Assert-Equal $script:calls 2 'different settings independent'
    $p.Threads=2
    $defer={param($candidate,$probe);$script:calls++;@{Id=$probe.Id;Context=$probe.Context;Status='RAM_ADMISSION_DEFERRED'}}
    $null=Invoke-AdaptiveCheckpointedProbe $store $c $p $defer
    $null=Invoke-AdaptiveCheckpointedProbe $store $c $p $defer
    Assert-Equal $script:calls 4 'deferred work never terminal checkpoint'
    # A completed minimum-context probe is reused; a timed-out tuning
    # probe is not cached as terminal. Both stay on the same campaign.
    $p.Threads=1
    $script:retryCalls=0
    $retry={
        param($candidate,$probe)
        $script:retryCalls++
        if($script:retryCalls -eq 1){return @{Id=$probe.Id;Context=$probe.Context;Status='TIME_DEFERRED';Samples=@()}}
        @{Id=$probe.Id;Context=$probe.Context;Status='OK';Samples=@(@{Status='OK';Rate=12})}
    }
    $retryKey=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes (Get-AdaptiveProbeCheckpointIdentity $store $c $p))
    $retryPath=Join-Path (Join-Path $store.Directory 'probes') "$retryKey.json"
    Assert-Equal ($retryKey -ne $originalKey) $true 'retry uses independent checkpoint'
    Assert-Equal (Invoke-AdaptiveCheckpointedProbe $store $c $p $retry).Status 'TIME_DEFERRED' 'first attempt deferred'
    Assert-Equal (Test-Path -LiteralPath $retryPath -PathType Leaf) $false 'timeout is not persisted as terminal evidence'
    $completedRetry=Invoke-AdaptiveCheckpointedProbe $store $c $p $retry
    Assert-Equal $completedRetry.Status 'OK' 'deferred probe retried'
    Assert-Equal (Test-Path -LiteralPath $retryPath -PathType Leaf) $true 'successful retry persisted'
    Assert-Equal $completedRetry.Samples[0].Rate 12 'retry contains a measurement'
    $reusedRetry=Invoke-AdaptiveCheckpointedProbe $store $c $p $retry
    Assert-Equal $reusedRetry.Status 'OK' 'completed retry reused'
    Assert-Equal $reusedRetry.Samples[0].Rate 12 'retry measurement reused'
    Assert-Equal $script:retryCalls 2 'one retry only'
    Set-AdaptiveOwnershipJournal $store 'OWNED_INTENT' $c $p
    Assert-Throws {New-AdaptiveCampaignStore $root $identity} 'unfinished journal blocks resume'
    Set-AdaptiveOwnershipJournal $store 'CLEARED' $c $p
    Assert-Equal (New-AdaptiveCampaignStore $root $identity).IdentityHash $store.IdentityHash 'clean journal permits resume'
    $functional=Join-Path $store.Directory 'functional-ownership.json'
    Write-AdaptiveAtomicBytes $functional (Get-AdaptiveJsonBytes @{Campaign=$store.IdentityHash;State='OWNED_INTENT'})
    Assert-Throws {Assert-AdaptiveNoOutstandingOwnership $root} 'functional Docker intent blocks different campaign'
    Write-AdaptiveAtomicBytes $functional (Get-AdaptiveJsonBytes @{Campaign=$store.IdentityHash;State='CLEARED'}) -Replace
    Assert-AdaptiveNoOutstandingOwnership $root
    # Never select an arbitrary checkpoint. Prove the original receipt is
    # intact and reusable, then alter only its recorded rate.
    $record=ConvertFrom-AdaptiveJson (Get-Content -LiteralPath $originalPath -Raw)
    Assert-Equal $record.Key $originalKey 'tamper target is original checkpoint'
    Assert-Equal (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $record.Identity)) $originalKey 'original receipt identity intact'
    Assert-Equal $record.Identity.Probe.Threads 8 'original probe settings'
    Assert-Equal @($record.Measurement.Samples).Count 1 'tamper target contains one sample'
    Assert-Equal $record.Measurement.Samples[0].Rate 10 'original measurement before tamper'
    Assert-Equal (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $record.Measurement)) $record.MeasurementSha256 'original receipt hash intact'
    $callsBeforeTamper=$script:calls
    $validReplay=Invoke-AdaptiveCheckpointedProbe $store $c $record.Identity.Probe $measure
    Assert-Equal $validReplay.Samples[0].Rate 10 'original receipt replays before tampering'
    Assert-Equal $script:calls $callsBeforeTamper 'original replay does not measure again'
    $record.Measurement.Samples[0].Rate=99
    Write-AdaptiveAtomicBytes $originalPath (Get-AdaptiveJsonBytes $record) -Replace
    $tamperedHash=(Get-FileHash -LiteralPath $originalPath -Algorithm SHA256).Hash
    $tamperError=$null
    try{Invoke-AdaptiveCheckpointedProbe $store $c $record.Identity.Probe $measure|Out-Null}catch{$tamperError=$_.Exception.Message}
    Assert-Equal $tamperError 'CHECKPOINT: integrity or identity mismatch; preserve evidence.' 'tampered measurement blocks resume for integrity reason'
    Assert-Equal $script:calls $callsBeforeTamper 'tamper does not trigger remeasurement'
    Assert-Equal (Get-FileHash -LiteralPath $originalPath -Algorithm SHA256).Hash $tamperedHash 'tampered evidence preserved'
    Assert-Equal (Invoke-AdaptiveCheckpointedProbe $store $c $p $retry).Samples[0].Rate 12 'independent retry remains reusable'
    Assert-Equal $script:retryCalls 2 'independent retry not repeated'
    $identity.OllamaVersion='different'
    Assert-Equal ((New-AdaptiveCampaignStore $root $identity).IdentityHash -ne $store.IdentityHash) $true 'version changes campaign identity'
} finally {if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
Write-Host "$script:checks adaptive checkpoint assertions passed."
