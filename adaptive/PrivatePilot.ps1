#requires -Version 7.2
# Caller holds both benchmark locks. Shared absolute deadline, no nested
# locks or fresh 12-hour budget when called from a multi-model queue.
function Invoke-AdaptivePrivatePilotLocked {
    param([Parameter(Mandatory)][string]$RepositoryRoot,[Parameter(Mandatory)][string]$root,
        [Parameter(Mandatory)][string]$digest,[Parameter(Mandatory)][string]$ProtectedModelsDirectory,
        [Parameter(Mandatory)][string]$OllamaExecutable,[Parameter(Mandatory)][datetime]$started,
        [Parameter(Mandatory)][datetime]$deadline,[ValidateSet('q8_0','q4_0')][string]$Cache='q8_0',
        [ValidateRange(11435,65535)][int]$Port=11435,[switch]$ExportSanitized,[switch]$EvictConfirmedRejected,
        [string]$QueueIdentity,[string]$ExpectedQuantization,[long]$ReviewedContextBufferBytes=0,$AutomaticReview,$ConditionalQ5,$RemoteCandidate,[switch]$ScreenOnly,[switch]$Frontier,
        [string]$AlpineImagePath)
    $fp=if($Frontier){Get-AdaptiveFrontierPolicy}
    $privatePilotSession=$null
    $privatePilotSessionState=@{Session=$null;Restarts=0;GenerationRetries=0}
    $privatePilotError=$null
    $allowed=@('Q4_K_M','Q3_K_M','Q2_K')
    $q5Authorization=$null
    if ($ExpectedQuantization -ceq 'Q5_K_M'){
        if (!$ConditionalQ5 -or $ConditionalQ5.QueueIdentity -cne $QueueIdentity){throw 'Q5: conditional queue authorization required.'}
        $node=@($ConditionalQ5.Nodes|Where-Object {$_.Digest -ceq $digest -and $_.InitialStatus -ceq 'WAITING_Q4_EVIDENCE' -and $_.Quantization -ceq 'Q5_K_M'})
        if ($node.Count -ne 1){throw 'Q5: conditional candidate not unique.'}
        $q5Authorization=Assert-AdaptivePrivateQ5Authorization $ConditionalQ5 $node[0].Candidate $AutomaticReview
        if (!$q5Authorization){throw 'Q5: durable authorization missing.'}
        $allowed+=@('Q5_K_M')
    }
    Assert-AdaptiveNoOutstandingOwnership $root
    # KISS: signal downstream profile checks that we reuse an existing Ollama
    # instance rather than launching a dedicated wrapper. When an existing
    # Ollama 0.40.21 is listening on the private port, we cannot bind a
    # performance profile to a specific candidate digest because we do not
    # control which models are loaded in the reused instance.
    if (@(Get-AdaptivePrivatePortListeners $Port).Count -and
        (Test-AdaptivePrivateOllamaResponding -Port $Port -DeadlineUtc ([datetime]::UtcNow.AddSeconds(10)))) {
        $env:ADAPTIVE_REUSED_SERVER='1'
    } else {
        $env:ADAPTIVE_REUSED_SERVER=$null
    }
    $offline={param($models) Test-AdaptivePrivatePilotOffline $root $Port -IgnorePreferredListener}
    if (!(& $offline $null)) {throw 'SERVER: previous private server or listener requires review.'}
    $prepared=Invoke-AdaptivePrivateStorePromotion $root $digest $ProtectedModelsDirectory $deadline $offline
    if ($prepared.Status -ceq 'DISK_ADMISSION_DEFERRED') {return @{Status=$prepared.Status;ManifestDigest=$digest}}
    if ($prepared.Status -cne 'PRIVATE_STORE_PREPARED_NOT_RUNTIME_VERIFIED') {throw "STORE: $($prepared.Status)"}
    if ($AutomaticReview -and $AutomaticReview.Method -ceq 'BOUNDED_AUTO_REVIEW_V1'){
        Assert-AdaptiveAutomaticReviewStore $root $digest $AutomaticReview $deadline
    }
    $externalPair=$null
    if ($AutomaticReview.Method -ceq 'BOUNDED_EXTERNAL_DRAFT_REVIEW_V1'){
        $inventory=Get-AdaptivePilotHardware
        $externalPair=Get-AdaptivePrivateExternalDraftPair $root $digest $RemoteCandidate $AutomaticReview $inventory.RamBytes $deadline
    }
    try {
        try {
            $privatePilotSession=Start-AdaptiveOwnedServer $root $digest $ProtectedModelsDirectory $OllamaExecutable $deadline -Cache $Cache -Port $Port -ExternalDraftPair $externalPair
        } catch {
            if ($_.Exception.Message -ceq 'SERVER: local model does not support completion.' -and
                $RemoteCandidate.CapabilityEvidence -ceq 'LOCAL_SHOW_REQUIRED' -and
                (Test-AdaptiveReviewedStageCapability $RemoteCandidate $AutomaticReview) -and (& $offline $null)){
                Assert-AdaptiveNoOutstandingOwnership $root
                return @{Status='LOCAL_CAPABILITY_UNSUPPORTED';ManifestDigest=$digest}
            }
            throw
        }
        $privatePilotSessionState.Session=$privatePilotSession
        $privatePilotRequest={
            param($path,$body,$timeout,$until,$guard,$wallBudget=0)
            Invoke-AdaptiveOwnedServerRequest $privatePilotSessionState.Session $path $body $timeout $until $guard $wallBudget
        }
        $privatePilotHardware=Get-AdaptivePilotHardware
        $catalog=Get-AdaptiveInstalledPilotCatalog $deadline -Request $privatePilotRequest -Frontier:$Frontier
        if (!$privatePilotSession.Reused) {
            if (@($catalog.Candidates).Count -ne 1 -or $catalog.Candidates[0].Name -cne 'benchmark-model:latest' -or
                (ConvertTo-AdaptiveDigest $catalog.Candidates[0].Digest) -cne $digest -or
                $catalog.Candidates[0].Quantization -notin $allowed) {throw 'CATALOG: unexpected private model or unsupported pilot quantization.'}
        } else {
            if (@($catalog.Candidates).Count -ne 1 -or $catalog.Candidates[0].Quantization -notin $allowed) {throw 'CATALOG: unexpected private model or unsupported pilot quantization.'}
        }
        if ($QueueIdentity) {
            if ($QueueIdentity -cnotmatch '^[a-f0-9]{64}$' -or $ExpectedQuantization -cnotin $allowed -or
                $catalog.Candidates[0].Quantization -ine $ExpectedQuantization) {throw 'CATALOG: runtime quantization differs from reviewed candidate.'}
            $reviewContext=if($Frontier){$fp.MinimumContext}else{(Get-AdaptivePolicy).LegacyReviewContext}
            $actualEstimate=Get-AdaptiveContextBufferEstimate $catalog.Candidates[0] $reviewContext
            $reviewedEstimate=if($Frontier){Get-AdaptiveReviewedContextBufferEstimate $AutomaticReview $reviewContext}else{@{Bytes=$ReviewedContextBufferBytes}}
            if (!$actualEstimate -or !$reviewedEstimate -or $reviewedEstimate.Bytes -lt $actualEstimate.Bytes) {
                return @{Status='REMOTE_GEOMETRY_REVIEW_REQUIRED';ManifestDigest=$digest}
            }
        }
        if ($q5Authorization){$catalog.Candidates[0].Status='PENDING'}
        $catalog.Candidates[0].DraftCapability=Get-AdaptivePrivateDraftCapability $catalog.Candidates[0] $privatePilotSession.Version $externalPair
        if ($externalPair -and !$catalog.Candidates[0].DraftCapability){throw 'EXTERNAL_DRAFT: installed metadata mismatch.'}
        $catalog.Coverage='SINGLE_PRIVATE_STAGED_MODEL_PILOT'
        $catalogHash=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $catalog)
        $source=@(Get-AdaptiveStageSourceRecords $RepositoryRoot 'Performance')
        $source+=@([ordered]@{Name='private-entry';Hash=(Get-FileHash -LiteralPath (Join-Path $RepositoryRoot 'Invoke-Ollama-PrivatePilot.ps1') -Algorithm SHA256).Hash})
        $identity=[ordered]@{Protocol='3.8';Hardware=$privatePilotHardware;OllamaVersion=$privatePilotSession.Version;CatalogSha256=$catalogHash
            SourceSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $source));Workload=(Get-AdaptivePolicy -Frontier:$Frontier)
            RuntimeProfile=[ordered]@{Mode='PRIVATE_STAGED_MODEL_PILOT';ExecutableSha256=$privatePilotSession.ExecutableSha256;RequestedKvCache=$Cache
                RequestedFlashAttention=$true;Backend='OBSERVED_ALLOCATION_ONLY';ProfileVerificationRequired=$true}
            ManifestDigest=$digest;ModelsDirectory=$privatePilotSession.ModelsDirectory;Mode='PRIVATE_STAGED_MODEL_PILOT'}
        if ($Frontier){$identity.Methodology=$fp.Methodology;$identity.PolicySha256=$fp.PolicySha256}
        if ($QueueIdentity) {$identity.QueueIdentity=$QueueIdentity}
        if ($q5Authorization){$identity.Q5AuthorizationSha256=$q5Authorization.Sha256}
        $privatePilotStore=New-AdaptiveCampaignStore $root $identity
        $catalogPath=Join-Path $privatePilotStore.Directory 'campaign-catalog.json'
        if (![IO.File]::Exists($catalogPath)) {Write-AdaptiveAtomicBytes $catalogPath (Get-AdaptiveJsonBytes $catalog)}
        if ((Get-FileHash -LiteralPath $catalogPath -Algorithm SHA256).Hash -ine $catalogHash) {throw 'CATALOG: snapshot changed.'}
        $privatePilotCacheEvidence=@{Verified=$false}
        $admit={
            param($candidate,$probe)
            if($Frontier -and $QueueIdentity){
                $reviewedProbeEstimate=Get-AdaptiveReviewedContextBufferEstimate $AutomaticReview $probe.Context
                $localProbeEstimate=Get-AdaptiveContextBufferEstimate $candidate $probe.Context
                if(!$reviewedProbeEstimate -or !$localProbeEstimate -or $localProbeEstimate.Bytes -gt $reviewedProbeEstimate.Bytes){return @{Status='METADATA_REQUIRED'}}
            }
            $estimate=if($privatePilotCacheEvidence.Verified) {
                Get-AdaptiveContextBufferEstimate $candidate $probe.Context -EffectiveKvCache $Cache -VerifiedFlashAttention
            }else{Get-AdaptiveContextBufferEstimate $candidate $probe.Context}
            $buffer=Get-AdaptiveDraftBufferBytes $candidate $probe $estimate
            if (!$buffer) {return @{Status='METADATA_REQUIRED'}}
            $disk=Get-AdaptiveDiskBytes $root
            $observed=@{TotalRamBytes=$privatePilotHardware.RamBytes;AvailableRamBytes=(Get-AdaptivePhysicalFreeBytes)
                ModelDiskFreeBytes=$disk;ReportDiskFreeBytes=$disk;SharedDiskVolume=$true;DedicatedVerified=$false;DedicatedShared=$true}
            Get-AdaptiveHardwareAdmission $candidate $observed $buffer
        }
        $journal={param($state,$candidate,$probe) Set-AdaptiveOwnershipJournal $privatePilotStore $state $candidate $probe -SessionNonce $privatePilotSessionState.Session.Nonce}
        $profileStart={param($candidate,$probe) New-AdaptiveLogCursor $privatePilotSessionState.Session}
        $profileVerify={
            param($candidate,$probe,$cursor)
            $fresh=Read-AdaptiveFreshLog $privatePilotSessionState.Session $cursor
            if ($externalPair){Get-AdaptiveExternalRunnerEvidence $fresh $Cache $probe $externalPair (Join-Path $privatePilotSessionState.Session.ModelsDirectory 'blobs')}
            else{Get-AdaptiveRunnerLaunchEvidence $fresh $Cache -Probe $probe}
        }
        $measure={
            param($candidate,$probe)
            $privatePilotMeasureOnce={
                Assert-AdaptiveOwnedServer $privatePilotSessionState.Session
                Invoke-AdaptiveRuntimeProbe $candidate $probe $deadline $admit $journal -Request $privatePilotRequest -ProfileStart $profileStart -ProfileVerify $profileVerify
            }
            $privatePilotRestart={
                $privatePilotCacheEvidence.Verified=$false
                Start-AdaptiveOwnedServer $root $digest $ProtectedModelsDirectory $OllamaExecutable $deadline -Cache $Cache -Port $Port -ExternalDraftPair $externalPair
            }
            $measurement=Invoke-AdaptiveRestartablePrivateProbe $privatePilotSessionState $root $deadline $privatePilotMeasureOnce $privatePilotRestart
            # A recoverable generation deferral is returned only after exact
            # idle, RAM recovery and journal clearance. Retry that same
            # configuration once per profile, not a different cache or score.
            $measurement=Invoke-AdaptiveGenerationRetry $measurement $privatePilotSessionState $candidate $probe $deadline {
                Assert-AdaptiveNoOutstandingOwnership $root
                Assert-AdaptiveOwnedServer $privatePilotSessionState.Session
            } {
                $privatePilotCacheEvidence.Verified=$false
                Invoke-AdaptiveRestartablePrivateProbe $privatePilotSessionState $root $deadline $privatePilotMeasureOnce $privatePilotRestart
            }
            if ($measurement.Status -ceq 'OK' -and $measurement.EffectiveProfile.Status -ceq 'VERIFIED') {$privatePilotCacheEvidence.Verified=$true}
            elseif ($measurement.Status -ceq 'PROFILE_UNVERIFIED') {$privatePilotCacheEvidence.Verified=$false}
            $measurement
        }
        $performance=Invoke-AdaptivePerformanceCampaign $catalog $privatePilotStore $privatePilotHardware $deadline $measure -SessionStartUtc $started -ExportSanitized:$ExportSanitized -EnableVerifiedMMap:(!$Frontier) -PrivateQ5Authorization $q5Authorization -EnableVerifiedDraft:(!$Frontier) -ScreenOnly:$ScreenOnly -Frontier:$Frontier
    } catch {
        $privatePilotError=$_
        throw
    } finally {
        if ($privatePilotSessionState.Session) {
            try {Stop-AdaptiveOwnedServer $privatePilotSessionState.Session} catch {
                if ($privatePilotError){throw "PILOT: inference failed: $($privatePilotError.Exception.Message); cleanup failed: $($_.Exception.Message)"}
                throw
            }
        }
    }
    # Explicit development pilot only. Do not mark a model complete merely
    # because performance finished; quality and comparisons may remain.
    if ($EvictConfirmedRejected -and $deadline -gt [datetime]::UtcNow.AddSeconds(10)) {
        Assert-AdaptiveNoOutstandingOwnership $root
        $decision=if(!$Frontier){Write-AdaptivePrivatePilotRejection $root $digest $privatePilotStore}
        if ($decision) {
            $eviction=Invoke-AdaptivePrivateStoreEviction $root $digest $ProtectedModelsDirectory $deadline $offline
            Write-Host "Private model retention: $($eviction.Status)"
        }
    }
    [ordered]@{Status='PERFORMANCE_RECORDED';ManifestDigest=$digest;Cache=$Cache;Store=$privatePilotStore;Performance=$performance}

}
