#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$RepositoryRoot,[Parameter(Mandatory)][string]$StateParent,[Parameter(Mandatory)][string]$OllamaExecutable)
$ErrorActionPreference='Stop'
if(!$IsWindows -or $env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or $PSVersionTable.PSVersion.ToString() -cne '7.6.10'){throw 'QWEN_4K: hosted Windows diagnostic only.'}
foreach($module in @('Policy','Metadata','Catalog','RemoteCatalog','SourceInventory','Hardware','Compression','Scheduler','Qualification','Transport','Advanced','Runtime','Checkpoint','Campaign','Functional','Heuristic','Reports','Download','PrivateStore','OwnedServer','PrivatePilot','PrivateQueue','PrivateBroker','PrivateQuality','AutoReview','AutoInputs')){
    . (Join-Path $RepositoryRoot "adaptive/$module.ps1")
}
$expected='a8b0c51577010a279d933d14c2a8ab4b268079d44c5c8830c0a93900f1827c67'
$receiptPath=Join-Path $env:RUNNER_TEMP 'qwen-q4-4096-reproduction.json'
$receipt=[ordered]@{Commit=$env:GITHUB_SHA;Scope='HOSTED_CPU_4K_DIAGNOSTIC_ONLY';ManifestDigest=$expected;Cache='q4_0';Context=4096;Status='NOT_RUN';CleanupVerified=$false}
$root=Assert-AdaptiveStagePath (Join-Path $StateParent 'ollama-benchmark-adaptive')
$deadline=[datetime]::UtcNow.AddMinutes(7)
$locks=$null;$session=$null
try{
    $locks=Enter-AdaptiveCampaignLocks $StateParent
    Assert-AdaptiveNoOutstandingOwnership $root
    $queues=@(Get-ChildItem -LiteralPath (Join-Path $root 'private-queues') -Recurse -File -Filter queue-summary.json)
    if($queues.Count -ne 1 -or $queues[0].Length -gt 64MB){throw 'QWEN_4K: missing or invalid production queue.'}
    $queue=Get-Content -LiteralPath $queues[0].FullName -Raw|ConvertFrom-Json -AsHashtable
    $idPath=Join-Path $queues[0].DirectoryName 'identity.json'
    if((Get-FileHash -LiteralPath $idPath -Algorithm SHA256).Hash -ine $queue.Queue){throw 'QWEN_4K: queue identity changed.'}
    $identity=Read-AdaptiveStageJson $idPath
    $matching=@($queue.Candidates|Where-Object {$_.Name -ceq 'qwen2.5:0.5b' -and $_.Digest -ceq $expected -and $_.SelectionDecision.Status -ceq 'SELECTION_CANDIDATE' -and $_.Quantization -ceq 'Q4_K_M'})
    if($matching.Count -ne 1){throw 'QWEN_4K: exact previously failing manifest not admitted.'}
    $row=$matching[0]
    $testProfile=@($row.ScreeningProfiles|Where-Object Cache -ceq 'q4_0')
    if($testProfile.Count -ne 1){throw 'QWEN_4K: missing production 2K Q4 screening receipt.'}
    $screen=Get-AdaptivePrivateQueueProfileEvidence $root $testProfile[0] $expected $queue.Queue
    if($screen.EvaluationStage -cne 'SCREENING_2K' -or @($screen.Qualifications).Count -ne 1){throw 'QWEN_4K: wrong screening evidence.'}
    $seed=$screen.Qualifications[0].Screen.BestSettings
    if(!$seed -or $seed.Context -ne 2048 -or !$screen.Qualifications[0].Screen.Decision.RateEvidenceValid){throw 'QWEN_4K: unverified seed.'}
    # Match the normal 4K transition from the current runner's measured winner.
    # The previous run did not preserve the original exact options or raw error.
    $probe=New-AdaptiveProbe 'context-4096' $seed.Gpu $seed.Threads 4096 $seed.Batch $seed.UseMMap $seed.DraftNumPredict
    $receipt.SeedCampaign=$testProfile[0].Campaign;$receipt.SeedSummarySha256=$testProfile[0].SummarySha256
    $receipt.Probe=$probe
    $protected=$identity.ProtectedModelsDirectory
    $null=Assert-AdaptiveSeparateStorePath $root $protected
    $offline={param($models) Test-AdaptivePrivatePilotOffline $root 11435 -IgnorePreferredListener}
    if(!(& $offline $null)){throw 'QWEN_4K: unresolved prior server.'}
    $promotion=Invoke-AdaptivePrivateStorePromotion $root $expected $protected $deadline $offline
    if($promotion.Status -cne 'PRIVATE_STORE_PREPARED_NOT_RUNTIME_VERIFIED'){throw 'QWEN_4K: warm verified model unavailable.'}
    $session=Start-AdaptiveOwnedServer $root $expected $protected $OllamaExecutable $deadline -Cache q4_0 -Port 11435
    $request={param($path,$body,$timeout,$until,$guard,$wallBudget=0) Invoke-AdaptiveOwnedServerRequest $session $path $body $timeout $until $guard $wallBudget}
    $catalog=Get-AdaptiveInstalledPilotCatalog $deadline -Request $request
    $local=$catalog.Candidates[0]
    if($catalog.Candidates.Count -ne 1 -or $local.Digest -cne $expected -or $local.Quantization -cne 'Q4_K_M' -or $local.Status -cne 'PENDING'){throw 'QWEN_4K: installed identity mismatch.'}
    $hardware=Get-AdaptivePilotHardware
    $pilotIdentity=Read-AdaptiveStageJson (Join-Path $root "$($testProfile[0].Campaign)/identity.json")
    if($pilotIdentity.RuntimeProfile.ExecutableSha256 -cne $session.ExecutableSha256 -or $pilotIdentity.OllamaVersion -cne $session.Version){throw 'QWEN_4K: runtime identity changed.'}
    $diagIdentity=[ordered]@{}
    foreach($key in $pilotIdentity.Keys){$diagIdentity[$key]=$pilotIdentity[$key]}
    $diagIdentity.Diagnostic='QWEN_Q4_4K_REPRO_V1'
    $store=New-AdaptiveCampaignStore $root $diagIdentity
    $admit={param($candidate,$probe)
        $buffer=Get-AdaptiveContextBufferEstimate $candidate $probe.Context
        if(!$buffer){return @{Status='METADATA_REQUIRED'}}
        $disk=Get-AdaptiveDiskBytes $root
        Get-AdaptiveHardwareAdmission $candidate @{TotalRamBytes=$hardware.RamBytes;AvailableRamBytes=(Get-AdaptivePhysicalFreeBytes);ModelDiskFreeBytes=$disk;ReportDiskFreeBytes=$disk;SharedDiskVolume=$true;DedicatedVerified=$false;DedicatedShared=$true} $buffer.Bytes
    }
    $journal={param($state,$candidate,$probe) Set-AdaptiveOwnershipJournal $store $state $candidate $probe -SessionNonce $session.Nonce}
    $start={param($candidate,$probe) New-AdaptiveLogCursor $session}
    $verify={param($candidate,$probe,$cursor) Get-AdaptiveRunnerLaunchEvidence (Read-AdaptiveFreshLog $session $cursor) q4_0 -Probe $probe}
    $once={Invoke-AdaptiveRuntimeProbe $local $probe $deadline $admit $journal -Request $request -ProfileStart $start -ProfileVerify $verify}
    $state=@{GenerationRetries=0}
    $first=& $once
    $result=Invoke-AdaptiveGenerationRetry $first $state $local $probe $deadline {
        Assert-AdaptiveNoOutstandingOwnership $root
        Assert-AdaptiveOwnedServer $session
    } $once
    $decision=Get-AdaptiveContextDecision $probe $result
    $receipt.Status=$result.Status;$receipt.Reason=$result.Reason;$receipt.Diagnostic=$result.GenerationDiagnostic
    $receipt.Retry=$result.GenerationRetry;$receipt.EffectiveProfile=$result.EffectiveProfile
    $receipt.Samples=@($result.Samples);$receipt.RateEvidenceValid=$decision.RateEvidenceValid
    $receipt.RetrievalPassed=$result.RetrievalPassed;$receipt.MemoryObservation=$result.MemoryObservation
    if($result.Status -cne 'OK' -or $result.EffectiveProfile.Status -cne 'VERIFIED' -or $result.EffectiveProfile.EffectiveKvCache -cne 'q4_0' -or !$decision.RateEvidenceValid){throw 'QWEN_4K: verified generation not reproduced successfully.'}
    $receipt.Status='VERIFIED_GENERATION_4K'
} catch {
    $receipt.ErrorSha256=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($_.Exception.Message))
    throw
} finally {
    try{
        if($session){Stop-AdaptiveOwnedServer $session}
        Assert-AdaptiveNoOutstandingOwnership $root
        $receipt.CleanupVerified=(Test-AdaptivePrivatePilotOffline $root 11435 -IgnorePreferredListener)
        if(!$receipt.CleanupVerified){throw 'QWEN_4K: cleanup not verified.'}
    } finally {
        $receipt|ConvertTo-Json -Depth 12|Set-Content -LiteralPath $receiptPath -Encoding utf8
        if($locks){foreach($lock in $locks){$lock.Dispose()}}
    }
}
