#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OllamaExecutable,[string]$IncompatibleOllamaExecutable,[string]$CrashRoot,[string]$CrashCampaign,[ValidateSet('START_INTENT','WRAPPER_ASSIGNED','CHILD_IDENTIFIED')][string]$CrashStage)
$ErrorActionPreference='Stop'
if (!$IsWindows -or $env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or
    $PSVersionTable.PSVersion.ToString() -cne '7.6.10') {throw 'REAL_CI: dedicated hosted Windows validation only.'}
$repository=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
foreach($module in @('Policy','Metadata','Catalog','RemoteCatalog','Hardware','Compression','Scheduler','Qualification','Transport','Advanced','Runtime','Checkpoint','Campaign','Functional','Heuristic','Reports','Download','PrivateStore','OwnedServer','PrivatePilot','PrivateQueue','PrivateBroker','PrivateQuality','AutoReview','AutoInputs')) {
    . (Join-Path $repository "adaptive/$module.ps1")
}
$frontierPolicy=Get-AdaptiveFrontierPolicy
# Deliberately crash only an isolated child of this hosted integration test.
# This path uses production launch, locks, journal, load and inventory checks.
if ($CrashRoot -or $CrashCampaign){
    $workerRoot=Assert-AdaptiveStagePath $CrashRoot
    if ([IO.Path]::GetDirectoryName($workerRoot) -ine [IO.Path]::GetFullPath($env:RUNNER_TEMP) -or
        [IO.Path]::GetFileName($workerRoot) -cnotmatch '^ollama-real-ci-[a-f0-9]{32}$' -or
        $CrashCampaign -cnotmatch '^[a-f0-9]{64}$'){throw 'REAL_CI: invalid crash worker scope.'}
    $workerLocks=Enter-AdaptiveCampaignLocks (Join-Path $workerRoot 'locks')
    $workerSession=$null
    try {
        $workerIdentity=Read-AdaptiveStageJson (Join-Path $workerRoot "$CrashCampaign/identity.json")
        $workerStore=New-AdaptiveCampaignStore $workerRoot $workerIdentity
        if ($workerStore.IdentityHash -cne $CrashCampaign -or $workerIdentity.Mode -cne 'PRIVATE_STAGED_MODEL_PILOT'){throw 'REAL_CI: crash worker identity mismatch.'}
        $workerProtected=if($env:OLLAMA_MODELS){$env:OLLAMA_MODELS}else{Join-Path $HOME '.ollama/models'}
        $workerProtected=[IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($workerProtected))
        $workerDeadline=[datetime]::UtcNow.AddMinutes(3)
        if ($CrashStage){
            $startupMarker=Join-Path $workerRoot 'startup-crash-ready.json'
            $startupFault={param($phase,$owned)
                if ($phase -cne $CrashStage){return}
                $observedProcesses=@(foreach($proc in @($owned.Wrapper,$owned.Process)){
                    if (!$proc){continue}
                    if (!$owned.Job.Contains($proc)){throw 'REAL_CI: startup process outside private job.'}
                    @{Pid=$proc.Id;StartedUtcTicks=$proc.StartTime.ToUniversalTime().Ticks.ToString([cultureinfo]::InvariantCulture)}
                })
                Write-AdaptiveAtomicBytes $startupMarker (Get-AdaptiveJsonBytes @{Phase=$phase;ParentPid=$PID;Nonce=$owned.Nonce;Port=$owned.Port;Processes=$observedProcesses})
                Start-Sleep -Seconds 45
                throw 'REAL_CI: startup crash controller did not terminate worker.'
            }
            $workerSession=Start-AdaptiveOwnedServer $workerRoot $workerIdentity.ManifestDigest $workerProtected $OllamaExecutable $workerDeadline -CpuOnly -Cache $workerIdentity.RuntimeProfile.RequestedKvCache -StartupObserver $startupFault
            throw 'REAL_CI: startup crash marker not reached.'
        }
        $workerSession=Start-AdaptiveOwnedServer $workerRoot $workerIdentity.ManifestDigest $workerProtected $OllamaExecutable $workerDeadline -CpuOnly -Cache $workerIdentity.RuntimeProfile.RequestedKvCache
        $workerCandidate=@{Name=$workerSession.ModelName;Digest=$workerIdentity.ManifestDigest}
        $workerProbe=New-AdaptiveProbe 'real-ci-interrupted-minimum' 0 ([math]::Min(4,$workerIdentity.Hardware.LogicalCpus)) $frontierPolicy.MinimumContext 0 -Frontier
        $script:AdaptiveOperationLogPath=Join-Path $workerRoot 'crash-operational.jsonl'
        Write-AdaptiveOperationalEvent 'PROBE_STARTED' @{Campaign=$workerStore.IdentityHash;Digest=$workerCandidate.Digest;Probe=$workerProbe.Id}
        Set-AdaptiveOwnershipJournal $workerStore OWNED_INTENT $workerCandidate $workerProbe -SessionNonce $workerSession.Nonce
        $workerPayload=@{model=$workerCandidate.Name;prompt='';options=(Get-AdaptiveRuntimeOptions $workerProbe $workerProbe.OutputTarget);stream=$false;keep_alive='5m'}
        if ('thinking' -cin @($workerSession.Show.capabilities)){$workerPayload.think=$false}
        $workerCursor=New-AdaptiveLogCursor $workerSession
        $workerLoaded=Invoke-AdaptiveOwnedServerRequest $workerSession '/api/generate' $workerPayload 180 $workerDeadline
        if ($workerLoaded.Data.done -ne $true){throw 'REAL_CI: worker load not acknowledged.'}
        $workerRunner=Get-AdaptiveOwnedRunner (Invoke-AdaptiveOwnedServerRequest $workerSession '/api/ps' $null 15 $workerDeadline) $workerCandidate
        $workerEffective=Get-AdaptiveRunnerLaunchEvidence (Read-AdaptiveFreshLog $workerSession $workerCursor) $workerIdentity.RuntimeProfile.RequestedKvCache -Probe $workerProbe
        Assert-AdaptiveRunnerProfile $workerRunner $workerProbe -EffectiveProfile $workerEffective
        Write-AdaptiveOperationalEvent 'RUNNER_LOADED' @{Campaign=$workerStore.IdentityHash;Digest=$workerCandidate.Digest;Probe=$workerProbe.Id}
        # Record live runner process identities from the actual private job.
        # The controller waits on exact handles, not process names or reused PIDs.
        $workerChildren=@(foreach($childInfo in Get-CimInstance Win32_Process -ErrorAction Stop|Where-Object ParentProcessId -eq $workerSession.Process.Id){
            $childProcess=Get-Process -Id $childInfo.ProcessId -ErrorAction Stop
            try {
                if (!$workerSession.Job.Contains($childProcess)){throw 'REAL_CI: runner outside owned job.'}
                @{Pid=$childProcess.Id;StartedUtcTicks=$childProcess.StartTime.ToUniversalTime().Ticks.ToString([cultureinfo]::InvariantCulture)}
            } finally {$childProcess.Dispose()}
        })
        if (!$workerChildren.Count){throw 'REAL_CI: no live runner child identified.'}
        Write-AdaptiveAtomicBytes (Join-Path $workerRoot 'crash-ready.json') (Get-AdaptiveJsonBytes @{ParentPid=$PID;Nonce=$workerSession.Nonce;Port=$workerSession.Port
            ServerPid=$workerSession.Process.Id;WrapperPid=$workerSession.Wrapper.Id;Campaign=$CrashCampaign;Probe=$workerProbe.Id;RunnerLoaded=$true;RunnerChildren=$workerChildren})
        # The controller kills this exact parent; timeout is a failing test.
        Start-Sleep -Seconds 45
        throw 'REAL_CI: crash controller did not terminate worker.'
    } finally {
        try {if($workerSession){Stop-AdaptiveOwnedServer $workerSession}}
        finally {foreach($workerLock in $workerLocks){$workerLock.Dispose()}}
    }
    exit 42
}
$root=Assert-AdaptiveStagePath (Join-Path $env:RUNNER_TEMP ("ollama-real-ci-"+[guid]::NewGuid().ToString('N'))) -MayNotExist
$null=[IO.Directory]::CreateDirectory($root)
$protected=if($env:OLLAMA_MODELS){$env:OLLAMA_MODELS}else{Join-Path $HOME '.ollama/models'}
$protected=[IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($protected))
$null=Assert-AdaptiveSeparateStorePath $root $protected
$deadline=[datetime]::UtcNow.AddMinutes(13)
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
    $family='smollm2';$tag='135m-instruct-q2_K';$siblingTag='135m-instruct-q4_K_M'
    $realDiscoveryFixture=@{SchemaVersion=1;Source='https://ollama.com/library';Method='official-html-links-v1';Coverage='TWO_CI_FIXTURES_ONLY'
        Candidates=@(@{Family=$family;Tag=$tag;Name="$($family):$tag"},@{Family=$family;Tag=$siblingTag;Name="$($family):$siblingTag"})}
    # Exercise the actual automatic-input path, not a test-only bypass.
    $legacyReview=Get-AdaptiveKnownBootstrapReview
    $inputIdentity=[ordered]@{Schema=1;Policy='REAL_CI_AUTOMATIC_INPUTS';TotalRamBytes=$hardware.RamBytes}
    $inputRefs=Get-AdaptiveAutomaticQueueInputs $root $inputIdentity $deadline -Discover {param($until);$realDiscoveryFixture} -Enrich {
        param($discovery,$until,$priorNames)
        Get-AdaptiveRemoteCatalog $discovery '0.40.21' $until 1 -PriorAttemptedNames $priorNames -SkipPriorAttempted -AllowCapabilityPreflight
    }
    $catalog=Read-AdaptiveRemoteCatalog $inputRefs.Catalog.Path $inputRefs.Catalog.Sha256 '0.40.21'
    $candidate=$catalog.Candidates|Where-Object {$_.Name -ceq "$($family):$tag"}
    $metadata=[ordered]@{Schema=1;Stage='REMOTE_METADATA';Commit=$env:GITHUB_SHA;Name=$candidate.Name
        Status=$candidate.Status;MetadataIssue=$candidate.MetadataIssue;Digest=$candidate.Digest
        ConfigDigest=$candidate.ConfigDigest;SizeBytes=$candidate.SizeBytes;Quantization=$candidate.Quantization
        ParametersB=$candidate.ParametersB;Format=$candidate.ModelFormat;CapabilityEvidence=$candidate.CapabilityEvidence}
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-ci-diagnostics.json') (Get-AdaptiveJsonBytes $metadata)
    $metadata|ConvertTo-Json -Compress
    if ($catalog.Candidates.Count -ne 2 -or $candidate.Digest -cne $legacyReview.ManifestDigest -or
        $candidate.ConfigDigest -cne $legacyReview.ConfigDigest -or $candidate.Status -cne 'REMOTE_REVIEW_REQUIRED' -or
        $candidate.Quantization -cne 'Q2_K' -or $candidate.SizeBytes -le 0 -or $candidate.SizeBytes -gt 256MB) {
        throw "REAL_CI: remote metadata rejected ($($candidate.Status); $($candidate.MetadataIssue); $($candidate.CapabilityEvidence))."
    }
    $catalogHash=$inputRefs.Catalog.Sha256
    $reviews=Read-AdaptiveStageJson $inputRefs.Review.Path
    if (@($reviews.Reviews).Count -ne 1 -or $reviews.Outcomes[0].Status -cne 'AUTO_REVIEWED'){throw "REAL_CI: automatic admission $($reviews.Outcomes[0].Status); stage=$($reviews.Outcomes[0].ReviewIssue); type=$($reviews.Outcomes[0].ErrorType); errorHash=$($reviews.Outcomes[0].ErrorSha256)"}
    $review=$reviews.Reviews[0]
    if ($candidate.CapabilityEvidence -cne 'LOCAL_SHOW_REQUIRED' -or $null -ne $candidate.TextGeneration -or
        $review.CapabilityPreflight -cne 'LOCAL_SHOW_REQUIRED' -or $review.ConfigDigest -cne $candidate.ConfigDigest){throw 'REAL_CI: provisional legacy path not exercised.'}
    $manifest=Get-AdaptiveRegistryManifest $family $tag $deadline -IncludeRaw
    if ($manifest.Digest -cne $candidate.Digest){throw 'REAL_CI: model manifest changed.'}
    $lowDisk=Invoke-AdaptiveStagedDownload $candidate $manifest.RawBytes $review $inventory $review.ContextBufferBytes $root $deadline -DiskFreeBytes {0L} -Fetch {throw 'REAL_CI: disk denial attempted a transfer.'}
    if ($lowDisk.Status -cne 'DISK_ADMISSION_DEFERRED' -or
        [IO.File]::Exists((Join-Path $root 'download-staging/ledger.json'))){
        throw 'REAL_CI: expected low-disk deferral without a transfer attempt.'
    }
    # Abort after the first real weight chunk has been written. Keep the
    # production transfer, disk/RAM guards, ownership journal and retry path.
    $interruptFetch={
        param($familyName,$item,$destination,$until,$productionGuard)
        if ($item.MediaType -cne 'application/vnd.ollama.image.model'){
            Receive-AdaptivePinnedBlob $familyName $item $destination $until $productionGuard
            return
        }
        $progress=@{FirstWriteBytes=0L}
        $interruptGuard={
            param([long]$upcoming=0)
            & $productionGuard $upcoming
            if ($upcoming -gt 0){
                if ($progress.FirstWriteBytes -gt 0){throw 'REAL_CI_INJECTED_STREAM_INTERRUPTION'}
                $progress.FirstWriteBytes=$upcoming
            }
        }
        Receive-AdaptivePinnedBlob $familyName $item $destination $until $interruptGuard
    }
    try {
        $null=Invoke-AdaptiveStagedDownload $candidate $manifest.RawBytes $review $inventory $review.ContextBufferBytes $root $deadline -Fetch $interruptFetch
        throw 'REAL_CI: expected weight transfer interruption.'
    } catch {
        if ($_.Exception.Message -cne 'REAL_CI_INJECTED_STREAM_INTERRUPTION'){throw}
    }
    $stageDir=Join-Path $root "download-staging/$($manifest.Digest)"
    $interruption=Read-AdaptiveStageJson (Join-Path $stageDir 'transfer-intent.json')
    if ($interruption.State -cne 'CLEARED' -or $interruption.BlobDigest -cne $review.ModelBlobDigest -or
        $interruption.RemovedPartialBytes -le 0 -or $interruption.RemovedPartialBytes -ge $interruption.MaximumBytes -or
        [IO.File]::Exists((Join-Path $stageDir $interruption.TemporaryName)) -or
        [IO.File]::Exists((Join-Path $stageDir "sha256-$($interruption.BlobDigest)")) -or
        [IO.File]::Exists((Join-Path $stageDir 'staged.json'))){
        throw 'REAL_CI: incomplete transfer was not correctly recorded and cleared.'
    }
    $staged=Invoke-AdaptiveStagedDownload $candidate $manifest.RawBytes $review $inventory $review.ContextBufferBytes $root $deadline
    if ($staged.Status -cne 'STAGED_NOT_INSTALLED'){throw "REAL_CI: staging $($staged.Status)"}
    # Real, digest-verified cold transfer followed by a warm staging retry.
    # Fail the test if the retry attempts any network transfer or charges
    # the ledger again. The production path verifies each existing blob.
    $ledgerPath=Join-Path $root 'download-staging/ledger.json'
    $ledgerHash=(Get-FileHash -LiteralPath $ledgerPath -Algorithm SHA256).Hash
    # Change one byte of the small configuration in this disposable CI
    # staging directory. Restore the exact bytes before promotion.
    $configPath=Assert-AdaptiveStagePath (Join-Path $stageDir "sha256-$($candidate.ConfigDigest)")
    if ([IO.FileInfo]::new($configPath).Length -gt 1MB){throw 'REAL_CI: oversized config fixture.'}
    $originalConfig=[IO.File]::ReadAllBytes($configPath)
    if ((Get-AdaptiveSha256 $originalConfig) -cne $candidate.ConfigDigest){throw 'REAL_CI: config fixture digest changed.'}
    $badConfig=[byte[]]$originalConfig.Clone()
    $badConfig[0]=$badConfig[0] -bxor 1
    try {
        [IO.File]::WriteAllBytes($configPath,$badConfig)
        try {
            $null=Invoke-AdaptiveStagedDownload $candidate $manifest.RawBytes $review $inventory $review.ContextBufferBytes $root $deadline -Fetch {throw 'REAL_CI: unexpected network transfer.'}
            throw 'REAL_CI: corrupted staging was accepted.'
        } catch {
            if ($_.Exception.Message -cne 'DOWNLOAD: corrupt existing staged blob; preserve for review.'){throw}
        }
        if ((Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash -ine (Get-AdaptiveSha256 $badConfig)){throw 'REAL_CI: corrupt config was silently replaced.'}
    } finally {
        [IO.File]::WriteAllBytes($configPath,$originalConfig)
    }
    $warm=Invoke-AdaptiveStagedDownload $candidate $manifest.RawBytes $review $inventory $review.ContextBufferBytes $root $deadline -Fetch {throw 'REAL_CI: warm staging attempted network transfer.'}
    if ($warm.Status -cne 'STAGED_NOT_INSTALLED' -or $warm.NetworkPlannedBytes -ne 0 -or
        $warm.CumulativeAttemptedBytes -ne $staged.CumulativeAttemptedBytes -or
        (Get-FileHash -LiteralPath $ledgerPath -Algorithm SHA256).Hash -cne $ledgerHash){
        throw 'REAL_CI: warm staging changed transfer evidence.'
    }
    $warmStageEvidence=[ordered]@{ManifestDigest=$manifest.Digest;SimulatedLowDiskStatus=$lowDisk.Status;CorruptConfigRejected=$true;InterruptedPartialBytes=$interruption.RemovedPartialBytes;RetryPlannedBytes=$staged.NetworkPlannedBytes;WarmNetworkBytes=$warm.NetworkPlannedBytes;LedgerUnchanged=$true}
    Write-Host 'REAL_CI: real warm staging verified without another network transfer.'
    # Independently review a real second manifest sharing metadata layers.
    # Never use the Q2 review or score to admit its Q4 sibling.
    $secondaryInputs=Get-AdaptiveAutomaticQueueInputs $root $inputIdentity $deadline -PrefetchNext -AlternateBatches -Discover {throw 'REAL_CI: second batch repeated discovery.'} -Enrich {
        param($discovery,$until,$priorNames)
        Get-AdaptiveRemoteCatalog $discovery '0.40.21' $until 1 -PriorAttemptedNames $priorNames -SkipPriorAttempted -AllowCapabilityPreflight
    }
    if ($secondaryInputs.BatchRole -cne 'NEXT'){throw 'REAL_CI: independent second batch was not selected.'}
    $siblingCatalog=Read-AdaptiveRemoteCatalog $secondaryInputs.Catalog.Path $secondaryInputs.Catalog.Sha256 '0.40.21'
    $sibling=$siblingCatalog.Candidates|Where-Object {$_.Name -ceq "$($family):$siblingTag"}
    if ($sibling.SizeBytes -le 0 -or $sibling.SizeBytes -gt 128MB -or $sibling.Quantization -cne 'Q4_K_M' -or
        $sibling.Digest -cnotmatch '^fd3168509652[a-f0-9]{52}$'){throw 'REAL_CI: unexpected second registry fixture.'}
    $siblingReviews=Read-AdaptiveStageJson $secondaryInputs.Review.Path
    if ($siblingReviews.Reviews.Count -ne 1){throw 'REAL_CI: second fixture requires independent review.'}
    $siblingReview=$siblingReviews.Reviews[0]
    $siblingManifest=Get-AdaptiveRegistryManifest $family $siblingTag $deadline -IncludeRaw
    $siblingStage=Invoke-AdaptiveStagedDownload $sibling $siblingManifest.RawBytes $siblingReview $inventory $siblingReview.ContextBufferBytes $root $deadline
    $sharedBytes=0L
    foreach($descriptor in $siblingStage.Descriptors){
        if ($descriptor.Digest -cin @($warm.Descriptors|ForEach-Object {$_.Digest})){$sharedBytes+=$descriptor.Bytes}
    }
    if ($siblingStage.Status -cne 'STAGED_NOT_INSTALLED' -or $sharedBytes -le 0 -or
        $siblingStage.LocalReusedBytes -ne $sharedBytes -or $siblingStage.NetworkPlannedBytes -le 0 -or
        $siblingStage.NetworkPlannedBytes+$sharedBytes -ne $siblingStage.Bytes -or
        $siblingStage.CumulativeAttemptedBytes-$warm.CumulativeAttemptedBytes -ne $siblingStage.NetworkPlannedBytes){
        throw 'REAL_CI: cross-manifest reuse or transfer accounting mismatch.'
    }
    $warmStageEvidence.SecondManifestDigest=$sibling.Digest
    $warmStageEvidence.CrossManifestReusedBytes=$sharedBytes
    $warmStageEvidence.SecondNetworkPlannedBytes=$siblingStage.NetworkPlannedBytes
    $primaryAgain=Get-AdaptiveAutomaticQueueInputs $root $inputIdentity $deadline -AlternateBatches -Discover {throw 'REAL_CI: primary resume repeated discovery.'}
    if ($primaryAgain.BatchRole -cne 'PRIMARY' -or $primaryAgain.Review.Sha256 -cne $inputRefs.Review.Sha256 -or
        $primaryAgain.Catalog.Sha256 -cne $inputRefs.Catalog.Sha256){throw 'REAL_CI: original batch changed on resume.'}
    $offline={param($models) Test-AdaptivePrivatePilotOffline $root $port}
    $layout=Get-AdaptivePrivateStoreLayout $root $manifest.Digest
    try {
        $null=Invoke-AdaptivePrivateStorePromotion $root $manifest.Digest $protected $deadline $offline -MoveBlob {
            param($from,$to)
            [IO.File]::Move($from,$to,$false)
            throw 'REAL_CI_INJECTED_PROMOTION_INTERRUPTION'
        }
        throw 'REAL_CI: expected promotion interruption.'
    } catch {
        if ($_.Exception.Message -cne 'REAL_CI_INJECTED_PROMOTION_INTERRUPTION'){throw}
    }
    $moved=@(Get-ChildItem -LiteralPath $layout.Blobs -File)
    if ($moved.Count -ne 1 -or [IO.File]::Exists($layout.Manifest) -or
        (Read-AdaptiveStageJson (Join-Path $stageDir 'promotion.json')).State -cne 'INTENT'){
        throw 'REAL_CI: interrupted promotion must leave one owned blob and an unpublished manifest.'
    }
    $movedHash=(Get-FileHash -LiteralPath $moved[0].FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($moved[0].Name -cne "sha256-$movedHash"){throw 'REAL_CI: interrupted promotion changed blob content.'}
    $promotion=Invoke-AdaptivePrivateStorePromotion $root $manifest.Digest $protected $deadline $offline
    if ($promotion.Status -cne 'PRIVATE_STORE_PREPARED_NOT_RUNTIME_VERIFIED'){throw "REAL_CI: promotion $($promotion.Status)"}
    if ((Get-FileHash -LiteralPath $moved[0].FullName -Algorithm SHA256).Hash -ine $movedHash){
        throw 'REAL_CI: promotion retry changed previously verified blob.'
    }
    $warmStageEvidence.RecoveredPromotionBlobSha256=$movedHash
    # Without a verified queue retention decision the model is protected.
    $retained=Invoke-AdaptivePrivateStoreEviction $root $manifest.Digest $protected $deadline $offline
    if ($retained.Status -cne 'PRIVATE_STORE_PROTECTED' -or
        (Get-FileHash -LiteralPath $layout.Manifest -Algorithm SHA256).Hash -ine $manifest.Digest -or
        (Get-FileHash -LiteralPath $moved[0].FullName -Algorithm SHA256).Hash -ine $movedHash){
        throw 'REAL_CI: retention check changed a protected model.'
    }
    $warmStageEvidence.ProtectedStatus=$retained.Status
    # The second manifest is an isolated negative generation fixture as
    # well as a storage fixture; it must never acquire a performance score.
    $siblingPromotion=Invoke-AdaptivePrivateStorePromotion $root $sibling.Digest $protected $deadline $offline
    if ($siblingPromotion.Status -cne 'PRIVATE_STORE_PREPARED_NOT_RUNTIME_VERIFIED'){throw 'REAL_CI: second promotion failed.'}
    Assert-AdaptiveAutomaticReviewStore $root $sibling.Digest $siblingReview $deadline
    $session=Start-AdaptiveOwnedServer $root $sibling.Digest $protected $exe $deadline -CpuOnly -Cache q8_0 -Port $port
    $negativeRequests=@{Count=0}
    $siblingRequest={param($path,$body,$timeout,$until,$guard,$wallBudget=0)
        # Deliberately malformed options only on the first real generation,
        # never on the inventory, load or unload request. The real server
        # must return HTTP 400; no response or measurement is mocked.
        if ($path -ceq '/api/generate' -and $body.prompt -and $body.stream -eq $true){
            $negativeRequests['Count']++
            $badBody=$body.Clone();$badBody.options='not-an-options-object'
            return (Invoke-AdaptiveOwnedServerRequest $session $path $badBody $timeout $until $guard $wallBudget)
        }
        Invoke-AdaptiveOwnedServerRequest $session $path $body $timeout $until $guard $wallBudget
    }
    $failureCatalog=Get-AdaptiveInstalledPilotCatalog $deadline -Request $siblingRequest -Frontier
    $failureCandidate=$failureCatalog.Candidates[0]
    if ($failureCatalog.Candidates.Count -ne 1 -or $failureCandidate.Digest -cne $sibling.Digest -or
        $failureCandidate.Quantization -cne 'Q4_K_M'){throw 'REAL_CI: wrong failure fixture identity.'}
    $failureSource=(Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $failureIdentity=[ordered]@{Protocol='3.8';Hardware=$hardware;OllamaVersion=$session.Version
        CatalogSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $failureCatalog));SourceSha256=$failureSource;Workload=(Get-AdaptivePolicy -Frontier);Methodology=$frontierPolicy.Methodology;PolicySha256=$frontierPolicy.PolicySha256
        RuntimeProfile=@{Mode='PRIVATE_STAGED_MODEL_PILOT';RequestedKvCache='q8_0';ExecutableSha256=$session.ExecutableSha256}
        ManifestDigest=$sibling.Digest;ModelsDirectory=$session.ModelsDirectory;Mode='PRIVATE_STAGED_MODEL_PILOT'}
    $failureStore=New-AdaptiveCampaignStore $root $failureIdentity
    $failureProbe=New-AdaptiveProbe 'real-ci-http-failure' 0 ([math]::Min(4,$hardware.LogicalCpus)) $frontierPolicy.MinimumContext 0 -Frontier
    $failureAdmit={param($c,$p)
        $estimate=Get-AdaptiveContextBufferEstimate $c $p.Context
        $reviewedEstimate=Get-AdaptiveReviewedContextBufferEstimate $siblingReview $p.Context
        if (!$estimate -or !$reviewedEstimate -or $estimate.Bytes -gt $reviewedEstimate.Bytes){throw 'REAL_CI: failure fixture geometry differs from review at requested context.'}
        $available=@{TotalRamBytes=$hardware.RamBytes;AvailableRamBytes=(Get-AdaptivePhysicalFreeBytes)
            ModelDiskFreeBytes=(Get-AdaptiveDiskBytes $root);ReportDiskFreeBytes=(Get-AdaptiveDiskBytes $root)
            SharedDiskVolume=$true;DedicatedVerified=$false;DedicatedShared=$true}
        Get-AdaptiveHardwareAdmission $c $available $estimate.Bytes
    }
    $failureJournal={param($state,$c,$p) Set-AdaptiveOwnershipJournal $failureStore $state $c $p -SessionNonce $session.Nonce}
    $failureProfileStart={param($c,$p) New-AdaptiveLogCursor $session}
    $failureProfileVerify={param($c,$p,$cursor) Get-AdaptiveRunnerLaunchEvidence (Read-AdaptiveFreshLog $session $cursor) q8_0 -Probe $p}
    $failureMeasure={param($c,$p)
        Invoke-AdaptiveRuntimeProbe $c $p $deadline $failureAdmit $failureJournal -Request $siblingRequest -ProfileStart $failureProfileStart -ProfileVerify $failureProfileVerify
    }
    $failureResult=Invoke-AdaptiveCheckpointedProbe $failureStore $failureCandidate $failureProbe $failureMeasure
    # Persist pre-failure evidence before enforcing the same real HTTP gate.
    $negativeDiagnostic=[ordered]@{Stage='NEGATIVE_GENERATION';ManifestDigest=$sibling.Digest;CpuOnly=$session.CpuOnly;Status=$failureResult.Status;Reason=$failureResult.Reason
        MalformedRequests=$negativeRequests['Count'];RuntimeGpuBytes=$failureResult.RuntimeGpuBytes;RuntimeReportedGpuBytes=$failureResult.RuntimeReportedGpuBytes;RuntimeBytes=$failureResult.RuntimeBytes;Samples=@($failureResult.Samples).Count
        CpuAmxEvidence=$failureResult.EffectiveProfile.CpuAmxEvidence}
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-phase4.json') (Get-AdaptiveJsonBytes $negativeDiagnostic)
    $negativeDiagnostic|ConvertTo-Json -Compress -Depth 8|Write-Host
    if ($negativeRequests['Count'] -ne 1 -or $failureResult.Status -cne 'GENERATION_ERROR_DEFERRED' -or $failureResult.Reason -cne 'HTTP_ERROR: 400 from /api/generate' -or
        @($failureResult.Samples).Count -ne 0 -or (Get-AdaptiveContextDecision $failureProbe $failureResult).Prune -or
        @(Get-ChildItem -LiteralPath (Join-Path $failureStore.Directory 'probes') -Filter '*.json' -File).Count -or
        (Read-AdaptiveStageJson $failureStore.Journal).State -cne 'CLEARED' -or
        @((Invoke-AdaptiveOwnedServerRequest $session '/api/ps' $null 15 $deadline).Data.models).Count){
        throw "REAL_CI: negative real generation did not isolate correctly (status=$($failureResult.Status), reason=$($failureResult.Reason), malformedRequests=$($negativeRequests['Count']), gpuBytes=$($failureResult.RuntimeGpuBytes), totalBytes=$($failureResult.RuntimeBytes))."
    }
    Stop-AdaptiveOwnedServer $session;$session=$null
    if (!(Test-AdaptivePrivatePilotOffline $root $port)){throw 'REAL_CI: failed candidate server not offline.'}
    $failureEvidence=[ordered]@{FailedManifest=$sibling.Digest;Status=$failureResult.Status;Reason=$failureResult.Reason
        CheckpointWritten=$false;Samples=0;MalformedRequests=$negativeRequests['Count'];CpuOnly=$true;OwnedRunnerCleared=$true;ServerStopped=$true;FollowingManifest=$manifest.Digest;FollowingValidSamples=0
        PlacementEvidence=$negativeDiagnostic}
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-phase4.json') (Get-AdaptiveJsonBytes $failureEvidence) -Replace
    Write-Host 'REAL_CI: real HTTP 400 isolated; next independently reviewed candidate will measure.'
    $evidenceDir=Join-Path $root 'ci-storage-fixtures'
    $decisionDir=Join-Path $root 'download-staging/retention-decisions'
    $null=[IO.Directory]::CreateDirectory($decisionDir)
    $null=[IO.Directory]::CreateDirectory($evidenceDir)
    $relativeEvidence="ci-storage-fixtures/$($sibling.Digest).json"
    $evidencePath=Join-Path $root $relativeEvidence
    $evidenceBytes=Get-AdaptiveJsonBytes @{ManifestDigest=$sibling.Digest;Purpose='STORAGE_AND_NEGATIVE_HTTP_FIXTURE';State='ABANDONED';Commit=$env:GITHUB_SHA}
    $evidenceSha=Get-AdaptiveSha256 $evidenceBytes
    Write-AdaptiveAtomicBytes $evidencePath $evidenceBytes
    Write-AdaptiveAtomicBytes (Join-Path $decisionDir "$($sibling.Digest).json") (Get-AdaptiveJsonBytes @{
        Schema=1;ManifestDigest=$sibling.Digest;Storage='PRIVATE_STAGING_ONLY';State='ABANDONED';Protected=$false
        PendingWork=$false;Resumable=$false;Noncompetitive=$false;LastUsedUtc=[datetime]::UtcNow.ToString('o')
        CheckpointPath=$relativeEvidence;CheckpointSha256=$evidenceSha})
    $siblingLayout=Get-AdaptivePrivateStoreLayout $root $sibling.Digest
    try {
        $null=Invoke-AdaptivePrivateStoreEviction $root $sibling.Digest $protected $deadline $offline -RemoveFile {
            param($path)
            if ($path -cne $siblingLayout.Manifest){throw 'REAL_CI: unexpected first eviction path.'}
            [IO.File]::Delete($path)
            throw 'REAL_CI_INJECTED_EVICTION_INTERRUPTION'
        }
        throw 'REAL_CI: expected interrupted eviction.'
    } catch {
        if ($_.Exception.Message -cne 'REAL_CI_INJECTED_EVICTION_INTERRUPTION'){throw}
    }
    if ([IO.File]::Exists($siblingLayout.Manifest) -or !(Get-ChildItem -LiteralPath $siblingLayout.Blobs -File)){
        throw 'REAL_CI: eviction must unpublish the manifest before removing weights.'
    }
    $evicted=Invoke-AdaptivePrivateStoreEviction $root $sibling.Digest $protected $deadline $offline
    if ($evicted.Status -cne 'PRIVATE_STORE_EVICTED' -or @(Get-ChildItem -LiteralPath $siblingLayout.Blobs -File).Count -or
        (Get-FileHash -LiteralPath $evidencePath -Algorithm SHA256).Hash -ine $evidenceSha -or
        (Get-FileHash -LiteralPath $layout.Manifest -Algorithm SHA256).Hash -ine $manifest.Digest){
        throw 'REAL_CI: resumed eviction changed protected content or left abandoned blobs.'
    }
    $warmStageEvidence.RecoveredEvictionManifest=$sibling.Digest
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
    $session=Start-AdaptiveOwnedServer $root $manifest.Digest $protected $exe $deadline -CpuOnly -Cache $cache -Port $port
    Write-Host 'REAL_CI: owned server identity and private inventory verified.'
    $request={param($path,$body,$timeout,$until,$guard,$wallBudget=0)
        Invoke-AdaptiveOwnedServerRequest $session $path $body $timeout $until $guard $wallBudget}
    $installed=Get-AdaptiveInstalledPilotCatalog $deadline -Request $request -Frontier
    $local=$installed.Candidates[0]
    Write-Host 'REAL_CI: installed catalog acquired; validating geometry.'
    if ($installed.Candidates.Count -ne 1 -or $local.Digest -cne $manifest.Digest -or $local.Quantization -cne 'Q2_K'){throw 'REAL_CI: installed identity mismatch.'}
    $probe=New-AdaptiveProbe 'real-ci-cpu-minimum' 0 ([math]::Min(4,$hardware.LogicalCpus)) $frontierPolicy.MinimumContext 0 -Frontier
    $estimate=Get-AdaptiveContextBufferEstimate $local $probe.Context
    $reviewedEstimate=Get-AdaptiveReviewedContextBufferEstimate $review $probe.Context
    if (!$estimate -or !$reviewedEstimate -or $estimate.Bytes -gt $reviewedEstimate.Bytes){throw 'REAL_CI: runtime geometry differs from review at requested context.'}
    $source=@(Get-ChildItem (Join-Path $repository 'adaptive') -File|Where-Object Extension -in @('.ps1','.cs')|Sort-Object Name|ForEach-Object {
        [ordered]@{Name=$_.Name;Hash=(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash}})
    $source+=@([ordered]@{Name='real-ci';Hash=(Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash})
    $identity=[ordered]@{Protocol='3.8';Hardware=$hardware;OllamaVersion=$session.Version;CatalogSha256=$catalogHash
        SourceSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $source));Workload=(Get-AdaptivePolicy -Frontier);Methodology=$frontierPolicy.Methodology;PolicySha256=$frontierPolicy.PolicySha256
        RuntimeProfile=@{Mode='PRIVATE_STAGED_MODEL_PILOT';RequestedKvCache=$cache;ExecutableSha256=$session.ExecutableSha256}
        ManifestDigest=$manifest.Digest;ModelsDirectory=$session.ModelsDirectory;Mode='PRIVATE_STAGED_MODEL_PILOT'}
    $store=New-AdaptiveCampaignStore $root $identity
    $admit={param($c,$p)
        $buffer=Get-AdaptiveContextBufferEstimate $c $p.Context
        $reviewedBuffer=Get-AdaptiveReviewedContextBufferEstimate $review $p.Context
        if (!$buffer -or !$reviewedBuffer -or $buffer.Bytes -gt $reviewedBuffer.Bytes){return @{Status='METADATA_REQUIRED'}}
        $observed=[ordered]@{TotalRamBytes=$hardware.RamBytes;AvailableRamBytes=(Get-AdaptivePhysicalFreeBytes)
            ModelDiskFreeBytes=(Get-AdaptiveDiskBytes $root);ReportDiskFreeBytes=(Get-AdaptiveDiskBytes $root)
            SharedDiskVolume=$true;DedicatedVerified=$false;DedicatedShared=$true}
        Get-AdaptiveHardwareAdmission $c $observed $buffer.Bytes}
    $journal={param($state,$c,$p) Set-AdaptiveOwnershipJournal $store $state $c $p -SessionNonce $session.Nonce}
    $profileStart={param($c,$p) New-AdaptiveLogCursor $session}
    $profileVerify={param($c,$p,$cursor) Get-AdaptiveRunnerLaunchEvidence (Read-AdaptiveFreshLog $session $cursor) $cache -Probe $p}
    $measure={param($c,$p)
        Invoke-AdaptiveRuntimeProbe $c $p $deadline $admit $journal -Request $request -ProfileStart $profileStart -ProfileVerify $profileVerify -EvaluateRetrieval:($cache -ceq 'q4_0')}
    Write-Host 'REAL_CI: starting real CPU runtime probe.'
    $result=Invoke-AdaptiveCheckpointedProbe $store $local $probe $measure
    [ordered]@{Stage='RUNTIME_PROBE';Status=$result.Status;ProfileStatus=$result.EffectiveProfile.Status;
        EffectiveKvCache=$result.EffectiveProfile.EffectiveKvCache;FlashAttention=$result.EffectiveProfile.FlashAttention;
        SampleCount=@($result.Samples).Count;Admission=$result.Admission.Status}|ConvertTo-Json -Compress
    $memory=$result.MemoryObservation
    $sampleDiagnostics.Add([ordered]@{Cache=$cache;Status=$result.Status;Profile=$result.EffectiveProfile;MemoryObservation=$memory;Samples=@($result.Samples)
        ExpectedInputTokens=$probe.InputTarget;ExpectedOutputTokens=$probe.OutputTarget;Workload=(Get-AdaptivePolicy).PerformanceWorkload})
    # Always publish the actual failed sample diagnostics as well as success.
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-sample-diagnostics.json') (Get-AdaptiveJsonBytes $sampleDiagnostics.ToArray()) -Replace
    # A tiny model may stop before the requested output tokens. Preserve actual sample status;
    # do not loosen the qualification policy or count invalid samples as OK.
    if ($result.Status -cnotin @('OK','INVALID_SAMPLE') -or $result.EffectiveProfile.Status -cne 'VERIFIED' -or $result.EffectiveProfile.EffectiveKvCache -cne $cache -or
        @($result.Samples).Count -ne $probe.Repeats -or @($result.Samples|Where-Object {$_.OutputTokens -le 0 -or $_.Rate -le 0}).Count -or !@($result.Samples|Where-Object Status -ceq 'OK').Count){
        throw "REAL_CI: no verified real CPU inference (status=$($result.Status), reason=$($result.Reason), gpuBytes=$($result.RuntimeGpuBytes), totalBytes=$($result.RuntimeBytes))."
    }
    if ($memory.Method -cne 'SYSTEM_FREE_RAM_SAMPLED_V1' -or $memory.CalibrationStatus -cne 'OBSERVED_NOT_CALIBRATED' -or
        $memory.EstimatedWorkloadRamBytes -le 0 -or $memory.EstimatedDedicatedCreditBytes -ne 0 -or
        $memory.BeforeLoadFreeBytes -lt (Get-AdaptivePolicy).ReserveRamBytes -or $memory.MinimumActiveFreeBytes -le 0 -or
        $memory.MinimumActiveFreeBytes -gt $memory.BeforeLoadFreeBytes -or $memory.AfterUnloadFreeBytes -lt (Get-AdaptivePolicy).ReserveRamBytes -or
        $memory.RunnerAllocationBytes -le 0 -or $memory.RunnerGpuAllocationBytes -ne 0 -or
        $memory.ObservedSystemFreeRamDropBytes -ne ($memory.BeforeLoadFreeBytes-$memory.MinimumActiveFreeBytes)){
        throw 'REAL_CI: missing or inconsistent real RAM observations.'
    }
    $decision=Get-AdaptiveContextDecision $probe $result
    if($cache -ceq 'q4_0'){
        $frontierProbe=$probe
        $frontierMeasurement=$result
        $frontierDecision=Get-AdaptiveContextDecision $frontierProbe $frontierMeasurement
        $frontierReceipt=[ordered]@{Methodology=$frontierPolicy.Methodology;PolicySha256=$frontierPolicy.PolicySha256;Scope='HOSTED_SINGLE_MINIMUM_CONFIGURATION_ONLY';ManifestDigest=$local.Digest;WeightQuantization=$local.Quantization;Cache=$cache;Probe=$frontierProbe;Measurement=$frontierMeasurement;RateEvidenceValid=$frontierDecision.RateEvidenceValid;ContextQualified=$frontierDecision.ContextQualified;FullPhaseA=$false;FullPhaseB=$false;FullPhaseC=$false}
        Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'frontier-real-minimum.json') (Get-AdaptiveJsonBytes $frontierReceipt) -Replace
        if($frontierMeasurement.EffectiveProfile.Status -cne 'VERIFIED' -or $frontierMeasurement.EffectiveProfile.EffectiveKvCache -cne 'q4_0' -or
            !$frontierDecision.RateEvidenceValid){throw 'REAL_CI: configured minimum frontier workload not verified.'}
        # A valid measured result can be slow or fail retrieval. Do not
        # require a tiny smoke fixture to qualify or manufacture a pass.
    }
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
        EstimatedWorkloadRamBytes=$memory.EstimatedWorkloadRamBytes;ObservedSystemFreeRamDropBytes=$memory.ObservedSystemFreeRamDropBytes
        RunnerAllocationBytes=$memory.RunnerAllocationBytes;RunnerGpuAllocationBytes=$memory.RunnerGpuAllocationBytes;RunnerReportedGpuAllocationBytes=$memory.RunnerReportedGpuAllocationBytes;GpuAccounting=$memory.GpuAccounting
        ValidSamples=@($result.Samples|Where-Object Status -ceq 'OK').Count;CheckpointReused=$true;ServerStopped=$true;StoreEntries=$storeEntries})
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-cache-transition.json') (Get-AdaptiveJsonBytes $cacheResults.ToArray()) -Replace
    Assert-AdaptivePrivateStoreTree $layout $manifest
    if ((Get-FileHash -LiteralPath $layout.Manifest -Algorithm SHA256).Hash -ine $manifest.Digest){throw 'REAL_CI: manifest changed across cache profiles.'}
    Write-Host "REAL_CI: cache $cache measured and stopped; same store verified."
    }
    if ($cacheResults.Count -ne 2){throw 'REAL_CI: both cache profiles required.'}
    $failureEvidence.FollowingValidSamples=0
    foreach($entry in $cacheResults){$failureEvidence.FollowingValidSamples+=$entry.ValidSamples}
    if ($failureEvidence.FailedManifest -ceq $failureEvidence.FollowingManifest -or $failureEvidence.FollowingValidSamples -le 0){throw 'REAL_CI: independent continuation missing.'}
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-phase4.json') (Get-AdaptiveJsonBytes $failureEvidence) -Replace
    # Preserve a real completed checkpoint and then abruptly terminate a
    # separate benchmark parent with an actual loaded private runner.
    $completedProbe=$probe
    $completedResult=$result
    $completedHash=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $completedResult)
    $completedKey=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes (Get-AdaptiveProbeCheckpointIdentity $store $local $completedProbe))
    $completedFile=Join-Path $store.Directory "probes/$completedKey.json"
    $completedFileHash=(Get-FileHash -LiteralPath $completedFile -Algorithm SHA256).Hash
    $crashCampaign=$store.IdentityHash
    $crashMarker=Join-Path $root 'crash-ready.json'
    $foreignJob=$null;$foreignProcess=$null;$foreignPort=0
    try {
                $foreignModels=Join-Path $root 'ci-foreign-models'
                $null=[IO.Directory]::CreateDirectory($foreignModels)
                $foreignPort=Select-AdaptivePrivatePort 11500
                $foreignInfo=[Diagnostics.ProcessStartInfo]::new()
                $foreignInfo.FileName=$exe;$foreignInfo.UseShellExecute=$false;$foreignInfo.CreateNoWindow=$true
                foreach($key in @($foreignInfo.Environment.Keys)){
                    if ($key -match '(?i)^(OLLAMA_|LLAMA_ARG_)' -or $key -match '(?i)^(HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY)$'){$null=$foreignInfo.Environment.Remove($key)}
                }
                $foreignEnvironment=Get-AdaptiveControlledServerEnvironment q8_0 $foreignModels -Port $foreignPort -CpuOnly
                foreach($key in $foreignEnvironment.Keys){$foreignInfo.Environment[$key]=$foreignEnvironment[$key]}
                $foreignInfo.ArgumentList.Add('serve')
                $foreignJob=[AdaptiveBenchmark.OwnedJob]::new()
                $foreignProcess=[Diagnostics.Process]::Start($foreignInfo)
                $foreignJob.Assign($foreignProcess)
                $foreignUntil=[datetime]::UtcNow.AddSeconds(45)
                while (!@(Get-AdaptivePrivatePortListeners $foreignPort).Count){
                    if ($foreignProcess.HasExited -or [datetime]::UtcNow -ge $foreignUntil){throw 'REAL_CI: independent Ollama startup failed.'}
                    Start-Sleep -Milliseconds 200
                }
                $foreignListeners=@(Get-AdaptivePrivatePortListeners $foreignPort)
                if (@($foreignListeners|Where-Object {$_.OwningProcess -ne $foreignProcess.Id -or $_.LocalAddress -cne '127.0.0.1'}).Count){throw 'REAL_CI: independent listener ownership mismatch.'}
                if ((Invoke-AdaptiveLocalRequest '/api/version' $null 5 ([datetime]::UtcNow.AddSeconds(8)) -Port $foreignPort).Data.version -cne '0.40.21'){throw 'REAL_CI: independent server not healthy.'}
    foreach($lock in $locks){$lock.Dispose()}
    $locks=@()
    $crashInfo=[Diagnostics.ProcessStartInfo]::new()
    $crashInfo.FileName=Join-Path $PSHOME 'pwsh.exe'
    $crashInfo.UseShellExecute=$false
    foreach($arg in @('-NoProfile','-NonInteractive','-File',$PSCommandPath,'-OllamaExecutable',$exe,'-CrashRoot',$root,'-CrashCampaign',$crashCampaign)){$crashInfo.ArgumentList.Add($arg)}
    $crashParent=[Diagnostics.Process]::Start($crashInfo)
    $crashServer=$null;$crashWrapper=$null
    $crashRunnerHandles=[Collections.Generic.List[object]]::new()
    try {
        $crashUntil=[datetime]::UtcNow.AddSeconds(100)
        while (![IO.File]::Exists($crashMarker)){
            if ($crashParent.HasExited -or [datetime]::UtcNow -ge $crashUntil){throw 'REAL_CI: crash worker did not reach loaded runner.'}
            Start-Sleep -Milliseconds 200
        }
        $crashEvidence=Read-AdaptiveStageJson $crashMarker
        if ($crashEvidence.ParentPid -ne $crashParent.Id -or $crashEvidence.Campaign -cne $crashCampaign -or
            $crashEvidence.Nonce -cnotmatch '^[a-f0-9]{32}$' -or $crashEvidence.RunnerLoaded -ne $true){throw 'REAL_CI: invalid crash worker evidence.'}
        $crashReceipt=Join-Path $root "owned-server-logs/$($crashEvidence.Nonce)/session.json"
        $crashRecord=Read-AdaptiveStageJson $crashReceipt
        if ($crashRecord.State -cne 'RUNNING_VERIFIED_INVENTORY' -or $crashRecord.Pid -ne $crashEvidence.ServerPid -or
            $crashRecord.WrapperPid -ne $crashEvidence.WrapperPid -or $crashRecord.Port -ne $crashEvidence.Port){throw 'REAL_CI: crash receipt mismatch.'}
        $crashServer=Get-Process -Id $crashRecord.Pid -ErrorAction Stop
        $crashWrapper=Get-Process -Id $crashRecord.WrapperPid -ErrorAction Stop
        if ($crashServer.StartTime.ToUniversalTime().ToString('o') -cne $crashRecord.StartedUtc -or
            $crashWrapper.StartTime.ToUniversalTime().Ticks.ToString([cultureinfo]::InvariantCulture) -cne $crashRecord.WrapperStartedUtcTicks){throw 'REAL_CI: crash process identity changed.'}
        if (!@($crashEvidence.RunnerChildren).Count){throw 'REAL_CI: no recorded runner child.'}
        foreach($childIdentity in $crashEvidence.RunnerChildren){
            $childHandle=Get-Process -Id $childIdentity.Pid -ErrorAction Stop
            $crashRunnerHandles.Add($childHandle)
            if ($childHandle.StartTime.ToUniversalTime().Ticks.ToString([cultureinfo]::InvariantCulture) -cne $childIdentity.StartedUtcTicks){throw 'REAL_CI: runner child identity changed.'}
        }
        $journalBefore=Get-FileHash -LiteralPath $store.Journal -Algorithm SHA256
        $receiptBefore=Get-FileHash -LiteralPath $crashReceipt -Algorithm SHA256
        if ((Read-AdaptiveStageJson $store.Journal).State -cne 'OWNED_INTENT'){throw 'REAL_CI: missing interrupted probe intent.'}
        # A real parent kill, not Stop-AdaptiveOwnedServer or graceful exit.
        $crashParent.Kill()
        if (!$crashParent.WaitForExit(10000) -or !$crashServer.WaitForExit(15000) -or !$crashWrapper.WaitForExit(15000)){
            throw 'REAL_CI: owned job survived abrupt parent termination.'
        }
        foreach($childHandle in $crashRunnerHandles){if (!$childHandle.WaitForExit(15000)){throw 'REAL_CI: runner child survived parent crash.'}}
        if (!(Wait-AdaptivePrivatePortRelease $crashRecord.Port 15)){throw 'REAL_CI: listener survived parent crash.'}
    } finally {
        if (!$crashParent.HasExited){$crashParent.Kill();$null=$crashParent.WaitForExit(10000)}
        if ($crashServer){$crashServer.Dispose()}
        if ($crashWrapper){$crashWrapper.Dispose()}
        foreach($childHandle in $crashRunnerHandles){$childHandle.Dispose()}
        $crashParent.Dispose()
    }
    $crashEvents=@(Get-Content -LiteralPath (Join-Path $root 'crash-operational.jsonl')|ForEach-Object {ConvertFrom-AdaptiveJson $_})
    if (($crashEvents.Event -join ',') -cne 'PROBE_STARTED,RUNNER_LOADED' -or
        @($crashEvents|Where-Object {$_.Fields.Campaign -cne $crashCampaign -or $_.Fields.Probe -cne $crashEvidence.Probe}).Count){
        throw 'REAL_CI: durable pre-crash log missing or mismatched.'
    }
    $failureEvidence.AbruptLogPreserved=$true
    $locks=Enter-AdaptiveCampaignLocks (Join-Path $root 'locks')
    # The independent Ollama is intentionally still running. Recovery must
    # use the exact named job, not global process absence.

    Repair-AdaptiveOfflineServerReceipts $root
    Repair-AdaptiveOfflineProbeJournals $root
    Assert-AdaptiveNoOutstandingOwnership $root
    $archivedReceipt=Join-Path $root "recovered-server-logs/$($crashEvidence.Nonce)/session.json"
    $archivedJournal=Join-Path $store.Directory "recovered-ownership-$($journalBefore.Hash.ToLowerInvariant()).json"
    if ((Get-FileHash -LiteralPath $archivedReceipt -Algorithm SHA256).Hash -cne $receiptBefore.Hash -or
        (Get-FileHash -LiteralPath $archivedJournal -Algorithm SHA256).Hash -cne $journalBefore.Hash){throw 'REAL_CI: crash evidence not preserved.'}
    $store=New-AdaptiveCampaignStore $root $identity
    if ($store.IdentityHash -cne $crashCampaign){throw 'REAL_CI: recovery changed campaign identity.'}
    $replayed=Invoke-AdaptiveCheckpointedProbe $store $local $completedProbe {throw 'REAL_CI: prior completed probe was rerun.'}
    if ((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $replayed)) -cne $completedHash -or
        (Get-FileHash -LiteralPath $completedFile -Algorithm SHA256).Hash -cne $completedFileHash){throw 'REAL_CI: prior checkpoint changed.'}
    $failureEvidence.PreviousCheckpointBytesPreserved=$true
    Write-Host 'REAL_CI: abrupt parent death, orphan cleanup, recovery and unchanged checkpoint verified.'
    $foreignListeners=@(Get-AdaptivePrivatePortListeners $foreignPort)
    if ($foreignProcess.HasExited -or !$foreignJob.Contains($foreignProcess) -or !$foreignListeners.Count -or
        @($foreignListeners|Where-Object {$_.OwningProcess -ne $foreignProcess.Id}).Count -or
        (Invoke-AdaptiveLocalRequest '/api/version' $null 5 ([datetime]::UtcNow.AddSeconds(8)) -Port $foreignPort).Data.version -cne '0.40.21'){
        throw 'REAL_CI: independent Ollama not preserved during parent recovery.'
    }
    } finally {
        if ($foreignJob){try {$foreignJob.Terminate()} finally {$foreignJob.Dispose()}}
        if ($foreignProcess){try {if (!$foreignProcess.HasExited){$foreignProcess.Kill()};if (!$foreignProcess.WaitForExit(10000)){throw 'REAL_CI: independent crash fixture did not stop.'}} finally {$foreignProcess.Dispose()}}
    }
    $recoveryResults=[ordered]@{ParentCrashRecovered=$true;ParentCrashIndependentOllamaPreserved=$true;PreviousCheckpointPreserved=$true;RunnerChildrenExited=$crashRunnerHandles.Count;ArchivedReceiptSha256=$receiptBefore.Hash
        ArchivedJournalSha256=$journalBefore.Hash;ServerRestarted=$false}
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-recovery.json') (Get-AdaptiveJsonBytes $recoveryResults) -Replace
    # Resume the interrupted probe, force the exact owned server to exit
    # after model load, and exercise the same bounded restart used in production.
    $recoveryState=@{Session=$null;Restarts=0;Injected=$false}
    $recoveryDeadline=[datetime]::UtcNow.AddMinutes(8) # 8K prefill, two full samples, retrieval and restart; test-only cap
    $recoveryState.Session=Start-AdaptiveOwnedServer $root $manifest.Digest $protected $exe $recoveryDeadline -CpuOnly -Cache $cache
    try {
        $probe=New-AdaptiveProbe 'real-ci-interrupted-minimum' 0 ([math]::Min(4,$hardware.LogicalCpus)) $frontierPolicy.MinimumContext 0 -Frontier
        $recoveryRequest={param($path,$body,$timeout,$until,$guard,$wallBudget=0)
            if (!$recoveryState.Injected -and $path -ceq '/api/generate' -and $body.prompt -and $body.keep_alive -ne 0){
                Assert-AdaptiveOwnedServer $recoveryState.Session
                $recoveryState.Injected=$true
                $recoveryState.Session.Process.Kill()
                if (!$recoveryState.Session.Process.WaitForExit(10000)){throw 'REAL_CI: injected owned exit did not complete.'}
            }
            Invoke-AdaptiveOwnedServerRequest $recoveryState.Session $path $body $timeout $until $guard $wallBudget
        }
        $recoveryJournal={param($state,$c,$p) Set-AdaptiveOwnershipJournal $store $state $c $p -SessionNonce $recoveryState.Session.Nonce}
        $recoveryProfileStart={param($c,$p) New-AdaptiveLogCursor $recoveryState.Session}
        $recoveryProfileVerify={param($c,$p,$cursor) Get-AdaptiveRunnerLaunchEvidence (Read-AdaptiveFreshLog $recoveryState.Session $cursor) $cache -Probe $p}
        $recoveryMeasure={param($candidate,$interruptedProbe)
            $once={Invoke-AdaptiveRuntimeProbe $candidate $interruptedProbe $recoveryDeadline $admit $recoveryJournal -Request $recoveryRequest -ProfileStart $recoveryProfileStart -ProfileVerify $recoveryProfileVerify}
            $restart={Start-AdaptiveOwnedServer $root $manifest.Digest $protected $exe $recoveryDeadline -CpuOnly -Cache $cache}
            Invoke-AdaptiveRestartablePrivateProbe $recoveryState $root $recoveryDeadline $once $restart
        }
        $recoveredResult=Invoke-AdaptiveCheckpointedProbe $store $local $probe $recoveryMeasure
        if (!$recoveryState.Injected -or $recoveryState.Restarts -ne 1 -or $recoveredResult.EffectiveProfile.Status -cne 'VERIFIED' -or
            !@($recoveredResult.Samples|Where-Object Status -ceq 'OK').Count -or (Read-AdaptiveStageJson $store.Journal).State -cne 'CLEARED'){
            throw 'REAL_CI: interrupted probe did not recover with valid inference.'
        }
        $recoveredKey=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes (Get-AdaptiveProbeCheckpointIdentity $store $local $probe))
        if ($recoveredKey -ceq $completedKey -or ![IO.File]::Exists((Join-Path $store.Directory "probes/$recoveredKey.json")) -or
            (Get-FileHash -LiteralPath $completedFile -Algorithm SHA256).Hash -cne $completedFileHash){throw 'REAL_CI: interrupted retry lost or duplicated checkpoint identity.'}
        $failureEvidence.InterruptedCheckpointRecovered=$true
        Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-phase4.json') (Get-AdaptiveJsonBytes $failureEvidence) -Replace
        $recoveryResults.ServerRestarted=$true
        $recoveryResults.ValidSamples=@($recoveredResult.Samples|Where-Object Status -ceq 'OK').Count
    } finally {
        if ($recoveryState.Session){Stop-AdaptiveOwnedServer $recoveryState.Session;$recoveryState.Session=$null}
    }
    if (!(Test-AdaptivePrivatePilotOffline $root $port)){throw 'REAL_CI: recovery server not offline.'}
    $recoveryResults.ServerStopped=$true
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-recovery.json') (Get-AdaptiveJsonBytes $recoveryResults) -Replace
    Write-Host 'REAL_CI: owned server exit, bounded restart and real resumed probe verified.'
    # Hosted-only deliberate fault: suspend precisely the verified private
    # server process using its live process handle, never a PID/name search.
    if (!('AdaptiveHostedFault' -as [type])){
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class AdaptiveHostedFault {
    [DllImport("ntdll.dll")]
    public static extern int NtSuspendProcess(IntPtr process);
}
'@
    }
    # Exercise abrupt parent termination at each durable startup transition.
    # The same promoted digest is reused, and a healthy new server is required
    # after each archived receipt. No test changes a real user model store.
    $startupResults=[Collections.Generic.List[object]]::new()
    $startupMarker=Join-Path $root 'startup-crash-ready.json'
    foreach($startupPhase in @('START_INTENT','WRAPPER_ASSIGNED','CHILD_IDENTIFIED')){
        if ([IO.File]::Exists($startupMarker)){[IO.File]::Delete($startupMarker)}
        foreach($lock in $locks){$lock.Dispose()}
        $locks=@()
        $startupInfo=[Diagnostics.ProcessStartInfo]::new()
        $startupInfo.FileName=Join-Path $PSHOME 'pwsh.exe'
        $startupInfo.UseShellExecute=$false
        foreach($arg in @('-NoProfile','-NonInteractive','-File',$PSCommandPath,'-OllamaExecutable',$exe,'-CrashRoot',$root,'-CrashCampaign',$crashCampaign,'-CrashStage',$startupPhase)){$startupInfo.ArgumentList.Add($arg)}
        $startupParent=[Diagnostics.Process]::Start($startupInfo)
        $startupHandles=[Collections.Generic.List[object]]::new()
        try {
            $startupUntil=[datetime]::UtcNow.AddSeconds(90)
            while (![IO.File]::Exists($startupMarker)){
                if ($startupParent.HasExited -or [datetime]::UtcNow -ge $startupUntil){throw "REAL_CI: startup stage $startupPhase not reached."}
                Start-Sleep -Milliseconds 200
            }
            $startupEvidence=Read-AdaptiveStageJson $startupMarker
            if ($startupEvidence.ParentPid -ne $startupParent.Id -or $startupEvidence.Phase -cne $startupPhase -or
                $startupEvidence.Nonce -cnotmatch '^[a-f0-9]{32}$'){throw 'REAL_CI: invalid startup crash marker.'}
            $startupReceipt=Join-Path $root "owned-server-logs/$($startupEvidence.Nonce)/session.json"
            $startupRecord=Read-AdaptiveStageJson $startupReceipt
            if ($startupRecord.State -cne 'START_INTENT' -or $startupRecord.Port -ne $startupEvidence.Port -or
                $startupRecord.ManifestDigest -cne $manifest.Digest){throw 'REAL_CI: startup crash receipt mismatch.'}
            $expectedProcesses=switch($startupPhase){'START_INTENT'{0};'WRAPPER_ASSIGNED'{1};'CHILD_IDENTIFIED'{2}}
            if (@($startupEvidence.Processes).Count -ne $expectedProcesses){throw 'REAL_CI: unexpected startup process count.'}
            foreach($processIdentity in $startupEvidence.Processes){
                $ownedHandle=Get-Process -Id $processIdentity.Pid -ErrorAction Stop
                $startupHandles.Add($ownedHandle)
                if ($ownedHandle.StartTime.ToUniversalTime().Ticks.ToString([cultureinfo]::InvariantCulture) -cne $processIdentity.StartedUtcTicks){throw 'REAL_CI: startup process identity changed.'}
            }
            $startupReceiptHash=(Get-FileHash -LiteralPath $startupReceipt -Algorithm SHA256).Hash
            $startupParent.Kill()
            if (!$startupParent.WaitForExit(10000)){throw 'REAL_CI: startup parent did not exit.'}
            foreach($ownedHandle in $startupHandles){if (!$ownedHandle.WaitForExit(15000)){throw 'REAL_CI: startup descendant survived.'}}
            if (!(Wait-AdaptivePrivatePortRelease $startupRecord.Port 15)){throw 'REAL_CI: startup listener survived.'}
        } finally {
            if (!$startupParent.HasExited){$startupParent.Kill();$null=$startupParent.WaitForExit(10000)}
            foreach($ownedHandle in $startupHandles){$ownedHandle.Dispose()}
            $startupParent.Dispose()
        }
        $locks=Enter-AdaptiveCampaignLocks (Join-Path $root 'locks')
        $startupUntil=[datetime]::UtcNow.AddSeconds(20)
        do {
            $startupRemaining=@(Get-CimInstance Win32_Process -ErrorAction Stop|Where-Object {$_.Name -like 'ollama*' -or $_.Name -like 'llama-server*' -or $_.CommandLine -like '*OwnedServerChild.ps1*'})
            if (!$startupRemaining.Count){break}
            Start-Sleep -Milliseconds 250
        } while ([datetime]::UtcNow -lt $startupUntil)
        if ($startupRemaining.Count){throw 'REAL_CI: startup descendant still active.'}
        Repair-AdaptiveOfflineServerReceipts $root
        Repair-AdaptiveOfflineProbeJournals $root
        Assert-AdaptiveNoOutstandingOwnership $root
        $startupArchive=Join-Path $root "recovered-server-logs/$($startupEvidence.Nonce)/session.json"
        if ((Get-FileHash -LiteralPath $startupArchive -Algorithm SHA256).Hash -cne $startupReceiptHash){throw 'REAL_CI: startup receipt not preserved.'}
        $startupRecovered=$null
        try {
            $startupRecovered=Start-AdaptiveOwnedServer $root $manifest.Digest $protected $exe ([datetime]::UtcNow.AddMinutes(2)) -CpuOnly -Cache $cache
            Assert-AdaptiveOwnedServer $startupRecovered
        } finally {if ($startupRecovered){Stop-AdaptiveOwnedServer $startupRecovered}}
        if (!(Test-AdaptivePrivatePilotOffline $root $port)){throw 'REAL_CI: startup recovery not offline.'}
        $startupResults.Add([ordered]@{Phase=$startupPhase;ProcessesExited=$expectedProcesses;ReceiptSha256=$startupReceiptHash;RestartHealthy=$true})
        $recoveryResults.StartupCrashes=$startupResults.ToArray()
        Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-recovery.json') (Get-AdaptiveJsonBytes $recoveryResults) -Replace
        Write-Host "REAL_CI: startup crash $startupPhase recovered, exact receipt preserved."
    }
    # Real port race: a foreign fixture binds the selected port after
    # selection, before the production wrapper is even launched.
    $raceState=@{Listener=$null;Port=0;Attempts=0}
    $raceServer=$null
    try {
        $raceObserver={param($phase,$owned)
            if ($phase -cne 'START_INTENT'){return}
            $raceState.Attempts++
            if ($raceState.Attempts -ne 1){return}
            $raceState.Port=$owned.Port
            $raceState.Listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,$owned.Port)
            $raceState.Listener.ExclusiveAddressUse=$true
            $raceState.Listener.Start()
        }
        $raceServer=Start-AdaptiveOwnedServer $root $manifest.Digest $protected $exe ([datetime]::UtcNow.AddMinutes(4)) -CpuOnly -Cache $cache -Port 11435 -StartupObserver $raceObserver
        if ($raceState.Attempts -ne 2 -or !$raceState.Listener -or $raceServer.Port -eq $raceState.Port){throw 'REAL_CI: actual bind race did not retry on a fresh port.'}
        $raceForeign=@(Get-AdaptivePrivatePortListeners $raceState.Port)
        if ($raceForeign.Count -ne 1 -or $raceForeign[0].OwningProcess -ne $PID){throw 'REAL_CI: race fixture was not preserved.'}
        Assert-AdaptiveOwnedServer $raceServer
        $recoveryResults.BindRace=@{Attempts=$raceState.Attempts;ForeignPort=$raceState.Port;RecoveredPort=$raceServer.Port;ForeignPreserved=$true}
    } finally {
        try {if ($raceServer){Stop-AdaptiveOwnedServer $raceServer}}
        finally {if ($raceState.Listener){$raceState.Listener.Stop()}}
    }
    if (!(Test-AdaptivePrivatePilotOffline $root $port)){throw 'REAL_CI: bind race recovery not offline.'}
    Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-recovery.json') (Get-AdaptiveJsonBytes $recoveryResults) -Replace
    Write-Host 'REAL_CI: real bind race recovered on another port, foreign fixture preserved.'
    $beforeMissing=@(Get-ChildItem -LiteralPath (Join-Path $root 'owned-server-logs') -Directory).Count
    $missingRejected=$false
    try {
        $unexpected=Start-AdaptiveOwnedServer $root $manifest.Digest $protected (Join-Path $root 'missing-ollama/ollama.exe') ([datetime]::UtcNow.AddMinutes(2)) -CpuOnly -Cache $cache
        Stop-AdaptiveOwnedServer $unexpected
    } catch {$missingRejected=$true}
    if (!$missingRejected -or @(Get-ChildItem -LiteralPath (Join-Path $root 'owned-server-logs') -Directory).Count -ne $beforeMissing){throw 'REAL_CI: missing executable not rejected before launch.'}
    $recoveryResults.MissingExecutableRejected=$true
    if (!$IncompatibleOllamaExecutable){throw 'REAL_CI: missing incompatible version fixture.'}
    $versionFailure=$null
    try {
        $incompatibleSession=Start-AdaptiveOwnedServer $root $manifest.Digest $protected $IncompatibleOllamaExecutable ([datetime]::UtcNow.AddMinutes(2)) -CpuOnly -Cache $cache
        Stop-AdaptiveOwnedServer $incompatibleSession
    } catch {$versionFailure=$_.Exception.Message}
    if ($versionFailure -cne 'SERVER: private store protocol only validated for Ollama 0.40.21.' -or !(Test-AdaptivePrivatePilotOffline $root $port)){
        throw "REAL_CI: incompatible real version did not fail closed: $versionFailure"
    }
    $recoveryResults.IncompatibleVersionRejected=$true
    $faultResults=[Collections.Generic.List[object]]::new()
    foreach($faultKind in @('MID_STREAM_EXIT','HUNG_SERVER','RUNNER_EXIT')){
        $faultState=@{Session=$null;Restarts=0;Injected=$false;ObservedFirstText=$false}
        $faultDeadline=[datetime]::UtcNow.AddMinutes(8) # same full-context recovery budget as the interrupted probe
        $foreignJob=$null;$foreignProcess=$null;$foreignPort=0
        try {
            if ($faultKind -ceq 'HUNG_SERVER'){
                $foreignModels=Join-Path $root 'ci-foreign-models'
                $null=[IO.Directory]::CreateDirectory($foreignModels)
                $foreignPort=Select-AdaptivePrivatePort 11500
                $foreignInfo=[Diagnostics.ProcessStartInfo]::new()
                $foreignInfo.FileName=$exe;$foreignInfo.UseShellExecute=$false;$foreignInfo.CreateNoWindow=$true
                foreach($key in @($foreignInfo.Environment.Keys)){
                    if ($key -match '(?i)^(OLLAMA_|LLAMA_ARG_)' -or $key -match '(?i)^(HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY)$'){$null=$foreignInfo.Environment.Remove($key)}
                }
                $foreignEnvironment=Get-AdaptiveControlledServerEnvironment q8_0 $foreignModels -Port $foreignPort -CpuOnly
                foreach($key in $foreignEnvironment.Keys){$foreignInfo.Environment[$key]=$foreignEnvironment[$key]}
                $foreignInfo.ArgumentList.Add('serve')
                $foreignJob=[AdaptiveBenchmark.OwnedJob]::new()
                $foreignProcess=[Diagnostics.Process]::Start($foreignInfo)
                $foreignJob.Assign($foreignProcess)
                $foreignUntil=[datetime]::UtcNow.AddSeconds(45)
                while (!@(Get-AdaptivePrivatePortListeners $foreignPort).Count){
                    if ($foreignProcess.HasExited -or [datetime]::UtcNow -ge $foreignUntil){throw 'REAL_CI: independent Ollama startup failed.'}
                    Start-Sleep -Milliseconds 200
                }
                $foreignListeners=@(Get-AdaptivePrivatePortListeners $foreignPort)
                if (@($foreignListeners|Where-Object {$_.OwningProcess -ne $foreignProcess.Id -or $_.LocalAddress -cne '127.0.0.1'}).Count){throw 'REAL_CI: independent listener ownership mismatch.'}
                if ((Invoke-AdaptiveLocalRequest '/api/version' $null 5 ([datetime]::UtcNow.AddSeconds(8)) -Port $foreignPort).Data.version -cne '0.40.21'){throw 'REAL_CI: independent server not healthy.'}
            }
            $faultState.Session=Start-AdaptiveOwnedServer $root $manifest.Digest $protected $exe $faultDeadline -CpuOnly -Cache $cache
            $faultProbe=New-AdaptiveProbe "real-ci-$faultKind-minimum" 0 ([math]::Min(4,$hardware.LogicalCpus)) $frontierPolicy.MinimumContext 0 -Frontier
            $faultObserver={
                Assert-AdaptiveOwnedServer $faultState.Session
                $faultState.ObservedFirstText=$true
                $faultState.Injected=$true
                if ($faultKind -ceq 'RUNNER_EXIT'){
                    $children=@(Get-CimInstance Win32_Process -ErrorAction Stop|Where-Object ParentProcessId -eq $faultState.Session.Process.Id)
                    if ($children.Count -ne 1){throw 'REAL_CI: exact runner child not unique.'}
                    $runner=Get-Process -Id $children[0].ProcessId -ErrorAction Stop
                    try {
                        if (!$faultState.Session.Job.Contains($runner)){throw 'REAL_CI: runner outside owned job.'}
                        $runner.Kill()
                        if (!$runner.WaitForExit(10000)){throw 'REAL_CI: runner did not exit.'}
                        Assert-AdaptiveOwnedServer $faultState.Session
                        $faultState.ServerSurvivedRunnerExit=$true
                    } finally {$runner.Dispose()}
                } else {
                    $faultState.Session.Process.Kill()
                    if (!$faultState.Session.Process.WaitForExit(10000)){throw 'REAL_CI: streamed owned exit did not complete.'}
                }
            }
            $faultRequest={param($path,$body,$timeout,$until,$guard,$wallBudget=0)
                if (!$faultState.Injected -and $path -ceq '/api/generate' -and $body.prompt -and $body.stream -eq $true){
                    if ($faultKind -cin @('MID_STREAM_EXIT','RUNNER_EXIT')){
                        return (Invoke-AdaptiveOwnedServerRequest $faultState.Session $path $body $timeout $until $guard $wallBudget -FirstTextObserver $faultObserver)
                    }
                    Assert-AdaptiveOwnedServer $faultState.Session
                    if ([AdaptiveHostedFault]::NtSuspendProcess($faultState.Session.Process.Handle) -ne 0){throw 'REAL_CI: cannot suspend exact owned process.'}
                    $faultState.Injected=$true
                    if ($faultState.Session.Process.HasExited){throw 'REAL_CI: suspended server unexpectedly exited.'}
                    $timeout=2
                }
                Invoke-AdaptiveOwnedServerRequest $faultState.Session $path $body $timeout $until $guard $wallBudget
            }
            $faultJournal={param($state,$c,$p) Set-AdaptiveOwnershipJournal $store $state $c $p -SessionNonce $faultState.Session.Nonce}
            $faultProfileStart={param($c,$p) New-AdaptiveLogCursor $faultState.Session}
            $faultProfileVerify={param($c,$p,$cursor) Get-AdaptiveRunnerLaunchEvidence (Read-AdaptiveFreshLog $faultState.Session $cursor) $cache -Probe $p}
            $faultMeasure={param($candidate,$interruptedProbe)
                $faultOnce={Invoke-AdaptiveRuntimeProbe $candidate $interruptedProbe $faultDeadline $admit $faultJournal -Request $faultRequest -ProfileStart $faultProfileStart -ProfileVerify $faultProfileVerify}
                $faultRestart={Start-AdaptiveOwnedServer $root $manifest.Digest $protected $exe $faultDeadline -CpuOnly -Cache $cache}
                Invoke-AdaptiveRestartablePrivateProbe $faultState $root $faultDeadline $faultOnce $faultRestart
            }
            $faultResult=Invoke-AdaptiveCheckpointedProbe $store $local $faultProbe $faultMeasure
            if (!$faultState.Injected -or $faultState.Restarts -ne 1 -or
                ($faultKind -cin @('MID_STREAM_EXIT','RUNNER_EXIT') -and !$faultState.ObservedFirstText) -or
                ($faultKind -ceq 'RUNNER_EXIT' -and !$faultState.ServerSurvivedRunnerExit) -or
                $faultResult.EffectiveProfile.Status -cne 'VERIFIED' -or !@($faultResult.Samples|Where-Object Status -ceq 'OK').Count -or
                (Read-AdaptiveStageJson $store.Journal).State -cne 'CLEARED'){throw "REAL_CI: $faultKind recovery failed."}
            $foreignPreserved=$false
            if ($foreignProcess){
                $foreignListeners=@(Get-AdaptivePrivatePortListeners $foreignPort)
                if ($foreignProcess.HasExited -or !$foreignJob.Contains($foreignProcess) -or !$foreignListeners.Count -or
                    @($foreignListeners|Where-Object {$_.OwningProcess -ne $foreignProcess.Id -or $_.LocalAddress -cne '127.0.0.1'}).Count -or
                    (Invoke-AdaptiveLocalRequest '/api/version' $null 5 ([datetime]::UtcNow.AddSeconds(8)) -Port $foreignPort).Data.version -cne '0.40.21'){
                    throw 'REAL_CI: independent Ollama not preserved.'
                }
                $foreignPreserved=$true
            }
            $faultResults.Add([ordered]@{Scenario=$faultKind;ObservedFirstText=$faultState.ObservedFirstText;Restarts=$faultState.Restarts
                ValidSamples=@($faultResult.Samples|Where-Object Status -ceq 'OK').Count;IndependentOllamaPreserved=$foreignPreserved;ServerSurvivedRunnerExit=($faultState.ServerSurvivedRunnerExit -eq $true)})
        } finally {
            try {if ($faultState.Session){Stop-AdaptiveOwnedServer $faultState.Session;$faultState.Session=$null}}
            finally {
                if ($foreignJob){
                    try {$foreignJob.Terminate()}finally{$foreignJob.Dispose()}
                }
                if ($foreignProcess){
                    try {
                        # The test created this exact process. If assignment
                        # failed, stop only that original process handle.
                        if (!$foreignProcess.HasExited){$foreignProcess.Kill()}
                        if (!$foreignProcess.WaitForExit(10000)){throw 'REAL_CI: independent fixture did not stop.'}
                    }finally{$foreignProcess.Dispose()}
                }
            }
        }
        if (!(Test-AdaptivePrivatePilotOffline $root $port)){throw "REAL_CI: $faultKind leaked private server."}
        $recoveryResults.AdditionalFaults=$faultResults.ToArray()
        Write-AdaptiveAtomicBytes (Join-Path $env:RUNNER_TEMP 'real-ollama-recovery.json') (Get-AdaptiveJsonBytes $recoveryResults) -Replace
        Write-Host "REAL_CI: $faultKind recovered with valid measured samples and clean stop."
    }
    $receipt=[ordered]@{Schema=1;Status='REAL_CPU_INTEGRATION_PASSED';Scope='HOSTED_CONFIGURED_MINIMUM_COMPONENT_PROBES_ONLY';Commit=$env:GITHUB_SHA
        Model=$candidate.Name;ManifestDigest=$manifest.Digest;Quantization=$local.Quantization;OllamaVersion='0.40.21'
        PowerShell=$PSVersionTable.PSVersion.ToString();RequestedContext=$frontierPolicy.MinimumContext;RequestedGpuLayers=0
        EffectiveKvCache=$result.EffectiveProfile.EffectiveKvCache;FlashAttention=$result.EffectiveProfile.FlashAttention
        MeasurementStatus=$result.Status;QualificationStatus=$decision.Status;ContextQualified=$decision.ContextQualified
        Samples=@($result.Samples|ForEach-Object { @{Status=$_.Status;Tokens=$_.OutputTokens;Rate=$_.Rate;PromptRate=$_.PromptRate}})
        CheckpointReused=$true;ServerStopped=$true;MinFreeRamBytes=$result.MinFreeRamBytes;MemoryObservation=$result.MemoryObservation;WarmStage=$warmStageEvidence;CacheTransition=$cacheResults.ToArray();Recovery=$recoveryResults}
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
