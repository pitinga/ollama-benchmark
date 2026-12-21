#requires -Version 7.2
# Explicit reviewed-candidate queue. No automatic trust in discovered tags,
# no scoring of blocked candidates, no inference on the user's model store.
# Explicit branch review is separate from tag-derived hints. The caller
# already pins the catalog/review document to exact SHA-256 identities.
# Automatic metadata cannot invent a release, tuning or model kind.
function Get-AdaptivePrivateReviewedBranch {
    param($Node)
    $review=$Node.Review;$e=$review.BranchEvidence
    if (!$e -or $review.BranchEvidenceSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $e)) -cne $review.BranchEvidenceSha256 -or
        $e.Method -cnotin @('EXPLICIT_REVIEWED_COMPARABLE_BRANCH_V1','PUBLISHER_DOCUMENTED_COMPARABLE_BRANCH_V1') -or
        $e.ManifestDigest -cne $Node.Digest -or $review.ManifestDigest -cne $Node.Digest -or
        $e.Family -cne $Node.Family -or $e.Quantization -cne $Node.Quantization -or
        $e.ParametersB -ne $Node.ParametersB -or $e.Architecture -cne $review.Geometry.Architecture -or
        $review.GeometryVerified -ne $true -or $e.BackendProfile -cne 'PRIVATE_ADAPTIVE_DUAL_CACHE_V1' -or
        $e.SourceRevision -cnotmatch '^https://(?:huggingface\.co|github\.com)/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/(?:blob|tree)/[a-f0-9]{40}(?:/[A-Za-z0-9_./-]+)?$' -or
        $e.SourceSha256 -cnotmatch '^[a-f0-9]{64}$' -or $e.SourceReviewed -ne $true -or
        $review.ExternalDraft -or $Node.Candidate.DraftConfig -or $Node.Quantization -cnotin @('Q2_K','Q3_K_M','Q4_K_M')){
        return
    }
    if($e.Method -ceq 'PUBLISHER_DOCUMENTED_COMPARABLE_BRANCH_V1'){
        $expected=Get-AdaptiveDocumentedComparableBranch $Node.Candidate $review
        if(!$expected -or (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $expected)) -cne $review.BranchEvidenceSha256){return}
    }
    # An explicit reviewed source, not merely a self-declared GGUF revision.
    # The source content is supplied/reviewed externally; no automatic
    # extraction/verification of developer or release is claimed here.
    foreach($key in @('Family','Release','Architecture','ModelKind','Tuning','Quantization','BackendProfile')){
        if($e.$key -isnot [string] -or $e.$key -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$'){return}
    }
    if($e.ParametersB -isnot [ValueType] -or $e.ParametersB -is [bool]){return}
    if($e.ModelKind -ceq 'moe'){
        if(!$review.Geometry.MemoryGeometry.ExpertGeometry -or $e.ActiveParametersB -isnot [ValueType] -or $e.ActiveParametersB -is [bool]){return}
    }elseif($e.ModelKind -cne 'dense' -or $review.Geometry.MemoryGeometry.ExpertGeometry -or $null -ne $e.ActiveParametersB){return}
    $key=Get-ComparableBranchKey $e
    if($key){[ordered]@{Key=$key;Identity=$e;EvidenceSha256=$review.BranchEvidenceSha256}}
}
function New-AdaptivePrivateQueue {
    param([Parameter(Mandatory)]$Catalog,[Parameter(Mandatory)]$ReviewDocument)
    if ($ReviewDocument.Schema -ne 1 -or $ReviewDocument.Reviews -isnot [Collections.IList]) {throw 'QUEUE: invalid review document.'}
    $reviews=@{}
    $reviewOutcomes=@{}
    foreach($outcome in @($ReviewDocument.Outcomes)){
        if ($outcome -and $outcome.Name -and $outcome.Status){$reviewOutcomes[[string]$outcome.Name]=[string]$outcome.Status}
    }
    foreach($review in $ReviewDocument.Reviews) {
        $digest=ConvertTo-AdaptiveDigest $review.ManifestDigest
        if (!$digest -or $reviews.ContainsKey($digest) -or $review.LocalUseApproved -isnot [bool] -or
            $review.GeometryVerified -isnot [bool] -or $review.Context -ne (Get-AdaptivePolicy).LegacyReviewContext -or
            $review.ContextBufferBytes -isnot [ValueType] -or $review.ContextBufferBytes -is [bool] -or
            $review.ContextBufferBytes -le 0 -or $review.ContextBufferBytes -gt 10TB -or
            [math]::Floor([double]$review.ContextBufferBytes) -ne $review.ContextBufferBytes) {throw 'QUEUE: invalid or duplicate review.'}
        $reviews[$digest]=$review
    }
    $rows=[Collections.Generic.List[object]]::new()
    $names=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $digests=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $sorted=@($Catalog.Candidates|Sort-Object @{Expression={if($_.Tag -ceq 'latest'){1}else{0}}},{$_.Name})
    foreach($item in $sorted) {
        if ($item.Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$' -or $item.Tag -cnotmatch '^[a-zA-Z0-9_][a-zA-Z0-9._-]*$' -or
            $item.Name -cne "$($item.Family):$($item.Tag)" -or !$names.Add($item.Name)) {throw 'QUEUE: invalid catalog name.'}
        $digest=ConvertTo-AdaptiveDigest $item.Digest
        $review=if($digest){$reviews[$digest]}else{$null}
        $status=[string]$item.Status
        if ($status -ceq 'EXCLUDED_LICENSE'){$status='REMOTE_METADATA_REQUIRED'}
        if ($digest -and @(Get-AdaptiveLicenseExclusions @($item.LicenseDigests)).Count){$status='EXCLUDED_LICENSE'}
        if ($status -cnotin @('DUPLICATE_DIGEST','EXCLUDED_REMOTE','EXCLUDED_WEIGHT_QUANTIZATION','UNSUPPORTED_PROFILE','EXCLUDED_VERSION_REQUIREMENT','EXCLUDED_LICENSE')) {
            $status='REMOTE_METADATA_REQUIRED'
            if ($digest -and $item.Status -ceq 'REMOTE_REVIEW_REQUIRED' -and $item.Installed -eq $false -and
                $item.Locality -ceq 'REMOTE_LOCAL_WEIGHTS_VERIFIED' -and
                ($item.TextGeneration -eq $true -or $item.CapabilityEvidence -ceq 'LOCAL_SHOW_REQUIRED') -and
                $item.ModelFormat -ceq 'gguf' -and $item.SizeBytes -gt 0 -and $item.Quantization -in (Get-AdaptivePolicy).AllowedWeightQuantizations) {
                $status='REMOTE_REVIEW_REQUIRED'
                $licenses=@($item.LicenseDigests|Sort-Object -Unique)
                if ($review -and (Test-AdaptiveReviewedStageCapability $item $review) -and $review.GeometryVerified -eq $true -and
                    (Test-AdaptiveLicenseReviewAdmission $digest $licenses $review)) {
                    $status=if($item.Quantization -ieq 'Q5_K_M'){'WAITING_Q4_EVIDENCE'}else{'PENDING'}
                }
            }
        }
        $selection=$null
        if($Catalog.SelectionPolicy -ceq 'REVIEWED_SOURCE_V1' -and $item.Status -ceq 'REMOTE_REVIEW_REQUIRED'){
            $selection=Get-AdaptiveModelSelectionDecision $item
            if($selection.Status -cne 'SELECTION_CANDIDATE' -and $status -cne 'EXCLUDED_LICENSE'){
                $status=$selection.Status
                # A blocked alias must not reserve the digest of an approved alias.
            }
        }
        if($status -cin @('PENDING','WAITING_Q4_EVIDENCE') -and !$digests.Add($digest)){$status='DUPLICATE_DIGEST'}
        $rows.Add([ordered]@{Name=$item.Name;Family=$item.Family;Tag=$item.Tag;Digest=$digest;ParametersB=$item.ParametersB
            Quantization=$item.Quantization;SizeBytes=$item.SizeBytes;Status=$status;InitialStatus=$status;Profiles=@();ScreeningProfiles=@();FullAttempted=$false
            Candidate=$item;Review=$review;SelectionDecision=$selection;ReviewStatus=$reviewOutcomes[[string]$item.Name];Attempted=$false;EverAttempted=$false;Quality=$null;StorageStatus=$null})
    }
    # Unknown review digests cannot silently authorize a future catalog.
    foreach($digest in $reviews.Keys){if (!@($rows|Where-Object {$_.Digest -ceq $digest}).Count){throw 'QUEUE: review digest absent from catalog.'}}
    return ,$rows.ToArray()
}
# A mutable performance-summary.json is a convenient latest view, not an
# immutable receipt. Publish a content-addressed copy before referencing it
# from the queue so a crash during a later partial-profile retry cannot
# invalidate the previous queue summary.
function Save-AdaptivePrivateQueueProfileSnapshot {
    param([string]$Directory)
    $source=Assert-AdaptiveStagePath (Join-Path $Directory 'performance-summary.json')
    $bytes=[IO.File]::ReadAllBytes($source)
    $hash=Get-AdaptiveSha256 $bytes
    $path=Assert-AdaptiveStagePath (Join-Path $Directory "performance-summary-$hash.json") -MayNotExist
    if (![IO.File]::Exists($path)){Write-AdaptiveAtomicBytes $path $bytes}
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $hash){throw 'QUEUE: immutable profile snapshot changed.'}
    $hash
}
function Get-AdaptivePrivateQueueProfileEvidence {
    param([string]$Root,[Alias('Profile')]$ProfileReference,[string]$Digest,[string]$QueueIdentity)
    if ($ProfileReference.Cache -cnotin @('q8_0','q4_0') -or $ProfileReference.Campaign -cnotmatch '^[a-f0-9]{64}$' -or
        $ProfileReference.SummarySha256 -cnotmatch '^[a-f0-9]{64}$') {throw 'QUEUE: invalid profile reference.'}
    $directory=Join-Path $Root $ProfileReference.Campaign
    $snapshot=Assert-AdaptiveStagePath (Join-Path $directory "performance-summary-$($ProfileReference.SummarySha256).json") -MayNotExist
    # Legacy receipts remain readable only while their original exact bytes
    # still match. Never substitute a new summary or weaken a hash check.
    $path=if([IO.File]::Exists($snapshot)){$snapshot}else{Assert-AdaptiveStagePath (Join-Path $directory 'performance-summary.json')}
    $identityPath=Assert-AdaptiveStagePath (Join-Path $directory 'identity.json')
    if ((Get-FileHash -LiteralPath $identityPath -Algorithm SHA256).Hash -ine $ProfileReference.Campaign -or
        (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $ProfileReference.SummarySha256) {throw 'QUEUE: profile evidence changed.'}
    $identity=Read-AdaptiveStageJson $identityPath
    $data=Read-AdaptiveStageJson $path
    if ($QueueIdentity -cnotmatch '^[a-f0-9]{64}$' -or $identity.QueueIdentity -cne $QueueIdentity -or
        $identity.Protocol -cne '3.8' -or $identity.Mode -cne 'PRIVATE_STAGED_MODEL_PILOT' -or
        $identity.ManifestDigest -cne $Digest -or $identity.RuntimeProfile.RequestedKvCache -cne $ProfileReference.Cache -or
        $data.Campaign -cne $ProfileReference.Campaign -or $data.Coverage -cne 'SINGLE_PRIVATE_STAGED_MODEL_PILOT' -or
        @($data.Candidates).Count -ne 1 -or (!$env:ADAPTIVE_REUSED_SERVER -and (ConvertTo-AdaptiveDigest $data.Candidates[0].Digest) -cne $Digest)) {throw 'QUEUE: profile not bound to candidate.'}
    foreach($measurement in @($data.Qualifications|ForEach-Object {$_.Measurements}|Where-Object {$_.Status -ceq 'OK'})) {
        if ($measurement.EffectiveProfile.Status -cne 'VERIFIED' -or
            $measurement.EffectiveProfile.EffectiveKvCache -cne $ProfileReference.Cache -or
            $measurement.EffectiveProfile.FlashAttention -ne $true) {throw 'QUEUE: measured cache/FA evidence mismatch.'}
    }
    $data
}
function Get-AdaptiveFrontierReceipt {
    param([string]$Root,[string]$QueueIdentity,$Variant,$Reference,[ValidateSet('A','B')][string]$Phase)
    $fp=Get-AdaptiveFrontierPolicy
    $data=Get-AdaptivePrivateQueueProfileEvidence $Root $Reference $Variant.Digest $QueueIdentity
    $expected=if($Phase -ceq 'A'){$fp.PhaseA}else{$fp.PhaseB}
    $identity=Read-AdaptiveStageJson (Join-Path $Root "$($Reference.Campaign)/identity.json")
    if($identity.Methodology -cne $fp.Methodology -or $identity.PolicySha256 -cne $fp.PolicySha256 -or $data.PolicySha256 -cne $fp.PolicySha256 -or $data.EvaluationStage -cne $expected -or
        @($data.Qualifications).Count -gt 1 -or ($Phase -ceq 'A' -and ($Reference.Cache -cne $fp.InitialCache -or $Variant.Quantization -cne $fp.InitialWeight))){
        throw 'FRONTIER: saved profile stage mismatch.'
    }
    if(!@($data.Qualifications).Count){return}
    $decision=Get-AdaptiveFrontierProfileDecision $Variant $Reference.Cache $data.Qualifications[0] -ScreenOnly:($Phase -ceq 'A')
    [ordered]@{Digest=$Variant.Digest;Cache=$Reference.Cache;EvidenceSha256=$Reference.SummarySha256
        Qualification=$data.Qualifications[0];Decision=$decision;Reference=$Reference
        Terminal=($data.Completed -eq $true -and $data.TraversalFinished -eq $true -and
            $decision.StatusMinimum -cin @('PASS','BELOW_FLOOR','NOT_QUALIFIED','RESOURCE_INELIGIBLE') -and
            ($Phase -ceq 'A' -or $decision.StatusTarget -cin @('PASS','BELOW_FLOOR','NOT_ELIGIBLE','UNSUPPORTED_CONTEXT','RESOURCE_INELIGIBLE','NOT_QUALIFIED')))}
}
# Cache references are dictionaries in production and on JSON resume.
# Never resolve their keys via Group-Object property adapters.
function Assert-AdaptiveUniqueCacheEvidence {
    param([AllowEmptyCollection()][object[]]$Profiles=@(),[string]$Scope='profile')
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($profileReceipt in $Profiles){
        if ($profileReceipt -isnot [Collections.IDictionary]){throw "QUEUE: invalid $Scope cache evidence."}
        $cache=$profileReceipt['Cache']
        if ($cache -isnot [string] -or $cache -cnotin @('q8_0','q4_0')){throw "QUEUE: invalid $Scope cache evidence."}
        if (!$seen.Add($cache)){throw "QUEUE: duplicate $Scope cache evidence: $cache"}
    }
}
function Get-AdaptivePrivateQueueOutcome {
    param([string]$Root,$Node,[string]$QueueIdentity)
    $profiles=@($Node.Profiles)
    Assert-AdaptiveUniqueCacheEvidence $profiles
    $evidence=@(foreach($profileReceipt in $profiles){Get-AdaptivePrivateQueueProfileEvidence $Root $profileReceipt $Node.Digest $QueueIdentity})
    if ($profiles.Count -ne 2) {return 'PROFILE_PENDING'}
    $screening=@($evidence|Where-Object {$_.EvaluationStage -ceq 'SCREENING_2K'})
    if($screening.Count -and $screening.Count -ne 2){throw 'QUEUE: mixed screening/full profile evidence.'}
    # Never label a model rejected on a single cache profile.
    $rejections=@(foreach($data in $evidence){Get-AdaptivePrivatePilotRejection $data $Node.Digest})
    if ($rejections.Count -eq 2) {return 'CONFIRMED_REJECTED'}
    if (@($evidence|Where-Object {$_.Completed -ne $true -or $_.TraversalFinished -ne $true}).Count) {return 'PERFORMANCE_DEFERRED'}
    if($screening.Count){
        if(@($screening|Where-Object {@($_.Qualifications).Count -ne 1 -or $_.Qualifications[0].Screen.Context -ne 2048 -or $_.Qualifications[0].Screen.AllProbesConfirmed -ne $true -or @($_.Qualifications[0].Probes|Where-Object Context -ne 2048).Count}).Count){return 'PERFORMANCE_DEFERRED'}
        return 'SCREENING_ONLY'
    }
    if (@($evidence|ForEach-Object {$_.Qualifications}|Where-Object {$_.QualityEligible -eq $true}).Count) {return 'QUALITY_PENDING'}
    # Full performance alone is not full quality/comparison completion.
    'PERFORMANCE_RECORDED'
}
function Get-AdaptivePrivatePruneMaximum {
    param([string]$Root,$Ancestor,[string]$QueueIdentity)
    if((Get-AdaptivePrivateQueueOutcome $Root $Ancestor $QueueIdentity) -cne 'CONFIRMED_REJECTED'){return}
    $rates=[Collections.Generic.List[double]]::new()
    foreach($profileReceipt in $Ancestor.Profiles){
        $data=Get-AdaptivePrivateQueueProfileEvidence $Root $profileReceipt $Ancestor.Digest $QueueIdentity
        $q=$data.Qualifications[0]
        if(!@($q.Measurements).Count){return}
        foreach($measurement in $q.Measurements){
            $d=Get-AdaptiveRateDecision -Samples @($measurement.Samples) -ScreeningComplete
            if(!$d.Prune -or $d.ValidSamples -ne @($measurement.Samples).Count){return}
            $rates.Add([double]$d.MaximumRate)
        }
    }
    if(!$rates.Count){return}
    $maximum=($rates.ToArray()|Measure-Object -Maximum).Maximum
    if($maximum -lt (Get-AdaptivePolicy).PruneBelowTokensPerSecond){return $maximum}
}
# Only the catalog/review digests may vary. All runtime/policy fields
# remain part of the scope. Changed source/hardware cannot inherit pruning.
function Get-AdaptivePrivateBranchHistoryScope {
    param($Identity)
    if(!$Identity -or $Identity.Schema -ne 1 -or $Identity.Protocol -cne '3.8' -or
        $Identity.CatalogSha256 -cnotmatch '^[a-f0-9]{64}$' -or $Identity.ReviewSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $Identity.SourceSha256 -cnotmatch '^[a-f0-9]{64}$' -or $Identity.ExecutableSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        !$Identity.Hardware -or !$Identity.Workload -or $Identity.EndpointPolicy -cne 'PRIVATE_LOOPBACK_DYNAMIC_V1' -or
        $Identity.SelectionPolicy -cnotin @('REVIEWED_SOURCE_V1','OBSERVE_REVIEWED_SOURCE_V1','LEGACY_UNFILTERED') -or
        $Identity.OllamaVersion -cne '0.40.21'){return}
    $fp=Get-AdaptiveFrontierPolicy
    if($Identity.EvaluationOrder -ceq $fp.Methodology){
        if($Identity.PolicySha256 -cne $fp.PolicySha256 -or
            ($Identity.Caches -join ',') -cne ($fp.Caches -join ',') -or
            (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $Identity.FrontierPolicy)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $fp))){return}
    }elseif(($Identity.Caches -join ',') -cne 'q8_0,q4_0'){return}
    $scope=[ordered]@{}
    foreach($key in @($Identity.Keys|Sort-Object -CaseSensitive)){
        if($key -cnotin @('CatalogSha256','ReviewSha256')){$scope[$key]=$Identity[$key]}
    }
    Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $scope)
}
function Get-AdaptivePrivateBranchHistoryDirectory {
    param([string]$Root,[string]$Scope,[string]$BranchKey)
    if($Scope -cnotmatch '^[a-f0-9]{64}$' -or !$BranchKey){throw 'QUEUE: invalid branch history scope.'}
    $keyHash=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($BranchKey))
    Assert-AdaptiveStagePath (Join-Path $Root "branch-history/$Scope/$keyHash") -MayNotExist
}
function Read-AdaptivePrivateBranchHistoryJson {
    param([string]$Path,[string]$Sha256,[long]$MaximumBytes=4MB)
    if($Sha256 -cnotmatch '^[a-f0-9]{64}$'){throw 'QUEUE: invalid historical identity.'}
    $file=Get-Item -LiteralPath (Assert-AdaptiveStagePath $Path) -ErrorAction Stop
    if($file -isnot [IO.FileInfo] -or $file.Length -gt $MaximumBytes -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'QUEUE: invalid historical evidence file.'}
    $bytes=[IO.File]::ReadAllBytes($file.FullName)
    if($bytes.Length -gt $MaximumBytes -or (Get-AdaptiveSha256 $bytes) -cne $Sha256){throw 'QUEUE: historical evidence hash mismatch.'}
    ConvertFrom-AdaptiveJson ([Text.UTF8Encoding]::new($false,$true).GetString($bytes))
}
# A digest attempted in any earlier compatible automatic batch remains
# independently resumable; never discard work because an alias appears
# in a later catalog. Persist before preparation/download, under queue locks.
function Get-AdaptivePrivateBranchAttemptPath {
    param([string]$Root,[string]$Scope,[string]$Digest)
    if($Scope -cnotmatch '^[a-f0-9]{64}$' -or $Digest -cnotmatch '^[a-f0-9]{64}$'){throw 'QUEUE: invalid attempt identity.'}
    Assert-AdaptiveStagePath (Join-Path $Root "branch-history/$Scope/attempted/$Digest.json") -MayNotExist
}
function Save-AdaptivePrivateBranchAttempt {
    param([string]$Root,[string]$Scope,[string]$Digest,[string]$QueueIdentity)
    if($QueueIdentity -cnotmatch '^[a-f0-9]{64}$'){throw 'QUEUE: invalid attempt queue.'}
    $path=Get-AdaptivePrivateBranchAttemptPath $Root $Scope $Digest
    if([IO.File]::Exists($path)){return}
    $null=[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    Write-AdaptiveAtomicBytes $path (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;Scope=$Scope;ManifestDigest=$Digest;FirstQueue=$QueueIdentity}))
}
function Test-AdaptivePrivatePriorBranchAttempt {
    param([string]$Root,[string]$Scope,[string]$Digest)
    # Any marker, including an unreadable or invalid one, conservatively
    # prevents pruning. This is not a positive receipt or a score.
    try{$path=Get-AdaptivePrivateBranchAttemptPath $Root $Scope $Digest
        Test-Path -LiteralPath $path -ErrorAction Stop
    }catch{return $true}
}
function Save-AdaptivePrivateBranchHistory {
    param([string]$Root,[string]$Scope,[string]$QueueIdentity,$Branch,$Node)
    # The index is a locator only. Readers reopen original pinned evidence.
    $record=[ordered]@{Schema=1;Method='CROSS_BATCH_BRANCH_ANCESTOR_V1';Scope=$Scope;Queue=$QueueIdentity
        BranchKey=$Branch.Key;Name=$Node.Name;ManifestDigest=$Node.Digest;BranchEvidenceSha256=$Branch.EvidenceSha256
        Profiles=@($Node.Profiles)}
    $bytes=Get-AdaptiveJsonBytes $record
    $hash=Get-AdaptiveSha256 $bytes
    $dir=Get-AdaptivePrivateBranchHistoryDirectory $Root $Scope $Branch.Key
    $null=[IO.Directory]::CreateDirectory($dir)
    $path=Assert-AdaptiveStagePath (Join-Path $dir "$hash.json") -MayNotExist
    if(![IO.File]::Exists($path)){
        if([IO.DriveInfo]::new([IO.Path]::GetPathRoot($path)).AvailableFreeSpace-$bytes.Length -lt (Get-AdaptivePolicy).ReportDiskReserveBytes){return}
        Write-AdaptiveAtomicBytes $path $bytes
    }
    $null=Read-AdaptivePrivateBranchHistoryJson $path $hash
}
function Get-AdaptivePrivateHistoricalBranches {
    param([string]$Root,[string]$Scope,[string]$BranchKey,[string]$CurrentQueue,[datetime]$Deadline)
    $dir=Get-AdaptivePrivateBranchHistoryDirectory $Root $Scope $BranchKey
    if(![IO.Directory]::Exists($dir)){return}
    $files=@(Get-ChildItem -LiteralPath $dir -File -Filter '*.json'|Select-Object -First 129)
    if($files.Count -gt 128){Write-Warning '[QUEUE] Branch history exceeds review budget; no historical pruning.';return}
    foreach($file in @($files|Sort-Object Name)){
        if($Deadline -le [datetime]::UtcNow.AddSeconds(2)){break}
        if($file.BaseName -cnotmatch '^[a-f0-9]{64}$'){continue}
        try{
            $record=Read-AdaptivePrivateBranchHistoryJson $file.FullName $file.BaseName
            if($record.Schema -ne 1 -or $record.Method -cne 'CROSS_BATCH_BRANCH_ANCESTOR_V1' -or
                $record.Scope -cne $Scope -or $record.BranchKey -cne $BranchKey -or $record.Queue -cnotmatch '^[a-f0-9]{64}$' -or
                $record.Queue -ceq $CurrentQueue){continue}
            $identity=Read-AdaptivePrivateBranchHistoryJson (Join-Path $Root "private-queues/$($record.Queue)/identity.json") $record.Queue
            if((Get-AdaptivePrivateBranchHistoryScope $identity) -cne $Scope){continue}
            $oldCatalog=Read-AdaptiveRemoteCatalog (Assert-AdaptiveStagePath (Join-Path $Root "catalogs/$($identity.CatalogSha256).json")) $identity.CatalogSha256 $identity.OllamaVersion
            $oldReview=Read-AdaptivePrivateBranchHistoryJson (Join-Path $Root "automatic-reviews/$($identity.ReviewSha256).json") $identity.ReviewSha256
            if($oldReview.CatalogSha256 -cne $identity.CatalogSha256){continue}
            $oldNodes=New-AdaptivePrivateQueue $oldCatalog $oldReview
            $matching=@($oldNodes|Where-Object {$_.Name -ceq $record.Name -and $_.Digest -ceq $record.ManifestDigest -and $_.InitialStatus -ceq 'PENDING'})
            if($matching.Count -ne 1){continue}
            $ancestor=$matching[0];$branch=Get-AdaptivePrivateReviewedBranch $ancestor
            if(!$branch -or $branch.Key -cne $BranchKey -or $branch.EvidenceSha256 -cne $record.BranchEvidenceSha256){continue}
            $ancestor.Profiles=@($record.Profiles)
            Assert-AdaptiveUniqueCacheEvidence $ancestor.Profiles
            if($ancestor.Profiles.Count -ne 2){continue}
            $consistent=$true
            foreach($profileReceipt in $ancestor.Profiles){
                $pilot=Read-AdaptivePrivateBranchHistoryJson (Join-Path $Root "$($profileReceipt.Campaign)/identity.json") $profileReceipt.Campaign
                if($pilot.OllamaVersion -cne $identity.OllamaVersion -or
                    $pilot.RuntimeProfile.ExecutableSha256 -cne $identity.ExecutableSha256 -or
                    (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $pilot.Hardware)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $identity.Hardware)) -or
                    (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $pilot.Workload)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $identity.Workload))){$consistent=$false;break}
            }
            if(!$consistent -or $null -eq (Get-AdaptivePrivatePruneMaximum $Root $ancestor $record.Queue)){continue}
            $ancestor.Status='CONFIRMED_REJECTED'
            [ordered]@{Node=$ancestor;Branch=$branch;Queue=$record.Queue;HistorySha256=$file.BaseName}
        }catch{
            Write-AdaptiveOperationalEvent 'BRANCH_HISTORY_INVALID' @{EvidenceSha256=$file.BaseName;ErrorSha256=(Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($_.Exception.Message)))}
        }
    }
}
# No profile, score or eviction authorization is transferred to a descendant.
function Set-AdaptivePrivateBranchPruning {
    param([string]$Root,$Nodes,[string]$QueueIdentity,$CrossBatchIdentity,[datetime]$Deadline=[datetime]::MaxValue)
    if($QueueIdentity -cnotmatch '^[a-f0-9]{64}$'){throw 'QUEUE: invalid pruning identity.'}
    $scope=$null
    if($CrossBatchIdentity){
        if((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $CrossBatchIdentity)) -cne $QueueIdentity){throw 'QUEUE: current pruning identity mismatch.'}
        $scope=Get-AdaptivePrivateBranchHistoryScope $CrossBatchIdentity
    }
    $branches=@{}
    foreach($node in @($Nodes|Where-Object {$_.Status -cin @('PENDING','CONFIRMED_REJECTED')})){
        # Most auto-discovered rows do not have reviewed branch evidence.
        if(!$node.Review.BranchEvidence){continue}
        $branch=Get-AdaptivePrivateReviewedBranch $node
        if(!$branch){continue}
        if(!$branches.ContainsKey($branch.Key)){$branches[$branch.Key]=[Collections.Generic.List[object]]::new()}
        $branches[$branch.Key].Add(@{Node=$node;Branch=$branch})
    }
    foreach($key in @($branches.Keys|Sort-Object -CaseSensitive)){
        $members=@($branches[$key].ToArray()|Sort-Object {$_.Node.ParametersB},{$_.Node.Name})
        $pending=@($members|Where-Object {$_.Node.Status -ceq 'PENDING' -and !$_.Node.Attempted -and !$_.Node.EverAttempted -and !@($_.Node.Profiles).Count})
        $ancestors=@($members|Where-Object {$_.Node.Status -ceq 'CONFIRMED_REJECTED'})
        if($scope -and $pending.Count){
            try{$ancestors+=@(Get-AdaptivePrivateHistoricalBranches $Root $scope $key $QueueIdentity $Deadline)}
            catch{Write-AdaptiveOperationalEvent 'BRANCH_HISTORY_READ_FAILED' @{ErrorSha256=(Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($_.Exception.Message)))} }
        }
        foreach($entry in @($ancestors|Sort-Object {$_.Node.ParametersB},{$_.Node.Name},{$_.Queue})){
            if($Deadline -le [datetime]::UtcNow.AddSeconds(2)){return}
            $ancestor=$entry.Node
            $ancestorQueue=if($entry.Queue){$entry.Queue}else{$QueueIdentity}
            $maximum=Get-AdaptivePrivatePruneMaximum $Root $ancestor $ancestorQueue
            if($null -eq $maximum){continue}
            if($scope -and $ancestorQueue -ceq $QueueIdentity){
                try{Save-AdaptivePrivateBranchHistory $Root $scope $QueueIdentity $entry.Branch $ancestor}
                catch{Write-AdaptiveOperationalEvent 'BRANCH_HISTORY_WRITE_FAILED' @{Digest=$ancestor.Digest;ErrorSha256=(Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($_.Exception.Message)))} }
            }
            if(!$pending.Count){continue}
            foreach($target in $pending){
                $node=$target.Node
                if($node.Status -cne 'PENDING' -or $node.Digest -ceq $ancestor.Digest -or
                    [double]$node.ParametersB -le [double]$ancestor.ParametersB){continue}
                if($scope -and (Test-AdaptivePrivatePriorBranchAttempt $Root $scope $node.Digest)){continue}
                $receipt=[ordered]@{Schema=1;Method='VERIFIED_SAME_QUEUE_BRANCH_PRUNE_V1';Queue=$QueueIdentity
                    BranchKey=$key;AncestorName=$ancestor.Name;AncestorDigest=$ancestor.Digest;AncestorParametersB=$ancestor.ParametersB
                    AncestorEvidenceSha256=$entry.Branch.EvidenceSha256;AncestorProfiles=@($ancestor.Profiles);MaximumObservedRate=$maximum
                    DescendantDigest=$node.Digest;DescendantParametersB=$node.ParametersB;DescendantEvidenceSha256=$target.Branch.EvidenceSha256}
                if($ancestorQueue -cne $QueueIdentity){
                    $receipt.Method='VERIFIED_CROSS_BATCH_BRANCH_PRUNE_V1';$receipt.AncestorQueue=$ancestorQueue
                    $receipt.HistoryScope=$scope;$receipt.HistorySha256=$entry.HistorySha256
                }
                $node.BranchPrune=$receipt
                $node.BranchPruneSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $receipt)
                $node.Status='SKIPPED_ANCESTOR_BELOW_FLOOR'
                Write-AdaptiveOperationalEvent 'BRANCH_DESCENDANT_SKIPPED' @{Digest=$node.Digest;AncestorDigest=$ancestor.Digest;EvidenceSha256=$node.BranchPruneSha256}
            }
        }
    }
}
function Get-AdaptivePrivateBranchInventory {
    param($Nodes)
    $keys=@{};$singletons=0;$verified=0;$skipped=0;$sizes=@{}
    foreach($node in $Nodes){
        if($node.InitialStatus -cne 'PENDING'){continue}
        if($node.Status -ceq 'SKIPPED_ANCESTOR_BELOW_FLOOR'){$skipped++}
        $branch=if($node.Review.BranchEvidence){Get-AdaptivePrivateReviewedBranch $node}
        if(!$branch){$singletons++;continue}
        $verified++
        if(!$keys.ContainsKey($branch.Key)){$keys[$branch.Key]=[Collections.Generic.HashSet[double]]::new()}
        $null=$keys[$branch.Key].Add([double]$node.ParametersB)
    }
    foreach($set in $keys.Values){$sizes[[string]$set.Count]=1+[int]$sizes[[string]$set.Count]}
    [ordered]@{Scope='ADMITTED_Q2_Q3_Q4_REVIEWED_BRANCHES';VerifiedCandidates=$verified;UnverifiedSingletons=$singletons;VerifiedBranches=$keys.Count
        TotalBranches=$keys.Count+$singletons;VerifiedBranchDistinctSizeCounts=$sizes;SkippedDescendants=$skipped}
}
function Write-AdaptivePrivateQueueRejection {
    param([string]$Root,$Node,[string]$QueueIdentity)
    if ((Get-AdaptivePrivateQueueOutcome $Root $Node $QueueIdentity) -cne 'CONFIRMED_REJECTED') {throw 'QUEUE: incomplete rejection evidence.'}
    $directory=Assert-AdaptiveStagePath (Join-Path $Root 'download-staging/retention-decisions') -MayNotExist
    $null=[IO.Directory]::CreateDirectory($directory)
    $evidenceDir=Assert-AdaptiveStagePath (Join-Path $Root "private-queues/$QueueIdentity/rejections") -MayNotExist
    $null=[IO.Directory]::CreateDirectory($evidenceDir)
    $relative="private-queues/$QueueIdentity/rejections/$($Node.Digest).json"
    $evidencePath=Join-Path $Root $relative
    $evidenceBytes=Get-AdaptiveJsonBytes ([ordered]@{Schema=1;ManifestDigest=$Node.Digest;Profiles=$Node.Profiles;State='CONFIRMED_REJECTED'})
    $hash=Get-AdaptiveSha256 $evidenceBytes
    if (![IO.File]::Exists($evidencePath)){Write-AdaptiveAtomicBytes $evidencePath $evidenceBytes}
    if ((Get-FileHash -LiteralPath $evidencePath -Algorithm SHA256).Hash -ine $hash) {throw 'QUEUE: rejection evidence collision.'}
    $path=Join-Path $directory "$($Node.Digest).json"
    if ([IO.File]::Exists($path)) {
        $old=Get-AdaptiveStageRetentionDecision (Join-Path $Root 'download-staging') $Node.Digest
        if (!$old -or $old.Decision.State -cne 'REJECTED' -or $old.Decision.CheckpointSha256 -cne $hash) {throw 'QUEUE: existing retention decision requires review.'}
        return
    }
    Write-AdaptiveAtomicBytes $path (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;ManifestDigest=$Node.Digest;Storage='PRIVATE_STAGING_ONLY'
        State='REJECTED';Protected=$false;PendingWork=$false;Resumable=$false;Noncompetitive=$true;LastUsedUtc=[datetime]::UtcNow.ToString('o')
        CheckpointPath=$relative;CheckpointSha256=$hash}))
}
function Invoke-AdaptivePrivateQueue {
    param([Parameter(Mandatory)]$Nodes,[Parameter(Mandatory)][datetime]$DeadlineUtc,
        [Parameter(Mandatory)][scriptblock]$Prepare,[Parameter(Mandatory)][scriptblock]$RunProfile,
        [Parameter(Mandatory)][scriptblock]$Save,[Parameter(Mandatory)][scriptblock]$Evaluate,
        [Parameter(Mandatory)][scriptblock]$Reject,[scriptblock]$RunQuality,[scriptblock]$ResolveConditional,
        [Collections.Generic.List[string]]$FamilyHistory=[Collections.Generic.List[string]]::new(),[scriptblock]$ApplyBranchPruning,[scriptblock]$BeforeAttempt,[string]$PreferredInitialDeveloper,[switch]$ScreenFirst)
    # One attempt per candidate per invocation; resource deferrals remain
    # retryable on a later run. No global family pruning on tag metadata.
    if($ApplyBranchPruning){$null=& $ApplyBranchPruning $Nodes}
    & $Save $Nodes
    # Stage A: traverse eligible ordinary weights at 2K before any deep
    # context tuning or quality. Keep screening receipts separate from
    # full-profile evidence; only real two-cache rejections may prune.
    if($ScreenFirst){
        $screenVisited=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        while($DeadlineUtc -gt [datetime]::UtcNow.AddSeconds(90)){
            $screenCandidates=@($Nodes|Where-Object {$_.Status -ceq 'PENDING' -and $_.Quantization -cne 'Q5_K_M' -and !$screenVisited.Contains($_.Digest)})
            $screenNode=Get-AdaptiveNextCandidate $screenCandidates $FamilyHistory.ToArray() -PreferredInitialDeveloper $PreferredInitialDeveloper
            if(!$screenNode){break}
            $null=$screenVisited.Add($screenNode.Digest)
            if(@($screenNode.ScreeningProfiles).Count -lt 2){
                if($BeforeAttempt){$null=& $BeforeAttempt $screenNode}
                $screenNode.Attempted=$true;$screenNode.EverAttempted=$true
                $null=$FamilyHistory.Remove([string]$screenNode.Family);$FamilyHistory.Add([string]$screenNode.Family)
                Write-Host "[SCREENING] $($screenNode.Name) | context 2048 | dual cache"
                Write-AdaptiveOperationalEvent 'SCREENING_STARTED' @{Digest=$screenNode.Digest}
                & $Save $Nodes
                $prepared=& $Prepare $screenNode $DeadlineUtc
                if($prepared.Status -cne 'READY'){$screenNode.Status=$prepared.Status;& $Save $Nodes;continue}
                foreach($cache in @('q8_0','q4_0')){
                    if($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(90)){break}
                    if(@($screenNode.ScreeningProfiles|Where-Object {$_.Cache -ceq $cache}).Count){continue}
                    Write-AdaptiveOperationalEvent 'SCREENING_PROFILE_STARTED' @{Digest=$screenNode.Digest;Cache=$cache}
                    $out=& $RunProfile $screenNode $cache $DeadlineUtc $true
                    Write-AdaptiveOperationalEvent 'SCREENING_PROFILE_FINISHED' @{Digest=$screenNode.Digest;Cache=$cache;Status=$out.Status;Campaign=$out.Profile.Campaign;SummarySha256=$out.Profile.SummarySha256}
                    if($out.Status -cne 'PERFORMANCE_RECORDED'){$screenNode.Status=$out.Status;break}
                    if($out.Profile.Cache -cne $cache){throw 'QUEUE: screening cache mismatch.'}
                    $next=@($screenNode.ScreeningProfiles)+@($out.Profile)
                    Assert-AdaptiveUniqueCacheEvidence $next
                    $screenNode.ScreeningProfiles=$next
                    & $Save $Nodes
                }
            }
            if($screenNode.Status -ceq 'PENDING'){
                if(@($screenNode.ScreeningProfiles).Count -eq 2){
                    $fullProfiles=$screenNode.Profiles
                    try{
                        $screenNode.Profiles=$screenNode.ScreeningProfiles
                        $screenOutcome=& $Evaluate $screenNode
                    }finally{$screenNode.Profiles=$fullProfiles}
                    if($screenOutcome -ceq 'CONFIRMED_REJECTED'){
                        $screenNode.Profiles=$screenNode.ScreeningProfiles
                        $screenNode.Status='CONFIRMED_REJECTED'
                        & $Save $Nodes
                        if($ApplyBranchPruning){$null=& $ApplyBranchPruning $Nodes;& $Save $Nodes}
                        & $Reject $screenNode $DeadlineUtc
                    }elseif($screenOutcome -cne 'SCREENING_ONLY'){$screenNode.Status='PERFORMANCE_DEFERRED'}
                }else{$screenNode.Status='PROFILE_PENDING'}
            }
            Write-Host "[SCREENING] $($screenNode.Name): $($screenNode.Status) | cache receipts $(@($screenNode.ScreeningProfiles).Count)"
            Write-AdaptiveOperationalEvent 'SCREENING_FINISHED' @{Digest=$screenNode.Digest;Status=$screenNode.Status;Profiles=@($screenNode.ScreeningProfiles).Count}
            & $Save $Nodes
        }
        # No deep traversal ahead of still-unvisited admitted candidates.
        if(@($Nodes|Where-Object {$_.Status -ceq 'PENDING' -and $_.Quantization -cne 'Q5_K_M' -and !$screenVisited.Contains($_.Digest)}).Count){return}
    }
    # Stage B: resume quality of previously qualified candidates without re-running
    # their complete performance traversal.
    if ($RunQuality) {
        foreach($qualityNode in @($Nodes|Where-Object {$_.Status -ceq 'QUALITY_PENDING'})) {
            if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(90)) {break}
            $qualityNode.Quality=& $RunQuality $qualityNode $DeadlineUtc
            if ($qualityNode.Quality.FunctionalComplete -eq $true){$qualityNode.Status='QUALITY_COMPLETED'}
            & $Save $Nodes
        }
    }
    while($DeadlineUtc -gt [datetime]::UtcNow.AddSeconds(90)) {
        $eligible=@($Nodes|Where-Object {$_.Status -ceq 'PENDING' -and $(if($ScreenFirst){!$_.FullAttempted -and ($_.Quantization -ceq 'Q5_K_M' -or @($_.ScreeningProfiles).Count -eq 2)}else{!$_.Attempted})})
        $ordinary=@($eligible|Where-Object {$_.Quantization -ine 'Q5_K_M'})
        if (!$ordinary.Count -and $ResolveConditional){
            $null=& $ResolveConditional $Nodes
            $eligible=@($Nodes|Where-Object {$_.Status -ceq 'PENDING' -and $(if($ScreenFirst){!$_.FullAttempted -and ($_.Quantization -ceq 'Q5_K_M' -or @($_.ScreeningProfiles).Count -eq 2)}else{!$_.Attempted})})
        }
        $node=Get-AdaptiveNextCandidate $(if($ordinary.Count){$ordinary}else{$eligible}) $FamilyHistory.ToArray() -PreferredInitialDeveloper $PreferredInitialDeveloper
        if (!$node) {break}
        if($BeforeAttempt){$null=& $BeforeAttempt $node}
        $node.Attempted=$true;$node.FullAttempted=$true;$node.EverAttempted=$true;$null=$FamilyHistory.Remove([string]$node.Family);$FamilyHistory.Add([string]$node.Family)
        Write-Host ("[{0:HH:mm:ss}] [MODEL] {1} | {2} | {3:N1} MiB | preparing verified private store" -f (Get-Date),$node.Name,$node.Quantization,($node.SizeBytes/1MB))
        & $Save $Nodes
        Write-AdaptiveOperationalEvent 'MODEL_STARTED' @{Digest=$node.Digest;RemainingSeconds=[math]::Max(0,[math]::Floor(($DeadlineUtc-[datetime]::UtcNow).TotalSeconds));SizeBytes=$node.SizeBytes}
        $prepared=& $Prepare $node $DeadlineUtc
        Write-AdaptiveOperationalEvent 'MODEL_PREPARED' @{Digest=$node.Digest;Status=$prepared.Status;RamAdmission=$node.RamAdmission}
        Write-Host ("[{0:HH:mm:ss}] [MODEL] {1}: {2}" -f (Get-Date),$node.Name,$prepared.Status)
        if ($prepared.Status -cne 'READY') {$node.Status=$prepared.Status;& $Save $Nodes;continue}
        foreach($cache in @('q8_0','q4_0')) {
            if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(90)) {break}
            if (@($node.Profiles|Where-Object {$_.Cache -ceq $cache}).Count) {continue}
            Write-Host ("[{0:HH:mm:ss}] [PROFILE] {1} | KV cache {2}" -f (Get-Date),$node.Name,$cache)
            Write-AdaptiveOperationalEvent 'PROFILE_STARTED' @{Digest=$node.Digest;Cache=$cache}
            $out=& $RunProfile $node $cache $DeadlineUtc
            Write-AdaptiveOperationalEvent 'PROFILE_FINISHED' @{Digest=$node.Digest;Cache=$cache;Status=$out.Status;Campaign=$out.Profile.Campaign;SummarySha256=$out.Profile.SummarySha256}
            Write-Host ("[{0:HH:mm:ss}] [PROFILE] {1} | {2}: {3}" -f (Get-Date),$node.Name,$cache,$out.Status)
            if ($out.Status -cne 'PERFORMANCE_RECORDED') {$node.Status=$out.Status;break}
            if ($out.Profile.Cache -cne $cache) {throw 'QUEUE: profile result mismatch.'}
            $nextProfiles=@($node.Profiles)+@($out.Profile)
            Assert-AdaptiveUniqueCacheEvidence $nextProfiles
            $node.Profiles=$nextProfiles
            & $Save $Nodes
        }
        if ($node.Status -ceq 'PENDING') {
            $node.Status=& $Evaluate $node
            Write-Host ("[{0:HH:mm:ss}] [MODEL] {1}: {2}" -f (Get-Date),$node.Name,$node.Status)
            # Save the decision before eviction; a failed eviction can be
            # recovered from the durable per-digest evidence.
            & $Save $Nodes
            if ($node.Status -ceq 'CONFIRMED_REJECTED') {
                if($ApplyBranchPruning){$null=& $ApplyBranchPruning $Nodes;& $Save $Nodes}
                & $Reject $node $DeadlineUtc
            }
            elseif ($node.Status -ceq 'QUALITY_PENDING' -and $RunQuality -and $DeadlineUtc -gt [datetime]::UtcNow.AddSeconds(90)) {
                $node.Quality=& $RunQuality $node $DeadlineUtc
                if ($node.Quality.FunctionalComplete -eq $true){$node.Status='QUALITY_COMPLETED'}
            }
        }
        & $Save $Nodes
    }
    & $Save $Nodes
}


function Get-AdaptivePrivateQueueComparison {
    param([string]$Root,$Node,[string]$QueueIdentity)
    # Compare the best measured configuration of each cache independently.
    # This is not a paired single-lever experiment or a functional score.
    $policy=Get-AdaptivePolicy
    $records=[Collections.Generic.List[object]]::new()
    $profiles=@($Node.Profiles)
    Assert-AdaptiveUniqueCacheEvidence $profiles -Scope 'comparison'
    foreach($profileReceipt in $profiles) {
        $data=Get-AdaptivePrivateQueueProfileEvidence $Root $profileReceipt $Node.Digest $QueueIdentity
        if (@($data.Qualifications).Count -gt 1) {throw 'QUEUE: invalid comparison qualification count.'}
        if (@($data.Qualifications).Count -eq 0) {continue}
        $qualification=$data.Qualifications[0]
        if ($qualification.Name -cne 'benchmark-model:latest' -or (ConvertTo-AdaptiveDigest $qualification.Digest) -cne $Node.Digest) {throw 'QUEUE: comparison qualification identity mismatch.'}
        foreach($rung in @($qualification.ContextResults)) {
            if ($rung.Context -notin $policy.ContextSteps -or $rung.BestSettings.Context -ne $rung.Context) {throw 'QUEUE: invalid comparison rung.'}
            $matching=@($qualification.Measurements|Where-Object {$_.Id -ceq $rung.BestSettings.Id -and $_.Context -eq $rung.Context})
            if ($matching.Count -ne 1) {throw 'QUEUE: comparison measurement identity mismatch.'}
            $m=$matching[0]
            # Recompute from saved repeated samples, never from a headline.
            $decision=Get-AdaptiveContextDecision $rung.BestSettings $m
            if ($decision.ContextQualified -ne $rung.Decision.ContextQualified -or $decision.RateEvidenceValid -ne $rung.Decision.RateEvidenceValid -or
                ($decision.RateEvidenceValid -and [math]::Abs($decision.MinimumRate-$rung.Decision.MinimumRate) -gt 0.000001)) {throw 'QUEUE: comparison decision differs from saved samples.'}
            $records.Add([ordered]@{Cache=$profileReceipt.Cache;Campaign=$profileReceipt.Campaign;SummarySha256=$profileReceipt.SummarySha256
                Context=$rung.Context;Probe=$rung.BestSettings;Decision=$decision;Measurement=$m
                ProfileCompleted=($data.Completed -eq $true -and $data.TraversalFinished -eq $true)
                QualitySettingsMatch=($qualification.QualityEligible -eq $true -and $qualification.QualityContext -eq $rung.Context -and
                    (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $qualification.QualitySettings)) -ceq (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $rung.BestSettings)))})
        }
    }
    $rungs=@(foreach($ctx in $policy.ContextSteps) {
        $rows=@($records.ToArray()|Where-Object {$_.Context -eq $ctx})
        if (!$rows.Count) {continue}
        Assert-AdaptiveUniqueCacheEvidence $rows -Scope 'comparison rung'
        $qualified=@($rows|Where-Object {$_.Decision.ContextQualified})
        $best=$null
        if ($qualified.Count) {
            $best=$qualified|Sort-Object @{Expression={$_.Decision.MinimumRate};Descending=$true},@{Expression={if($_.Cache -ceq 'q8_0'){0}else{1}}}|Select-Object -First 1
            $near=@($qualified|Where-Object {$_.Decision.MinimumRate -ge $best.Decision.MinimumRate*(1-$policy.MarginalGainFraction)})
            if (@($near|Where-Object {$null -eq $_.Measurement.MinFreeRamBytes -or $_.Measurement.MinFreeRamBytes -lt $policy.ReserveRamBytes}).Count -eq 0) {
                $best=$near|Sort-Object @{Expression={$_.Measurement.MinFreeRamBytes};Descending=$true},
                    @{Expression={$_.Decision.MinimumRate};Descending=$true},@{Expression={if($_.Cache -ceq 'q8_0'){0}else{1}}}|Select-Object -First 1
            }
        }
        $both=($rows.Count -eq 2 -and @($rows|Where-Object {!$_.Decision.ContextEvidenceValid}).Count -eq 0)
        $summaryRows=@(foreach($row in $rows){
            [ordered]@{Cache=$row.Cache;Campaign=$row.Campaign;SummarySha256=$row.SummarySha256
                Qualified=$row.Decision.ContextQualified;MinimumRate=if($row.Decision.RateEvidenceValid){$row.Decision.MinimumRate}else{$null}
                MinFreeRamBytes=if($row.Decision.RateEvidenceValid){$row.Measurement.MinFreeRamBytes}else{$null}
                MedianTtftSec=if($row.Decision.RateEvidenceValid){$row.Measurement.MedianTtftSec}else{$null}
                MedianPromptRate=if($row.Decision.RateEvidenceValid){$row.Measurement.MedianPromptRate}else{$null}
                Probe=$row.Probe;ProfileCompleted=$row.ProfileCompleted}
        })
        [ordered]@{Context=$ctx;Profiles=$summaryRows;BothContextEvidenceValid=$both
            PreferredMeasuredCache=if($best){$best.Cache}else{$null}
            PreferenceScope=if(!$best){'NO_QUALIFIED_PROFILE'}elseif($both){'BEST_MEASURED_BOTH_CACHES'}else{'PROVISIONAL_MISSING_OR_INVALID_OTHER_CACHE'}
            QualityReplayCandidate=if($ctx -eq $policy.FunctionalMinContext -and $best -and $best.QualitySettingsMatch -and $best.Decision.QualityEligible) {
                [ordered]@{Cache=$best.Cache;Campaign=$best.Campaign;SummarySha256=$best.SummarySha256;Probe=$best.Probe
                    Status='RECORDED_NOT_REPLAYED';Provisional=(!$both -or !$best.ProfileCompleted)}
            }else{$null}}
    })
    [ordered]@{Method='BEST_MEASURED_PROFILE_BY_CONTEXT_V1';Rungs=$rungs;QualityReplayCandidate=(@($rungs|Where-Object Context -eq $policy.FunctionalMinContext)|Select-Object -First 1).QualityReplayCandidate;QualityComplete=$false}
}


function Write-AdaptivePrivateQueueRetention {
    param([string]$Root,$Node,[string]$QueueIdentity,[scriptblock]$VerifyCompletedQuality)
    $outcome=Get-AdaptivePrivateQueueOutcome $Root $Node $QueueIdentity
    # Only complete, hash-verified dual-profile performance is eligible.
    # Quality-pending candidates are last resort: quality checkpoints remain
    # outside the model store and exact replay can resume after redownload.
    if ($outcome -cnotin @('PERFORMANCE_RECORDED','QUALITY_PENDING')) {return}
    $completedQuality=$null
    if ($outcome -ceq 'QUALITY_PENDING' -and $Node.Status -ceq 'QUALITY_COMPLETED') {
        if (!$VerifyCompletedQuality){return}
        $completedQuality=& $VerifyCompletedQuality $Node
        if (!$completedQuality -or $completedQuality.FunctionalComplete -ne $true){throw 'QUEUE: complete quality evidence missing.'}
    }
    $state=if($outcome -ceq 'PERFORMANCE_RECORDED' -or $completedQuality){'COMPLETED'}else{'RETRYABLE'}
    $directory=Assert-AdaptiveStagePath (Join-Path $Root 'download-staging/retention-decisions') -MayNotExist
    $null=[IO.Directory]::CreateDirectory($directory)
    $evidenceDir=Assert-AdaptiveStagePath (Join-Path $Root "private-queues/$QueueIdentity/retention") -MayNotExist
    $null=[IO.Directory]::CreateDirectory($evidenceDir)
    $record=[ordered]@{Schema=1;Queue=$QueueIdentity;ManifestDigest=$Node.Digest;Profiles=$Node.Profiles;State=$outcome}
    if ($completedQuality){
        $record.State='QUALITY_COMPLETED'
        $record.Quality=@{ReplaySha256=$completedQuality.ReplaySha256;HeuristicSummarySha256=$completedQuality.SummarySha256
            FunctionalSummarySha256=$completedQuality.Functional.SummarySha256;CompletionMarkerSha256=$completedQuality.Functional.CompletionMarkerSha256}
    }
    $bytes=Get-AdaptiveJsonBytes $record
    $hash=Get-AdaptiveSha256 $bytes
    $relative="private-queues/$QueueIdentity/retention/$hash.json"
    $evidence=Join-Path $Root $relative
    if (![IO.File]::Exists($evidence)){Write-AdaptiveAtomicBytes $evidence $bytes}
    if ((Get-FileHash -LiteralPath $evidence -Algorithm SHA256).Hash -ine $hash){throw 'QUEUE: retention evidence changed.'}
    $path=Join-Path $directory "$($Node.Digest).json"
    if ([IO.File]::Exists($path)) {
        $old=Get-AdaptiveStageRetentionDecision (Join-Path $Root 'download-staging') $Node.Digest
        # Never overwrite manual protection or another campaign's decision.
        if (!$old -or $old.Decision.State -cne $state -or $old.Decision.CheckpointSha256 -cne $hash){return}
        return $old
    }
    Write-AdaptiveAtomicBytes $path (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;ManifestDigest=$Node.Digest;Storage='PRIVATE_STAGING_ONLY'
        State=$state;Protected=$false;PendingWork=($state -ceq 'RETRYABLE');Resumable=($state -ceq 'RETRYABLE')
        Noncompetitive=$false;LastUsedUtc=[datetime]::UtcNow.ToString('o');CheckpointPath=$relative;CheckpointSha256=$hash}))
    Get-AdaptiveStageRetentionDecision (Join-Path $Root 'download-staging') $Node.Digest
}
function Invoke-AdaptivePrivateQueueReclamation {
    param([string]$Root,$Nodes,[string]$QueueIdentity,[string]$ExcludeDigest,[long]$AdditionalBytes,
        [datetime]$DeadlineUtc,[scriptblock]$Evict,[scriptblock]$VerifyCompletedQuality,
        [scriptblock]$DiskFreeBytes={param($directory) [IO.DriveInfo]::new([IO.Path]::GetPathRoot($directory)).AvailableFreeSpace})
    if ($AdditionalBytes -lt 0){throw 'QUEUE: invalid disk requirement.'}
    $p=Get-AdaptivePolicy;$floor=[math]::Max($p.ModelDiskReserveBytes,$p.ReportDiskReserveBytes)
    $candidates=[Collections.Generic.List[object]]::new()
    foreach($node in @($Nodes|Where-Object {$_.Digest -and $_.Digest -cne $ExcludeDigest -and $_.Status -cin @('PERFORMANCE_RECORDED','QUALITY_PENDING','QUALITY_COMPLETED')})){
        if ($node.Digest -cnotmatch '^[a-f0-9]{64}$'){throw 'QUEUE: invalid reclamation digest.'}
        $source=Join-Path $Root "download-staging/$($node.Digest)"
        $promotionPath=Assert-AdaptiveStagePath (Join-Path $source 'promotion.json') -MayNotExist
        if (![IO.File]::Exists($promotionPath) -or (Read-AdaptiveStageJson $promotionPath).State -cne 'DONE'){continue}
        $evictionPath=Assert-AdaptiveStagePath (Join-Path $source 'private-eviction.json') -MayNotExist
        $interrupted=$false
        if ([IO.File]::Exists($evictionPath)) {
            $eviction=Read-AdaptiveStageJson $evictionPath
            if ($eviction.State -ceq 'DONE'){continue}
            if ($eviction.State -cne 'INTENT'){throw 'QUEUE: invalid eviction state.'}
            $interrupted=$true
        }
        $candidates.Add([ordered]@{Node=$node;Priority=if($interrupted){0}elseif($node.Status -cin @('PERFORMANCE_RECORDED','QUALITY_COMPLETED')){1}else{2};Interrupted=$interrupted})
    }
    $events=[Collections.Generic.List[object]]::new()
    foreach($candidate in @($candidates.ToArray()|Sort-Object {$_.Priority},{$_.Node.Name})){
        if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(10)){break}
        $free=[long](& $DiskFreeBytes $Root)
        if (!$candidate.Interrupted -and $free -ge $floor -and $AdditionalBytes -le $free-$floor){break}
        $decision=Write-AdaptivePrivateQueueRetention $Root $candidate.Node $QueueIdentity $VerifyCompletedQuality
        if (!$decision){if($candidate.Interrupted){throw 'QUEUE: interrupted eviction lacks verified retention decision.'};continue}
        $result=& $Evict $candidate.Node $AdditionalBytes $DeadlineUtc
        if ($result.Status -ceq 'PRIVATE_STORE_EVICTED') {
            $candidate.Node.StorageStatus='EVICTED_PRIVATE_STORE'
            $events.Add($result)
        }
    }
    $free=[long](& $DiskFreeBytes $Root)
    [ordered]@{Status=if($free -ge $floor -and $AdditionalBytes -le $free-$floor){'SPACE_AVAILABLE'}else{'DISK_ADMISSION_DEFERRED'}
        FreeBytes=$free;Events=$events.ToArray()}
}


function Get-AdaptivePrivateWeightComparisons {
    param($Nodes)
    # Group-Object Key on an OrderedDictionary does not reliably resolve
    # the stored Key property. Use an explicit ordinal map.
    $byPair=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach($memberNode in $Nodes){
        $pairKey=Get-AdaptiveReviewedPairKey $memberNode
        if (!$pairKey -or $memberNode.InitialStatus -cnotin @('PENDING','WAITING_Q4_EVIDENCE')){continue}
        if (!$byPair.ContainsKey($pairKey)){$byPair.Add($pairKey,[Collections.Generic.List[object]]::new())}
        $byPair[$pairKey].Add($memberNode)
    }
    foreach($pairKey in @($byPair.Keys|Sort-Object)){
        $members=@($byPair[$pairKey].ToArray()|Sort-Object Quantization,Name)
        $refs=@($members|Where-Object {$_.Quantization -ceq 'Q4_K_M'})
        $quantizations=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $digests=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $ambiguous=$false
        foreach($m in $members){if(!$quantizations.Add($m.Quantization) -or !$digests.Add($m.Digest)){$ambiguous=$true;break}}
        if ($refs.Count -ne 1 -or $members.Count -lt 2 -or $ambiguous){continue}
        [ordered]@{Key=$pairKey;Method='GGUF_DECLARED_SOURCE_AND_STRUCTURE_V1';Confidence='STRUCTURE_AND_DECLARED_REVISION_MATCH_NOT_WEIGHT_PROOF'
            ReferenceDigest=$refs[0].Digest;ReferenceName=$refs[0].Name
            Variants=@(foreach($m in $members){[ordered]@{Name=$m.Name;Digest=$m.Digest;Quantization=$m.Quantization;SizeBytes=$m.SizeBytes;Status=$m.Status}})
            IndependentQualificationRequired=$true}
    }
}
function Get-AdaptivePrivateQ5Headroom {
    param([string]$Root,$Nodes,[string]$QueueIdentity)
    $policy=Get-AdaptivePolicy
    $fp=Get-AdaptiveFrontierPolicy
    $queueIdentityPath=Join-Path $Root "private-queues/$QueueIdentity/identity.json"
    $queueRecord=if([IO.File]::Exists($queueIdentityPath)){
        Read-AdaptivePrivateBranchHistoryJson $queueIdentityPath $QueueIdentity
    }
    $isFrontier=($queueRecord.EvaluationOrder -ceq $fp.Methodology)
    if($isFrontier -and $queueRecord.PolicySha256 -cne $fp.PolicySha256){throw 'Q5: queue policy mismatch.'}
    foreach($group in @(Get-AdaptivePrivateWeightComparisons $Nodes)){
        $ref=@($Nodes|Where-Object {$_.Digest -ceq $group.ReferenceDigest -and $_.Name -ceq $group.ReferenceName})[0]
        $q5=@($group.Variants|Where-Object {$_.Quantization -ceq 'Q5_K_M'})
        if ($q5.Count -ne 1){continue}
        $decision=[ordered]@{PairKey=$group.Key;ReferenceDigest=$ref.Digest;CandidateDigest=$q5[0].Digest;Eligible=$false
            Reason='Q4_EVIDENCE_REQUIRED';RequiredFreeBytes=$null;MinimumMeasuredFreeBytes=$null;Profile=$null}
        $delta=[long]$q5[0].SizeBytes-[long]$ref.SizeBytes
        if ($delta -le 0){$decision.Reason='INVALID_WEIGHT_DELTA';$decision;continue}
        $decision.RequiredFreeBytes=[long][math]::Ceiling($delta*1.10+$policy.ReserveRamBytes+$policy.ConditionalWeightMarginBytes)
        $bestMinimum=-1L
        Assert-AdaptiveUniqueCacheEvidence @($ref.Profiles) -Scope 'Q4 headroom'
        foreach($profileReceipt in @($ref.Profiles|Sort-Object Cache)){
            $data=Get-AdaptivePrivateQueueProfileEvidence $Root $profileReceipt $ref.Digest $QueueIdentity
            if ($data.Completed -ne $true -or $data.TraversalFinished -ne $true -or @($data.Qualifications).Count -ne 1){continue}
            $qual=$data.Qualifications[0]
            # Current queues must never authorize a Q5 using a legacy
            # qualification (or vice versa), even if RAM evidence is valid.
            if(($qual.Methodology -ceq $fp.Methodology) -ne $isFrontier){continue}
            if($isFrontier){
                # Stable first-cache authorization, same-size Q4 reference,
                # and conservative measured free RAM. Q5 rechecks live RAM.
                if($profileReceipt.Cache -cne $fp.InitialCache -or $data.EvaluationStage -cne $fp.PhaseB){continue}
                $exact=Get-AdaptiveFrontierReceipt $Root $QueueIdentity $ref $profileReceipt 'B'
                if(!$exact -or !$exact.Terminal){continue}
                $proof=$exact.Decision
                if($proof.StatusMinimum -cne 'PASS' -or $proof.StatusTarget -cnotin @('PASS','BELOW_FLOOR','UNSUPPORTED_CONTEXT','RESOURCE_INELIGIBLE','NOT_QUALIFIED')){continue}
                $free=@($proof.Rungs|Where-Object Status -ceq 'PASS'|ForEach-Object MinFreeRamBytes)
                if(!$free.Count -or @($free|Where-Object {$null -eq $_ -or $_ -lt $policy.ReserveRamBytes -or ![double]::IsFinite([double]$_)}).Count){continue}
                $bestMinimum=[long]($free|Measure-Object -Minimum).Minimum
                $decision.MinimumMeasuredFreeBytes=$bestMinimum;$decision.Profile=$profileReceipt
                continue
            }
            if ($qual.Name -cne 'benchmark-model:latest' -or (ConvertTo-AdaptiveDigest $qual.Digest) -cne $ref.Digest -or
                $qual.QualityEligible -ne $true -or $qual.QualityContext -ne 16384 -or $qual.MaximumQualifiedContext -notin @(16384,32768,65536)){continue}
            $rungs=@($qual.ContextResults|Where-Object {$_.Outcome -ceq 'QUALIFIED'})
            $expected=@($policy.ContextSteps|Where-Object {$_ -le $qual.MaximumQualifiedContext})
            if (($rungs.Context -join ',') -cne ($expected -join ',')){continue}
            $minimum=[long]::MaxValue;$valid=$true
            foreach($rung in $rungs){
                $m=@($qual.Measurements|Where-Object {$_.Id -ceq $rung.BestSettings.Id -and $_.Context -eq $rung.Context})
                if ($rung.BestSettings.Context -ne $rung.Context -or $m.Count -ne 1 -or !(Get-AdaptiveContextDecision $rung.BestSettings $m[0]).ContextQualified -or
                    $null -eq $m[0].MinFreeRamBytes -or ![double]::IsFinite([double]$m[0].MinFreeRamBytes) -or
                    $m[0].MinFreeRamBytes -lt $policy.ReserveRamBytes){$valid=$false;break}
                $minimum=[math]::Min($minimum,[long]$m[0].MinFreeRamBytes)
            }
            if ($valid -and $minimum -gt $bestMinimum){
                $bestMinimum=$minimum;$decision.MinimumMeasuredFreeBytes=$minimum;$decision.Profile=$profileReceipt
            }
        }
        if ($bestMinimum -ge 0){
            $decision.Eligible=$bestMinimum -ge $decision.RequiredFreeBytes
            $decision.Reason=if($decision.Eligible){'Q4_HEADROOM_CONFIRMED'}else{'Q4_HEADROOM_INSUFFICIENT'}
        }
        $decision
    }
}


function Get-AdaptivePrivateQ5AuthorizationRecord {
    [CmdletBinding()]
    param([string]$Root,$Nodes,[string]$QueueIdentity,$Q5Node)
    if ($QueueIdentity -cnotmatch '^[a-f0-9]{64}$' -or $Q5Node.Quantization -cne 'Q5_K_M' -or
        $Q5Node.InitialStatus -cne 'WAITING_Q4_EVIDENCE' -or $Q5Node.Digest -cnotmatch '^[a-f0-9]{64}$'){
        Write-Verbose 'Q5: candidate identity not eligible.';return
    }
    $wantedPairKey=Get-AdaptiveReviewedPairKey $Q5Node
    if (!$wantedPairKey){Write-Verbose 'Q5: no structural pair key.';return}
    # Materialize downstream evidence first. Do not execute the filtering
    # script block while nested helper functions have active local scopes.
    $allHeadroom=@(Get-AdaptivePrivateQ5Headroom $Root $Nodes $QueueIdentity)
    $headroomMatches=[Collections.Generic.List[object]]::new()
    foreach($headroomRow in $allHeadroom){
        if ($headroomRow.PairKey -ceq $wantedPairKey -and $headroomRow.CandidateDigest -ceq $Q5Node.Digest -and $headroomRow.Eligible -eq $true){$headroomMatches.Add($headroomRow)}
    }
    if ($headroomMatches.Count -ne 1){Write-Verbose "Q5: expected one eligible headroom record, found $($headroomMatches.Count).";return}
    $selectedHeadroom=$headroomMatches[0]
    $referenceNodes=[Collections.Generic.List[object]]::new()
    foreach($referenceNode in $Nodes){
        if ($referenceNode.Digest -ceq $selectedHeadroom.ReferenceDigest -and $referenceNode.InitialStatus -ceq 'PENDING' -and $referenceNode.Quantization -ceq 'Q4_K_M'){$referenceNodes.Add($referenceNode)}
    }
    if ($referenceNodes.Count -ne 1){Write-Verbose "Q5: expected one Q4 reference, found $($referenceNodes.Count).";return}
    $referenceProfiles=@($referenceNodes[0].Profiles)
    # Validate all references before choosing the initial cache. A malformed
    # or duplicated non-selected cache must never be hidden by filtering.
    Assert-AdaptiveUniqueCacheEvidence $referenceProfiles -Scope 'Q4 reference'
    $queueIdentityPath=Join-Path $Root "private-queues/$QueueIdentity/identity.json"
    $queueIdentityRecord=if([IO.File]::Exists($queueIdentityPath)){
        if((Get-FileHash -LiteralPath $queueIdentityPath -Algorithm SHA256).Hash -ine $QueueIdentity){throw 'Q5: queue identity hash mismatch.'}
        Read-AdaptiveStageJson $queueIdentityPath
    }
    $isFrontier=($queueIdentityRecord.EvaluationOrder -ceq (Get-AdaptiveFrontierPolicy).Methodology)
    if($isFrontier){
        $fp=Get-AdaptiveFrontierPolicy
        if($queueIdentityRecord.PolicySha256 -cne $fp.PolicySha256){throw 'Q5: queue policy mismatch.'}
        $referenceProfiles=@($referenceProfiles|Where-Object Cache -ceq $fp.InitialCache)
    }
    Assert-AdaptiveUniqueCacheEvidence $referenceProfiles -Scope 'Q4 reference'
    $referenceCaches=@(foreach($rp in $referenceProfiles){$rp.Cache})
    $invalidCaches=if($isFrontier){$referenceProfiles.Count -ne 1 -or $referenceCaches[0] -cne $fp.InitialCache}else{$referenceProfiles.Count -ne 2 -or (@($referenceCaches|Sort-Object) -join ',') -cne 'q4_0,q8_0'}
    if ($invalidCaches){
        Write-Verbose "Q5: incomplete dual-cache evidence: $($referenceCaches -join ',').";return
    }
    foreach($referenceProfile in $referenceProfiles){
        $referenceData=Get-AdaptivePrivateQueueProfileEvidence $Root $referenceProfile $selectedHeadroom.ReferenceDigest $QueueIdentity
        if ($referenceData.Completed -ne $true -or $referenceData.TraversalFinished -ne $true){Write-Verbose 'Q5: reference traversal incomplete.';return}
    }
    [ordered]@{Schema=1;Method='CONDITIONAL_Q5_V1';Queue=$QueueIdentity;PairKey=$wantedPairKey;CandidateDigest=$Q5Node.Digest
        CandidateName=$Q5Node.Name;CandidateReviewSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $Q5Node.Review))
        ReferenceDigest=$selectedHeadroom.ReferenceDigest;ReferenceReviewSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $referenceNodes[0].Review))
        ReferenceProfiles=@($referenceProfiles|Sort-Object Cache);Headroom=$selectedHeadroom}
}
function Get-AdaptivePrivateQ5Authorization {
    param([string]$Root,$Nodes,[string]$QueueIdentity,$Node,[switch]$Create)
    $record=Get-AdaptivePrivateQ5AuthorizationRecord $Root $Nodes $QueueIdentity $Node
    if (!$record){return}
    $bytes=Get-AdaptiveJsonBytes $record;$sha=Get-AdaptiveSha256 $bytes
    $dir=Assert-AdaptiveStagePath (Join-Path $Root "private-queues/$QueueIdentity/q5-authorizations") -MayNotExist
    $path=Assert-AdaptiveStagePath (Join-Path $dir "$($record.PairKey).json") -MayNotExist
    if (![IO.File]::Exists($path)){
        if (!$Create){return}
        $null=[IO.Directory]::CreateDirectory($dir)
        Write-AdaptiveAtomicBytes $path $bytes
    }
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $sha){throw 'Q5: existing group authorization differs; explicit review required.'}
    [ordered]@{Sha256=$sha;Record=$record}
}
function Assert-AdaptivePrivateQ5Authorization {
    param($Context,$Candidate,$Review)
    if (!$Context -or $Context.QueueIdentity -cnotmatch '^[a-f0-9]{64}$'){return}
    $digest=ConvertTo-AdaptiveDigest $Candidate.Digest
    $nodes=@($Context.Nodes|Where-Object {$_.Digest -ceq $digest -and $_.Name -ceq $Candidate.Name -and $_.Quantization -ceq 'Q5_K_M' -and $_.InitialStatus -ceq 'WAITING_Q4_EVIDENCE'})
    if ($nodes.Count -ne 1 -or $nodes[0].SizeBytes -ne $Candidate.SizeBytes -or
        (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $nodes[0].Review)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $Review))){return}
    Get-AdaptivePrivateQ5Authorization $Context.Root $Context.Nodes $Context.QueueIdentity $nodes[0]
}
function Resolve-AdaptivePrivateQ5Admissions {
    param([string]$Root,$Nodes,[string]$QueueIdentity)
    foreach($node in @($Nodes|Where-Object {$_.Status -ceq 'WAITING_Q4_EVIDENCE' -and !$_.Attempted})){
        $auth=Get-AdaptivePrivateQ5Authorization $Root $Nodes $QueueIdentity $node -Create
        if ($auth){$node.Q5AuthorizationSha256=$auth.Sha256;$node.Status='PENDING'}
    }
}
