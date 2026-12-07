#requires -Version 7.2
# Private server lifecycle. Caller holds campaign locks throughout. No
# persistent environment changes, no attachment to an existing server.
function Initialize-AdaptiveOwnedJob {
    if (!$IsWindows) {throw 'SERVER: owned job requires Windows.'}
    if (!('AdaptiveBenchmark.OwnedJob' -as [type])) {Add-Type -Path (Join-Path $PSScriptRoot 'OwnedJob.cs')}
}
function Get-AdaptivePrivatePortListeners {
    param([int]$Port)
    # Query all listening sockets; an empty result is not a swallowed
    # Get-NetTCPConnection failure.
    @(Get-NetTCPConnection -State Listen -ErrorAction Stop|Where-Object LocalPort -eq $Port)
}
function Assert-AdaptiveOwnedChildIdentity {
    param($Job,[Diagnostics.Process]$Process,$Receipt,[string]$Executable,[string]$ExecutableSha256)
    if (!$Process -or $Process.HasExited -or !$Job.Contains($Process)) {throw 'SERVER: child job membership mismatch.'}
    if ($Receipt.Pid -ne $Process.Id -or $Receipt.StartedUtcTicks -isnot [string] -or
        $Receipt.StartedUtcTicks -cnotmatch '^[0-9]{1,19}$' -or
        $Process.StartTime.ToUniversalTime().Ticks.ToString([cultureinfo]::InvariantCulture) -cne $Receipt.StartedUtcTicks) {
        throw 'SERVER: child creation identity mismatch.'
    }
    if ($Process.Path -ine $Executable) {throw 'SERVER: child executable path mismatch.'}
    if ($ExecutableSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        (Get-FileHash -LiteralPath $Process.Path -Algorithm SHA256).Hash -ine $ExecutableSha256) {
        throw 'SERVER: child executable digest mismatch.'
    }
}
function Assert-AdaptiveOwnedServer {
    param([Parameter(Mandatory)]$Session)
    if (!$Session -or $Session.Stopped -or $Session.Wrapper.HasExited -or !$Session.Process -or $Session.Process.HasExited -or
        !$Session.Job.Contains($Session.Process) -or $Session.Process.StartTime.ToUniversalTime().ToString('o') -cne $Session.StartedUtc) {
        throw 'SERVER: owned process no longer verified.'
    }
    $listeners=@(Get-AdaptivePrivatePortListeners $Session.Port)
    if (!$listeners.Count -or @($listeners|Where-Object {$_.OwningProcess -ne $Session.Process.Id -or $_.LocalAddress -cne '127.0.0.1'}).Count) {
        throw 'SERVER: private listener ownership or address changed.'
    }
    foreach($file in @($Session.Stdout,$Session.Stderr)){
        $null=Assert-AdaptiveStagePath $file
        if ([IO.FileInfo]::new($file).Length -gt 64MB) {throw 'SERVER: log budget exceeded.'}
    }
}
function Invoke-AdaptiveOwnedServerRequest {
    param([Parameter(Mandatory)]$Session,[string]$Path,[hashtable]$Body,[int]$Timeout,[datetime]$Deadline,
        [scriptblock]$Guard,[double]$WallBudget=0)
    Assert-AdaptiveOwnedServer $Session
    # PowerShell resolves scriptblock variables dynamically. The HTTP
    # transport and task waiter both bind a parameter named Guard; reading
    # $Guard inside the wrapper would resolve to the wrapper itself.
    # Use invocation-specific names distinct from the downstream scopes.
    $ownedRequestCallerGuard=$Guard
    $ownedRequestSession=$Session
    $ownedRequestGuard={
        if ($ownedRequestSession.Wrapper.HasExited -or $ownedRequestSession.Process.HasExited -or
            !$ownedRequestSession.Job.Contains($ownedRequestSession.Process)) {throw 'SERVER: owned process exited.'}
        if ($ownedRequestCallerGuard) {& $ownedRequestCallerGuard}
        foreach($ownedRequestLog in @($ownedRequestSession.Stdout,$ownedRequestSession.Stderr)){
            if ([IO.FileInfo]::new($ownedRequestLog).Length -gt 64MB) {throw 'SERVER: log budget exceeded.'}
        }
    }
    $response=Invoke-AdaptiveLocalRequest $Path $Body $Timeout $Deadline $ownedRequestGuard -GenerationWallBudgetSec $WallBudget -Port $Session.Port
    Assert-AdaptiveOwnedServer $Session
    $response
}
function Wait-AdaptivePrivatePortRelease {
    param([int]$Port,[ValidateRange(1,30)][int]$Seconds=10)
    $until=[datetime]::UtcNow.AddSeconds($Seconds)
    do {
        if (!@(Get-AdaptivePrivatePortListeners $Port).Count){return $true}
        Start-Sleep -Milliseconds 200
    } while ([datetime]::UtcNow -lt $until)
    return (!@(Get-AdaptivePrivatePortListeners $Port).Count)
}
# Only reconcile a provably offline session; never terminate a process by
# name or PID during recovery. Caller holds both campaign locks.
function Repair-AdaptiveOfflineServerReceipts {
    param([Parameter(Mandatory)][string]$BenchmarkRoot)
    $logs=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'owned-server-logs') -MayNotExist
    if (![IO.Directory]::Exists($logs)){return}
    $leasePath=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'owned-server.lock') -MayNotExist
    $lease=[IO.FileStream]::new($leasePath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        foreach($dir in [IO.Directory]::EnumerateDirectories($logs)){
            $null=Assert-AdaptiveStagePath $dir
            $path=Assert-AdaptiveStagePath (Join-Path $dir 'session.json')
            $record=Read-AdaptiveStageJson $path
            if ($record.Schema -ne 1){throw 'RECOVERY: unknown receipt schema.'}
            if ($record.State -ceq 'STOPPED'){continue}
            $nonce=[IO.Path]::GetFileName($dir)
            if ($nonce -cnotmatch '^[a-f0-9]{32}
    param([Parameter(Mandatory)]$Session)
    if ($Session.Stopped) {return}
    # Terminate only the job we created, never by process name or port.
    # Confirm no descendants remain before exposing an offline receipt.
    try {
        if ($Session.Job) {
            $Session.Job.Terminate()
            $until=[datetime]::UtcNow.AddSeconds(15)
            while ($Session.Job.ActiveCount() -gt 0 -and [datetime]::UtcNow -lt $until) {Start-Sleep -Milliseconds 100}
            if ($Session.Job.ActiveCount() -ne 0) {throw 'SERVER: process tree did not stop.'}
        }
        if ($Session.Wrapper -and !$Session.Wrapper.WaitForExit(5000)) {throw 'SERVER: wrapper did not exit.'}
        if ($Session.Port -and !(Wait-AdaptivePrivatePortRelease $Session.Port)) {throw 'SERVER: private port still occupied; do not mutate store.'}
        $Session.Stopped=$true
        if ($Session.Receipt) {
            Write-AdaptiveAtomicBytes $Session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='STOPPED';ManifestDigest=$Session.ManifestDigest;Cache=$Session.Cache;Port=$Session.Port;Utc=[datetime]::UtcNow.ToString('o')}) -Replace
        }
    } finally {
        if ($Session.Job) {$Session.Job.Dispose()}
        if ($Session.Process) {$Session.Process.Dispose()}
        if ($Session.Wrapper) {$Session.Wrapper.Dispose()}
        if ($Session.Lease) {$Session.Lease.Dispose()}
    }
}
function Start-AdaptiveOwnedServer {
    param([Parameter(Mandatory)][string]$BenchmarkRoot,[Parameter(Mandatory)][string]$ManifestDigest,
        [Parameter(Mandatory)][string]$ProtectedModelsDirectory,[Parameter(Mandatory)][string]$OllamaExecutable,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,
        [ValidateSet('q8_0','q4_0')][string]$Cache='q8_0',[ValidateRange(11435,65535)][int]$Port=11435,
        [scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes},$ExternalDraftPair)
    Initialize-AdaptiveOwnedJob
    $digest=ConvertTo-AdaptiveDigest $ManifestDigest
    if (!$digest) {throw 'SERVER: invalid manifest digest.'}
    $root=Assert-AdaptiveSeparateStorePath $BenchmarkRoot $ProtectedModelsDirectory
    $layout=Get-AdaptivePrivateStoreLayout $root $digest
    $null=Assert-AdaptiveSeparateStorePath $layout.ModelsDirectory $ProtectedModelsDirectory
    $exe=Assert-AdaptiveStagePath $OllamaExecutable
    if ([IO.Path]::GetFileName($exe) -ine 'ollama.exe') {throw 'SERVER: exact Ollama executable required.'}
    $hash=(Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
    $leasePath=Assert-AdaptiveStagePath (Join-Path $root 'owned-server.lock') -MayNotExist
    $lease=[IO.FileStream]::new($leasePath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $session=[ordered]@{Lease=$lease;Job=$null;Wrapper=$null;Process=$null;Stopped=$false;Port=0;Receipt=$null;ManifestDigest=$digest;Cache=$Cache}
    $assigned=$false
    try {
        if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(60) -or [long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes) {throw 'SERVER: startup resource/deadline gate.'}
        if (@(Get-AdaptivePrivatePortListeners $Port).Count) {throw 'SERVER: requested port already occupied; no existing server will be stopped.'}
        $stage=Join-Path $root "download-staging/$digest"
        $manifest=Get-AdaptiveStageOwnership $stage $digest
        if (!$manifest) {throw 'SERVER: missing stage ownership.'}
        $aux=@($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.draft'})
        if ($aux.Count){
            $m=@($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'})
            if ($aux.Count -ne 1 -or $m.Count -ne 1 -or $ExternalDraftPair.Method -cne 'EXTERNAL_DRAFT_DUAL_BLOB_VERIFIED_V1' -or
                $ExternalDraftPair.ManifestDigest -cne $digest -or $ExternalDraftPair.Evidence.DraftDigest -cne $aux[0].Digest -or
                $ExternalDraftPair.Evidence.TargetDigest -cne $m[0].Digest -or
                (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $ExternalDraftPair.Evidence)) -cne $ExternalDraftPair.EvidenceSha256){
                throw 'SERVER: verified external draft pair required.'
            }
        }elseif ($ExternalDraftPair){throw 'SERVER: unexpected external draft evidence.'}
        $promotion=Read-AdaptiveStageJson (Join-Path $stage 'promotion.json')
        $owner=Read-AdaptiveStageJson $layout.Owner
        $receipt=Read-AdaptiveStageJson (Join-Path $stage 'staged.json')
        if ($promotion.State -cne 'DONE' -or $promotion.ManifestDigest -cne $digest -or
            $owner.Storage -cne 'PRIVATE_SINGLE_DIGEST' -or $owner.ManifestDigest -cne $digest -or
            $owner.TransactionId -cne $promotion.TransactionId -or $receipt.Status -cne 'PROMOTED' -or
            $receipt.ManifestDigest -cne $digest -or [IO.File]::Exists((Join-Path $stage 'private-eviction.json'))) {throw 'SERVER: private store not eligible for launch.'}
        Assert-AdaptivePrivateStoreTree $layout $manifest
        if ((Get-FileHash -LiteralPath $layout.Manifest -Algorithm SHA256).Hash -ine $digest) {throw 'SERVER: named manifest changed.'}
        $startupGuard={
            if ($DeadlineUtc -le [datetime]::UtcNow -or [long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes) {throw 'SERVER: startup guard.'}
        }
        foreach($desc in @($manifest.Descriptors|Group-Object {$_.Digest}|ForEach-Object {$_.Group[0]})) {
            $path=Assert-AdaptiveStagePath (Join-Path $layout.Blobs "sha256-$($desc.Digest)")
            if ((Get-AdaptiveStagedBlobHash $path $desc.Bytes $DeadlineUtc $startupGuard) -cne $desc.Digest) {throw 'SERVER: private blob changed.'}
        }
        $nonce=[guid]::NewGuid().ToString('N')
        $directory=Assert-AdaptiveStagePath (Join-Path $root "owned-server-logs/$nonce") -MayNotExist
        $null=[IO.Directory]::CreateDirectory($directory)
        $session.Receipt=Join-Path $directory 'session.json'
        $session.Stdout=Join-Path $directory 'stdout.log';$session.Stderr=Join-Path $directory 'stderr.log'
        Write-AdaptiveAtomicBytes $session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='START_INTENT';ManifestDigest=$digest;Cache=$Cache;Port=$Port;ExecutableSha256=$hash})
        $info=[Diagnostics.ProcessStartInfo]::new()
        $info.FileName=Join-Path $PSHOME 'pwsh.exe'
        $info.UseShellExecute=$false;$info.CreateNoWindow=$true
        foreach($key in @($info.Environment.Keys)){
            if ($key -match '(?i)^(OLLAMA_|LLAMA_ARG_)' -or $key -match '(?i)^(HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY)$') {$null=$info.Environment.Remove($key)}
        }
        $environment=Get-AdaptiveControlledServerEnvironment $Cache $layout.ModelsDirectory -Port $Port
        foreach($key in $environment.Keys){$info.Environment[$key]=$environment[$key]}
        foreach($arg in @('-NoLogo','-NoProfile','-NonInteractive','-File',(Join-Path $PSScriptRoot 'OwnedServerChild.ps1'),'-SessionDirectory',$directory,'-OllamaExecutable',$exe,'-Nonce',$nonce)){$info.ArgumentList.Add($arg)}
        $session.Job=[AdaptiveBenchmark.OwnedJob]::new()
        $session.Wrapper=[Diagnostics.Process]::Start($info)
        # Wrapper is gated; if job assignment fails it never starts Ollama.
        $session.Job.Assign($session.Wrapper);$assigned=$true
        $session.Port=$Port
        Write-AdaptiveAtomicBytes (Join-Path $directory 'launch.gate') ([Text.Encoding]::UTF8.GetBytes($nonce))
        $until=[datetime]::UtcNow.AddSeconds(45)
        $childPath=Join-Path $directory 'child.json'
        while (![IO.File]::Exists($childPath)) {
            & $startupGuard
            if ($session.Wrapper.HasExited -or [datetime]::UtcNow -ge $until) {throw 'SERVER: child startup failed.'}
            Start-Sleep -Milliseconds 100
        }
        $child=Read-AdaptiveStageJson $childPath
        if ($child.Nonce -cne $nonce -or $child.Pid -le 0) {throw 'SERVER: invalid child receipt.'}
        $session.Process=Get-Process -Id $child.Pid -ErrorAction Stop
        Assert-AdaptiveOwnedChildIdentity $session.Job $session.Process $child $exe $hash
        $session.StartedUtc=$session.Process.StartTime.ToUniversalTime().ToString('o')
        while (!@(Get-AdaptivePrivatePortListeners $Port).Count) {
            & $startupGuard
            if ($session.Process.HasExited -or [datetime]::UtcNow -ge $until) {throw 'SERVER: listener startup failed.'}
            Start-Sleep -Milliseconds 200
        }
        Assert-AdaptiveOwnedServer $session
        $version=(Invoke-AdaptiveOwnedServerRequest $session '/api/version' $null 15 $DeadlineUtc $startupGuard).Data.version
        if ($version -cne '0.40.21') {throw 'SERVER: private store protocol only validated for Ollama 0.40.21.'}
        $tags=(Invoke-AdaptiveOwnedServerRequest $session '/api/tags' $null 15 $DeadlineUtc $startupGuard).Data.models
        if (($tags -isnot [array] -and $tags -isnot [Collections.IList]) -or $tags.Count -ne 1 -or
            $tags[0].name -cne $layout.ModelName -or (ConvertTo-AdaptiveDigest $tags[0].digest) -cne $digest) {throw 'SERVER: private inventory identity mismatch.'}
        $show=(Invoke-AdaptiveOwnedServerRequest $session '/api/show' @{model=$layout.ModelName} 15 $DeadlineUtc $startupGuard).Data
        if ($show.remote_model -or $show.remote_host -or $show.details.remote_model -or $show.details.remote_host -or
            'completion' -cnotin @($show.capabilities) -or 'cloud' -cin @($show.capabilities) -or
            $show.details.quantization_level -notin (Get-AdaptivePolicy).AllowedWeightQuantizations) {throw 'SERVER: private model is not verified local text/allowed weight quantization.'}
        $running=(Invoke-AdaptiveOwnedServerRequest $session '/api/ps' $null 15 $DeadlineUtc $startupGuard).Data.models
        if (($running -isnot [array] -and $running -isnot [Collections.IList]) -or $running.Count) {throw 'SERVER: private server not idle.'}
        $session.Version=$version;$session.ExecutableSha256=$hash;$session.ModelsDirectory=$layout.ModelsDirectory
        $session.ModelName=$layout.ModelName;$session.Show=$show;$session.RequestedKvCache=$Cache
        Write-AdaptiveAtomicBytes $session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='RUNNING_VERIFIED_INVENTORY';ManifestDigest=$digest;Cache=$Cache;Port=$Port;Pid=$session.Process.Id;StartedUtc=$session.StartedUtc;ExecutableSha256=$hash;OllamaVersion=$version}) -Replace
        $session
    } catch {
        # If assignment failed, the gate has not been written. Only this
        # exact wrapper may be stopped; never touch a foreign listener.
        if (!$assigned -and $session.Wrapper -and !$session.Wrapper.HasExited) {$session.Wrapper.Kill()}
        $startupError=$_
        try {Stop-AdaptiveOwnedServer $session} catch {
            throw "SERVER: startup failed: $($startupError.Exception.Message); cleanup failed: $($_.Exception.Message)"
        }
        throw $startupError
    }
}


# A conservative offline assertion for the explicit single-model pilot.
# The caller holds both outer campaign locks. An unresolved server receipt
# requires review; do not infer that the store is safe from a free port alone.
function Test-AdaptivePrivatePilotOffline {
    param([string]$BenchmarkRoot,[int]$Port)
    if (@(Get-AdaptivePrivatePortListeners $Port).Count) {return $false}
    $leasePath=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'owned-server.lock') -MayNotExist
    $lease=$null
    try {
        $lease=[IO.FileStream]::new($leasePath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
        $logs=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'owned-server-logs') -MayNotExist
        if ([IO.Directory]::Exists($logs)) {
            foreach($dir in [IO.Directory]::EnumerateDirectories($logs)) {
                $null=Assert-AdaptiveStagePath $dir
                $path=Join-Path $dir 'session.json'
                if (![IO.File]::Exists($path)) {return $false}
                $record=Read-AdaptiveStageJson $path
                if ($record.Schema -ne 1 -or $record.State -cne 'STOPPED') {return $false}
            }
        }
        return $true
    } finally {if($lease){$lease.Dispose()}}
}
function Get-AdaptivePrivatePilotRejection {
    param([Parameter(Mandatory)]$Performance,[Parameter(Mandatory)][string]$ManifestDigest)
    $digest=ConvertTo-AdaptiveDigest $ManifestDigest
    if (!$digest -or $Performance.Protocol -cne '3.8' -or $Performance.Coverage -cne 'SINGLE_PRIVATE_STAGED_MODEL_PILOT' -or
        $Performance.Completed -ne $true -or $Performance.TraversalFinished -ne $true -or
        @($Performance.Candidates).Count -ne 1 -or @($Performance.Qualifications).Count -ne 1) {return}
    $c=$Performance.Candidates[0];$q=$Performance.Qualifications[0]
    if ((ConvertTo-AdaptiveDigest $c.Digest) -cne $digest -or (ConvertTo-AdaptiveDigest $q.Digest) -cne $digest -or
        $c.Name -cne 'benchmark-model:latest' -or $q.Name -cne $c.Name -or
        $q.Status -cne 'BELOW_PERFORMANCE_FLOOR' -or $q.StopReason -cne 'BELOW_PERFORMANCE_FLOOR' -or
        $q.Prune -ne $true -or $q.QualityEligible -ne $false -or $c.DeferredProbes -ne 0 -or
        $q.Screen.Context -ne 2048 -or $q.Screen.AllProbesConfirmed -ne $true -or
        $q.Screen.ProbeCount -le 0 -or @($q.Measurements).Count -ne $q.Screen.ProbeCount -or
        @($q.Measurements|Where-Object {$_.Status -cne 'OK' -or $_.EffectiveProfile.Status -cne 'VERIFIED'}).Count -or
        $null -eq $q.Screen.MaximumObservedRate -or $q.Screen.MaximumObservedRate -ge (Get-AdaptivePolicy).PruneBelowTokensPerSecond) {return}
    [ordered]@{State='REJECTED';Protected=$false;PendingWork=$false;Resumable=$false;Noncompetitive=$true}
}
function Write-AdaptivePrivatePilotRejection {
    param([string]$BenchmarkRoot,[string]$ManifestDigest,$Store)
    $digest=ConvertTo-AdaptiveDigest $ManifestDigest
    if (!$digest -or $Store.IdentityHash -cnotmatch '^[a-f0-9]{64}$') {throw 'RETENTION: invalid pilot decision identity.'}
    $root=Assert-AdaptiveStagePath $BenchmarkRoot
    $path=Assert-AdaptiveStagePath (Join-Path $root "$($Store.IdentityHash)/performance-summary.json")
    $performance=Read-AdaptiveStageJson $path
    if ($performance.Campaign -cne $Store.IdentityHash) {throw 'RETENTION: pilot report identity mismatch.'}
    $rejection=Get-AdaptivePrivatePilotRejection $performance $digest
    if (!$rejection) {return}
    $decision=[ordered]@{Schema=1;ManifestDigest=$digest;Storage='PRIVATE_STAGING_ONLY';State=$rejection.State
        Protected=$false;PendingWork=$false;Resumable=$false;Noncompetitive=$true;LastUsedUtc=[datetime]::UtcNow.ToString('o')
        CheckpointPath="$($Store.IdentityHash)/performance-summary.json";CheckpointSha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()}
    $directory=Assert-AdaptiveStagePath (Join-Path $root 'download-staging/retention-decisions') -MayNotExist
    $null=[IO.Directory]::CreateDirectory($directory)
    $dest=Assert-AdaptiveStagePath (Join-Path $directory "$digest.json") -MayNotExist
    if ([IO.File]::Exists($dest)) {throw 'RETENTION: preexisting decision requires review.'}
    Write-AdaptiveAtomicBytes $dest (Get-AdaptiveJsonBytes $decision)
    $decision
}
 -or $record.State -cnotin @('START_INTENT','RUNNING_VERIFIED_INVENTORY') -or
                $record.Port -lt 11435 -or $record.Port -gt 65535 -or !(ConvertTo-AdaptiveDigest $record.ManifestDigest)){
                throw 'RECOVERY: unknown receipt identity; explicit review required.'
            }
            if (@(Get-AdaptivePrivatePortListeners $record.Port).Count){throw 'RECOVERY: private listener still active; no process stopped.'}
            $processes=@(Get-CimInstance Win32_Process -ErrorAction Stop)
            if (@($processes|Where-Object {$_.Name -like 'ollama*' -or $_.CommandLine -like '*OwnedServerChild.ps1*'}).Count){
                throw 'RECOVERY: close Ollama and other benchmark sessions normally, then retry; no process stopped.'
            }
            $childPath=Assert-AdaptiveStagePath (Join-Path $dir 'child.json') -MayNotExist
            if ([IO.File]::Exists($childPath)){
                $child=Read-AdaptiveStageJson $childPath
                if ($child.Nonce -cne $nonce -or $child.Pid -le 0 -or $child.StartedUtcTicks -cnotmatch '^[0-9]{1,19}
    param([Parameter(Mandatory)]$Session)
    if ($Session.Stopped) {return}
    # Terminate only the job we created, never by process name or port.
    # Confirm no descendants remain before exposing an offline receipt.
    try {
        if ($Session.Job) {
            $Session.Job.Terminate()
            $until=[datetime]::UtcNow.AddSeconds(15)
            while ($Session.Job.ActiveCount() -gt 0 -and [datetime]::UtcNow -lt $until) {Start-Sleep -Milliseconds 100}
            if ($Session.Job.ActiveCount() -ne 0) {throw 'SERVER: process tree did not stop.'}
        }
        if ($Session.Wrapper -and !$Session.Wrapper.WaitForExit(5000)) {throw 'SERVER: wrapper did not exit.'}
        if ($Session.Port -and @(Get-AdaptivePrivatePortListeners $Session.Port).Count) {throw 'SERVER: private port still occupied; do not mutate store.'}
        $Session.Stopped=$true
        if ($Session.Receipt) {
            Write-AdaptiveAtomicBytes $Session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='STOPPED';ManifestDigest=$Session.ManifestDigest;Cache=$Session.Cache;Port=$Session.Port;Utc=[datetime]::UtcNow.ToString('o')}) -Replace
        }
    } finally {
        if ($Session.Job) {$Session.Job.Dispose()}
        if ($Session.Process) {$Session.Process.Dispose()}
        if ($Session.Wrapper) {$Session.Wrapper.Dispose()}
        if ($Session.Lease) {$Session.Lease.Dispose()}
    }
}
function Start-AdaptiveOwnedServer {
    param([Parameter(Mandatory)][string]$BenchmarkRoot,[Parameter(Mandatory)][string]$ManifestDigest,
        [Parameter(Mandatory)][string]$ProtectedModelsDirectory,[Parameter(Mandatory)][string]$OllamaExecutable,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,
        [ValidateSet('q8_0','q4_0')][string]$Cache='q8_0',[ValidateRange(11435,65535)][int]$Port=11435,
        [scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes},$ExternalDraftPair)
    Initialize-AdaptiveOwnedJob
    $digest=ConvertTo-AdaptiveDigest $ManifestDigest
    if (!$digest) {throw 'SERVER: invalid manifest digest.'}
    $root=Assert-AdaptiveSeparateStorePath $BenchmarkRoot $ProtectedModelsDirectory
    $layout=Get-AdaptivePrivateStoreLayout $root $digest
    $null=Assert-AdaptiveSeparateStorePath $layout.ModelsDirectory $ProtectedModelsDirectory
    $exe=Assert-AdaptiveStagePath $OllamaExecutable
    if ([IO.Path]::GetFileName($exe) -ine 'ollama.exe') {throw 'SERVER: exact Ollama executable required.'}
    $hash=(Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
    $leasePath=Assert-AdaptiveStagePath (Join-Path $root 'owned-server.lock') -MayNotExist
    $lease=[IO.FileStream]::new($leasePath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $session=[ordered]@{Lease=$lease;Job=$null;Wrapper=$null;Process=$null;Stopped=$false;Port=0;Receipt=$null;ManifestDigest=$digest;Cache=$Cache}
    $assigned=$false
    try {
        if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(60) -or [long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes) {throw 'SERVER: startup resource/deadline gate.'}
        if (@(Get-AdaptivePrivatePortListeners $Port).Count) {throw 'SERVER: requested port already occupied; no existing server will be stopped.'}
        $stage=Join-Path $root "download-staging/$digest"
        $manifest=Get-AdaptiveStageOwnership $stage $digest
        if (!$manifest) {throw 'SERVER: missing stage ownership.'}
        $aux=@($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.draft'})
        if ($aux.Count){
            $m=@($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'})
            if ($aux.Count -ne 1 -or $m.Count -ne 1 -or $ExternalDraftPair.Method -cne 'EXTERNAL_DRAFT_DUAL_BLOB_VERIFIED_V1' -or
                $ExternalDraftPair.ManifestDigest -cne $digest -or $ExternalDraftPair.Evidence.DraftDigest -cne $aux[0].Digest -or
                $ExternalDraftPair.Evidence.TargetDigest -cne $m[0].Digest -or
                (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $ExternalDraftPair.Evidence)) -cne $ExternalDraftPair.EvidenceSha256){
                throw 'SERVER: verified external draft pair required.'
            }
        }elseif ($ExternalDraftPair){throw 'SERVER: unexpected external draft evidence.'}
        $promotion=Read-AdaptiveStageJson (Join-Path $stage 'promotion.json')
        $owner=Read-AdaptiveStageJson $layout.Owner
        $receipt=Read-AdaptiveStageJson (Join-Path $stage 'staged.json')
        if ($promotion.State -cne 'DONE' -or $promotion.ManifestDigest -cne $digest -or
            $owner.Storage -cne 'PRIVATE_SINGLE_DIGEST' -or $owner.ManifestDigest -cne $digest -or
            $owner.TransactionId -cne $promotion.TransactionId -or $receipt.Status -cne 'PROMOTED' -or
            $receipt.ManifestDigest -cne $digest -or [IO.File]::Exists((Join-Path $stage 'private-eviction.json'))) {throw 'SERVER: private store not eligible for launch.'}
        Assert-AdaptivePrivateStoreTree $layout $manifest
        if ((Get-FileHash -LiteralPath $layout.Manifest -Algorithm SHA256).Hash -ine $digest) {throw 'SERVER: named manifest changed.'}
        $startupGuard={
            if ($DeadlineUtc -le [datetime]::UtcNow -or [long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes) {throw 'SERVER: startup guard.'}
        }
        foreach($desc in @($manifest.Descriptors|Group-Object {$_.Digest}|ForEach-Object {$_.Group[0]})) {
            $path=Assert-AdaptiveStagePath (Join-Path $layout.Blobs "sha256-$($desc.Digest)")
            if ((Get-AdaptiveStagedBlobHash $path $desc.Bytes $DeadlineUtc $startupGuard) -cne $desc.Digest) {throw 'SERVER: private blob changed.'}
        }
        $nonce=[guid]::NewGuid().ToString('N')
        $directory=Assert-AdaptiveStagePath (Join-Path $root "owned-server-logs/$nonce") -MayNotExist
        $null=[IO.Directory]::CreateDirectory($directory)
        $session.Receipt=Join-Path $directory 'session.json'
        $session.Stdout=Join-Path $directory 'stdout.log';$session.Stderr=Join-Path $directory 'stderr.log'
        Write-AdaptiveAtomicBytes $session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='START_INTENT';ManifestDigest=$digest;Cache=$Cache;Port=$Port;ExecutableSha256=$hash})
        $info=[Diagnostics.ProcessStartInfo]::new()
        $info.FileName=Join-Path $PSHOME 'pwsh.exe'
        $info.UseShellExecute=$false;$info.CreateNoWindow=$true
        foreach($key in @($info.Environment.Keys)){
            if ($key -match '(?i)^(OLLAMA_|LLAMA_ARG_)' -or $key -match '(?i)^(HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY)$') {$null=$info.Environment.Remove($key)}
        }
        $environment=Get-AdaptiveControlledServerEnvironment $Cache $layout.ModelsDirectory -Port $Port
        foreach($key in $environment.Keys){$info.Environment[$key]=$environment[$key]}
        foreach($arg in @('-NoLogo','-NoProfile','-NonInteractive','-File',(Join-Path $PSScriptRoot 'OwnedServerChild.ps1'),'-SessionDirectory',$directory,'-OllamaExecutable',$exe,'-Nonce',$nonce)){$info.ArgumentList.Add($arg)}
        $session.Job=[AdaptiveBenchmark.OwnedJob]::new()
        $session.Wrapper=[Diagnostics.Process]::Start($info)
        # Wrapper is gated; if job assignment fails it never starts Ollama.
        $session.Job.Assign($session.Wrapper);$assigned=$true
        $session.Port=$Port
        Write-AdaptiveAtomicBytes (Join-Path $directory 'launch.gate') ([Text.Encoding]::UTF8.GetBytes($nonce))
        $until=[datetime]::UtcNow.AddSeconds(45)
        $childPath=Join-Path $directory 'child.json'
        while (![IO.File]::Exists($childPath)) {
            & $startupGuard
            if ($session.Wrapper.HasExited -or [datetime]::UtcNow -ge $until) {throw 'SERVER: child startup failed.'}
            Start-Sleep -Milliseconds 100
        }
        $child=Read-AdaptiveStageJson $childPath
        if ($child.Nonce -cne $nonce -or $child.Pid -le 0) {throw 'SERVER: invalid child receipt.'}
        $session.Process=Get-Process -Id $child.Pid -ErrorAction Stop
        Assert-AdaptiveOwnedChildIdentity $session.Job $session.Process $child $exe $hash
        $session.StartedUtc=$session.Process.StartTime.ToUniversalTime().ToString('o')
        while (!@(Get-AdaptivePrivatePortListeners $Port).Count) {
            & $startupGuard
            if ($session.Process.HasExited -or [datetime]::UtcNow -ge $until) {throw 'SERVER: listener startup failed.'}
            Start-Sleep -Milliseconds 200
        }
        Assert-AdaptiveOwnedServer $session
        $version=(Invoke-AdaptiveOwnedServerRequest $session '/api/version' $null 15 $DeadlineUtc $startupGuard).Data.version
        if ($version -cne '0.40.21') {throw 'SERVER: private store protocol only validated for Ollama 0.40.21.'}
        $tags=(Invoke-AdaptiveOwnedServerRequest $session '/api/tags' $null 15 $DeadlineUtc $startupGuard).Data.models
        if (($tags -isnot [array] -and $tags -isnot [Collections.IList]) -or $tags.Count -ne 1 -or
            $tags[0].name -cne $layout.ModelName -or (ConvertTo-AdaptiveDigest $tags[0].digest) -cne $digest) {throw 'SERVER: private inventory identity mismatch.'}
        $show=(Invoke-AdaptiveOwnedServerRequest $session '/api/show' @{model=$layout.ModelName} 15 $DeadlineUtc $startupGuard).Data
        if ($show.remote_model -or $show.remote_host -or $show.details.remote_model -or $show.details.remote_host -or
            'completion' -cnotin @($show.capabilities) -or 'cloud' -cin @($show.capabilities) -or
            $show.details.quantization_level -notin (Get-AdaptivePolicy).AllowedWeightQuantizations) {throw 'SERVER: private model is not verified local text/allowed weight quantization.'}
        $running=(Invoke-AdaptiveOwnedServerRequest $session '/api/ps' $null 15 $DeadlineUtc $startupGuard).Data.models
        if (($running -isnot [array] -and $running -isnot [Collections.IList]) -or $running.Count) {throw 'SERVER: private server not idle.'}
        $session.Version=$version;$session.ExecutableSha256=$hash;$session.ModelsDirectory=$layout.ModelsDirectory
        $session.ModelName=$layout.ModelName;$session.Show=$show;$session.RequestedKvCache=$Cache
        Write-AdaptiveAtomicBytes $session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='RUNNING_VERIFIED_INVENTORY';ManifestDigest=$digest;Cache=$Cache;Port=$Port;Pid=$session.Process.Id;StartedUtc=$session.StartedUtc;ExecutableSha256=$hash;OllamaVersion=$version}) -Replace
        $session
    } catch {
        # If assignment failed, the gate has not been written. Only this
        # exact wrapper may be stopped; never touch a foreign listener.
        if (!$assigned -and $session.Wrapper -and !$session.Wrapper.HasExited) {$session.Wrapper.Kill()}
        Stop-AdaptiveOwnedServer $session
        throw
    }
}


# A conservative offline assertion for the explicit single-model pilot.
# The caller holds both outer campaign locks. An unresolved server receipt
# requires review; do not infer that the store is safe from a free port alone.
function Test-AdaptivePrivatePilotOffline {
    param([string]$BenchmarkRoot,[int]$Port)
    if (@(Get-AdaptivePrivatePortListeners $Port).Count) {return $false}
    $leasePath=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'owned-server.lock') -MayNotExist
    $lease=$null
    try {
        $lease=[IO.FileStream]::new($leasePath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
        $logs=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'owned-server-logs') -MayNotExist
        if ([IO.Directory]::Exists($logs)) {
            foreach($dir in [IO.Directory]::EnumerateDirectories($logs)) {
                $null=Assert-AdaptiveStagePath $dir
                $path=Join-Path $dir 'session.json'
                if (![IO.File]::Exists($path)) {return $false}
                $record=Read-AdaptiveStageJson $path
                if ($record.Schema -ne 1 -or $record.State -cne 'STOPPED') {return $false}
            }
        }
        return $true
    } finally {if($lease){$lease.Dispose()}}
}
function Get-AdaptivePrivatePilotRejection {
    param([Parameter(Mandatory)]$Performance,[Parameter(Mandatory)][string]$ManifestDigest)
    $digest=ConvertTo-AdaptiveDigest $ManifestDigest
    if (!$digest -or $Performance.Protocol -cne '3.8' -or $Performance.Coverage -cne 'SINGLE_PRIVATE_STAGED_MODEL_PILOT' -or
        $Performance.Completed -ne $true -or $Performance.TraversalFinished -ne $true -or
        @($Performance.Candidates).Count -ne 1 -or @($Performance.Qualifications).Count -ne 1) {return}
    $c=$Performance.Candidates[0];$q=$Performance.Qualifications[0]
    if ((ConvertTo-AdaptiveDigest $c.Digest) -cne $digest -or (ConvertTo-AdaptiveDigest $q.Digest) -cne $digest -or
        $c.Name -cne 'benchmark-model:latest' -or $q.Name -cne $c.Name -or
        $q.Status -cne 'BELOW_PERFORMANCE_FLOOR' -or $q.StopReason -cne 'BELOW_PERFORMANCE_FLOOR' -or
        $q.Prune -ne $true -or $q.QualityEligible -ne $false -or $c.DeferredProbes -ne 0 -or
        $q.Screen.Context -ne 2048 -or $q.Screen.AllProbesConfirmed -ne $true -or
        $q.Screen.ProbeCount -le 0 -or @($q.Measurements).Count -ne $q.Screen.ProbeCount -or
        @($q.Measurements|Where-Object {$_.Status -cne 'OK' -or $_.EffectiveProfile.Status -cne 'VERIFIED'}).Count -or
        $null -eq $q.Screen.MaximumObservedRate -or $q.Screen.MaximumObservedRate -ge (Get-AdaptivePolicy).PruneBelowTokensPerSecond) {return}
    [ordered]@{State='REJECTED';Protected=$false;PendingWork=$false;Resumable=$false;Noncompetitive=$true}
}
function Write-AdaptivePrivatePilotRejection {
    param([string]$BenchmarkRoot,[string]$ManifestDigest,$Store)
    $digest=ConvertTo-AdaptiveDigest $ManifestDigest
    if (!$digest -or $Store.IdentityHash -cnotmatch '^[a-f0-9]{64}$') {throw 'RETENTION: invalid pilot decision identity.'}
    $root=Assert-AdaptiveStagePath $BenchmarkRoot
    $path=Assert-AdaptiveStagePath (Join-Path $root "$($Store.IdentityHash)/performance-summary.json")
    $performance=Read-AdaptiveStageJson $path
    if ($performance.Campaign -cne $Store.IdentityHash) {throw 'RETENTION: pilot report identity mismatch.'}
    $rejection=Get-AdaptivePrivatePilotRejection $performance $digest
    if (!$rejection) {return}
    $decision=[ordered]@{Schema=1;ManifestDigest=$digest;Storage='PRIVATE_STAGING_ONLY';State=$rejection.State
        Protected=$false;PendingWork=$false;Resumable=$false;Noncompetitive=$true;LastUsedUtc=[datetime]::UtcNow.ToString('o')
        CheckpointPath="$($Store.IdentityHash)/performance-summary.json";CheckpointSha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()}
    $directory=Assert-AdaptiveStagePath (Join-Path $root 'download-staging/retention-decisions') -MayNotExist
    $null=[IO.Directory]::CreateDirectory($directory)
    $dest=Assert-AdaptiveStagePath (Join-Path $directory "$digest.json") -MayNotExist
    if ([IO.File]::Exists($dest)) {throw 'RETENTION: preexisting decision requires review.'}
    Write-AdaptiveAtomicBytes $dest (Get-AdaptiveJsonBytes $decision)
    $decision
}
 -or
                    @($processes|Where-Object ProcessId -eq $child.Pid).Count){
                    throw 'RECOVERY: child identity unresolved; explicit review required.'
                }
            }
            if ($record.Pid -and @($processes|Where-Object ProcessId -eq $record.Pid).Count){throw 'RECOVERY: recorded PID still exists.'}
            if (@(Get-AdaptivePrivatePortListeners $record.Port).Count){throw 'RECOVERY: listener appeared; retry safely.'}
            $archive=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'recovered-server-logs') -MayNotExist
            $null=[IO.Directory]::CreateDirectory($archive)
            $destination=Assert-AdaptiveStagePath (Join-Path $archive $nonce) -MayNotExist
            [IO.Directory]::Move($dir,$destination)
            Write-Host "[RECOVERY] Archived offline private session $nonce; original evidence preserved."
        }
    } finally {$lease.Dispose()}
}
function Stop-AdaptiveOwnedServer {
    param([Parameter(Mandatory)]$Session)
    if ($Session.Stopped) {return}
    # Terminate only the job we created, never by process name or port.
    # Confirm no descendants remain before exposing an offline receipt.
    try {
        if ($Session.Job) {
            $Session.Job.Terminate()
            $until=[datetime]::UtcNow.AddSeconds(15)
            while ($Session.Job.ActiveCount() -gt 0 -and [datetime]::UtcNow -lt $until) {Start-Sleep -Milliseconds 100}
            if ($Session.Job.ActiveCount() -ne 0) {throw 'SERVER: process tree did not stop.'}
        }
        if ($Session.Wrapper -and !$Session.Wrapper.WaitForExit(5000)) {throw 'SERVER: wrapper did not exit.'}
        if ($Session.Port -and @(Get-AdaptivePrivatePortListeners $Session.Port).Count) {throw 'SERVER: private port still occupied; do not mutate store.'}
        $Session.Stopped=$true
        if ($Session.Receipt) {
            Write-AdaptiveAtomicBytes $Session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='STOPPED';ManifestDigest=$Session.ManifestDigest;Cache=$Session.Cache;Port=$Session.Port;Utc=[datetime]::UtcNow.ToString('o')}) -Replace
        }
    } finally {
        if ($Session.Job) {$Session.Job.Dispose()}
        if ($Session.Process) {$Session.Process.Dispose()}
        if ($Session.Wrapper) {$Session.Wrapper.Dispose()}
        if ($Session.Lease) {$Session.Lease.Dispose()}
    }
}
function Start-AdaptiveOwnedServer {
    param([Parameter(Mandatory)][string]$BenchmarkRoot,[Parameter(Mandatory)][string]$ManifestDigest,
        [Parameter(Mandatory)][string]$ProtectedModelsDirectory,[Parameter(Mandatory)][string]$OllamaExecutable,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,
        [ValidateSet('q8_0','q4_0')][string]$Cache='q8_0',[ValidateRange(11435,65535)][int]$Port=11435,
        [scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes},$ExternalDraftPair)
    Initialize-AdaptiveOwnedJob
    $digest=ConvertTo-AdaptiveDigest $ManifestDigest
    if (!$digest) {throw 'SERVER: invalid manifest digest.'}
    $root=Assert-AdaptiveSeparateStorePath $BenchmarkRoot $ProtectedModelsDirectory
    $layout=Get-AdaptivePrivateStoreLayout $root $digest
    $null=Assert-AdaptiveSeparateStorePath $layout.ModelsDirectory $ProtectedModelsDirectory
    $exe=Assert-AdaptiveStagePath $OllamaExecutable
    if ([IO.Path]::GetFileName($exe) -ine 'ollama.exe') {throw 'SERVER: exact Ollama executable required.'}
    $hash=(Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
    $leasePath=Assert-AdaptiveStagePath (Join-Path $root 'owned-server.lock') -MayNotExist
    $lease=[IO.FileStream]::new($leasePath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $session=[ordered]@{Lease=$lease;Job=$null;Wrapper=$null;Process=$null;Stopped=$false;Port=0;Receipt=$null;ManifestDigest=$digest;Cache=$Cache}
    $assigned=$false
    try {
        if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(60) -or [long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes) {throw 'SERVER: startup resource/deadline gate.'}
        if (@(Get-AdaptivePrivatePortListeners $Port).Count) {throw 'SERVER: requested port already occupied; no existing server will be stopped.'}
        $stage=Join-Path $root "download-staging/$digest"
        $manifest=Get-AdaptiveStageOwnership $stage $digest
        if (!$manifest) {throw 'SERVER: missing stage ownership.'}
        $aux=@($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.draft'})
        if ($aux.Count){
            $m=@($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'})
            if ($aux.Count -ne 1 -or $m.Count -ne 1 -or $ExternalDraftPair.Method -cne 'EXTERNAL_DRAFT_DUAL_BLOB_VERIFIED_V1' -or
                $ExternalDraftPair.ManifestDigest -cne $digest -or $ExternalDraftPair.Evidence.DraftDigest -cne $aux[0].Digest -or
                $ExternalDraftPair.Evidence.TargetDigest -cne $m[0].Digest -or
                (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $ExternalDraftPair.Evidence)) -cne $ExternalDraftPair.EvidenceSha256){
                throw 'SERVER: verified external draft pair required.'
            }
        }elseif ($ExternalDraftPair){throw 'SERVER: unexpected external draft evidence.'}
        $promotion=Read-AdaptiveStageJson (Join-Path $stage 'promotion.json')
        $owner=Read-AdaptiveStageJson $layout.Owner
        $receipt=Read-AdaptiveStageJson (Join-Path $stage 'staged.json')
        if ($promotion.State -cne 'DONE' -or $promotion.ManifestDigest -cne $digest -or
            $owner.Storage -cne 'PRIVATE_SINGLE_DIGEST' -or $owner.ManifestDigest -cne $digest -or
            $owner.TransactionId -cne $promotion.TransactionId -or $receipt.Status -cne 'PROMOTED' -or
            $receipt.ManifestDigest -cne $digest -or [IO.File]::Exists((Join-Path $stage 'private-eviction.json'))) {throw 'SERVER: private store not eligible for launch.'}
        Assert-AdaptivePrivateStoreTree $layout $manifest
        if ((Get-FileHash -LiteralPath $layout.Manifest -Algorithm SHA256).Hash -ine $digest) {throw 'SERVER: named manifest changed.'}
        $startupGuard={
            if ($DeadlineUtc -le [datetime]::UtcNow -or [long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes) {throw 'SERVER: startup guard.'}
        }
        foreach($desc in @($manifest.Descriptors|Group-Object {$_.Digest}|ForEach-Object {$_.Group[0]})) {
            $path=Assert-AdaptiveStagePath (Join-Path $layout.Blobs "sha256-$($desc.Digest)")
            if ((Get-AdaptiveStagedBlobHash $path $desc.Bytes $DeadlineUtc $startupGuard) -cne $desc.Digest) {throw 'SERVER: private blob changed.'}
        }
        $nonce=[guid]::NewGuid().ToString('N')
        $directory=Assert-AdaptiveStagePath (Join-Path $root "owned-server-logs/$nonce") -MayNotExist
        $null=[IO.Directory]::CreateDirectory($directory)
        $session.Receipt=Join-Path $directory 'session.json'
        $session.Stdout=Join-Path $directory 'stdout.log';$session.Stderr=Join-Path $directory 'stderr.log'
        Write-AdaptiveAtomicBytes $session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='START_INTENT';ManifestDigest=$digest;Cache=$Cache;Port=$Port;ExecutableSha256=$hash})
        $info=[Diagnostics.ProcessStartInfo]::new()
        $info.FileName=Join-Path $PSHOME 'pwsh.exe'
        $info.UseShellExecute=$false;$info.CreateNoWindow=$true
        foreach($key in @($info.Environment.Keys)){
            if ($key -match '(?i)^(OLLAMA_|LLAMA_ARG_)' -or $key -match '(?i)^(HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY)$') {$null=$info.Environment.Remove($key)}
        }
        $environment=Get-AdaptiveControlledServerEnvironment $Cache $layout.ModelsDirectory -Port $Port
        foreach($key in $environment.Keys){$info.Environment[$key]=$environment[$key]}
        foreach($arg in @('-NoLogo','-NoProfile','-NonInteractive','-File',(Join-Path $PSScriptRoot 'OwnedServerChild.ps1'),'-SessionDirectory',$directory,'-OllamaExecutable',$exe,'-Nonce',$nonce)){$info.ArgumentList.Add($arg)}
        $session.Job=[AdaptiveBenchmark.OwnedJob]::new()
        $session.Wrapper=[Diagnostics.Process]::Start($info)
        # Wrapper is gated; if job assignment fails it never starts Ollama.
        $session.Job.Assign($session.Wrapper);$assigned=$true
        $session.Port=$Port
        Write-AdaptiveAtomicBytes (Join-Path $directory 'launch.gate') ([Text.Encoding]::UTF8.GetBytes($nonce))
        $until=[datetime]::UtcNow.AddSeconds(45)
        $childPath=Join-Path $directory 'child.json'
        while (![IO.File]::Exists($childPath)) {
            & $startupGuard
            if ($session.Wrapper.HasExited -or [datetime]::UtcNow -ge $until) {throw 'SERVER: child startup failed.'}
            Start-Sleep -Milliseconds 100
        }
        $child=Read-AdaptiveStageJson $childPath
        if ($child.Nonce -cne $nonce -or $child.Pid -le 0) {throw 'SERVER: invalid child receipt.'}
        $session.Process=Get-Process -Id $child.Pid -ErrorAction Stop
        Assert-AdaptiveOwnedChildIdentity $session.Job $session.Process $child $exe $hash
        $session.StartedUtc=$session.Process.StartTime.ToUniversalTime().ToString('o')
        while (!@(Get-AdaptivePrivatePortListeners $Port).Count) {
            & $startupGuard
            if ($session.Process.HasExited -or [datetime]::UtcNow -ge $until) {throw 'SERVER: listener startup failed.'}
            Start-Sleep -Milliseconds 200
        }
        Assert-AdaptiveOwnedServer $session
        $version=(Invoke-AdaptiveOwnedServerRequest $session '/api/version' $null 15 $DeadlineUtc $startupGuard).Data.version
        if ($version -cne '0.40.21') {throw 'SERVER: private store protocol only validated for Ollama 0.40.21.'}
        $tags=(Invoke-AdaptiveOwnedServerRequest $session '/api/tags' $null 15 $DeadlineUtc $startupGuard).Data.models
        if (($tags -isnot [array] -and $tags -isnot [Collections.IList]) -or $tags.Count -ne 1 -or
            $tags[0].name -cne $layout.ModelName -or (ConvertTo-AdaptiveDigest $tags[0].digest) -cne $digest) {throw 'SERVER: private inventory identity mismatch.'}
        $show=(Invoke-AdaptiveOwnedServerRequest $session '/api/show' @{model=$layout.ModelName} 15 $DeadlineUtc $startupGuard).Data
        if ($show.remote_model -or $show.remote_host -or $show.details.remote_model -or $show.details.remote_host -or
            'completion' -cnotin @($show.capabilities) -or 'cloud' -cin @($show.capabilities) -or
            $show.details.quantization_level -notin (Get-AdaptivePolicy).AllowedWeightQuantizations) {throw 'SERVER: private model is not verified local text/allowed weight quantization.'}
        $running=(Invoke-AdaptiveOwnedServerRequest $session '/api/ps' $null 15 $DeadlineUtc $startupGuard).Data.models
        if (($running -isnot [array] -and $running -isnot [Collections.IList]) -or $running.Count) {throw 'SERVER: private server not idle.'}
        $session.Version=$version;$session.ExecutableSha256=$hash;$session.ModelsDirectory=$layout.ModelsDirectory
        $session.ModelName=$layout.ModelName;$session.Show=$show;$session.RequestedKvCache=$Cache
        Write-AdaptiveAtomicBytes $session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='RUNNING_VERIFIED_INVENTORY';ManifestDigest=$digest;Cache=$Cache;Port=$Port;Pid=$session.Process.Id;StartedUtc=$session.StartedUtc;ExecutableSha256=$hash;OllamaVersion=$version}) -Replace
        $session
    } catch {
        # If assignment failed, the gate has not been written. Only this
        # exact wrapper may be stopped; never touch a foreign listener.
        if (!$assigned -and $session.Wrapper -and !$session.Wrapper.HasExited) {$session.Wrapper.Kill()}
        Stop-AdaptiveOwnedServer $session
        throw
    }
}


# A conservative offline assertion for the explicit single-model pilot.
# The caller holds both outer campaign locks. An unresolved server receipt
# requires review; do not infer that the store is safe from a free port alone.
function Test-AdaptivePrivatePilotOffline {
    param([string]$BenchmarkRoot,[int]$Port)
    if (@(Get-AdaptivePrivatePortListeners $Port).Count) {return $false}
    $leasePath=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'owned-server.lock') -MayNotExist
    $lease=$null
    try {
        $lease=[IO.FileStream]::new($leasePath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
        $logs=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'owned-server-logs') -MayNotExist
        if ([IO.Directory]::Exists($logs)) {
            foreach($dir in [IO.Directory]::EnumerateDirectories($logs)) {
                $null=Assert-AdaptiveStagePath $dir
                $path=Join-Path $dir 'session.json'
                if (![IO.File]::Exists($path)) {return $false}
                $record=Read-AdaptiveStageJson $path
                if ($record.Schema -ne 1 -or $record.State -cne 'STOPPED') {return $false}
            }
        }
        return $true
    } finally {if($lease){$lease.Dispose()}}
}
function Get-AdaptivePrivatePilotRejection {
    param([Parameter(Mandatory)]$Performance,[Parameter(Mandatory)][string]$ManifestDigest)
    $digest=ConvertTo-AdaptiveDigest $ManifestDigest
    if (!$digest -or $Performance.Protocol -cne '3.8' -or $Performance.Coverage -cne 'SINGLE_PRIVATE_STAGED_MODEL_PILOT' -or
        $Performance.Completed -ne $true -or $Performance.TraversalFinished -ne $true -or
        @($Performance.Candidates).Count -ne 1 -or @($Performance.Qualifications).Count -ne 1) {return}
    $c=$Performance.Candidates[0];$q=$Performance.Qualifications[0]
    if ((ConvertTo-AdaptiveDigest $c.Digest) -cne $digest -or (ConvertTo-AdaptiveDigest $q.Digest) -cne $digest -or
        $c.Name -cne 'benchmark-model:latest' -or $q.Name -cne $c.Name -or
        $q.Status -cne 'BELOW_PERFORMANCE_FLOOR' -or $q.StopReason -cne 'BELOW_PERFORMANCE_FLOOR' -or
        $q.Prune -ne $true -or $q.QualityEligible -ne $false -or $c.DeferredProbes -ne 0 -or
        $q.Screen.Context -ne 2048 -or $q.Screen.AllProbesConfirmed -ne $true -or
        $q.Screen.ProbeCount -le 0 -or @($q.Measurements).Count -ne $q.Screen.ProbeCount -or
        @($q.Measurements|Where-Object {$_.Status -cne 'OK' -or $_.EffectiveProfile.Status -cne 'VERIFIED'}).Count -or
        $null -eq $q.Screen.MaximumObservedRate -or $q.Screen.MaximumObservedRate -ge (Get-AdaptivePolicy).PruneBelowTokensPerSecond) {return}
    [ordered]@{State='REJECTED';Protected=$false;PendingWork=$false;Resumable=$false;Noncompetitive=$true}
}
function Write-AdaptivePrivatePilotRejection {
    param([string]$BenchmarkRoot,[string]$ManifestDigest,$Store)
    $digest=ConvertTo-AdaptiveDigest $ManifestDigest
    if (!$digest -or $Store.IdentityHash -cnotmatch '^[a-f0-9]{64}$') {throw 'RETENTION: invalid pilot decision identity.'}
    $root=Assert-AdaptiveStagePath $BenchmarkRoot
    $path=Assert-AdaptiveStagePath (Join-Path $root "$($Store.IdentityHash)/performance-summary.json")
    $performance=Read-AdaptiveStageJson $path
    if ($performance.Campaign -cne $Store.IdentityHash) {throw 'RETENTION: pilot report identity mismatch.'}
    $rejection=Get-AdaptivePrivatePilotRejection $performance $digest
    if (!$rejection) {return}
    $decision=[ordered]@{Schema=1;ManifestDigest=$digest;Storage='PRIVATE_STAGING_ONLY';State=$rejection.State
        Protected=$false;PendingWork=$false;Resumable=$false;Noncompetitive=$true;LastUsedUtc=[datetime]::UtcNow.ToString('o')
        CheckpointPath="$($Store.IdentityHash)/performance-summary.json";CheckpointSha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()}
    $directory=Assert-AdaptiveStagePath (Join-Path $root 'download-staging/retention-decisions') -MayNotExist
    $null=[IO.Directory]::CreateDirectory($directory)
    $dest=Assert-AdaptiveStagePath (Join-Path $directory "$digest.json") -MayNotExist
    if ([IO.File]::Exists($dest)) {throw 'RETENTION: preexisting decision requires review.'}
    Write-AdaptiveAtomicBytes $dest (Get-AdaptiveJsonBytes $decision)
    $decision
}
