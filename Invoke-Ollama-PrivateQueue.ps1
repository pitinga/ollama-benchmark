#requires -Version 7.2
[CmdletBinding()]
param([string]$CatalogPath,[string]$CatalogSha256,[switch]$Discover,[switch]$RefreshInputs,
    [string]$ReviewPath,[string]$ReviewSha256,[switch]$AutoReview,
    [Parameter(Mandatory)][string]$OllamaExecutable,[string]$ProtectedModelsDirectory,
    [string]$StateParent=$PSScriptRoot,[string]$Python="python",[string]$TaskBundle=(Join-Path $PSScriptRoot "quality-data/tasks.json"),
    [ValidateRange(11435,65535)][int]$Port=11435,[ValidateRange(0.1,12)][double]$Hours=12,
    [string]$AlpineImagePath)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
if (!$IsWindows) {throw 'Private queue pilot requires Windows.'}
foreach($module in @('Policy','Metadata','Catalog','RemoteCatalog','SourceInventory','Hardware','Compression','Scheduler','Qualification','Transport','Advanced','Runtime','Checkpoint','Campaign','Functional','Heuristic','Reports','Download','PrivateStore','OwnedServer','PrivatePilot','PrivateQueue','PrivateBroker','PrivateQuality','AutoReview','AutoInputs','Frontier','FrontierQueue','AlpineImage')) {
    . (Join-Path $PSScriptRoot "adaptive/$module.ps1")
}
if (!$ProtectedModelsDirectory) {
    $ProtectedModelsDirectory=$env:OLLAMA_MODELS
    if (!$ProtectedModelsDirectory) {$ProtectedModelsDirectory=[Environment]::GetEnvironmentVariable('OLLAMA_MODELS','User')}
    if (!$ProtectedModelsDirectory) {$ProtectedModelsDirectory=[Environment]::GetEnvironmentVariable('OLLAMA_MODELS','Machine')}
    if (!$ProtectedModelsDirectory) {$ProtectedModelsDirectory=Join-Path $HOME '.ollama/models'}
}
$ProtectedModelsDirectory=[IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($ProtectedModelsDirectory))
$StateParent=Assert-AdaptiveStagePath $StateParent -MayNotExist
$root=Assert-AdaptiveSeparateStorePath (Join-Path $StateParent 'ollama-benchmark-adaptive') $ProtectedModelsDirectory
$started=[datetime]::UtcNow;$deadline=$started.AddHours($Hours)
if ($Discover -and ($CatalogPath -or $CatalogSha256)){throw 'QUEUE: choose discovery or pinned catalog.'}
if (!$Discover -and (!$CatalogPath -or !$CatalogSha256)){throw 'QUEUE: -Discover or pinned catalog required.'}
if ($Discover){$AutoReview=$true}
if ($RefreshInputs -and !$AutoReview){throw 'QUEUE: refresh requires automatic inputs.'}
if ($AutoReview -and ($ReviewPath -or $ReviewSha256)){throw 'QUEUE: choose automatic or explicit review.'}
if (!$AutoReview -and (!$ReviewPath -or !$ReviewSha256)){throw 'QUEUE: explicit review or -AutoReview required.'}
$locks=Enter-AdaptiveCampaignLocks $StateParent
$queueError=$null
try {
    $logDirectory=Assert-AdaptiveStagePath (Join-Path $root 'operational-logs') -MayNotExist
    $null=[IO.Directory]::CreateDirectory($logDirectory)
    $script:AdaptiveOperationLogPath=Assert-AdaptiveStagePath (Join-Path $logDirectory "$([guid]::NewGuid().ToString('N')).jsonl") -MayNotExist
    Write-AdaptiveOperationalEvent 'SESSION_STARTED' @{BudgetHours=$Hours;DeadlineUtc=$deadline.ToString('o')}
    Write-Host "[LOG] $script:AdaptiveOperationLogPath"
    Repair-AdaptiveOfflineServerReceipts $root
    Repair-AdaptiveOfflineProbeJournals $root
    Assert-AdaptiveNoOutstandingOwnership $root
    $offline={param($models) Test-AdaptivePrivatePilotOffline $root $Port -IgnorePreferredListener}
    if (!(& $offline $null)) {throw 'QUEUE: prior server or listener requires review.'}
    $exe=Assert-AdaptiveStagePath $OllamaExecutable
    if ([IO.Path]::GetFileName($exe) -ine 'ollama.exe') {throw 'QUEUE: exact Ollama executable required.'}
    $frontierPolicy=Get-AdaptiveFrontierPolicy
    $hardware=Get-AdaptivePilotHardware
    if ($AutoReview) {
        $inputSources=@(Get-AdaptiveStageSourceRecords $PSScriptRoot 'Catalog')
        $inputIdentity=[ordered]@{Schema=1;Policy='AUTO_INPUTS_STRICT_SOURCE_V1';PolicySha256=$frontierPolicy.PolicySha256;PreferredWeight=$frontierPolicy.InitialWeight;TotalRamBytes=$hardware.RamBytes;Hardware=$hardware
            SourceSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $inputSources));LicenseReferenceSha256=(Get-AdaptiveLicenseReferenceIdentity)
            ExecutableSha256=(Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
            PinnedCatalogSha256=$CatalogSha256;OllamaVersion='0.40.21'}
        $inputs=Get-AdaptiveAutomaticQueueInputs $root $inputIdentity $deadline -Refresh:$RefreshInputs -PinnedCatalogPath $CatalogPath -PinnedCatalogSha256 $CatalogSha256 -PrefetchNext:$Discover -AlternateBatches:$Discover -PreferredWeight $frontierPolicy.InitialWeight
        $CatalogPath=$inputs.Catalog.Path;$CatalogSha256=$inputs.Catalog.Sha256
        $ReviewPath=$inputs.Review.Path;$ReviewSha256=$inputs.Review.Sha256
        Write-Host "Automatic batch: $($inputs.BatchRole) | Catalog: $CatalogSha256 | Review: $ReviewSha256"
    }
    $catalog=Read-AdaptiveRemoteCatalog (Assert-AdaptiveStagePath $CatalogPath) $CatalogSha256 '0.40.21'
    if($catalog.SelectionPolicy -cne 'REVIEWED_SOURCE_V1'){throw 'QUEUE: strict source selection required for current benchmark.'}
$null=Assert-AdaptiveStagePath $ReviewPath
if ($ReviewSha256 -cnotmatch '^[a-f0-9]{64}$' -or (Get-FileHash -LiteralPath $ReviewPath -Algorithm SHA256).Hash -ine $ReviewSha256) {throw 'QUEUE: review snapshot digest mismatch.'}
if ([IO.FileInfo]::new($ReviewPath).Length -gt 4MB) {throw 'QUEUE: review document exceeds metadata budget.'}
$reviewBytes=[IO.File]::ReadAllBytes($ReviewPath)
if ((Get-AdaptiveSha256 $reviewBytes) -cne $ReviewSha256) {throw 'QUEUE: review document changed.'}
$reviews=[Text.UTF8Encoding]::new($false,$true).GetString($reviewBytes)|ConvertFrom-Json -AsHashtable
if ($reviews.CatalogSha256 -cne $CatalogSha256) {throw 'QUEUE: review snapshot not bound to catalog.'}
    $nodes=New-AdaptivePrivateQueue $catalog $reviews
    $initialAdmitted=@($nodes|Where-Object InitialStatus -ceq 'PENDING').Count
    Write-Host ("[{0:HH:mm:ss}] [QUEUE] {1} discovered; {2} admitted; {3} waiting for Q4 evidence" -f (Get-Date),$nodes.Count,$initialAdmitted,@($nodes|Where-Object InitialStatus -ceq 'WAITING_Q4_EVIDENCE').Count)
    foreach($statusGroup in @($nodes|Group-Object -Property { [string]$_['Status'] }|Sort-Object Count -Descending)){Write-Host ("[QUEUE] {0}: {1}" -f $statusGroup.Name,$statusGroup.Count)}
    $sources=@(Get-AdaptiveStageSourceRecords $PSScriptRoot 'Queue')
    $sources+=@([ordered]@{Name='queue-entry';Hash=(Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash})
    $sources+=@([ordered]@{Name='license-references';Hash=(Get-AdaptiveLicenseReferenceIdentity)})
    $identity=[ordered]@{Schema=1;Protocol='3.8';EvaluationOrder=$frontierPolicy.Methodology;PolicySha256=$frontierPolicy.PolicySha256;CatalogSha256=$CatalogSha256;ReviewSha256=$ReviewSha256;Hardware=$hardware
        ExecutableSha256=(Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
        SourceSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $sources));Caches=$frontierPolicy.Caches;FrontierPolicy=$frontierPolicy;EndpointPolicy='PRIVATE_LOOPBACK_DYNAMIC_V1'
        OllamaVersion='0.40.21';SelectionPolicy=if($catalog.SelectionPolicy){$catalog.SelectionPolicy}else{'LEGACY_UNFILTERED'}
        ProtectedModelsDirectory=$ProtectedModelsDirectory;Workload=(Get-AdaptivePolicy -Frontier)}
    $identityBytes=Get-AdaptiveJsonBytes $identity
    $queueId=Get-AdaptiveSha256 $identityBytes
    $directory=Assert-AdaptiveStagePath (Join-Path $root "private-queues/$queueId") -MayNotExist
    $null=[IO.Directory]::CreateDirectory($directory)
    $idPath=Join-Path $directory 'identity.json'
    if (![IO.File]::Exists($idPath)){Write-AdaptiveAtomicBytes $idPath $identityBytes}
    if ((Get-FileHash -LiteralPath $idPath -Algorithm SHA256).Hash -ine $queueId){throw 'QUEUE: identity changed.'}
    $summaryPath=Join-Path $directory 'queue-summary.json'
    $conditionalQ5=@{Root=$root;Nodes=$nodes;QueueIdentity=$queueId}
    $queueFamilyHistory=[Collections.Generic.List[string]]::new()
    if ([IO.File]::Exists($summaryPath)) {
        $prior=Read-AdaptiveStageJson $summaryPath
        if ($prior.Queue -cne $queueId -or $prior.Methodology -cne $frontierPolicy.Methodology -or $prior.PolicySha256 -cne $frontierPolicy.PolicySha256 -or @($prior.Candidates).Count -ne $nodes.Count){throw 'FRONTIER: resume identity mismatch.'}
        foreach($node in @($nodes|Where-Object {$_.InitialStatus -cin @('PENDING','WAITING_Q4_EVIDENCE')})){
            $old=@($prior.Candidates|Where-Object {$_.Name -ceq $node.Name -and $_.Digest -ceq $node.Digest})
            if($old.Count -ne 1){throw 'FRONTIER: missing resume candidate.'}
            $node.EverAttempted=($old[0].EverAttempted -eq $true -or $old[0].AttemptedThisRun -eq $true -or @($old[0].Profiles).Count -gt 0 -or @($old[0].ScreeningProfiles).Count -gt 0)
            foreach($field in @('ScreeningProfiles','Profiles')){
                Assert-AdaptiveUniqueCacheEvidence @($old[0][$field]) -Scope 'frontier resume'
                $phase=if($field -ceq 'ScreeningProfiles'){'A'}else{'B'}
                foreach($savedProfile in @($old[0][$field])){
                    $null=Get-AdaptiveFrontierReceipt $root $queueId $node $savedProfile $phase
                    $node[$field]+= @($savedProfile)
                }
            }
        }
        foreach($node in @($nodes|Where-Object {$_.InitialStatus -ceq 'WAITING_Q4_EVIDENCE' -and @($_.Profiles).Count})){
            $auth=Get-AdaptivePrivateQ5Authorization $root $nodes $queueId $node
            if(!$auth){throw 'FRONTIER: resumed Q5 authorization missing.'}
            $node.Q5AuthorizationSha256=$auth.Sha256
            $node.Status='PENDING'
            foreach($savedProfile in $node.Profiles){
                $profileIdentity=Read-AdaptiveStageJson (Join-Path $root "$($savedProfile.Campaign)/identity.json")
                if($profileIdentity.Q5AuthorizationSha256 -cne $auth.Sha256){throw 'FRONTIER: resumed Q5 authorization changed.'}
            }
        }
    }
    $verifyCompletedQuality={
        param($candidate)
        $qualityPlan=Get-AdaptivePrivateQualityPlan $root $candidate $queueId
        Get-AdaptivePrivateQualityCompletion $qualityPlan $TaskBundle $PSScriptRoot
    }
    # Reconstruct from file-backed evidence, never trust the old queue label.
    foreach($node in @($nodes|Where-Object {$_.Status -ceq 'QUALITY_PENDING'})){
        $completed=& $verifyCompletedQuality $node
        if ($completed){
            $node.Quality=$completed
            if ($completed.FunctionalComplete -eq $true){$node.Status='QUALITY_COMPLETED'}
        }
    }
    $save={
        param($queueRows,$branchStates=@(),$qualityRows=@(),$ranking=@(),$batchProgress)
        $rows=@(foreach($row in $queueRows){$record=[ordered]@{Name=$row.Name;Family=$row.Family;Digest=$row.Digest;Quantization=$row.Quantization
            SizeBytes=$row.SizeBytes;Status=$row.Status;Profiles=@($row.Profiles);ScreeningProfiles=@($row.ScreeningProfiles)
            Quality=$row.Quality;StorageStatus=$row.StorageStatus;RamAdmission=$row.RamAdmission;ReviewStatus=$row.ReviewStatus;SelectionDecision=$row.SelectionDecision;LicensePolicy=$row.Review.LicensePolicy;LicensePolicySha256=$row.Review.LicensePolicySha256;MetadataIssue=$row.Candidate.MetadataIssue;MetadataAttempted=$row.Candidate.MetadataAttempted;CapabilityEvidence=$row.Candidate.CapabilityEvidence;AttemptedThisRun=$row.Attempted;Q5AuthorizationSha256=$row.Q5AuthorizationSha256;PairKey=(Get-AdaptiveReviewedPairKey $row);Comparison=$null}
            if($row.EverAttempted){$record.EverAttempted=$true}
            if($row.BranchPrune){$record.BranchPrune=$row.BranchPrune;$record.BranchPruneSha256=$row.BranchPruneSha256}
            $record
        })
        Write-AdaptiveAtomicBytes $summaryPath (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;Queue=$queueId;Coverage='REVIEWED_FRONTIER_BATCH';Methodology=$frontierPolicy.Methodology;PolicySha256=$frontierPolicy.PolicySha256;Branches=@($branchStates);FinalistQuality=@($qualityRows);FamilyRanking=@($ranking)
            BatchProgress=$batchProgress;BatchPerformanceComplete=($batchProgress.BatchPerformanceComplete -eq $true);BatchQualityComplete=($batchProgress.BatchQualityComplete -eq $true)
            GlobalCoverageComplete=$false;GlobalCoverageStatus='NOT_ATTESTED_PARTIAL_CATALOG';QualityComplete=$false;FamilyHistory=$queueFamilyHistory.ToArray();FunctionalMode=if($TaskBundle){'ISOLATED_TASK_BUNDLE'}else{'FUNCTIONAL_DEFERRED_NO_SANDBOX'};UpdatedUtc=[datetime]::UtcNow.ToString('o');Candidates=$rows
            BranchInventory=(Get-AdaptivePrivateBranchInventory $queueRows);WeightComparisons=@(Get-AdaptivePrivateWeightComparisons $queueRows)})) -Replace
    }
    $reject={
        param($queueNode,$until)
        Assert-AdaptiveNoOutstandingOwnership $root
        if (!(& $offline $null)) {throw 'QUEUE: offline proof required before eviction.'}
        Write-AdaptivePrivateQueueRejection $root $queueNode $queueId
        if ($until -gt [datetime]::UtcNow.AddSeconds(10)) {
            $result=Invoke-AdaptivePrivateStoreEviction $root $queueNode.Digest $ProtectedModelsDirectory $until $offline
            Write-Host "$($queueNode.Name) | $($result.Status)"
        }
    }
    # Recover interrupted/unfinished rejection cleanup before new downloads.
    foreach($node in @($nodes|Where-Object {$_.Status -ceq 'CONFIRMED_REJECTED'})){& $reject $node $deadline}
    $evictForSpace={
        param($victim,$bytes,$until)
        Assert-AdaptiveNoOutstandingOwnership $root
        if (!(& $offline $null)){throw 'QUEUE: private server must be offline before reclamation.'}
        Invoke-AdaptivePrivateStoreEviction $root $victim.Digest $ProtectedModelsDirectory $until $offline -AdditionalBytes $bytes
    }
    # Finish previously interrupted owned-store evictions even without pressure.
    $null=Invoke-AdaptivePrivateQueueReclamation $root $nodes $queueId '' 0 $deadline $evictForSpace -VerifyCompletedQuality $verifyCompletedQuality
    $prepare={
        param($queueNode,$until)
        Assert-AdaptiveNoOutstandingOwnership $root
        if ($queueNode.Quantization -ceq 'Q5_K_M' -and !(Assert-AdaptivePrivateQ5Authorization $conditionalQ5 $queueNode.Candidate $queueNode.Review)){
            return @{Status='WAITING_Q4_EVIDENCE'}
        }
        if (!(& $offline $null)) {throw 'QUEUE: offline proof required before preparation.'}
        # Screen at the actual minimum context before allocating a download.
        # Retain the immutable 2K metadata baseline for existing staging
        # receipts, but do not use it as the 8K admission decision.
        $frontierMinimum=(Get-AdaptiveFrontierPolicy).MinimumContext
        if($queueNode.Review.Geometry.MaximumContext -and $queueNode.Review.Geometry.MaximumContext -lt $frontierMinimum){return @{Status='UNSUPPORTED_CONTEXT'}}
        $reviewedMinimum=Get-AdaptiveReviewedContextBufferEstimate $queueNode.Review $frontierMinimum
        if(!$reviewedMinimum){return @{Status='REMOTE_GEOMETRY_REVIEW_REQUIRED'}}
        $requiredRam=[long]($queueNode.SizeBytes+$reviewedMinimum.Bytes+(Get-AdaptivePolicy).ReserveRamBytes)
        if($requiredRam -gt $hardware.RamBytes){return @{Status='HARDWARE_INELIGIBLE';RequiredRamBytes=$requiredRam;TotalRamBytes=[long]$hardware.RamBytes}}
        $stageDir=Join-Path $root "download-staging/$($queueNode.Digest)"
        $promotionPath=Join-Path $stageDir 'promotion.json'
        if ([IO.File]::Exists($promotionPath)) {
            $promotion=Read-AdaptiveStageJson $promotionPath
            $evictionPath=Join-Path $stageDir 'private-eviction.json'
            if ([IO.File]::Exists($evictionPath) -and $promotion.State -cne 'REARMED') {
                $eviction=Read-AdaptiveStageJson $evictionPath
                if ($eviction.State -ceq 'INTENT') {
                    $null=Invoke-AdaptivePrivateStoreEviction $root $queueNode.Digest $ProtectedModelsDirectory $until $offline
                }
                $null=Invoke-AdaptivePrivateStoreRearm $root $queueNode.Digest $ProtectedModelsDirectory $until $offline
            } elseif ($promotion.State -ceq 'REARMED') {
                $null=Invoke-AdaptivePrivateStoreRearm $root $queueNode.Digest $ProtectedModelsDirectory $until $offline
            } elseif ($promotion.State -cin @('DONE','INTENT')) {
                $queueNode.StorageStatus='PRIVATE_STORE_PRESENT'
                return @{Status='READY'}
            } else {throw 'QUEUE: unexpected promotion state.'}
        }
        # Resolve the tag again, then refuse any change of immutable digest
        # or size. Native Ollama pull is intentionally not used.
        try {$fresh=Get-AdaptiveRegistryManifest $queueNode.Family $queueNode.Tag $until -IncludeRaw}
        catch {return @{Status='REMOTE_MANIFEST_UNAVAILABLE'}}
        if ($fresh.Digest -cne $queueNode.Digest -or $fresh.SizeBytes -ne $queueNode.SizeBytes) {return @{Status='REMOTE_MANIFEST_CHANGED'}}
        $disk=Get-AdaptiveDiskBytes $root
        $inventory=@{TotalRamBytes=$hardware.RamBytes;AvailableRamBytes=(Get-AdaptivePhysicalFreeBytes);ModelDiskFreeBytes=$disk
            ReportDiskFreeBytes=$disk;SharedDiskVolume=$true;DedicatedVerified=$false;DedicatedShared=$true}
        $staged=Invoke-AdaptiveStagedDownload $queueNode.Candidate $fresh.RawBytes $queueNode.Review $inventory $queueNode.Review.ContextBufferBytes $root $until -ConditionalQ5 $conditionalQ5 -ProtectedModelsDirectory $ProtectedModelsDirectory -AssertOffline $offline
        # First staging tries exact missing bytes and staging reclamation.
        # Only then reclaim installed private stores. Recheck real disk space
        # and retry at most twice (initial floor then exact missing bytes).
        for($attempt=0;$attempt -lt 2 -and $staged.Status -ceq 'DISK_ADMISSION_DEFERRED';$attempt++){
            $required=if($null -ne $staged.AdditionalDiskBytes){[long]$staged.AdditionalDiskBytes}else{[long]$queueNode.SizeBytes+$fresh.RawBytes.Length+1MB}
            $reclaimed=Invoke-AdaptivePrivateQueueReclamation $root $nodes $queueId $queueNode.Digest $required $until $evictForSpace -VerifyCompletedQuality $verifyCompletedQuality
            if ($reclaimed.Status -cne 'SPACE_AVAILABLE'){break}
            $staged=Invoke-AdaptiveStagedDownload $queueNode.Candidate $fresh.RawBytes $queueNode.Review $inventory $queueNode.Review.ContextBufferBytes $root $until -ConditionalQ5 $conditionalQ5 -ProtectedModelsDirectory $ProtectedModelsDirectory -AssertOffline $offline
        }
        if ($staged.Status -cne 'STAGED_NOT_INSTALLED') {
            if ($staged.RamAdmission){
                $queueNode.RamAdmission=$staged.RamAdmission
                $ram=$staged.RamAdmission
                Write-Host ("[RAM] {0}: available {1:N3} GiB | estimated required including reserve {2:N3} GiB | reserve {3:N3} GiB | weights {4:N1} MiB | context/buffers {5:N3} GiB" -f $staged.Status,($ram.AvailableBytes/1GB),($ram.RequiredBytes/1GB),($ram.ReserveBytes/1GB),($ram.ModelBytes/1MB),($ram.ContextBufferBytes/1GB))
            }
            return @{Status=$staged.Status}
        }
        $queueNode.StorageStatus='STAGED_NOT_INSTALLED'
        @{Status='READY'}
    }
    $run={
        param($queueNode,$cache,$until,[bool]$screenOnly=$false)
        $out=Invoke-AdaptivePrivatePilotLocked $PSScriptRoot $root $queueNode.Digest $ProtectedModelsDirectory $exe $started $until -Cache $cache -Port $Port -QueueIdentity $queueId -ExpectedQuantization $queueNode.Quantization -ReviewedContextBufferBytes $queueNode.Review.ContextBufferBytes -AutomaticReview $queueNode.Review -ConditionalQ5 $conditionalQ5 -RemoteCandidate $queueNode.Candidate -ScreenOnly:$screenOnly -Frontier -AlpineImagePath $AlpineImagePath
        if ($out.Status -cne 'PERFORMANCE_RECORDED') {return @{Status=$out.Status}}
        $ref=[ordered]@{Cache=$cache;Campaign=$out.Store.IdentityHash;SummarySha256=(Save-AdaptivePrivateQueueProfileSnapshot $out.Store.Directory)}
        $null=Get-AdaptivePrivateQueueProfileEvidence $root $ref $queueNode.Digest $queueId
        @{Status='PERFORMANCE_RECORDED';Profile=$ref}
    }
    $runQuality={
        param($queueNode,$until,$finalistEvidence)
        # Retrieval and lexical quality are local non-execution evidence.
        # The quality worker itself defers functional execution without a sandbox.
        $qualityPlan=Get-AdaptivePrivateQualityPlan $root $queueNode $queueId -FinalistEvidence $finalistEvidence
        if ($qualityPlan) {
            $completed=Get-AdaptivePrivateQualityCompletion $qualityPlan $TaskBundle $PSScriptRoot
            if ($completed){return $completed}
            $priorQuality=Get-AdaptivePrivateHeuristicReceipt $qualityPlan
            if (!$priorQuality -or $priorQuality.Status -cne 'HEURISTIC_COMPLETED' -or [IO.File]::Exists($TaskBundle)) {
                $ready=& $prepare $queueNode $until
                if ($ready.Status -cne 'READY'){return @{Status=$ready.Status;FunctionalComplete=$false}}
                $promoted=Invoke-AdaptivePrivateStorePromotion $root $queueNode.Digest $ProtectedModelsDirectory $until $offline
                if ($promoted.Status -cne 'PRIVATE_STORE_PREPARED_NOT_RUNTIME_VERIFIED'){return @{Status=$promoted.Status;FunctionalComplete=$false}}
                if ($queueNode.Review.Method -ceq 'BOUNDED_AUTO_REVIEW_V1'){
                    Assert-AdaptiveAutomaticReviewStore $root $queueNode.Digest $queueNode.Review $until
                }
                $queueNode.StorageStatus='PRIVATE_STORE_PRESENT'
            }
        }
        Invoke-AdaptivePrivateHeuristicReplayLocked $root $queueNode $queueId $ProtectedModelsDirectory $exe $started $until $Port -Python $Python -TaskBundle $TaskBundle -RepositoryRoot $PSScriptRoot -ConditionalQ5 $conditionalQ5 -FinalistEvidence $finalistEvidence -AlpineImagePath $AlpineImagePath
    }
    $resolveQ5={param($queueRows) Resolve-AdaptivePrivateQ5Admissions $root $queueRows $queueId}
    Invoke-AdaptiveFrontierQueue $root $queueId $nodes $deadline $prepare $run $save $runQuality $resolveQ5 -QueueIdentityRecord $identity
    # Bounded batches are not complete family catalogs. No legacy advance
    # or cross-batch pruning using old performance receipts.
    $attemptedCount=@($nodes|Where-Object Attempted).Count
    $profileCount=0;$screenProfileCount=0;foreach($node in $nodes){$profileCount+=@($node.Profiles).Count;$screenProfileCount+=@($node.ScreeningProfiles).Count}
    Write-Host "[SUMMARY] Screening profiles: $screenProfileCount; full/rejection profile references: $profileCount"
    Write-Host ("[{0:HH:mm:ss}] [SUMMARY] Discovered: {1} | Initially admitted: {2} | Attempted this run: {3} | Recorded profiles (including resumed): {4}" -f (Get-Date),$nodes.Count,$initialAdmitted,$attemptedCount,$profileCount)
    if (!$initialAdmitted -and !$profileCount -and !$screenProfileCount){Write-Warning '[SUMMARY] NO_CANDIDATE_ADMITTED: no inference was scheduled. Inspect review and metadata statuses.'}
    elseif (!$profileCount){Write-Warning '[SUMMARY] NO_FULL_PROFILE: screening or deferred receipts only; inspect probe checkpoints.'}
    foreach($statusGroup in @($nodes|Group-Object -Property { [string]$_['Status'] }|Sort-Object Count -Descending)){Write-Host ("[SUMMARY] {0}: {1}" -f $statusGroup.Name,$statusGroup.Count)}
    Write-Host "Reviewed private queue results: $summaryPath"
    $statusCounts=[ordered]@{}
    foreach($row in $nodes){
        if ([string]::IsNullOrWhiteSpace([string]$row.Status)){throw 'QUEUE: empty status in final summary.'}
        $statusCounts[[string]$row.Status]=1+[int]$statusCounts[[string]$row.Status]
    }
    Write-AdaptiveOperationalEvent 'SESSION_FINISHED' @{Queue=$queueId;Discovered=$nodes.Count;Attempted=$attemptedCount;Profiles=$profileCount;ScreeningProfiles=$screenProfileCount;StatusCounts=$statusCounts}
} catch {
    $queueError=$_
    # Do not mask the original or compound cleanup exception if logging fails.
    try {
        $message=$queueError.Exception.Message
        $kind=if($message -cmatch '^[A-Z_]+:'){$Matches[0].TrimEnd(':')}else{'UNCLASSIFIED'}
        Write-AdaptiveOperationalEvent 'SESSION_FAILED' @{Kind=$kind;ErrorSha256=(Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($message)));CleanupFailed=($message -match 'cleanup failed:')}
    } catch {Write-Warning 'Could not persist operational failure record.'}
    throw $queueError
} finally {
    $script:AdaptiveOperationLogPath=$null
    Exit-AdaptiveCampaignLocks $locks -PrimaryException $queueError.Exception
}
