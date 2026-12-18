#requires -Version 7.2
# Controlled replay at the verified quality context for the lexical cohort. No host execution of
# generated answers and no functional score implied by lexical checks.
function Get-AdaptivePrivateQualityPlan {
    param([string]$Root,$Node,[string]$QueueIdentity,$FinalistEvidence)
    $fp=Get-AdaptiveFrontierPolicy
    if($FinalistEvidence){
        $winner=$FinalistEvidence
    }else{
        if ((Get-AdaptivePrivateQueueOutcome $Root $Node $QueueIdentity) -cne 'QUALITY_PENDING') {return}
        $comparison=Get-AdaptivePrivateQueueComparison $Root $Node $QueueIdentity
        $winner=$comparison.QualityReplayCandidate
    }
    if (!$winner) {return}
    $winningProfile=@($Node.Profiles|Where-Object {$_.Cache -ceq $winner.Cache -and $_.Campaign -ceq $winner.Campaign -and $_.SummarySha256 -ceq $winner.SummarySha256})
    if ($winningProfile.Count -ne 1) {throw 'QUALITY: ambiguous winning profile.'}
    $data=Get-AdaptivePrivateQueueProfileEvidence $Root $winningProfile[0] $Node.Digest $QueueIdentity
    $qualification=$data.Qualifications[0]
    if($FinalistEvidence -and ($data.EvaluationStage -cne $fp.PhaseB -or $data.PolicySha256 -cne $fp.PolicySha256 -or $qualification.Methodology -cne $fp.Methodology -or $qualification.PolicySha256 -cne $fp.PolicySha256)){throw 'QUALITY: legacy frontier receipt.'}
    $directory=Join-Path $Root $winner.Campaign
    $identity=Read-AdaptiveStageJson (Join-Path $directory 'identity.json')
    if($FinalistEvidence -and ($identity.Methodology -cne $fp.Methodology -or $identity.PolicySha256 -cne $fp.PolicySha256)){throw 'QUALITY: campaign policy mismatch.'}
    if (!(Get-AdaptiveFunctionalAdmission $qualification $identity.OllamaVersion)) {throw 'QUALITY: missing sequential admission.'}
    # Verify every preceding rung, not merely the winning 16K summary.
    $requiredRungs=if($qualification.Methodology -ceq $fp.Methodology){@($qualification.ContextResults|Where-Object {$_.Context -le $qualification.QualityContext})}else{@($qualification.ContextResults|Select-Object -First 4)}
    foreach($rung in $requiredRungs) {
        $probe=$rung.BestSettings
        $recorded=@($qualification.Probes|Where-Object {$_.Id -ceq $probe.Id -and $_.Context -eq $probe.Context})
        $measured=@($qualification.Measurements|Where-Object {$_.Id -ceq $probe.Id -and $_.Context -eq $probe.Context})
        if ($recorded.Count -ne 1 -or $measured.Count -ne 1 -or
            (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $recorded[0])) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $probe)) -or
            !(Get-AdaptiveContextDecision $probe $measured[0]).ContextQualified) {throw 'QUALITY: prior rung not independently qualified.'}
    }
    if ((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $qualification.QualitySettings)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $winner.Probe))) {
        throw 'QUALITY: selected probe differs from exact quality settings.'
    }
    # Immutable replay identity. Include the source performance summary,
    # exact quality code, all settings and the original lexical workload definition.
    $qualitySourceHash=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @(Get-AdaptiveStageSourceRecords (Split-Path -Parent $PSScriptRoot) 'Quality'))
    $replay=[ordered]@{Schema=1;Protocol='3.8';Queue=$QueueIdentity;ManifestDigest=$Node.Digest;Cache=$winner.Cache
        Campaign=$winner.Campaign;PerformanceSha256=$winner.SummarySha256;Probe=$winner.Probe
        FixtureSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @(Get-AdaptiveReviewCases)));QualitySourceSha256=$qualitySourceHash}
    if($FinalistEvidence){$replay.PolicySha256=$fp.PolicySha256}
    [ordered]@{Replay=$replay;ReplaySha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $replay));Identity=$identity
        Qualification=$qualification;Performance=$data;Directory=$directory}
}
function Write-AdaptivePrivateFunctionalAdmission {
    param($Plan)
    $replayJson=[Text.UTF8Encoding]::new($false).GetString((Get-AdaptiveJsonBytes $Plan.Replay))
    if ((Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($replayJson))) -cne $Plan.ReplaySha256) {throw 'QUALITY: replay identity changed.'}
    $admission=[ordered]@{schema=2;protocol='3.8';ollama=$Plan.Identity.OllamaVersion;qualification=$Plan.Qualification
        replay_json=$replayJson;replay_sha256=$Plan.ReplaySha256}
    $bytes=Get-AdaptiveJsonBytes $admission
    $sha=Get-AdaptiveSha256 $bytes
    $path=Assert-AdaptiveStagePath (Join-Path $Plan.Directory "private-functional-admission-$sha.json") -MayNotExist
    if (![IO.File]::Exists($path)){Write-AdaptiveAtomicBytes $path $bytes}
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $sha) {throw 'QUALITY: functional admission changed.'}
    [ordered]@{Status='ADMISSION_PREPARED_NOT_EXECUTED';AdmissionSha256=$sha;ReplaySha256=$Plan.ReplaySha256;File=[IO.Path]::GetFileName($path)}
}
function Get-AdaptivePrivateRetrievalReceipt {
    param($Plan)
    if(!$Plan.Replay.PolicySha256){return}
    $path=Assert-AdaptiveStagePath (Join-Path $Plan.Directory "retrieval-quality-$($Plan.ReplaySha256).json") -MayNotExist
    if(![IO.File]::Exists($path)){return}
    $record=Read-AdaptiveStageJson $path
    $e=$record.Receipt
    if(!$e -or $record.Sha256 -cnotmatch '^[a-f0-9]{64}$' -or
        (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $e)) -cne $record.Sha256 -or $e.Schema -ne 1 -or
        $e.ReplaySha256 -cne $Plan.ReplaySha256 -or $e.PolicySha256 -cne $Plan.Replay.PolicySha256 -or
        $e.Digest -cne $Plan.Replay.ManifestDigest -or $e.Cache -cne $Plan.Replay.Cache -or $e.Context -ne $Plan.Replay.Probe.Context -or
        $e.Status -cnotin @('PASSED','FAILED') -or $e.Diagnostic.Method -cne 'INDEPENDENT_CONTEXT_MARKERS_V2' -or
        $e.Diagnostic.EvidenceValid -ne $true -or $e.Diagnostic.Passed -isnot [bool] -or
        ($e.Status -ceq 'PASSED') -ne $e.Diagnostic.Passed){throw 'QUALITY: retrieval receipt integrity or identity mismatch.'}
    $d=$e.Diagnostic
    if(($d.InputTokens -isnot [int] -and $d.InputTokens -isnot [long]) -or
        ($d.OutputTokens -isnot [int] -and $d.OutputTokens -isnot [long]) -or
        $d.InputTokens -lt [math]::Floor($Plan.Replay.Probe.InputTarget*0.8) -or
        $d.InputTokens -gt $e.Context -or $d.OutputTokens -le 0 -or $d.OutputTokens -gt ($e.Context-$d.InputTokens) -or
        $d.AnswerSha256 -cnotmatch '^[a-f0-9]{64}$' -or $d.ExpectedSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $d.FirstMarkerMatched -isnot [bool] -or $d.LastMarkerMatched -isnot [bool] -or
        $d.Passed -ne ($d.FirstMarkerMatched -and $d.LastMarkerMatched -and $d.AnswerSha256 -ceq $d.ExpectedSha256)){
        throw 'QUALITY: invalid retrieval measurement evidence.'
    }
    $e
}
function Get-AdaptivePrivateHeuristicReceipt {
    param($Plan)
    $path=Assert-AdaptiveStagePath (Join-Path $Plan.Directory 'heuristic-summary.json') -MayNotExist
    if (![IO.File]::Exists($path)) {return}
    $summary=Read-AdaptiveStageJson $path
    if ($summary.ReplayEvidenceSha256 -cne $Plan.ReplaySha256) {return}
    if ($summary.Protocol -cne '3.8' -or $summary.Campaign -cne $Plan.Replay.Campaign -or
        $summary.ScoreType -cne 'HEURISTIC_LEXICAL_EVIDENCE_NOT_FUNCTIONAL_CORRECTNESS' -or $summary.CasesPerVariant -ne 14 -or
        @($summary.Models).Count -ne 1) {throw 'QUALITY: invalid heuristic summary.'}
    $model=$summary.Models[0]
    if ($model.Digest -cne $Plan.Replay.ManifestDigest -or $model.Name -cne 'benchmark-model:latest' -or $model.Context -ne $Plan.Replay.Probe.Context) {throw 'QUALITY: heuristic model identity mismatch.'}
    $ids=@(Get-AdaptiveReviewCases|ForEach-Object {$_.Id})
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $attempted=0;$valid=0
    foreach($row in @($model.Cases)) {
        # Deferrals contain only a probe identity; they are not scores.
        $id=([string]$row.Id) -creplace '^review-',''
        if ($id -cnotin $ids -or !$seen.Add($id) -or $row.Context -ne $Plan.Replay.Probe.Context) {throw 'QUALITY: unexpected lexical case.'}
        if ($row.Status -cin @('OK','INVALID_SAMPLE')) {
            if ($row.CaseId -cne $id -or $row.EffectiveProfile.Status -cne 'VERIFIED' -or
                $row.EffectiveProfile.EffectiveKvCache -cne $Plan.Replay.Cache -or $row.EffectiveProfile.FlashAttention -ne $true -or
                ($null -ne $Plan.Replay.Probe.DraftNumPredict -and !(Test-AdaptiveDraftEvidence $Plan.Replay.Probe $row.EffectiveProfile 1))) {throw 'QUALITY: lexical replay profile mismatch.'}
            $attempted++
            if ($row.Status -ceq 'OK') {$valid++}
        }
    }
    if ($model.Attempted -ne $attempted -or $model.Valid -ne $valid -or $model.Completed -ne ($attempted -eq 14)) {throw 'QUALITY: inconsistent lexical summary counts.'}
    $cognitiveReceipt=Get-AdaptivePrivateRetrievalReceipt $Plan
    if($Plan.Replay.PolicySha256 -and !$cognitiveReceipt){return}
    [ordered]@{Retrieval=$cognitiveReceipt;Status=if($model.Completed){'HEURISTIC_COMPLETED'}else{'HEURISTIC_RESUMABLE'}
        Campaign=$Plan.Replay.Campaign;ReplaySha256=$Plan.ReplaySha256;SummarySha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        Cache=$Plan.Replay.Cache;Context=$Plan.Replay.Probe.Context;Attempted=$attempted;Valid=$valid;Scheduled=14
        EvidencePct=$model.EvidencePct;ScoreType=$summary.ScoreType;FunctionalComplete=$false}
}
function Get-AdaptivePrivateQualityCompletion {
    param($Plan,[string]$TaskBundle,[string]$RepositoryRoot)
    if (!$Plan){return}
    $heuristic=Get-AdaptivePrivateHeuristicReceipt $Plan
    if (!$heuristic -or $heuristic.Status -cne 'HEURISTIC_COMPLETED'){return}
    $currentQualitySource=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @(Get-AdaptiveStageSourceRecords $RepositoryRoot 'Quality'))
    if($Plan.Replay.QualitySourceSha256 -cne $currentQualitySource){throw 'QUALITY: source identity changed.'}
    $admission=Write-AdaptivePrivateFunctionalAdmission $Plan
    $functional=Get-AdaptivePrivateFunctionalCompletion $Plan $admission @{Name='benchmark-model:latest';Digest=$Plan.Replay.ManifestDigest} $TaskBundle $RepositoryRoot
    if (!$functional){return}
    $heuristic.FunctionalAdmission=$admission
    $heuristic.Functional=$functional
    $heuristic.FunctionalComplete=$functional.Complete -eq $true
    $heuristic
}
function Invoke-AdaptivePrivateHeuristicReplayLocked {
    param([string]$Root,[string]$Node,[string]$QueueIdentity,[string]$ProtectedModelsDirectory,
        [string]$OllamaExecutable,[datetime]$StartedUtc,[datetime]$DeadlineUtc,[int]$Port=11435,
        [string]$Python="python",[string]$TaskBundle,[string]$RepositoryRoot,$ConditionalQ5,$FinalistEvidence,
        [string]$AlpineImagePath)
    $plan=Get-AdaptivePrivateQualityPlan $Root $Node $QueueIdentity -FinalistEvidence $FinalistEvidence
    if (!$plan) {return @{Status='QUALITY_REPLAY_NOT_ADMITTED';FunctionalComplete=$false}}
    $q5Authorization=$null
    if ($Node.Quantization -ceq 'Q5_K_M'){
        $q5Authorization=Assert-AdaptivePrivateQ5Authorization $ConditionalQ5 $Node.Candidate $Node.Review
        if (!$q5Authorization -or $plan.Identity.Q5AuthorizationSha256 -cne $q5Authorization.Sha256){throw 'Q5: quality replay authorization mismatch.'}
    }
    $completed=Get-AdaptivePrivateQualityCompletion $plan $TaskBundle $RepositoryRoot
    if ($completed){return $completed}
    $functionalAdmission=Write-AdaptivePrivateFunctionalAdmission $plan
    $prior=Get-AdaptivePrivateHeuristicReceipt $plan
    if ($prior -and $prior.Status -ceq 'HEURISTIC_COMPLETED' -and (!$TaskBundle -or ![IO.File]::Exists($TaskBundle))) {
        $prior.FunctionalAdmission=$functionalAdmission
        $prior.Functional=@{Status=if(!$TaskBundle){'FUNCTIONAL_DEFERRED_NO_SANDBOX'}else{'FUNCTIONAL_TASK_BUNDLE_REQUIRED'};Complete=$false}
        return $prior
    }
    if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(90)) {
        if ($prior) {$prior.FunctionalAdmission=$functionalAdmission;return $prior}
        return @{Status='QUALITY_TIME_DEFERRED';FunctionalComplete=$false;FunctionalAdmission=$functionalAdmission}
    }
    Assert-AdaptiveNoOutstandingOwnership $Root
    $offline={param($models) Test-AdaptivePrivatePilotOffline $Root $Port -IgnorePreferredListener}
    if (!(& $offline $null)) {throw 'QUALITY: prior private server unresolved.'}
    $externalPair=$null
    if ($Node.Review.Method -ceq 'BOUNDED_EXTERNAL_DRAFT_REVIEW_V1'){
        $inventory=Get-AdaptivePilotHardware
        $externalPair=Get-AdaptivePrivateExternalDraftPair $Root $Node.Digest $Node.Candidate $Node.Review $inventory.RamBytes $DeadlineUtc
    }
    $session=$null
    try {
        $session=Start-AdaptiveOwnedServer $Root $Node.Digest $ProtectedModelsDirectory $OllamaExecutable $DeadlineUtc -Cache $plan.Replay.Cache -Port $Port -ExternalDraftPair $externalPair
        $hardware=Get-AdaptivePilotHardware
        if ($session.Version -cne $plan.Identity.OllamaVersion -or $session.ExecutableSha256 -cne $plan.Identity.RuntimeProfile.ExecutableSha256 -or
            (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $hardware)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $plan.Identity.Hardware))) {
            throw 'QUALITY: runtime hardware or binary differs from qualification.'
        }
        $privateQualityRequest={param($path,$body,$timeout,$until,$guard,$wallBudget=0) Invoke-AdaptiveOwnedServerRequest $session $path $body $timeout $until $guard $wallBudget}
        $catalog=Get-AdaptiveInstalledPilotCatalog $DeadlineUtc -Request $privateQualityRequest -Frontier:([bool]$FinalistEvidence)
        if ($q5Authorization){$catalog.Candidates[0].Status='PENDING'}
        if (@($catalog.Candidates).Count -eq 1){$catalog.Candidates[0].DraftCapability=Get-AdaptivePrivateDraftCapability $catalog.Candidates[0] $session.Version $externalPair}
        $catalog.Coverage='SINGLE_PRIVATE_STAGED_MODEL_PILOT'
        if ((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $catalog)) -cne $plan.Identity.CatalogSha256 -or
            @($catalog.Candidates).Count -ne 1 -or $catalog.Candidates[0].Digest -cne $Node.Digest) {throw 'QUALITY: local catalog changed.'}
        $qualityStore=New-AdaptiveCampaignStore $Root $plan.Identity
        if ($qualityStore.IdentityHash -cne $plan.Replay.Campaign) {throw 'QUALITY: replay campaign identity changed.'}
        $qualityCacheVerified=@{Value=$false}
        $qualityAdmit={
            param($candidate,$probe)
            $estimate=if($qualityCacheVerified.Value){Get-AdaptiveContextBufferEstimate $candidate $probe.Context -EffectiveKvCache $plan.Replay.Cache -VerifiedFlashAttention}else{Get-AdaptiveContextBufferEstimate $candidate $probe.Context}
            $buffer=Get-AdaptiveDraftBufferBytes $candidate $probe $estimate
            if (!$buffer) {return @{Status='METADATA_REQUIRED'}}
            $disk=Get-AdaptiveDiskBytes $Root
            $inventory=@{TotalRamBytes=$hardware.RamBytes;AvailableRamBytes=(Get-AdaptivePhysicalFreeBytes);ModelDiskFreeBytes=$disk
                ReportDiskFreeBytes=$disk;SharedDiskVolume=$true;DedicatedVerified=$false;DedicatedShared=$true}
            Get-AdaptiveHardwareAdmission $candidate $inventory $buffer
        }
        $qualityJournal={param($state,$candidate,$probe) Set-AdaptiveOwnershipJournal $qualityStore $state $candidate $probe -SessionNonce $session.Nonce}
        $qualityProfileStart={param($candidate,$probe) New-AdaptiveLogCursor $session}
        $qualityProfileVerify={
            param($candidate,$probe,$cursor)
            $fresh=Read-AdaptiveFreshLog $session $cursor
            if ($externalPair){Get-AdaptiveExternalRunnerEvidence $fresh $plan.Replay.Cache $probe $externalPair (Join-Path $session.ModelsDirectory 'blobs')}
            else{Get-AdaptiveRunnerLaunchEvidence $fresh $plan.Replay.Cache -Probe $probe}
        }
        # Fresh minimum-context check establishes quantized KV evidence for this launch.
        # No credit from old log files or cached performance checkpoints.
        $retrievalReceipt=Get-AdaptivePrivateRetrievalReceipt $plan
        $revalidation=@($plan.Qualification.ContextResults[0].BestSettings)
        if($plan.Replay.Probe.Context -ne $revalidation[0].Context){$revalidation+=@($plan.Replay.Probe)}
        foreach($probe in $revalidation){
            if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(90)) {return @{Status='QUALITY_TIME_DEFERRED';FunctionalComplete=$false}}
            $evaluateRetrieval=([bool]$FinalistEvidence -and !$retrievalReceipt -and $probe.Context -eq $plan.Replay.Probe.Context)
            $check=Invoke-AdaptiveRuntimeProbe $catalog.Candidates[0] $probe $DeadlineUtc $qualityAdmit $qualityJournal -Request $privateQualityRequest -ProfileStart $qualityProfileStart -ProfileVerify $qualityProfileVerify -EvaluateRetrieval:$evaluateRetrieval
            if ($check.EffectiveProfile.Status -cne 'VERIFIED' -or $check.EffectiveProfile.EffectiveKvCache -cne $plan.Replay.Cache -or
                !(Get-AdaptiveContextDecision $probe $check).ContextQualified) {
                return @{Status='QUALITY_REVALIDATION_DEFERRED';Reason=$check.Status;Context=$probe.Context;FunctionalComplete=$false}
            }
            if($evaluateRetrieval){
                if($check.RetrievalStatus -cnotin @('PASSED','FAILED') -or $check.RetrievalDiagnostic.EvidenceValid -ne $true){return @{Status='QUALITY_RETRIEVAL_DEFERRED';FunctionalComplete=$false}}
                # Keep the cognitive result independent of programming scores.
                # Bind it to the exact replay and verified measured context.
                $retrievalReceipt=[ordered]@{Schema=1;ReplaySha256=$plan.ReplaySha256;PolicySha256=$plan.Replay.PolicySha256;Digest=$Node.Digest;Cache=$plan.Replay.Cache;Context=$probe.Context;Status=$check.RetrievalStatus;Diagnostic=$check.RetrievalDiagnostic}
                $retrievalBytes=Get-AdaptiveJsonBytes $retrievalReceipt
                $retrievalPath=Join-Path $plan.Directory "retrieval-quality-$($plan.ReplaySha256).json"
                if(![IO.File]::Exists($retrievalPath)){Write-AdaptiveAtomicBytes $retrievalPath (Get-AdaptiveJsonBytes ([ordered]@{Sha256=(Get-AdaptiveSha256 $retrievalBytes);Receipt=$retrievalReceipt}))}
                $retrievalReceipt=Get-AdaptivePrivateRetrievalReceipt $plan
            }
            $qualityCacheVerified.Value=$true
        }
        $reviewMeasure={
            param($candidate,$probe,$case)
            Invoke-AdaptiveRuntimeProbe $candidate $probe $DeadlineUtc $qualityAdmit $qualityJournal -Request $privateQualityRequest -ProfileStart $qualityProfileStart -ProfileVerify $qualityProfileVerify -ReviewCase $case
        }
        if (!$prior -or $prior.Status -cne "HEURISTIC_COMPLETED") {
            Invoke-AdaptiveHeuristicReviews @($plan.Qualification) $catalog $qualityStore $session.Version $DeadlineUtc $reviewMeasure -ReplayEvidenceSha256 $plan.ReplaySha256
        }
        Write-AdaptiveCampaignReport $qualityStore $plan.Performance $DeadlineUtc $StartedUtc
        $receipt=Get-AdaptivePrivateHeuristicReceipt $plan
        if (!$receipt) {return @{Status='HEURISTIC_RESUMABLE';FunctionalComplete=$false}}
        $receipt.FunctionalAdmission=$functionalAdmission
        if($retrievalReceipt){$receipt.Retrieval=$retrievalReceipt}
        if ($receipt.Status -ceq 'HEURISTIC_COMPLETED' -and (!$TaskBundle -or ![IO.File]::Exists($TaskBundle))) {
            $receipt.Functional=@{Status=if(!$TaskBundle){'FUNCTIONAL_DEFERRED_NO_SANDBOX'}else{'FUNCTIONAL_TASK_BUNDLE_REQUIRED'};Complete=$false}
            $receipt.FunctionalComplete=$false
        } elseif ($receipt.Status -ceq 'HEURISTIC_COMPLETED') {
            $receipt.Functional=Invoke-AdaptivePrivateFunctionalChild $Python $RepositoryRoot $TaskBundle $plan $functionalAdmission $catalog.Candidates[0] $plan.Replay.Probe $DeadlineUtc $privateQualityRequest $qualityAdmit $qualityJournal $qualityProfileStart $qualityProfileVerify ('thinking' -cin @($session.Show.capabilities))
            $receipt.FunctionalComplete=$receipt.Functional.Complete -eq $true
        }
        $currentQualitySource=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @(Get-AdaptiveStageSourceRecords $RepositoryRoot 'Quality'))
        if($plan.Replay.QualitySourceSha256 -cne $currentQualitySource){throw 'QUALITY: source changed during evaluation.'}
        $receipt
    } finally {if($session){Stop-AdaptiveOwnedServer $session}}
}
