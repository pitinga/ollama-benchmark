#requires -Version 7.7
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OllamaExecutable)
$ErrorActionPreference='Stop'
if (!$IsWindows -or $env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or
    $PSVersionTable.PSVersion.ToString() -cne '7.7.0') {throw 'REAL_CI: dedicated hosted Windows validation only.'}
$repository=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
foreach($module in @('Policy','Metadata','Catalog','RemoteCatalog','Hardware','Compression','Scheduler','Qualification','Transport','Advanced','Runtime','Checkpoint','Campaign','Functional','Heuristic','Reports','Download','PrivateStore','OwnedServer','PrivatePilot','PrivateQueue','PrivateBroker','PrivateQuality','AutoReview','AutoInputs')) {
    . (Join-Path $repository "adaptive/$module.ps1")
}
$root=Assert-AdaptiveStagePath (Join-Path $env:RUNNER_TEMP ("ollama-real-ci-"+[guid]::NewGuid().ToString('N'))) -MayNotExist
$null=[IO.Directory]::CreateDirectory($root)
$protected=if($env:OLLAMA_MODELS){$env:OLLAMA_MODELS}else{Join-Path $HOME '.ollama/models'}
$protected=[IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($protected))
$null=Assert-AdaptiveSeparateStorePath $root $protected
$deadline=[datetime]::UtcNow.AddMinutes(9)
$port=11435
$exe=Assert-AdaptiveStagePath $OllamaExecutable
$locks=Enter-AdaptiveCampaignLocks (Join-Path $root 'locks')
$session=$null
$passed=$false
try {
    Assert-AdaptiveNoOutstandingOwnership $root
    if (!(Test-AdaptivePrivatePilotOffline $root $port)){throw 'REAL_CI: occupied server or outstanding ownership.'}
    $hardware=Get-AdaptivePilotHardware
    $disk=Get-AdaptiveDiskBytes $root
    $inventory=[ordered]@{TotalRamBytes=$hardware.RamBytes;AvailableRamBytes=(Get-AdaptivePhysicalFreeBytes)
        ModelDiskFreeBytes=$disk;ReportDiskFreeBytes=$disk;SharedDiskVolume=$true;DedicatedVerified=$false;DedicatedShared=$true}
    # A deliberately narrow fixture, not a claim of exhaustive discovery.
    $family='smollm2';$tag='135m-instruct-q2_K'
    $realDiscoveryFixture=@{SchemaVersion=1;Method='official-html-links-v1';Coverage='SINGLE_CI_FIXTURE_ONLY'
        Candidates=@(@{Family=$family;Tag=$tag;Name="$($family):$tag"})}
    # Exercise the actual automatic-input path, not a test-only bypass.
    $legacyReview=Get-AdaptiveKnownBootstrapReview
    $inputIdentity=[ordered]@{Schema=1;Policy='REAL_CI_AUTOMATIC_INPUTS';TotalRamBytes=$hardware.RamBytes}
    $inputRefs=Get-AdaptiveAutomaticQueueInputs $root $inputIdentity $deadline -Discover {param($until);$realDiscoveryFixture}
    $catalog=Read-AdaptiveRemoteCatalog $inputRefs.Catalog.Path $inputRefs.Catalog.Sha256 '0.40.21'
    $candidate=$catalog.Candidates[0]
    $metadata=[ordered]@{Schema=1;Stage='REMOTE_METADATA';Commit=$env:GITHUB_SHA;Name=$candidate.Name
        Status=$candidate.Status;MetadataIssue=$candidate.MetadataIssue;Digest=$candidate.Digest
        ConfigDigest=$candidate.ConfigDigest;SizeBytes=$candidate.SizeBytes;Quantization=$candidate.Quantization
        ParametersB=$candidate.ParametersB;Format=$candidate.ModelFormat;CapabilityEvidence=$candidate.CapabilityEvidence}
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-ci-diagnostics.json') (Get-AdaptiveJsonBytes $metadata)
    $metadata|ConvertTo-Json -Compress
    if ($catalog.Candidates.Count -ne 1 -or $candidate.Digest -cne $legacyReview.ManifestDigest -or
        $candidate.ConfigDigest -cne $legacyReview.ConfigDigest -or $candidate.Status -cne 'REMOTE_REVIEW_REQUIRED' -or
        $candidate.Quantization -cne 'Q2_K' -or $candidate.SizeBytes -le 0 -or $candidate.SizeBytes -gt 256MB) {
        throw "REAL_CI: remote metadata rejected ($($candidate.Status); $($candidate.MetadataIssue); $($candidate.CapabilityEvidence))."
    }
    $catalogHash=$inputRefs.Catalog.Sha256
    $reviews=Read-AdaptiveStageJson $inputRefs.Review.Path
    if (@($reviews.Reviews).Count -ne 1 -or $reviews.Outcomes[0].Status -cne 'AUTO_REVIEWED'){throw "REAL_CI: automatic admission $($reviews.Outcomes[0].Status)"}
    $review=$reviews.Reviews[0]
    $manifest=Get-AdaptiveRegistryManifest $family $tag $deadline -IncludeRaw
    if ($manifest.Digest -cne $candidate.Digest){throw 'REAL_CI: model manifest changed.'}
    $staged=Invoke-AdaptiveStagedDownload $candidate $manifest.RawBytes $review $inventory $review.ContextBufferBytes $root $deadline
    if ($staged.Status -cne 'STAGED_NOT_INSTALLED'){throw "REAL_CI: staging $($staged.Status)"}
    $offline={param($models) Test-AdaptivePrivatePilotOffline $root $port}
    $promotion=Invoke-AdaptivePrivateStorePromotion $root $manifest.Digest $protected $deadline $offline
    if ($promotion.Status -cne 'PRIVATE_STORE_PREPARED_NOT_RUNTIME_VERIFIED'){throw "REAL_CI: promotion $($promotion.Status)"}
    Assert-AdaptiveAutomaticReviewStore $root $manifest.Digest $review $deadline
    Write-Host 'REAL_CI: staging, promotion and automatic review verified; starting owned server.'
    $cacheResults=[Collections.Generic.List[object]]::new()
    $sampleDiagnostics=[Collections.Generic.List[object]]::new()
    $layout=Get-AdaptivePrivateStoreLayout $root $manifest.Digest
    foreach($cache in @('q8_0','q4_0')){
    # Use the same on-disk store for both launches, including actual cache
    # artifacts written by the first server. No synthetic tree cleanup.
    $promotion=Invoke-AdaptivePrivateStorePromotion $root $manifest.Digest $protected $deadline $offline
    if ($promotion.Status -cne 'PRIVATE_STORE_PREPARED_NOT_RUNTIME_VERIFIED'){throw 'REAL_CI: warm promotion failed.'}
    $session=Start-AdaptiveOwnedServer $root $manifest.Digest $protected $exe $deadline -Cache $cache -Port $port
    Write-Host 'REAL_CI: owned server identity and private inventory verified.'
    $request={param($path,$body,$timeout,$until,$guard,$wallBudget=0)
        Invoke-AdaptiveOwnedServerRequest $session $path $body $timeout $until $guard $wallBudget}
    $installed=Get-AdaptiveInstalledPilotCatalog $deadline -Request $request
    $local=$installed.Candidates[0]
    Write-Host 'REAL_CI: installed catalog acquired; validating geometry.'
    if ($installed.Candidates.Count -ne 1 -or $local.Digest -cne $manifest.Digest -or $local.Quantization -cne 'Q2_K'){throw 'REAL_CI: installed identity mismatch.'}
    $estimate=Get-AdaptiveContextBufferEstimate $local 2048
    if (!$estimate -or $estimate.Bytes -gt $review.ContextBufferBytes){throw 'REAL_CI: runtime geometry differs from review.'}
    $probe=New-AdaptiveProbe 'real-ci-cpu-2k' 0 ([math]::Min(4,$hardware.LogicalCpus)) 2048 64
    $source=@(Get-ChildItem (Join-Path $repository 'adaptive') -File|Where-Object Extension -in @('.ps1','.cs')|Sort-Object Name|ForEach-Object {
        [ordered]@{Name=$_.Name;Hash=(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash}})
    $source+=@([ordered]@{Name='real-ci';Hash=(Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash})
    $identity=[ordered]@{Protocol='3.8';Hardware=$hardware;OllamaVersion=$session.Version;CatalogSha256=$catalogHash
        SourceSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $source));Workload=(Get-AdaptivePolicy)
        RuntimeProfile=@{Mode='HOSTED_REAL_CPU_SMOKE_ONLY';RequestedKvCache=$cache;ExecutableSha256=$session.ExecutableSha256}
        ManifestDigest=$manifest.Digest}
    $store=New-AdaptiveCampaignStore $root $identity
    $admit={param($c,$p)
        $buffer=Get-AdaptiveContextBufferEstimate $c $p.Context
        if (!$buffer){return @{Status='METADATA_REQUIRED'}}
        $observed=[ordered]@{TotalRamBytes=$hardware.RamBytes;AvailableRamBytes=(Get-AdaptivePhysicalFreeBytes)
            ModelDiskFreeBytes=(Get-AdaptiveDiskBytes $root);ReportDiskFreeBytes=(Get-AdaptiveDiskBytes $root)
            SharedDiskVolume=$true;DedicatedVerified=$false;DedicatedShared=$true}
        Get-AdaptiveHardwareAdmission $c $observed $buffer.Bytes}
    $journal={param($state,$c,$p) Set-AdaptiveOwnershipJournal $store $state $c $p -SessionNonce $session.Nonce}
    $profileStart={param($c,$p) New-AdaptiveLogCursor $session}
    $profileVerify={param($c,$p,$cursor) Get-AdaptiveRunnerLaunchEvidence (Read-AdaptiveFreshLog $session $cursor) $cache -Probe $p}
    $measure={param($c,$p)
        Invoke-AdaptiveRuntimeProbe $c $p $deadline $admit $journal -Request $request -ProfileStart $profileStart -ProfileVerify $profileVerify}
    Write-Host 'REAL_CI: starting real CPU runtime probe.'
    $result=Invoke-AdaptiveCheckpointedProbe $store $local $probe $measure
    [ordered]@{Stage='RUNTIME_PROBE';Status=$result.Status;ProfileStatus=$result.EffectiveProfile.Status;
        EffectiveKvCache=$result.EffectiveProfile.EffectiveKvCache;FlashAttention=$result.EffectiveProfile.FlashAttention;
        SampleCount=@($result.Samples).Count;Admission=$result.Admission.Status}|ConvertTo-Json -Compress
    $sampleDiagnostics.Add([ordered]@{Cache=$cache;Status=$result.Status;Profile=$result.EffectiveProfile;Samples=@($result.Samples)
        ExpectedInputTokens=$probe.InputTarget;ExpectedOutputTokens=$probe.OutputTarget;Workload=(Get-AdaptivePolicy).PerformanceWorkload})
    # Always publish the actual failed sample diagnostics as well as success.
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-sample-diagnostics.json') (Get-AdaptiveJsonBytes $sampleDiagnostics.ToArray()) -Replace
    # A tiny model may stop before 64 tokens. Preserve actual sample status;
    # do not loosen the qualification policy or count invalid samples as OK.
    if ($result.Status -cnotin @('OK','INVALID_SAMPLE') -or $result.EffectiveProfile.Status -cne 'VERIFIED' -or $result.EffectiveProfile.EffectiveKvCache -cne $cache -or
        @($result.Samples).Count -ne 2 -or @($result.Samples|Where-Object {$_.OutputTokens -le 0 -or $_.Rate -le 0}).Count -or !@($result.Samples|Where-Object Status -ceq 'OK').Count){
        throw "REAL_CI: no verified real CPU inference ($($result.Status))."
    }
    $decision=Get-AdaptiveContextDecision $probe $result
    $resumed=Invoke-AdaptiveCheckpointedProbe $store $local $probe {throw 'REAL_CI: completed checkpoint was not reused.'}
    if ((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $result)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $resumed))){
        throw 'REAL_CI: checkpoint content changed.'
    }
    if ((Read-AdaptiveStageJson $store.Journal).State -cne 'CLEARED'){throw 'REAL_CI: runner ownership not cleared.'}
    $running=(Invoke-AdaptiveOwnedServerRequest $session '/api/ps' $null 15 $deadline).Data.models
    if (@($running).Count){throw 'REAL_CI: runner not unloaded.'}
    Stop-AdaptiveOwnedServer $session
    $session=$null
    if (!(Test-AdaptivePrivatePilotOffline $root $port)){throw 'REAL_CI: server not confirmed stopped.'}
    if ((Get-AdaptivePhysicalFreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes){throw 'REAL_CI: RAM reserve not recovered.'}
    # Capture actual derived paths before the next launch; no contents,
    # model data or sensitive paths are included in the diagnostic receipt.
    $storeEntries=@(Get-ChildItem -LiteralPath $layout.ModelsDirectory -Force -Recurse|ForEach-Object {
        [IO.Path]::GetRelativePath($layout.ModelsDirectory,$_.FullName)
    })
    $cacheResults.Add([ordered]@{Cache=$cache;Status=$result.Status;EffectiveCache=$result.EffectiveProfile.EffectiveKvCache
        ValidSamples=@($result.Samples|Where-Object Status -ceq 'OK').Count;CheckpointReused=$true;ServerStopped=$true;StoreEntries=$storeEntries})
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-cache-transition.json') (Get-AdaptiveJsonBytes $cacheResults.ToArray()) -Replace
    Assert-AdaptivePrivateStoreTree $layout $manifest
    if ((Get-FileHash -LiteralPath $layout.Manifest -Algorithm SHA256).Hash -ine $manifest.Digest){throw 'REAL_CI: manifest changed across cache profiles.'}
    Write-Host "REAL_CI: cache $cache measured and stopped; same store verified."
    }
    if ($cacheResults.Count -ne 2){throw 'REAL_CI: both cache profiles required.'}
    $receipt=[ordered]@{Schema=1;Status='REAL_CPU_INTEGRATION_PASSED';Scope='HOSTED_2K_ONLY';Commit=$env:GITHUB_SHA
        Model=$candidate.Name;ManifestDigest=$manifest.Digest;Quantization=$local.Quantization;OllamaVersion='0.40.21'
        PowerShell=$PSVersionTable.PSVersion.ToString();RequestedContext=2048;RequestedGpuLayers=0
        EffectiveKvCache=$result.EffectiveProfile.EffectiveKvCache;FlashAttention=$result.EffectiveProfile.FlashAttention
        MeasurementStatus=$result.Status;QualificationStatus=$decision.Status;ContextQualified=$decision.ContextQualified
        Samples=@($result.Samples|ForEach-Object { @{Status=$_.Status;Tokens=$_.OutputTokens;Rate=$_.Rate;PromptRate=$_.PromptRate}})
        CheckpointReused=$true;ServerStopped=$true;MinFreeRamBytes=$result.MinFreeRamBytes;CacheTransition=$cacheResults.ToArray()}
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-ci-receipt.json') (Get-AdaptiveJsonBytes $receipt)
    $receipt|ConvertTo-Json -Depth 8
    $passed=$true
} finally {
    try {if($session){Stop-AdaptiveOwnedServer $session;$session=$null}}
    finally {foreach($lock in $locks){$lock.Dispose()}}
    # The disposable hosted VM owns its entire scratch tree. Preserve failed
    # evidence until runner teardown; only remove this exact successful root.
    if ($passed -and (Test-AdaptivePrivatePilotOffline $root $port)){
        $safe=Assert-AdaptiveStagePath $root
        if ([IO.Path]::GetFileName($safe) -match '^ollama-real-ci-[a-f0-9]{32}$' -and
            [IO.Path]::GetDirectoryName($safe) -ieq [IO.Path]::GetFullPath($env:RUNNER_TEMP)){
            Remove-Item -LiteralPath $safe -Recurse -Force -ErrorAction Stop
        }else{throw 'REAL_CI: unexpected cleanup root.'}
    }
}
