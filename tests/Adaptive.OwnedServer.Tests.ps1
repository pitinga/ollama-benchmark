#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Advanced','Transport','Checkpoint','Download','PrivateStore','OwnedServer')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action}catch{$failed=$true};Assert-Equal $failed $true $Label}
$root=Join-Path ([IO.Path]::GetTempPath()) ('owned-server-test-'+[guid]::NewGuid())
$null=[IO.Directory]::CreateDirectory($root)
try {
    $envBefore=$env:OLLAMA_HOST
    $testProfile=Get-AdaptiveControlledServerEnvironment q4_0 $root -Port 11435
    Assert-Equal $testProfile.OLLAMA_HOST '127.0.0.1:11435' 'private loopback endpoint'
    Assert-Equal $testProfile.OLLAMA_KV_CACHE_TYPE 'q4_0' 'quantized KV only'
    Assert-Equal $testProfile.OLLAMA_NO_CLOUD '1' 'cloud disabled'
    Assert-Equal $testProfile.OLLAMA_IGPU_ENABLE '1' 'integrated GPU explicitly enabled'
    Assert-Equal $testProfile.OLLAMA_VULKAN '1' 'Vulkan explicitly enabled'
    $cpu=Get-AdaptiveControlledServerEnvironment q4_0 $root -Port 11435 -CpuOnly
    Assert-Equal $cpu.OLLAMA_VULKAN '0' 'CPU-only disables Vulkan discovery'
    Assert-Equal $cpu.OLLAMA_IGPU_ENABLE '0' 'CPU-only disables iGPU'
    foreach($key in @('CUDA_VISIBLE_DEVICES','HIP_VISIBLE_DEVICES','ROCR_VISIBLE_DEVICES','GGML_VK_VISIBLE_DEVICES','GPU_DEVICE_ORDINAL')){
        Assert-Equal $cpu[$key] '-1' "CPU-only device visibility: $key"
        Assert-Equal ($testProfile.Contains($key)) $false "ordinary mode retains original environment: $key"
    }
    Assert-Equal $cpu.OLLAMA_KV_CACHE_TYPE 'q4_0' 'CPU mode retains cache'
    Assert-Equal $cpu.OLLAMA_NO_CLOUD '1' 'CPU mode retains local-only gate'
    Assert-Equal (Select-AdaptivePrivatePort 11435 -CanBind {param($p);$p -eq 11436}) 11436 'foreign preferred listener selects alternative'
    Assert-Equal (Select-AdaptivePrivatePort 65535 -CanBind {param($p);$p -eq 11435}) 11435 'bounded port search wraps'
    Assert-Throws {Select-AdaptivePrivatePort 11435 -CanBind {$false}} 'no port never stops another service'
    & {
        $script:releasePolls=0
        function Get-AdaptivePrivatePortListeners {param($Port);$script:releasePolls++;if($script:releasePolls -le 2){@{OwningProcess=123}}}
        Assert-Equal (Wait-AdaptivePrivatePortRelease 11435 3) $true 'delayed socket release tolerated'
        function Get-AdaptivePrivatePortListeners {param($Port);@{OwningProcess=123}}
        Assert-Equal (Wait-AdaptivePrivatePortRelease 11435 1) $false 'persistent listener remains blocked'
        function Get-AdaptivePrivatePortListeners {param($Port)}
        function Get-CimInstance {param($ClassName);@()}
        $nonce='a'*32
        $dir=Join-Path $root "owned-server-logs/$nonce"
        $null=[IO.Directory]::CreateDirectory($dir)
        $receipt=Join-Path $dir 'session.json'
        Write-AdaptiveAtomicBytes $receipt (Get-AdaptiveJsonBytes @{Schema=1;State='START_INTENT';ManifestDigest=('b'*64);Port=11435})
        $before=Get-FileHash $receipt
        Repair-AdaptiveOfflineServerReceipts $root
        Assert-Equal (Test-Path $dir) $false 'offline intent removed from active receipts'
        Assert-Equal (Get-FileHash (Join-Path $root "recovered-server-logs/$nonce/session.json")).Hash $before.Hash 'original receipt preserved byte-for-byte'
        $null=[IO.Directory]::CreateDirectory($dir)
        Write-AdaptiveAtomicBytes $receipt (Get-AdaptiveJsonBytes @{Schema=1;State='START_INTENT';ManifestDigest=('b'*64);Port=11435})
        function Get-CimInstance {param($ClassName);@{Name='ollama.exe';ProcessId=123}}
        Assert-Throws {Repair-AdaptiveOfflineServerReceipts $root} 'active Ollama blocks recovery'
        Assert-Equal (Test-Path $receipt) $true 'unresolved receipt preserved'
        function Get-CimInstance {param($ClassName);@{Name='llama-server.exe';ProcessId=456}}
        Assert-Throws {Repair-AdaptiveOfflineServerReceipts $root} 'live llama runner blocks recovery'
    }
    & {
        $script:attempts=0
        function Start-AdaptiveOwnedServerAttempt { param([switch]$CpuOnly) $script:attempts++;Assert-Equal ([bool]$CpuOnly) $true 'CPU-only propagated through retry';if($script:attempts -eq 1){throw 'SERVER: listener startup failed.'};@{Version='fixture'} }
        function Test-AdaptivePrivatePilotOffline {param($BenchmarkRoot,$Port,[switch]$IgnorePreferredListener);$true}
        $started=Start-AdaptiveOwnedServer $root ('b'*64) $root 'ollama.exe' ([datetime]::UtcNow.AddMinutes(3)) -FreeBytes {3GB} -CpuOnly
        Assert-Equal $started.Version 'fixture' 'bounded retry after clean startup failure'
        Assert-Equal $script:attempts 2 'exactly one startup retry'
        function Start-AdaptiveOwnedServerAttempt {$script:attempts++;throw 'SERVER: private blob changed.'}
        Assert-Throws {Start-AdaptiveOwnedServer $root ('b'*64) $root 'ollama.exe' ([datetime]::UtcNow.AddMinutes(3)) -FreeBytes {3GB}} 'integrity error is fatal'
        Assert-Equal $script:attempts 3 'no retry on integrity failure'
    }
    & {
        function Get-AdaptivePrivatePortListeners {param($Port)}
        function Get-CimInstance {param($ClassName);@()}
        $recoveryRoot=Join-Path $root 'probe-recovery'
        $digest='d'*64;$nonce='e'*32
        $layout=Get-AdaptivePrivateStoreLayout $recoveryRoot $digest
        $identity=[ordered]@{Protocol='3.8';Hardware=@{CPU='fixture'};OllamaVersion='0.40.21';CatalogSha256=('a'*64);SourceSha256=('b'*64);Workload=@{Version=1};Mode='PRIVATE_STAGED_MODEL_PILOT';ManifestDigest=$digest;ModelsDirectory=$layout.ModelsDirectory;RuntimeProfile=@{Mode='PRIVATE_STAGED_MODEL_PILOT';RequestedKvCache='q8_0'}}
        $store=New-AdaptiveCampaignStore $recoveryRoot $identity
        $receiptDir=Join-Path $recoveryRoot "owned-server-logs/$nonce"
        $null=[IO.Directory]::CreateDirectory($receiptDir)
        $receipt=Join-Path $receiptDir 'session.json'
        Write-AdaptiveAtomicBytes $receipt (Get-AdaptiveJsonBytes @{Schema=1;State='STOPPED';ManifestDigest=$digest;Cache='q8_0';Port=11436})
        $candidate=@{Name='benchmark-model:latest';Digest=$digest};$probe=@{Id='cpu'}
        Set-AdaptiveOwnershipJournal $store OWNED_INTENT $candidate $probe -SessionNonce $nonce
        Assert-Throws {Set-AdaptiveOwnershipJournal $store CLEARED $candidate $probe -SessionNonce ('f'*32)} 'wrong server binding cannot clear intent'
        $before=Get-FileHash -LiteralPath $store.Journal -Algorithm SHA256
        Repair-AdaptiveOfflineProbeJournals $recoveryRoot
        Assert-Equal (Read-AdaptiveStageJson $store.Journal).State 'CLEARED' 'exact offline private intent recovered'
        $archived=Join-Path $store.Directory "recovered-ownership-$($before.Hash.ToLowerInvariant()).json"
        Assert-Equal (Get-FileHash -LiteralPath $archived -Algorithm SHA256).Hash $before.Hash 'original probe journal preserved'
        Set-AdaptiveOwnershipJournal $store OWNED_INTENT $candidate $probe
        Assert-Throws {Repair-AdaptiveOfflineProbeJournals $recoveryRoot} 'legacy unbound intent remains blocked'
        Assert-Equal (Read-AdaptiveStageJson $store.Journal).State 'OWNED_INTENT' 'legacy original untouched'
        # A completed owned job is a narrower proof than process-name absence.
        # Test the exact nonce/cache/digest/executable binding; an unrelated
        # live Ollama must not authorize clearing ambiguous older journals.
        $proofRoot=Join-Path $root 'stopped-proof'
        $proofLayout=Get-AdaptivePrivateStoreLayout $proofRoot $digest
        $proofIdentity=[ordered]@{Protocol='3.8';Hardware=@{CPU='fixture'};OllamaVersion='0.40.21';CatalogSha256=('a'*64);SourceSha256=('b'*64);Workload=@{Version=1};Mode='PRIVATE_STAGED_MODEL_PILOT';ManifestDigest=$digest;ModelsDirectory=$proofLayout.ModelsDirectory
            RuntimeProfile=@{Mode='PRIVATE_STAGED_MODEL_PILOT';RequestedKvCache='q8_0';ExecutableSha256=('a'*64)}}
        $proofStore=New-AdaptiveCampaignStore $proofRoot $proofIdentity
        $proofDir=Join-Path $proofRoot "owned-server-logs/$nonce"
        $null=[IO.Directory]::CreateDirectory($proofDir)
        $proofReceipt=Join-Path $proofDir 'session.json'
        Write-AdaptiveAtomicBytes $proofReceipt (Get-AdaptiveJsonBytes @{Schema=1;State='STOPPED';ManifestDigest=$digest;Cache='q8_0';Port=11436;ExecutableSha256=('a'*64);JobEmptyVerified=$true})
        Set-AdaptiveOwnershipJournal $proofStore OWNED_INTENT $candidate $probe -SessionNonce $nonce
        function Get-CimInstance {param($ClassName);@{Name='ollama.exe';ProcessId=999}}
        Assert-Throws {Repair-AdaptiveOfflineProbeJournals $proofRoot} 'foreign server blocks unproven recovery'
        $proof=@{Stopped=$true;JobEmptyVerified=$true;Nonce=$nonce;Receipt=$proofReceipt;ManifestDigest=$digest;Cache='q8_0';Port=11436;ExecutableSha256=('a'*64)}
        $wrongProof=@{}+$proof;$wrongProof.Nonce='f'*32
        Assert-Throws {Repair-AdaptiveOfflineProbeJournals $proofRoot -VerifiedStoppedSession $wrongProof} 'different session proof rejected'
        Repair-AdaptiveOfflineProbeJournals $proofRoot -VerifiedStoppedSession $proof
        Assert-Equal (Read-AdaptiveStageJson $proofStore.Journal).State 'CLEARED' 'exact job proof permits safe independent server coexistence'
    }
    & {
        $dead=@{Process=@{HasExited=$true};Wrapper=@{HasExited=$false};Stopped=$false}
        $alive=@{Process=@{HasExited=$false};Wrapper=@{HasExited=$false};Stopped=$false}
        Assert-Equal (Test-AdaptiveOwnedExitFailure $dead 'SERVER: owned process no longer verified.') $true 'observed owned exit recoverable'
        Assert-Equal (Test-AdaptiveOwnedExitFailure $dead 'RUNTIME: SERVER: owned process exited.; cleanup failed: SERVER: owned process no longer verified.') $true 'preserved first error recoverable'
        Assert-Equal (Test-AdaptiveOwnedExitFailure $alive 'SERVER: owned process no longer verified.') $false 'live ambiguous process never restarted'
        Assert-Equal (Test-AdaptiveOwnedExitFailure $dead 'SERVER: private listener ownership or address changed.') $false 'listener identity failure not retried'
        Assert-Equal (Test-AdaptiveOwnedExitFailure $dead 'RAM_EMERGENCY: request cancelled.') $false 'RAM emergency not retried'
        & {
            function Assert-AdaptiveOwnedServer {param($Session)}
            function Invoke-AdaptiveOwnedServerRequest { @{Data=@{version='0.40.21'}} }
            $until=[datetime]::UtcNow.AddMinutes(4)
            Assert-Equal (Test-AdaptiveOwnedRestartFailure $alive 'HTTP_TIMEOUT: bounded request timed out.' $until {3GB}) $false 'healthy API timeout never restarts'
            Assert-Equal (Test-AdaptiveOwnedRestartFailure $alive 'SERVER: owned runner exited.' $until {3GB}) $false 'unproven runner exit never restarts'
            $alive.RunnerExitObserved=$true
            Assert-Equal (Test-AdaptiveOwnedRestartFailure $alive 'SERVER: owned runner exited.' $until {3GB}) $true 'observed owned runner exit allows bounded restart'
            $alive.Remove('RunnerExitObserved')
            function Invoke-AdaptiveOwnedServerRequest {throw 'HTTP_TIMEOUT: bounded request timed out.'}
            Assert-Equal (Test-AdaptiveOwnedRestartFailure $alive 'RUNTIME: HTTP_TIMEOUT: bounded request timed out.; cleanup failed: HTTP_TIMEOUT: bounded request timed out.' $until {3GB}) $true 'independent health timeout confirms unresponsive owned server'
            Assert-Equal (Test-AdaptiveOwnedRestartFailure $alive 'TIME_BUDGET: campaign deadline reached.' $until {3GB}) $false 'deadline never restarts'
            Assert-Equal (Test-AdaptiveOwnedRestartFailure $alive 'HTTP_TIMEOUT: bounded request timed out.' $until {512MB}) $false 'low RAM never restarts'
            function Invoke-AdaptiveOwnedServerRequest {throw 'SERVER: private listener ownership or address changed.'}
            Assert-Equal (Test-AdaptiveOwnedRestartFailure $alive 'HTTP_TIMEOUT: bounded request timed out.' $until {3GB}) $false 'health identity failure never restarts'
        }
        $script:probeAttempts=0;$script:probeRestarts=0
        $sessionFixture=@{Process=@{HasExited=$true};Wrapper=@{HasExited=$false};Stopped=$false;Version='fixture';Cache='q8_0';ManifestDigest=('b'*64);ModelsDirectory=$root;ExecutableSha256=('a'*64)}
        $state=@{Session=$sessionFixture;Restarts=0}
        function Stop-AdaptiveOwnedServer {param($Session);$Session.Stopped=$true}
        function Repair-AdaptiveOfflineServerReceipts {param($BenchmarkRoot)}
        function Repair-AdaptiveOfflineProbeJournals {param($BenchmarkRoot,$VerifiedStoppedSession)}
        function Assert-AdaptiveNoOutstandingOwnership {param($Root)}
        function Assert-AdaptiveOwnedServer {param($Session)}
        $measure={$script:probeAttempts++;if($script:probeAttempts -eq 1){throw 'SERVER: owned process exited.'};'measured'}
        $restart={$script:probeRestarts++;@{Process=@{HasExited=$false};Wrapper=@{HasExited=$false};Stopped=$false;Version='fixture';Cache='q8_0';ManifestDigest=('b'*64);ModelsDirectory=$root;ExecutableSha256=('a'*64)}}
        Assert-Equal (Invoke-AdaptiveRestartablePrivateProbe $state $root ([datetime]::UtcNow.AddMinutes(4)) $measure $restart -OwnedProbeFreeBytes {3GB}) 'measured' 'owned exit retry'
        Assert-Equal $state.Restarts 1 'shared restart budget consumed'
        Assert-Equal $script:probeAttempts 2 'only interrupted probe repeated'
        $state.Session.Process.HasExited=$true
        Assert-Throws {Invoke-AdaptiveRestartablePrivateProbe $state $root ([datetime]::UtcNow.AddMinutes(4)) {throw 'SERVER: owned process exited.'} $restart -OwnedProbeFreeBytes {3GB}} 'second exit fails closed'
        Assert-Equal $script:probeRestarts 1 'no repeated server restarts'
    }
    Assert-Equal $env:OLLAMA_HOST $envBefore 'parent environment unchanged'
    $digest='a'*64
    $sample=@{Status='OK';EffectiveProfile=@{Status='VERIFIED'}}
    $summary=@{Protocol='3.8';Coverage='SINGLE_PRIVATE_STAGED_MODEL_PILOT';Completed=$true;TraversalFinished=$true
        Candidates=@(@{Name='benchmark-model:latest';Digest=$digest;DeferredProbes=0})
        Qualifications=@(@{Name='benchmark-model:latest';Digest=$digest;Status='BELOW_PERFORMANCE_FLOOR';StopReason='BELOW_PERFORMANCE_FLOOR'
            Prune=$true;QualityEligible=$false;Measurements=@($sample);Screen=@{Context=2048;AllProbesConfirmed=$true;ProbeCount=1;MaximumObservedRate=4.5}})}
    Assert-Equal (Get-AdaptivePrivatePilotRejection $summary $digest).State 'REJECTED' 'confirmed low speed eviction decision'
    $sample.EffectiveProfile.Status='UNVERIFIED'
    Assert-Equal ($null -eq (Get-AdaptivePrivatePilotRejection $summary $digest)) $true 'unknown cache never authorizes rejection'
    $sample.EffectiveProfile.Status='VERIFIED';$summary.Qualifications[0].QualityEligible=$true
    Assert-Equal ($null -eq (Get-AdaptivePrivatePilotRejection $summary $digest)) $true 'pending quality retained'
    $summary.Qualifications[0].QualityEligible=$false;$summary.Completed=$false
    Assert-Equal ($null -eq (Get-AdaptivePrivatePilotRejection $summary $digest)) $true 'incomplete campaign retained'
    $summary.Completed=$true;$summary.Qualifications[0].Screen.MaximumObservedRate=5
    Assert-Equal ($null -eq (Get-AdaptivePrivatePilotRejection $summary $digest)) $true 'floor is strict less than five'
    # Exercise real nested task-wait scope without HTTP or an Ollama install.
    # The mock deliberately binds Guard/Session/file variables to reproduce
    # the downstream dynamic shadowing from the real integration failure.
    & {
        function Assert-AdaptiveOwnedServer {param($Session);$script:ownedGuardAssertions++}
        function Invoke-AdaptiveLocalRequest {
            param($Path,$Body,$TimeoutSeconds,$DeadlineUtc,[scriptblock]$Guard,$GenerationWallBudgetSec,$Port)
            $Session=@{Wrapper=@{HasExited=$true}}
            $file='foreign'
            $completion=[Threading.Tasks.TaskCompletionSource[string]]::new()
            $completion.SetResult('transport-ok')
            $cancel=[Threading.CancellationTokenSource]::new()
            try {
                $value=Wait-AdaptiveHttpTask $completion.Task $cancel $Guard
                @{Data=@{version=$value}}
            }finally{$cancel.Dispose()}
        }
        $script:ownedGuardAssertions=0
        $script:ownedGuardCalls=0
        $stdout=Join-Path $root 'stdout.log';$stderr=Join-Path $root 'stderr.log'
        [IO.File]::WriteAllText($stdout,'fixture');[IO.File]::WriteAllText($stderr,'fixture')
        $fakeJob=[pscustomobject]@{}
        $fakeJob|Add-Member -MemberType ScriptMethod -Name Contains -Value {param($Process);$true}
        $ownedSession=@{Wrapper=@{HasExited=$false};Process=@{HasExited=$false};Job=$fakeJob;Port=11435;Stdout=$stdout;Stderr=$stderr}
        $until=[datetime]::UtcNow.AddMinutes(1)
        $value=Invoke-AdaptiveOwnedServerRequest $ownedSession '/api/version' $null 15 $until {$script:ownedGuardCalls++}
        Assert-Equal $value.Data.version 'transport-ok' 'nested transport returns exact result'
        Assert-Equal $script:ownedGuardCalls 1 'caller safety guard called once, not recursively'
        Assert-Equal $script:ownedGuardAssertions 2 'owned server asserted before and after transport'
        $value=Invoke-AdaptiveOwnedServerRequest $ownedSession '/api/version' $null 15 $until
        Assert-Equal $value.Data.version 'transport-ok' 'null guard still checks ownership'
        Assert-Equal $script:ownedGuardCalls 1 'no stale guard reused'
        $failure=$null
        try{Invoke-AdaptiveOwnedServerRequest $ownedSession '/api/version' $null 15 $until {throw 'fixture emergency RAM'}|Out-Null}catch{$failure=$_.Exception.Message}
        Assert-Equal $failure 'fixture emergency RAM' 'caller safety failure propagated'
        $ownedSession.Wrapper.HasExited=$true
        $failure=$null
        try{Invoke-AdaptiveOwnedServerRequest $ownedSession '/api/version' $null 15 $until {$script:ownedGuardCalls++}|Out-Null}catch{$failure=$_.Exception.Message}
        Assert-Equal $failure 'SERVER: owned process exited.' 'exited process remains blocked'
        Assert-Equal $script:ownedGuardCalls 1 'no caller guard after lost ownership'
    }
    if ($IsWindows) {
        Initialize-AdaptiveOwnedJob
        $namedNonce=[guid]::NewGuid().ToString('N')
        Assert-Equal ([AdaptiveBenchmark.OwnedJob]::IsAbsent($namedNonce)) $true 'new named job absent'
        $namedJob=[AdaptiveBenchmark.OwnedJob]::new($namedNonce)
        try {
            Assert-Equal ([AdaptiveBenchmark.OwnedJob]::IsAbsent($namedNonce)) $false 'live named job detected'
            Assert-Throws { [AdaptiveBenchmark.OwnedJob]::new($namedNonce) } 'existing named job cannot be adopted'
        } finally {$namedJob.Dispose()}
        Assert-Equal ([AdaptiveBenchmark.OwnedJob]::IsAbsent($namedNonce)) $true 'closed empty named job absent'
        $job=[AdaptiveBenchmark.OwnedJob]::new()
        $process=$null
        try {
            $info=[Diagnostics.ProcessStartInfo]::new()
            $info.FileName=Join-Path $PSHOME 'pwsh.exe'
            $info.UseShellExecute=$false;$info.CreateNoWindow=$true
            foreach($arg in @('-NoProfile','-NonInteractive','-Command','Start-Sleep -Seconds 60')){$info.ArgumentList.Add($arg)}
            $process=[Diagnostics.Process]::Start($info)
            $job.Assign($process)
            Assert-Equal $job.Contains($process) $true 'exact process job membership'
            Assert-Equal ($job.ActiveCount() -ge 1) $true 'active process count'
            $receipt=@{Pid=$process.Id;StartedUtcTicks=$process.StartTime.ToUniversalTime().Ticks.ToString([cultureinfo]::InvariantCulture)}
            $roundTrip=ConvertFrom-AdaptiveJson ([Text.Encoding]::UTF8.GetString((Get-AdaptiveJsonBytes $receipt)))
            $hash=(Get-FileHash -LiteralPath $process.Path -Algorithm SHA256).Hash.ToLowerInvariant()
            Assert-AdaptiveOwnedChildIdentity $job $process $roundTrip $process.Path $hash
            $wrong=@{}+$roundTrip;$wrong.StartedUtcTicks='1'
            Assert-Throws {Assert-AdaptiveOwnedChildIdentity $job $process $wrong $process.Path $hash} 'reject wrong creation time'
            $wrong=@{}+$roundTrip;$wrong.Pid=$process.Id+1
            Assert-Throws {Assert-AdaptiveOwnedChildIdentity $job $process $wrong $process.Path $hash} 'reject wrong PID'
            Assert-Throws {Assert-AdaptiveOwnedChildIdentity $job $process $roundTrip $process.Path ('a'*64)} 'reject wrong executable hash'
            Assert-Throws {Assert-AdaptiveOwnedChildIdentity $job $process $roundTrip 'C:\foreign.exe' $hash} 'reject wrong executable path'
            $job.Dispose()
            Assert-Equal $process.WaitForExit(10000) $true 'kill on close stops owned process'
        } finally {
            $job.Dispose()
            if ($process) {if (!$process.HasExited) {$process.Kill()};$process.Dispose()}
        }
    }
} finally {Remove-Item -LiteralPath $root -Recurse -Force}
Write-Host 'Owned server environment and Windows job controls passed.'
