#requires -Version 7.2
# Campaign identity, exclusive Windows locks and immutable probe evidence.
# Caller must hold both locks throughout performance work. Never migrate
# old V3.7 records or automatically clear an interrupted ownership journal.
. (Join-Path $PSScriptRoot 'Identity.ps1')

# Stage source identities are conservative by default: unknown/new sources
# affect every stage. Exclude only modules whose effects cross a separately
# verified artifact/receipt boundary. Shared admission, ownership, metadata,
# policy, evidence readers and writers remain bound.
function Get-AdaptiveStageSourceRecords {
    param([Parameter(Mandatory)][string]$RepositoryRoot,[Parameter(Mandatory)][ValidateSet('Catalog','Queue','Performance','Quality','Pilot')][string]$Stage)
    $excluded=@('ReportFormatting.ps1')
    switch($Stage){
        'Catalog' {$excluded+=@('PrivateQuality.ps1','PrivateBroker.ps1','Heuristic.ps1','FrontierQueue.ps1','PrivatePilot.ps1','Campaign.ps1','Reports.ps1')}
        'Queue' {$excluded+=@('AutoInputs.ps1','PrivateQuality.ps1','PrivateBroker.ps1','Heuristic.ps1')}
        'Performance' {$excluded+=@('AutoInputs.ps1','PrivateQuality.ps1','PrivateBroker.ps1','Heuristic.ps1','FrontierQueue.ps1')}
        'Quality' {$excluded+=@('AutoInputs.ps1')}
        'Pilot' {$excluded=@()}
    }
    [ordered]@{Name='source-scope-v2';Hash=$Stage}
    foreach($sourceFile in @(Get-ChildItem -LiteralPath (Join-Path $RepositoryRoot 'adaptive') -File -ErrorAction Stop|Where-Object {($_.Extension -in @('.ps1','.cs') -or ($Stage -ceq 'Pilot' -and $_.Name -ceq 'benchmark-policy.json')) -and $_.Name -cnotin $excluded}|Sort-Object Name)){
        [ordered]@{Name=$sourceFile.Name;Hash=(Get-FileHash -LiteralPath $sourceFile.FullName -Algorithm SHA256).Hash}
    }
}
function Write-AdaptiveAtomicBytes {
    param([string]$Path,[byte[]]$Bytes,[switch]$Replace)
    $temp="$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $file=[IO.FileStream]::new($temp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try {$file.Write($Bytes,0,$Bytes.Length);$file.Flush($true)} finally {$file.Dispose()}
        [IO.File]::Move($temp,$Path,[bool]$Replace)
    } finally {if([IO.File]::Exists($temp)){[IO.File]::Delete($temp)}}
}
# The queue sets a unique, benchmark-owned session path under its locks.
# No prompts, answers, raw HTTP bodies or private filesystem paths are logged.
function Write-AdaptiveOperationalEvent {
    param([Parameter(Mandatory)][Alias('Event')][string]$EventName,[System.Collections.IDictionary]$Fields=@{})
    $configured=Get-Variable -Name AdaptiveOperationLogPath -Scope Script -ErrorAction SilentlyContinue
    if (!$configured -or !$configured.Value){return}
    $record=[ordered]@{Schema=1;Utc=[datetime]::UtcNow.ToString('o');Event=$EventName;Fields=$Fields}
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $record -Depth 12 -Compress)+"`n")
    $file=[IO.FileStream]::new([string]$configured.Value,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::Read)
    try {$file.Write($bytes,0,$bytes.Length);$file.Flush($true)} finally {$file.Dispose()}
}
function Exit-AdaptiveCampaignLocks {
    param([object[]]$Locks,[Exception]$PrimaryException)
    $failures=[Collections.Generic.List[Exception]]::new()
    foreach ($campaignLock in $Locks) {
        try {$campaignLock.Dispose()} catch {$failures.Add($_.Exception)}
    }
    if ($failures.Count) {
        if ($PrimaryException) {$failures.Insert(0,$PrimaryException)}
        throw [AggregateException]::new('LOCK: campaign lock cleanup failed.',$failures.ToArray())
    }
}
function Enter-AdaptiveCampaignLocks {
    param([Parameter(Mandatory)][string]$RepositoryRoot)
    # Same lock order as functional Python companion. Do not break a lock.
    # Linux flock interoperability is not verified; actual runner Windows-only.
    if (!$IsWindows) {throw 'LOCK: integrated campaign currently requires Windows.'}
    $locks=[Collections.Generic.List[object]]::new()
    try {
        foreach ($name in @('ollama-benchmark-overnight','ollama-benchmark-adaptive')) {
            $dir=Join-Path $RepositoryRoot $name
            $null=[IO.Directory]::CreateDirectory($dir)
            $locks.Add([IO.FileStream]::new((Join-Path $dir 'benchmark.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None))
        }
        return ,$locks.ToArray()
    } catch {
        Exit-AdaptiveCampaignLocks $locks.ToArray() -PrimaryException $_.Exception
        throw 'LOCK: another benchmark owns the lock, or lock path is inaccessible.'
    }
}
function New-AdaptiveCampaignStore {
    param([Parameter(Mandatory)][string]$Root,[Parameter(Mandatory)]$Identity)
    # Identity must bind exact hardware, Ollama version, effective profile,
    # catalog hash, source/protocol and complete workload definition.
    foreach ($field in @('Protocol','Hardware','OllamaVersion','CatalogSha256','SourceSha256','Workload','RuntimeProfile')) {
        if ($null -eq $Identity.$field -or ($Identity.$field -is [string] -and [string]::IsNullOrWhiteSpace($Identity.$field))) {throw "IDENTITY: missing $field"}
    }
    if ($Identity.Protocol -cne '3.8' -or $Identity.CatalogSha256 -cnotmatch '^[a-f0-9]{64}$' -or $Identity.SourceSha256 -cnotmatch '^[a-f0-9]{64}$') {throw 'IDENTITY: invalid campaign profile.'}
    $bytes=Get-AdaptiveJsonBytes $Identity
    $hash=Get-AdaptiveSha256 $bytes
    $directory=Join-Path ([IO.Path]::GetFullPath($Root)) $hash
    $null=[IO.Directory]::CreateDirectory($directory)
    $null=[IO.Directory]::CreateDirectory((Join-Path $directory 'probes'))
    $manifest=Join-Path $directory 'identity.json'
    if (![IO.File]::Exists($manifest)) {Write-AdaptiveAtomicBytes $manifest $bytes}
    if ((Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash -ine $hash) {throw 'IDENTITY: campaign manifest changed.'}
    $journal=Join-Path $directory 'ownership.json'
    if ([IO.File]::Exists($journal)) {
        $record=ConvertFrom-AdaptiveJson (Get-Content -LiteralPath $journal -Raw)
        if ($record.Campaign -cne $hash -or $record.State -cne 'CLEARED') {throw 'OWNERSHIP: interrupted session requires explicit operator review.'}
    }
    [pscustomobject]@{Directory=$directory;IdentityHash=$hash;Journal=$journal}
}
function Set-AdaptiveOwnershipJournal {
    param($Store,[ValidateSet('OWNED_INTENT','CLEARED','REVIEW_REQUIRED')][string]$State,$Candidate,$Probe,[string]$SessionNonce)
    $digest=ConvertTo-AdaptiveDigest $Candidate.Digest
    if (!$digest) {throw 'OWNERSHIP: invalid candidate digest.'}
    if ($SessionNonce -and $SessionNonce -cnotmatch '^[a-f0-9]{32}$'){throw 'OWNERSHIP: invalid server session nonce.'}
    if ([IO.File]::Exists($Store.Journal)) {
        $previous=ConvertFrom-AdaptiveJson (Get-Content -LiteralPath $Store.Journal -Raw)
        if ($previous.Campaign -cne $Store.IdentityHash -or $previous.State -cnotin @('CLEARED','OWNED_INTENT')) {throw 'OWNERSHIP: journal requires review.'}
        if ($State -eq 'OWNED_INTENT' -and $previous.State -ne 'CLEARED') {throw 'OWNERSHIP: outstanding prior intent.'}
        if ($State -ne 'OWNED_INTENT' -and ($previous.State -ne 'OWNED_INTENT' -or $previous.Model -cne $Candidate.Name -or $previous.Digest -cne $digest -or $previous.Probe -cne $Probe.Id -or ([string]$previous.SessionNonce -cne [string]$SessionNonce))) {throw 'OWNERSHIP: journal identity mismatch.'}
    } elseif ($State -ne 'OWNED_INTENT') {throw 'OWNERSHIP: missing intent.'}
    $record=[ordered]@{Campaign=$Store.IdentityHash;State=$State;Model=$Candidate.Name;Digest=$digest;Probe=$Probe.Id;Utc=[datetime]::UtcNow.ToString('o')}
    if ($SessionNonce){$record.SessionNonce=$SessionNonce}
    Write-AdaptiveAtomicBytes $Store.Journal (Get-AdaptiveJsonBytes $record) -Replace
}
function Get-AdaptiveProbeCheckpointIdentity {
    param($Store,$Candidate,$Probe)
    $digest=ConvertTo-AdaptiveDigest $Candidate.Digest
    if (!$digest) {throw 'CHECKPOINT: invalid model digest.'}
    [ordered]@{Campaign=$Store.IdentityHash;Name=$Candidate.Name;Digest=$digest;Probe=$Probe}
}
function Invoke-AdaptiveCheckpointedProbe {
    param($Store,$Candidate,$Probe,[Parameter(Mandatory)][scriptblock]$Measure)
    $identity=Get-AdaptiveProbeCheckpointIdentity $Store $Candidate $Probe
    $key=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $identity)
    $path=Join-Path (Join-Path $Store.Directory 'probes') "$key.json"
    if ([IO.File]::Exists($path)) {
        $record=ConvertFrom-AdaptiveJson (Get-Content -LiteralPath $path -Raw)
        if ($record.Key -cne $key -or (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $record.Identity)) -cne $key -or
            $record.Measurement.Id -cne $Probe.Id -or $record.Measurement.Context -ne $Probe.Context -or
            (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $record.Measurement)) -cne $record.MeasurementSha256) {
            throw 'CHECKPOINT: integrity or identity mismatch; preserve evidence.'
        }
        Write-Host ("[{0:HH:mm:ss}] [PROBE] Reused checkpoint {1} | context {2} | {3}" -f (Get-Date),$Probe.Id,$Probe.Context,$record.Measurement.Status)
        Write-AdaptiveOperationalEvent 'PROBE_REUSED' @{Campaign=$Store.IdentityHash;Digest=$identity.Digest;Probe=$Probe.Id;Context=$Probe.Context;Status=$record.Measurement.Status;Key=$key}
        return $record.Measurement
    }
    Write-AdaptiveOperationalEvent 'PROBE_STARTED' @{Campaign=$Store.IdentityHash;Digest=$identity.Digest;Probe=$Probe.Id;Context=$Probe.Context;Key=$key}
    Write-Host ("[{0:HH:mm:ss}] [PROBE] {1} | context {2} | starting" -f (Get-Date),$Probe.Id,$Probe.Context)
    $timer=[Diagnostics.Stopwatch]::StartNew()
    $measurement=& $Measure $Candidate $Probe
    $timer.Stop()
    if ($null -eq $measurement -or $measurement.Id -cne $Probe.Id -or $measurement.Context -ne $Probe.Context) {throw 'CHECKPOINT: measurement identity mismatch.'}
    $timed=[ordered]@{}
    if ($measurement -is [System.Collections.IDictionary]) {foreach ($field in $measurement.Keys) {$timed[$field]=$measurement[$field]}}
    else {foreach ($property in $measurement.PSObject.Properties) {$timed[$property.Name]=$property.Value}}
    $timed.ElapsedSec=[math]::Round($timer.Elapsed.TotalSeconds,6)
    $measurement=$timed
    Write-Host ("[{0:HH:mm:ss}] [PROBE] {1} | context {2} | {3} | {4:N2}s" -f (Get-Date),$Probe.Id,$Probe.Context,$measurement.Status,$measurement.ElapsedSec)
    # Resource/admission failure is not a reusable terminal performance
    # result. Record only valid successful samples or completed invalid
    # workloads; transient deferrals are re-evaluated next session.
    if ($measurement.Status -cin @('OK','INVALID_SAMPLE')) {
        $record=[ordered]@{Key=$key;Identity=$identity;Measurement=$measurement;MeasurementSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $measurement))}
        Write-AdaptiveAtomicBytes $path (Get-AdaptiveJsonBytes $record)
    }
    Write-AdaptiveOperationalEvent 'PROBE_FINISHED' @{Campaign=$Store.IdentityHash;Digest=$identity.Digest;Probe=$Probe.Id;Context=$Probe.Context;Key=$key
        Status=$measurement.Status;ElapsedSec=$measurement.ElapsedSec;SampleCount=@($measurement.Samples|Where-Object {$null -ne $_}).Count
        ValidSamples=@($measurement.Samples|Where-Object Status -ceq 'OK').Count;MinFreeRamBytes=$measurement.MinFreeRamBytes
        RequiredRamBytes=$measurement.Admission.RequiredRamBytes;GenerationDiagnostic=$measurement.GenerationDiagnostic;GenerationRetry=$measurement.GenerationRetry;Reason=if($measurement.Reason -cmatch '^(GENERATION_EVENT_ERROR: (CANCELLED|RESOURCE|CONTEXT|CACHE|DECODE|RUNNER|UNCLASSIFIED) status=[0-9]{1,3} sha256=[a-f0-9]{64}|HTTP_ERROR: [0-9]{3} from /api/generate|HTTP_TIMEOUT: bounded request timed out\.|TIME_BUDGET: (no request time remaining|campaign deadline reached)\.)$'){$measurement.Reason}else{$null}}
    $measurement
}

function Assert-AdaptiveNoOutstandingOwnership {
    param([Parameter(Mandatory)][string]$Root)
    # Check ALL adaptive campaigns, not merely the newly computed identity.
    # An interrupted server must not be bypassed by changing the catalog.
    if (![IO.Directory]::Exists($Root)) {return}
    foreach ($dir in Get-ChildItem -LiteralPath $Root -Directory) {
        foreach($file in @('ownership.json','functional-ownership.json')){
            $path=Join-Path $dir.FullName $file
            if (![IO.File]::Exists($path)) {continue}
            $record=ConvertFrom-AdaptiveJson (Get-Content -LiteralPath $path -Raw)
            if ($record.Campaign -cne $dir.Name -or $record.State -cne 'CLEARED') {throw "OWNERSHIP: unresolved $file in $($dir.Name); explicit review required."}
        }
    }
}
