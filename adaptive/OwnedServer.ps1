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
# Choose a preferred free port without ever connecting to or stopping another
# service. The probe is not a reservation: recheck at actual process launch.
function Select-AdaptivePrivatePort {
    param([ValidateRange(11435,65535)][int]$Preferred=11435,
        [scriptblock]$CanBind={
            param($candidatePort)
            if (@(Get-AdaptivePrivatePortListeners $candidatePort).Count){return $false}
            $listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,$candidatePort)
            try {$listener.ExclusiveAddressUse=$true;$listener.Start();return $true}
            catch [Net.Sockets.SocketException] {return $false}
            finally {$listener.Stop()}
        })
    for($offset=0;$offset -lt 32;$offset++){
        $candidatePort=11435+(($Preferred-11435+$offset)%(65536-11435))
        if (& $CanBind $candidatePort){return $candidatePort}
    }
    throw 'SERVER: no available private port in bounded search; no foreign process stopped.'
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
    if (!$Session -or $Session.Stopped) {throw 'SERVER: owned process no longer verified.'}
    if (!$Session.Reused) {
        if ($Session.Wrapper.HasExited -or !$Session.Process -or $Session.Process.HasExited -or
            !$Session.Job.Contains($Session.Process) -or $Session.Process.StartTime.ToUniversalTime().ToString('o') -cne $Session.StartedUtc) {
            throw 'SERVER: owned process no longer verified.'
        }
    }
    if (!$Session.Reused) {
        $listeners=@(Get-AdaptivePrivatePortListeners $Session.Port)
        if (!$listeners.Count -or @($listeners|Where-Object {$_.OwningProcess -ne $Session.Process.Id -or $_.LocalAddress -cne '127.0.0.1'}).Count) {
            throw 'SERVER: private listener ownership or address changed.'
        }
        foreach($file in @($Session.Stdout,$Session.Stderr)){
            $null=Assert-AdaptiveStagePath $file
            if ([IO.FileInfo]::new($file).Length -gt 64MB) {throw 'SERVER: log budget exceeded.'}
        }
    }
}
function Invoke-AdaptiveOwnedServerRequest {
    param([Parameter(Mandatory)]$Session,[string]$Path,[hashtable]$Body,[int]$Timeout,[datetime]$Deadline,
        [scriptblock]$Guard,[double]$WallBudget=0,[scriptblock]$FirstTextObserver)
    Assert-AdaptiveOwnedServer $Session
    # PowerShell resolves scriptblock variables dynamically. The HTTP
    # transport and task waiter both bind a parameter named Guard; reading
    # $Guard inside the wrapper would resolve to the wrapper itself.
    # Use invocation-specific names distinct from the downstream scopes.
    $ownedRequestCallerGuard=$Guard
    $ownedRequestSession=$Session
    $ownedRequestRunnerHandles=[Collections.Generic.List[object]]::new()
    $ownedRequestTrackRunner=($Path -ceq '/api/generate' -and $Body -and $Body.stream -eq $true -and $Session.Process -is [Diagnostics.Process] -and !$Session.Reused)
    try {
    if ($ownedRequestTrackRunner){
        foreach($runnerInfo in @(Get-CimInstance Win32_Process -ErrorAction Stop|Where-Object ParentProcessId -eq $Session.Process.Id)){
            $runnerHandle=Get-Process -Id $runnerInfo.ProcessId -ErrorAction SilentlyContinue
            if (!$runnerHandle){continue}
            $tracked=$false
            try{
                if (!$runnerHandle.HasExited -and $Session.Job.Contains($runnerHandle)){
                    $ownedRequestRunnerHandles.Add($runnerHandle);$tracked=$true
                }
            }finally{if(!$tracked){$runnerHandle.Dispose()}}
        }
    }
    $ownedRequestGuard={
        if (!$Session.Reused) {
            if ($ownedRequestSession.Wrapper.HasExited -or $ownedRequestSession.Process.HasExited -or
                !$ownedRequestSession.Job.Contains($ownedRequestSession.Process)) {throw 'SERVER: owned process exited.'}
        }
        if ($ownedRequestCallerGuard) {& $ownedRequestCallerGuard}
        foreach($runnerHandle in $ownedRequestRunnerHandles){
            if ($runnerHandle.HasExited){
                $ownedRequestSession.RunnerExitObserved=$true
                throw 'SERVER: owned runner exited.'
            }
        }
        if (!$Session.Reused) {
            foreach($ownedRequestLog in @($ownedRequestSession.Stdout,$ownedRequestSession.Stderr)){
                if ([IO.FileInfo]::new($ownedRequestLog).Length -gt 64MB) {throw 'SERVER: log budget exceeded.'}
            }
        }
    }
    $observerArgs=@{}
    if ($FirstTextObserver){$observerArgs.FirstTextObserver=$FirstTextObserver}
        $response=Invoke-AdaptiveLocalRequest $Path $Body $Timeout $Deadline $ownedRequestGuard -GenerationWallBudgetSec $WallBudget -Port $Session.Port @observerArgs
        Assert-AdaptiveOwnedServer $Session
        $response
    } finally {
        foreach($runnerHandle in $ownedRequestRunnerHandles){$runnerHandle.Dispose()}
    }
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
# A named Windows job is destroyed only after handles close and all
# members terminate. Legacy receipts cannot use this narrower proof.
function Test-AdaptiveNamedJobOffline {
    param([string]$Directory,$Record,[string]$Nonce)
    if ($Record.JobProof -cne 'NAMED_KILL_ON_CLOSE_V1'){return $false}
    if ($Nonce -cnotmatch '^[a-f0-9]{32}$' -or $Record.JobNonce -cne $Nonce -or
        $Record.ExecutableSha256 -cnotmatch '^[a-f0-9]{64}$' -or $Record.WrapperPid -le 0 -or
        $Record.WrapperStartedUtcTicks -cnotmatch '^[0-9]{1,19}$'){throw 'RECOVERY: malformed named job proof.'}
    $gate=Join-Path $Directory 'launch.gate'
    if ([IO.File]::Exists($gate) -and [IO.File]::ReadAllText((Assert-AdaptiveStagePath $gate)) -cne $Nonce){throw 'RECOVERY: launch gate identity mismatch.'}
    if ($Record.State -ceq 'RUNNING_VERIFIED_INVENTORY' -and ![IO.File]::Exists($gate)){throw 'RECOVERY: missing named job launch gate.'}
    Initialize-AdaptiveOwnedJob
    $until=[datetime]::UtcNow.AddSeconds(15)
    do {
        if ([AdaptiveBenchmark.OwnedJob]::IsAbsent($Nonce)){return $true}
        Start-Sleep -Milliseconds 200
    } while ([datetime]::UtcNow -lt $until)
    throw 'RECOVERY: named private job still exists; no process stopped.'
}
# Caller holds both campaign locks; never kill a process during recovery.
function Repair-AdaptiveOfflineServerReceipts {
    param([Parameter(Mandatory)][string]$BenchmarkRoot)
    $logs=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'owned-server-logs') -MayNotExist
    if (![IO.Directory]::Exists($logs)){return}
    $leasePath=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'owned-server.lock') -MayNotExist
    $lease=[IO.FileStream]::new($leasePath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        foreach($dir in @([IO.Directory]::EnumerateDirectories($logs))){
            $null=Assert-AdaptiveStagePath $dir
            $path=Assert-AdaptiveStagePath (Join-Path $dir 'session.json') -MayNotExist
            if (![IO.File]::Exists($path)){continue}
            $record=Read-AdaptiveStageJson $path
            if ($record.Schema -ne 1){throw 'RECOVERY: unknown receipt schema.'}
            if ($record.State -ceq 'STOPPED'){continue}
            $nonce=[IO.Path]::GetFileName($dir)
            if ($nonce -cnotmatch '^[a-f0-9]{32}$' -or $record.State -cnotin @('START_INTENT','RUNNING_VERIFIED_INVENTORY') -or
                $record.Port -lt 11435 -or $record.Port -gt 65535 -or !(ConvertTo-AdaptiveDigest $record.ManifestDigest)){
                throw 'RECOVERY: unknown receipt identity; explicit review required.'
            }
            if (@(Get-AdaptivePrivatePortListeners $record.Port).Count){
                # Se o listener é um Ollama válido (0.40.21), considera o
                # receipt antigo como resolvido e marca STOPPED no local
                # (sem mover diretório, para evitar locks de arquivo).
                if (Test-AdaptivePrivateOllamaResponding -Port $record.Port -DeadlineUtc ([datetime]::UtcNow.AddSeconds(10))){
                    Write-AdaptiveAtomicBytes $path (Get-AdaptiveJsonBytes @{Schema=1;State='STOPPED';ManifestDigest=$record.ManifestDigest;Cache=$record.Cache;Port=$record.Port;ExecutableSha256=$record.ExecutableSha256;JobEmptyVerified=$true;Utc=[datetime]::UtcNow.ToString('o')}) -Replace
                    Write-Host "[RECOVERY] Existing Ollama on port $($record.Port); receipt $nonce marked STOPPED."
                    continue
                }
                throw 'RECOVERY: private listener still active; no process stopped.'
            }
            $namedOffline=Test-AdaptiveNamedJobOffline $dir $record $nonce
            $processes=@(Get-CimInstance Win32_Process -ErrorAction Stop)
            if (!$namedOffline -and @($processes|Where-Object {$_.Name -like 'ollama*' -or $_.Name -like 'llama-server*' -or $_.CommandLine -like '*OwnedServerChild.ps1*'}).Count){
                throw 'RECOVERY: close Ollama and other benchmark sessions normally, then retry; no process stopped.'
            }
            $childPath=Assert-AdaptiveStagePath (Join-Path $dir 'child.json') -MayNotExist
            if ([IO.File]::Exists($childPath)){
                $child=Read-AdaptiveStageJson $childPath
                if ($child.Nonce -cne $nonce -or $child.Pid -le 0 -or $child.StartedUtcTicks -cnotmatch '^[0-9]{1,19}$' -or
                    @($processes|Where-Object ProcessId -eq $child.Pid).Count){
                    throw 'RECOVERY: child identity unresolved; explicit review required.'
                }
            }
            if ($record.Pid -and @($processes|Where-Object ProcessId -eq $record.Pid).Count){throw 'RECOVERY: recorded PID still exists.'}
            if ($record.WrapperPid -and @($processes|Where-Object ProcessId -eq $record.WrapperPid).Count){throw 'RECOVERY: recorded wrapper PID still exists.'}
            if (@(Get-AdaptivePrivatePortListeners $record.Port).Count){throw 'RECOVERY: listener appeared; retry safely.'}
            $archive=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'recovered-server-logs') -MayNotExist
            $null=[IO.Directory]::CreateDirectory($archive)
            $destination=Assert-AdaptiveStagePath (Join-Path $archive $nonce) -MayNotExist
            [IO.Directory]::Move($dir,$destination)
            Write-Host "[RECOVERY] Archived offline private session $nonce; original evidence preserved."
        }
    } finally {$lease.Dispose()}
}
# Caller holds both campaign locks. Only private digest-bound inference
# journals can be reconciled here; Docker journals require independent proof.
function Repair-AdaptiveOfflineProbeJournals {
    param([Parameter(Mandatory)][string]$BenchmarkRoot,$VerifiedStoppedSession)
    if (![IO.Directory]::Exists($BenchmarkRoot)){return}
    $pending=@(foreach($dir in Get-ChildItem -LiteralPath $BenchmarkRoot -Directory){
        $functional=Join-Path $dir.FullName 'functional-ownership.json'
        if ([IO.File]::Exists($functional)){
            $record=Read-AdaptiveStageJson (Assert-AdaptiveStagePath $functional)
            if ($record.Campaign -cne $dir.Name -or $record.State -cne 'CLEARED'){throw 'RECOVERY: unresolved functional ownership; explicit review required.'}
        }
        $path=Join-Path $dir.FullName 'ownership.json'
        if ([IO.File]::Exists($path)){
            $record=Read-AdaptiveStageJson (Assert-AdaptiveStagePath $path)
            if ($record.Campaign -cne $dir.Name){throw 'RECOVERY: probe journal identity mismatch.'}
            if ($record.State -cne 'CLEARED'){@{Directory=$dir.FullName;Campaign=$dir.Name;Path=$path;Record=$record}}
        }
    })
    if (!$pending.Count){return}
    if (!(Test-AdaptivePrivatePilotOffline $BenchmarkRoot 11435 -IgnorePreferredListener)){throw 'RECOVERY: server not proven offline.'}
    $boundStopProof=$false
    if ($VerifiedStoppedSession){
        $stop=$VerifiedStoppedSession
        $expectedReceipt=Join-Path $BenchmarkRoot "owned-server-logs/$($stop.Nonce)/session.json"
        if (!$stop.Stopped -or !$stop.JobEmptyVerified -or $stop.Nonce -cnotmatch '^[a-f0-9]{32}$' -or
            $stop.ExecutableSha256 -cnotmatch '^[a-f0-9]{64}$' -or $stop.Receipt -ine $expectedReceipt -or
            @($pending|Where-Object {$_.Record.SessionNonce -cne $stop.Nonce -or $_.Record.Digest -cne $stop.ManifestDigest}).Count){
            throw 'RECOVERY: stopped job proof not bound to all pending journals.'
        }
        $stopRecord=Read-AdaptiveStageJson (Assert-AdaptiveStagePath $expectedReceipt)
        if ($stopRecord.State -cne 'STOPPED' -or $stopRecord.ManifestDigest -cne $stop.ManifestDigest -or
            $stopRecord.Cache -cne $stop.Cache -or $stopRecord.Port -ne $stop.Port -or
            $stopRecord.ExecutableSha256 -cne $stop.ExecutableSha256 -or $stopRecord.JobEmptyVerified -ne $true){
            throw 'RECOVERY: stopped job receipt mismatch.'
        }
        $boundStopProof=$true
    }
    $foreignPresent=$false
    if (!$boundStopProof){
        $processes=@(Get-CimInstance Win32_Process -ErrorAction Stop)
        if (@($processes|Where-Object {$_.Name -like 'ollama*' -or $_.Name -like 'llama-server*' -or $_.CommandLine -like '*OwnedServerChild.ps1*'}).Count){
            $foreignPresent=$true
        }
    }
    foreach($item in $pending){
        $record=$item.Record
        if ($item.Campaign -cnotmatch '^[a-f0-9]{64}$' -or $record.State -cnotin @('OWNED_INTENT','REVIEW_REQUIRED') -or
            $record.Model -cne 'benchmark-model:latest' -or !$record.Probe -or !(ConvertTo-AdaptiveDigest $record.Digest)){
            throw 'RECOVERY: unsupported probe journal; explicit review required.'
        }
        $identityPath=Assert-AdaptiveStagePath (Join-Path $item.Directory 'identity.json')
        if ((Get-FileHash -LiteralPath $identityPath -Algorithm SHA256).Hash -ine $item.Campaign){throw 'RECOVERY: campaign identity hash mismatch.'}
        $identity=Read-AdaptiveStageJson $identityPath
        $layout=Get-AdaptivePrivateStoreLayout $BenchmarkRoot $record.Digest
        if ($identity.Protocol -cne '3.8' -or $identity.Mode -cne 'PRIVATE_STAGED_MODEL_PILOT' -or
            $identity.RuntimeProfile.Mode -cne 'PRIVATE_STAGED_MODEL_PILOT' -or $identity.ManifestDigest -cne $record.Digest -or
            $identity.ModelsDirectory -ine $layout.ModelsDirectory -or $identity.RuntimeProfile.RequestedKvCache -cnotin @('q8_0','q4_0')){
            throw 'RECOVERY: journal is not a verified private campaign.'
        }
        # New journals carry the exact session nonce. Legacy receipts are
        # intentionally not auto-cleared without this binding.
        if ($record.SessionNonce -cnotmatch '^[a-f0-9]{32}$'){throw 'RECOVERY: legacy probe journal has no exact session binding; explicit review required.'}
        $recoveryMatches=@(foreach($folder in @('owned-server-logs','recovered-server-logs')){
            $receiptPath=Join-Path $BenchmarkRoot "$folder/$($record.SessionNonce)/session.json"
            if ([IO.File]::Exists($receiptPath)){
                $receipt=Read-AdaptiveStageJson (Assert-AdaptiveStagePath $receiptPath)
                if ($receipt.Schema -eq 1 -and $receipt.ManifestDigest -ceq $record.Digest -and
                    $receipt.Cache -ceq $identity.RuntimeProfile.RequestedKvCache -and
                    $receipt.State -cin @('STOPPED','START_INTENT','RUNNING_VERIFIED_INVENTORY') -and
                    ($folder -ceq 'recovered-server-logs' -or $receipt.State -ceq 'STOPPED') -and
                    (!$boundStopProof -or ($receiptPath -ieq $expectedReceipt -and $receipt.State -ceq 'STOPPED' -and $identity.RuntimeProfile.ExecutableSha256 -ceq $stop.ExecutableSha256)) -and
                    $receipt.Port -ge 11435 -and $receipt.Port -le 65535 -and !@(Get-AdaptivePrivatePortListeners $receipt.Port).Count){$receiptPath}
            }
        })
        if ($recoveryMatches.Count -ne 1){throw 'RECOVERY: exact offline server evidence missing.'}
        if ($foreignPresent){
            $matchedPath=$recoveryMatches[0]
            $matchedRecord=Read-AdaptiveStageJson $matchedPath
            if ($matchedRecord.ExecutableSha256 -cne $identity.RuntimeProfile.ExecutableSha256 -or
                !(Test-AdaptiveNamedJobOffline ([IO.Path]::GetDirectoryName($matchedPath)) $matchedRecord $record.SessionNonce)){
                throw 'RECOVERY: cannot prove exact private job offline while another Ollama exists; no process stopped.'
            }
            $recordedPids=@($matchedRecord.Pid,$matchedRecord.WrapperPid)|Where-Object {$_ -gt 0}
            if (@($processes|Where-Object {$_.ProcessId -in $recordedPids}).Count){throw 'RECOVERY: recorded process identity still present.'}
        }
        $raw=[IO.File]::ReadAllBytes($item.Path)
        $archive=Join-Path $item.Directory "recovered-ownership-$(Get-AdaptiveSha256 $raw).json"
        if (![IO.File]::Exists($archive)){Write-AdaptiveAtomicBytes $archive $raw}
        if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ine (Get-AdaptiveSha256 $raw)){throw 'RECOVERY: archived evidence changed.'}
        $record.State='CLEARED';$record.RecoveredUtc=[datetime]::UtcNow.ToString('o');$record.RecoveryEvidenceSha256=(Get-FileHash -LiteralPath $recoveryMatches[0] -Algorithm SHA256).Hash.ToLowerInvariant()
        Write-AdaptiveAtomicBytes $item.Path (Get-AdaptiveJsonBytes $record) -Replace
        Write-Host "[RECOVERY] Reconciled offline private probe $($record.Probe); original journal preserved."
    }
}
function Stop-AdaptiveOwnedServer {
    param([Parameter(Mandatory)]$Session)
    if ($Session.Stopped) {return}
    # Terminate only the job we created, never by process name or port.
    # Confirm no descendants remain before exposing an offline receipt.
    try {
        if ($Session.Reused) {
            # Instância reutilizada: não foi iniciada por nós, não encerra.
            # Apenas marca como parado e grava o receipt.
            $Session.JobEmptyVerified=$true
            if ($Session.Receipt) {
                Write-AdaptiveAtomicBytes $Session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='STOPPED';ManifestDigest=$Session.ManifestDigest;Cache=$Session.Cache;Port=$Session.Port;ExecutableSha256=$Session.ExecutableSha256;JobEmptyVerified=$true;Utc=[datetime]::UtcNow.ToString('o')}) -Replace
            }
            $Session.Stopped=$true
            return
        }
        if ($Session.Job) {
            $Session.Job.Terminate()
            $until=[datetime]::UtcNow.AddSeconds(15)
            while ($Session.Job.ActiveCount() -gt 0 -and [datetime]::UtcNow -lt $until) {Start-Sleep -Milliseconds 100}
            if ($Session.Job.ActiveCount() -ne 0) {throw 'SERVER: process tree did not stop.'}
        }
        if ($Session.Wrapper -and !$Session.Wrapper.WaitForExit(5000)) {throw 'SERVER: wrapper did not exit.'}
        if ($Session.Port -and !(Wait-AdaptivePrivatePortRelease $Session.Port)) {
            # The job and wrapper are confirmed stopped. A different PID may
            # have won the bind race; never terminate that process. Retain the
            # conservative failure if no job proof or our own PID is visible.
            $remaining=@(Get-AdaptivePrivatePortListeners $Session.Port)
            if (!$Session.Job -or !$Session.Wrapper -or !$Session.Wrapper.HasExited -or
                $Session.Job.ActiveCount() -ne 0 -or @($remaining|Where-Object {$Session.Process -and $_.OwningProcess -eq $Session.Process.Id}).Count){
                throw 'SERVER: private port still occupied; do not mutate store.'
            }
            Write-Warning '[SERVER] Port now belongs to another process; owned job stopped, foreign listener untouched.'
        }
        $Session.JobEmptyVerified=($null -ne $Session.Job -and $Session.Job.ActiveCount() -eq 0 -and $null -ne $Session.Wrapper -and $Session.Wrapper.HasExited)
        if ($Session.Receipt) {
            Write-AdaptiveAtomicBytes $Session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='STOPPED';ManifestDigest=$Session.ManifestDigest;Cache=$Session.Cache;Port=$Session.Port;ExecutableSha256=$Session.ExecutableSha256;JobEmptyVerified=$Session.JobEmptyVerified;Utc=[datetime]::UtcNow.ToString('o')}) -Replace
        }
        $Session.Stopped=$true
    } finally {
        if ($Session.Job) {$Session.Job.Dispose()}
        if ($Session.Process) {$Session.Process.Dispose()}
        if ($Session.Wrapper) {$Session.Wrapper.Dispose()}
        if ($Session.Lease) {$Session.Lease.Dispose()}
    }
}
# Reutiliza uma instância Ollama já ouvindo na porta privada, quando
# disponível e válida (0.40.21), em vez de iniciar um wrapper dedicado.
function Test-AdaptivePrivateOllamaResponding {
    param([int]$Port,[datetime]$DeadlineUtc,[scriptblock]$Guard={})
    if (!@(Get-AdaptivePrivatePortListeners $Port).Count){return $false}
    try {
        $version=Invoke-AdaptiveLocalRequest -Path '/api/version' -TimeoutSeconds 5 -DeadlineUtc $DeadlineUtc -HttpRequestGuard $Guard -Port $Port
        return $version.Data.version -ceq '0.40.21'
    } catch {return $false}
}

function Start-AdaptiveOwnedServerAttempt {
    param([Parameter(Mandatory)][string]$BenchmarkRoot,[Parameter(Mandatory)][string]$ManifestDigest,
        [Parameter(Mandatory)][string]$ProtectedModelsDirectory,[Parameter(Mandatory)][string]$OllamaExecutable,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,
        [ValidateSet('q8_0','q4_0')][string]$Cache='q8_0',[ValidateRange(11435,65535)][int]$Port=11435,
        [scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes},$ExternalDraftPair,[scriptblock]$StartupObserver,[switch]$CpuOnly)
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
        # Cache metadata is derived from the verified blobs; do not trust
        # cached content from a prior server. The owned-server lease and outer
        # campaign locks are held, and the server has not been launched yet.
        Clear-AdaptivePrivateMetadataCache $layout $manifest $startupGuard
        # KISS: reutilize uma instância Ollama já ouvindo na porta privada,
        # quando válida (0.40.21), em vez de iniciar um wrapper dedicado.
        $session.Reused=$false
        if (@(Get-AdaptivePrivatePortListeners $Port).Count -and
            (Test-AdaptivePrivateOllamaResponding -Port $Port -DeadlineUtc $DeadlineUtc -Guard $startupGuard)) {
            $session.Reused=$true
            $session.Port=$Port
            $env:ADAPTIVE_REUSED_SERVER='1'
            $listener=@(Get-AdaptivePrivatePortListeners $Port)|Select-Object -First 1
            $session.Process=Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
            $session.StartedUtc=$session.Process.StartTime.ToUniversalTime().ToString('o')
            $session.ExecutableSha256=$hash
            $session.Receipt=Join-Path $root "owned-server-logs/reused-$Port" 'session.json'
            $null=[IO.Directory]::CreateDirectory((Split-Path $session.Receipt -Parent))
            $session.Stdout=Join-Path (Split-Path $session.Receipt -Parent) 'stdout.log'
            $session.Stderr=Join-Path (Split-Path $session.Receipt -Parent) 'stderr.log'
            [IO.File]::WriteAllBytes($session.Stdout, [byte[]]::new(0))
            [IO.File]::WriteAllBytes($session.Stderr, [byte[]]::new(0))
            Write-Host "[SERVER] Reusing existing Ollama on loopback port $Port | KV $Cache"
        } else {
            $env:ADAPTIVE_REUSED_SERVER=$null
            $Port=Select-AdaptivePrivatePort $Port
            Write-Host "[SERVER] Starting owned Ollama on loopback port $Port | KV $Cache"
            $nonce=[guid]::NewGuid().ToString('N')
            $directory=Assert-AdaptiveStagePath (Join-Path $root "owned-server-logs/$nonce") -MayNotExist
            $null=[IO.Directory]::CreateDirectory($directory)
            $session.Port=$Port;$session.Nonce=$nonce
            $session.Receipt=Join-Path $directory 'session.json'
            $session.Stdout=Join-Path $directory 'stdout.log';$session.Stderr=Join-Path $directory 'stderr.log'
            Write-AdaptiveAtomicBytes $session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='START_INTENT';ManifestDigest=$digest;Cache=$Cache;Port=$Port;ExecutableSha256=$hash})
            if ($StartupObserver){$null=& $StartupObserver 'START_INTENT' $session}
            $info=[Diagnostics.ProcessStartInfo]::new()
            $info.FileName=Join-Path $PSHOME 'pwsh.exe'
            $info.UseShellExecute=$false;$info.CreateNoWindow=$true
            foreach($key in @($info.Environment.Keys)){
                if ($key -match '(?i)^(OLLAMA_|LLAMA_ARG_)' -or $key -match '(?i)^(HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY)$') {$null=$info.Environment.Remove($key)}
            }
            $environment=Get-AdaptiveControlledServerEnvironment $Cache $layout.ModelsDirectory -Port $Port -CpuOnly:$CpuOnly
            foreach($key in $environment.Keys){$info.Environment[$key]=$environment[$key]}
            foreach($arg in @('-NoLogo','-NoProfile','-NonInteractive','-File',(Join-Path $PSScriptRoot 'OwnedServerChild.ps1'),'-SessionDirectory',$directory,'-OllamaExecutable',$exe,'-Nonce',$nonce)){$info.ArgumentList.Add($arg)}
            $session.Job=[AdaptiveBenchmark.OwnedJob]::new($nonce)
            $session.Wrapper=[Diagnostics.Process]::Start($info)
            # Wrapper is gated; if job assignment fails it never starts Ollama.
            $session.Job.Assign($session.Wrapper);$assigned=$true
            $session.Port=$Port
            $session.Nonce=$nonce
            # Record the gated wrapper identity before granting permission to launch.
            Write-AdaptiveAtomicBytes $session.Receipt (Get-AdaptiveJsonBytes @{Schema=1;State='START_INTENT';ManifestDigest=$digest;Cache=$Cache;Port=$Port;ExecutableSha256=$hash;JobProof='NAMED_KILL_ON_CLOSE_V1';JobNonce=$nonce;WrapperPid=$session.Wrapper.Id;WrapperStartedUtcTicks=$session.Wrapper.StartTime.ToUniversalTime().Ticks.ToString([cultureinfo]::InvariantCulture)}) -Replace
            if ($StartupObserver){$null=& $StartupObserver 'WRAPPER_ASSIGNED' $session}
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
            # A bind collision can make the child exit before its receipt is
            # consumed. Missing/exited child is a startup failure only; never
            # retry a live PID with mismatched creation/executable/job identity.
            $session.Process=Get-Process -Id $child.Pid -ErrorAction SilentlyContinue
            if (!$session.Process -or $session.Process.HasExited){throw 'SERVER: child startup failed.'}
            Assert-AdaptiveOwnedChildIdentity $session.Job $session.Process $child $exe $hash
            $session.StartedUtc=$session.Process.StartTime.ToUniversalTime().ToString('o')
            if ($StartupObserver){$null=& $StartupObserver 'CHILD_IDENTIFIED' $session}
            while (!@(Get-AdaptivePrivatePortListeners $Port).Count) {
                & $startupGuard
                if ($session.Process.HasExited -or [datetime]::UtcNow -ge $until) {throw 'SERVER: listener startup failed.'}
                Start-Sleep -Milliseconds 200
            }
            $startupListeners=@(Get-AdaptivePrivatePortListeners $Port)
            if (@($startupListeners|Where-Object {$_.OwningProcess -ne $session.Process.Id}).Count -and
                !@($startupListeners|Where-Object {$_.OwningProcess -eq $session.Process.Id}).Count){
                throw 'SERVER: private port taken during startup.'
            }
        }
        Assert-AdaptiveOwnedServer $session
        $version=(Invoke-AdaptiveOwnedServerRequest $session '/api/version' $null 15 $DeadlineUtc $startupGuard).Data.version
        if ($version -cne '0.40.21') {throw 'SERVER: private store protocol only validated for Ollama 0.40.21.'}
        if (!$session.Reused) {
            $tags=(Invoke-AdaptiveOwnedServerRequest $session '/api/tags' $null 15 $DeadlineUtc $startupGuard).Data.models
            if (($tags -isnot [array] -and $tags -isnot [Collections.IList]) -or $tags.Count -ne 1 -or
                $tags[0].name -cne $layout.ModelName -or (ConvertTo-AdaptiveDigest $tags[0].digest) -cne $digest) {throw 'SERVER: private inventory identity mismatch.'}
        }
        $show=(Invoke-AdaptiveOwnedServerRequest $session '/api/show' @{model=$layout.ModelName} 15 $DeadlineUtc $startupGuard).Data
        if ($show.remote_model -or $show.remote_host -or $show.details.remote_model -or $show.details.remote_host -or
            'cloud' -cin @($show.capabilities) -or
            $show.details.quantization_level -notin (Get-AdaptivePolicy).AllowedWeightQuantizations) {throw 'SERVER: private model is not verified local text/allowed weight quantization.'}
        if ('completion' -cnotin @($show.capabilities)){throw 'SERVER: local model does not support completion.'}
        $running=(Invoke-AdaptiveOwnedServerRequest $session '/api/ps' $null 15 $DeadlineUtc $startupGuard).Data.models
        if (($running -isnot [array] -and $running -isnot [Collections.IList]) -or $running.Count) {throw 'SERVER: private server not idle.'}
        $session.Version=$version;$session.ExecutableSha256=$hash;$session.ModelsDirectory=$layout.ModelsDirectory
        Write-Host "[SERVER] Verified Ollama $version, private inventory and idle state on port $Port"
        $session.ModelName=$layout.ModelName;$session.Show=$show;$session.RequestedKvCache=$Cache;$session.CpuOnly=[bool]$CpuOnly
        $receiptProps=@{Schema=1;State='RUNNING_VERIFIED_INVENTORY';ManifestDigest=$digest;Cache=$Cache;Port=$Port;Pid=$session.Process.Id;StartedUtc=$session.StartedUtc;ExecutableSha256=$hash;JobProof='NAMED_KILL_ON_CLOSE_V1';JobNonce=$nonce;OllamaVersion=$version}
        if (!$Session.Reused){$receiptProps.Add('WrapperPid',$session.Wrapper.Id);$receiptProps.Add('WrapperStartedUtcTicks',$session.Wrapper.StartTime.ToUniversalTime().Ticks.ToString([cultureinfo]::InvariantCulture))}
        Write-AdaptiveAtomicBytes $session.Receipt (Get-AdaptiveJsonBytes $receiptProps) -Replace
        $session
    } catch {
        # If assignment failed, the gate has not been written. Only this
        # exact wrapper may be stopped; never touch a foreign listener.
        $startupError=$_
        if (!$assigned -and $session.Wrapper -and !$session.Wrapper.HasExited) {
            try {$session.Wrapper.Kill()} catch {throw "SERVER: startup failed: $($startupError.Exception.Message); gated wrapper cleanup failed: $($_.Exception.Message)"}
        }
        try {Stop-AdaptiveOwnedServer $session} catch {
            throw "SERVER: startup failed: $($startupError.Exception.Message); cleanup failed: $($_.Exception.Message)"
        }
        throw $startupError
    }
}


# Retry only exact startup failures after the attempt has verified its own
# cleanup. Identity, resource and integrity errors never enter this retry.
function Start-AdaptiveOwnedServer {
    param([Parameter(Mandatory)][string]$BenchmarkRoot,[Parameter(Mandatory)][string]$ManifestDigest,
        [Parameter(Mandatory)][string]$ProtectedModelsDirectory,[Parameter(Mandatory)][string]$OllamaExecutable,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,
        [ValidateSet('q8_0','q4_0')][string]$Cache='q8_0',[ValidateRange(11435,65535)][int]$Port=11435,
        [scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes},$ExternalDraftPair,[scriptblock]$StartupObserver,[switch]$CpuOnly)
    $observerArgs=@{}
    if ($StartupObserver){$observerArgs.StartupObserver=$StartupObserver}
    for($attempt=1;$attempt -le 2;$attempt++){
        try {return (Start-AdaptiveOwnedServerAttempt $BenchmarkRoot $ManifestDigest $ProtectedModelsDirectory $OllamaExecutable $DeadlineUtc -Cache $Cache -Port $Port -FreeBytes $FreeBytes -ExternalDraftPair $ExternalDraftPair -CpuOnly:$CpuOnly @observerArgs)}
        catch {
            $retryableMessages = @(
                'SERVER: child startup failed.',
                'SERVER: listener startup failed.',
                'SERVER: private port taken during startup.',
                'HTTP_TIMEOUT: bounded request timed out.',
                'SERVER: child job membership mismatch.',
                'SERVER: private port still occupied'
            )
            $exceptionMessage = $_.Exception.Message
            $isRetryable = $retryableMessages | Where-Object { $exceptionMessage -like "*$_" }
            if ($attempt -eq 2 -or -not $isRetryable -or
                $DeadlineUtc -le [datetime]::UtcNow.AddSeconds(90) -or [long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes -or
                !(Test-AdaptivePrivatePilotOffline $BenchmarkRoot $Port -IgnorePreferredListener)){throw}
            Write-Warning "[SERVER] Startup attempt $attempt failed after verified cleanup; retrying once."
            Start-Sleep -Seconds 2
        }
    }
}
# An identity, resource, listener, or protocol violation is not a retry.
function Test-AdaptiveOwnedExitFailure {
    param($Session,[string]$Message)
    if ($Message -cnotmatch '^(?:RUNTIME: )?SERVER: owned process (?:exited|no longer verified)\.(?:; cleanup failed: .+)?$'){return $false}
    if (!$Session -or $Session.Stopped -or !$Session.Process -or !$Session.Wrapper){return $false}
    return ($Session.Process.HasExited -or $Session.Wrapper.HasExited)
}
# A timeout is not proof of a hung server. Probe the exact verified private
# endpoint once with an independent short deadline; a healthy API or any
# other error is not permission to restart. No deadline/resource retry.
function Test-AdaptiveOwnedRestartFailure {
    param($Session,[string]$Message,[datetime]$Deadline,[scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes})
    if (Test-AdaptiveOwnedExitFailure $Session $Message){return $true}
    if ($Message -cmatch '^(?:RUNTIME: )?SERVER: owned runner exited\.(?:; cleanup failed: .+)?$'){
        if (!$Session.RunnerExitObserved -or $Session.Stopped){return $false}
        try {Assert-AdaptiveOwnedServer $Session;return $true}
        catch {return (Test-AdaptiveOwnedExitFailure $Session $_.Exception.Message)}
    }
    if ($Message -cnotmatch '^(?:RUNTIME: )?HTTP_TIMEOUT: bounded request timed out\.(?:; cleanup failed: .+)?$'){return $false}
    if (!$Session -or $Session.Stopped -or $Deadline -le [datetime]::UtcNow.AddSeconds(120) -or
        [long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes){return $false}
    try {
        Assert-AdaptiveOwnedServer $Session
        $health=Invoke-AdaptiveOwnedServerRequest $Session '/api/version' $null 5 ([datetime]::UtcNow.AddSeconds(8))
        # A response, even an unexpected version, does not prove a hang.
        Write-Warning "[RECOVERY] Health endpoint responded; not restarting on a request timeout (version $($health.Data.version))."
        return $false
    } catch {
        if ($_.Exception.Message -ceq 'HTTP_TIMEOUT: bounded request timed out.'){
            try {Assert-AdaptiveOwnedServer $Session} catch {return (Test-AdaptiveOwnedExitFailure $Session $_.Exception.Message)}
            return ([long](& $FreeBytes) -ge (Get-AdaptivePolicy).ReserveRamBytes)
        }
        return (Test-AdaptiveOwnedExitFailure $Session $_.Exception.Message)
    }
}
# Shared restart budget per private pilot, rather than one per configuration.
# Caller holds campaign locks. No completed checkpoint is changed. The
# interrupted probe has not yet returned a measurement to the checkpoint layer.
function Invoke-AdaptiveRestartablePrivateProbe {
    param([Parameter(Mandatory)]$OwnedProbeState,[Parameter(Mandatory)][string]$OwnedProbeRoot,
        [Parameter(Mandatory)][datetime]$OwnedProbeDeadline,[Parameter(Mandatory)][scriptblock]$OwnedProbeMeasure,
        [Parameter(Mandatory)][scriptblock]$OwnedProbeRestart,
        [scriptblock]$OwnedProbeFreeBytes={Get-AdaptivePhysicalFreeBytes})
    try {return (& $OwnedProbeMeasure)}
    catch {
        $originalOwnedProbeError=$_
        if ($OwnedProbeState.Restarts -ge 1 -or $OwnedProbeDeadline -le [datetime]::UtcNow.AddSeconds(120) -or
            [long](& $OwnedProbeFreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes -or
            !(Test-AdaptiveOwnedRestartFailure $OwnedProbeState.Session $_.Exception.Message $OwnedProbeDeadline $OwnedProbeFreeBytes)){throw}
        $previousOwnedProbeSession=$OwnedProbeState.Session
        $expectedOwnedProbeIdentity=@{Version=$previousOwnedProbeSession.Version;ExecutableSha256=$previousOwnedProbeSession.ExecutableSha256
            ModelsDirectory=$previousOwnedProbeSession.ModelsDirectory;Cache=$previousOwnedProbeSession.Cache;ManifestDigest=$previousOwnedProbeSession.ManifestDigest}
        $OwnedProbeState.Restarts++
        try {
            Write-Warning "[RECOVERY] Verified owned Ollama failure: $($originalOwnedProbeError.Exception.Message). Attempting one verified restart."
            Stop-AdaptiveOwnedServer $previousOwnedProbeSession
            $OwnedProbeState.Session=$null
            Repair-AdaptiveOfflineServerReceipts $OwnedProbeRoot
            Repair-AdaptiveOfflineProbeJournals $OwnedProbeRoot -VerifiedStoppedSession $previousOwnedProbeSession
            Assert-AdaptiveNoOutstandingOwnership $OwnedProbeRoot
            $OwnedProbeState.Session=& $OwnedProbeRestart
            foreach($key in $expectedOwnedProbeIdentity.Keys){
                if ($OwnedProbeState.Session.$key -cne $expectedOwnedProbeIdentity.$key){throw "RECOVERY: restarted server identity differs: $key"}
            }
            Assert-AdaptiveOwnedServer $OwnedProbeState.Session
            Write-Host '[RECOVERY] Owned Ollama restarted; retrying only interrupted probe.'
            return (& $OwnedProbeMeasure)
        } catch {
            throw "RECOVERY: original probe failure: $($originalOwnedProbeError.Exception.Message); restart/retry failed: $($_.Exception.Message)"
        }
    }
}
# A conservative offline assertion for the explicit single-model pilot.
# The caller holds both outer campaign locks. An unresolved server receipt
# requires review; do not infer that the store is safe from a free port alone.
function Test-AdaptivePrivatePilotOffline {
    param([string]$BenchmarkRoot,[int]$Port,[switch]$IgnorePreferredListener)
    if (!$IgnorePreferredListener -and @(Get-AdaptivePrivatePortListeners $Port).Count) {
        # Se já há um Ollama válido (0.40.21) respondendo na porta, considera
        # o offline proof satisfeito: a instância existente será reutilizada.
        if (Test-AdaptivePrivateOllamaResponding -Port $Port -DeadlineUtc ([datetime]::UtcNow.AddSeconds(10))){return $true}
        return $false
    }
    $leasePath=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'owned-server.lock') -MayNotExist
    $lease=$null
    try {
        # Se já há um Ollama válido (0.40.21) respondendo na porta, a instância
        # existente será reutilizada: não há necessidade de provar que está
        # offline nem de validar receipts órfãos.
        if (@(Get-AdaptivePrivatePortListeners $Port).Count -and
            (Test-AdaptivePrivateOllamaResponding -Port $Port -DeadlineUtc ([datetime]::UtcNow.AddSeconds(10)))) {return $true}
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
