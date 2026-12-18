#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Scheduler','Qualification','Checkpoint','Download','OwnedServer','RemoteCatalog','PrivateQueue','Advanced','Frontier','FrontierQueue')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Candidate($Family,$Tag,$Digest,$Size,$Quant='Q4_K_M'){
    [ordered]@{Name="$Family"+':'+$Tag;Family=$Family;Tag=$Tag;Digest=$Digest;ParametersB=$Size;SizeBytes=$Size*1GB
        Quantization=$Quant;Status='REMOTE_REVIEW_REQUIRED';Installed=$false;Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED'
        TextGeneration=$true;ModelFormat='gguf';LicenseDigests=@(('f'*64))}
}
function Review($Digest){@{ManifestDigest=$Digest;LocalUseApproved=$true;GeometryVerified=$true;Context=2048;ContextBufferBytes=1GB;LicenseDigests=@(('f'*64))}}
$a=Candidate one 2b ('a'*64) 2
$b=Candidate two 3b ('b'*64) 3
$c=Candidate one 4b ('c'*64) 4
$d=Candidate three 8b ('d'*64) 8
$alias=Candidate one latest ('a'*64) 2
$q5=Candidate two q5 ('e'*64) 3 'Q5_K_M'
$catalog=@{Candidates=@($a,$b,$c,$d,$alias,$q5)}
$review=@{Schema=1;Reviews=@((Review $a.Digest),(Review $b.Digest),(Review $c.Digest),(Review $q5.Digest))}
$nodes=New-AdaptivePrivateQueue $catalog $review
Assert-Equal (@($nodes|Where-Object {$_.Status -ceq 'PENDING'}).Count) 3 'three reviewed digests only'
Assert-Equal ($nodes|Where-Object {$_.Name -ceq 'one:latest'}).Status 'DUPLICATE_DIGEST' 'alias not repeated'
Assert-Equal ($nodes|Where-Object {$_.Name -ceq 'three:8b'}).Status 'REMOTE_REVIEW_REQUIRED' 'unreviewed not admitted'
Assert-Equal ($nodes|Where-Object {$_.Name -ceq 'two:q5'}).Status 'WAITING_Q4_EVIDENCE' 'Q5 blocked'
$unknown=Candidate unknown 1b ('7'*64) 1
$unknown.LicenseDigests=@()
$unknownReceipt=[ordered]@{Policy='PERSONAL_LOCAL_FREE_V1';ManifestDigest=$unknown.Digest;LicenseDigests=@();RulesSha256=(Get-AdaptiveLicenseRuleIdentity)
    Disposition='CANDIDATE';Exclusions=@();Authorization='NOT_ESTABLISHED';Inventory=@{Policy='PERSONAL_LOCAL_FREE_V1';Layers=@()}}
$unknownReview=Review $unknown.Digest;$unknownReview.LicenseDigests=@();$unknownReview.LocalUseApproved=$false
$unknownReview.LicensePolicy=$unknownReceipt;$unknownReview.LicensePolicySha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $unknownReceipt)
Assert-Equal (New-AdaptivePrivateQueue @{Candidates=@($unknown)} @{Schema=1;Reviews=@($unknownReview)})[0].Status 'PENDING' 'new receipt allows unknown license'
$unknownReview.LicensePolicySha256='0'*64
Assert-Equal (New-AdaptivePrivateQueue @{Candidates=@($unknown)} @{Schema=1;Reviews=@($unknownReview)})[0].Status 'REMOTE_REVIEW_REQUIRED' 'tampered receipt cannot stage'
$pending=Candidate four 2b ('9'*64) 2
$pending.TextGeneration=$null;$pending.CapabilityEvidence='LOCAL_SHOW_REQUIRED';$pending.MetadataIssue='CONFIG_CAPABILITIES_MISSING';$pending.ConfigCapabilities=@();$pending.ConfigDigest='8'*64
$pendingReview=Review $pending.Digest
$pendingReview.Method='BOUNDED_AUTO_REVIEW_V1';$pendingReview.CapabilityPreflight='LOCAL_SHOW_REQUIRED';$pendingReview.ConfigDigest=$pending.ConfigDigest;$pendingReview.ModelBlobDigest='7'*64
$pendingNodes=New-AdaptivePrivateQueue @{Candidates=@($pending)} @{Schema=1;Reviews=@($pendingReview)}
Assert-Equal $pendingNodes[0].Status 'PENDING' 'provisional candidate may be staged'
Assert-Equal ($null -eq $pendingNodes[0].Candidate.TextGeneration) $true 'queue does not assert completion'
$pendingReview.ConfigDigest='6'*64
Assert-Equal (New-AdaptivePrivateQueue @{Candidates=@($pending)} @{Schema=1;Reviews=@($pendingReview)})[0].Status 'REMOTE_REVIEW_REQUIRED' 'mismatched capability review blocked'
$script:events=[Collections.Generic.List[string]]::new()
$prepare={param($node,$until)
    $script:events.Add("prepare:$($node.Name)")
    if ($node.Name -ceq 'two:3b'){return @{Status='DISK_ADMISSION_DEFERRED'}}
    @{Status='READY'}
}
$run={param($node,$cache,$until)
    $script:events.Add("$($node.Name):$cache")
    @{Status='PERFORMANCE_RECORDED';Profile=@{Cache=$cache}}
}
$save={param($rows)}
$evaluate={param($node)
    Assert-Equal $node.Profiles.Count 2 'both profiles before outcome'
    if ($node.Name -ceq 'one:2b'){'CONFIRMED_REJECTED'}else{'QUALITY_PENDING'}
}
$reject={param($node,$until) $script:events.Add("reject:$($node.Name)")}
Invoke-AdaptivePrivateQueue $nodes ([datetime]::UtcNow.AddMinutes(5)) $prepare $run $save $evaluate $reject
Assert-Equal ($script:events -join ',') 'prepare:one:2b,one:2b:q8_0,one:2b:q4_0,reject:one:2b,prepare:two:3b,prepare:one:4b,one:4b:q8_0,one:4b:q4_0' 'fair queue and cleanup before next download'
Assert-Equal ($nodes|Where-Object {$_.Name -ceq 'two:3b'}).Status 'DISK_ADMISSION_DEFERRED' 'disk deferral not failure'
Assert-Equal ($nodes|Where-Object {$_.Name -ceq 'one:4b'}).Status 'QUALITY_PENDING' 'quality pending not removed'
$script:events.Clear()
Invoke-AdaptivePrivateQueue (New-AdaptivePrivateQueue $catalog $review) ([datetime]::UtcNow.AddSeconds(5)) $prepare $run $save $evaluate $reject
Assert-Equal $script:events.Count 0 'absolute deadline prevents new work'
$historyFixture=[Collections.Generic.List[string]]::new();$historyFixture.Add('one')
Invoke-AdaptivePrivateQueue (New-AdaptivePrivateQueue $catalog $review) ([datetime]::UtcNow.AddMinutes(5)) $prepare $run $save $evaluate $reject -FamilyHistory $historyFixture
Assert-Equal $script:events[0] 'prepare:two:3b' 'prior session family cursor prevents starvation'
Assert-Equal ($historyFixture.ToArray() -join ',') 'two,one' 'bounded latest-use history preserved'
# A candidate-level operational deferral must not abort the independent queue.
$failureNodes=New-AdaptivePrivateQueue $catalog $review
$script:events.Clear()
$failureRun={param($node,$cache,$until)
    $script:events.Add("$($node.Name):$cache")
    if ($node.Name -ceq 'one:2b'){return @{Status='GENERATION_ERROR_DEFERRED'}}
    @{Status='PERFORMANCE_RECORDED';Profile=@{Cache=$cache}}
}
Invoke-AdaptivePrivateQueue $failureNodes ([datetime]::UtcNow.AddMinutes(5)) $prepare $failureRun $save $evaluate $reject
Assert-Equal ($failureNodes|Where-Object {$_.Name -ceq 'one:2b'}).Status 'GENERATION_ERROR_DEFERRED' 'failed candidate quarantined for session'
Assert-Equal @((($failureNodes|Where-Object {$_.Name -ceq 'one:2b'}).Profiles)).Count 0 'no profile fabricated for failed candidate'
Assert-Equal ($failureNodes|Where-Object {$_.Name -ceq 'one:4b'}).Status 'QUALITY_PENDING' 'independent candidate continued'
Assert-Equal ($script:events -contains 'one:4b:q4_0') $true 'later candidate ran both cache profiles'
# Real file-backed profile linkage and two-profile rejection logic, with
# synthetic measurements only. No actual model or network activity.
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$root=Join-Path ([IO.Path]::GetTempPath()) ('private-queue-evidence-'+[guid]::NewGuid())
$queueId='9'*64
$digest='a'*64
function Make-Profile([string]$Cache,[double]$Rate,[bool]$Complete=$true,[string]$Effective=$Cache) {
    $identity=[ordered]@{Protocol='3.8';Mode='PRIVATE_STAGED_MODEL_PILOT';QueueIdentity=$queueId;ManifestDigest=$digest;RuntimeProfile=@{RequestedKvCache=$Cache}}
    if($script:historyFixtureIdentity){
        $identity.Hardware=$script:historyFixtureIdentity.Hardware;$identity.Workload=$script:historyFixtureIdentity.Workload
        $identity.OllamaVersion=$script:historyFixtureIdentity.OllamaVersion;$identity.RuntimeProfile.ExecutableSha256=$script:historyFixtureIdentity.ExecutableSha256
    }
    $bytes=Get-AdaptiveJsonBytes $identity;$id=Get-AdaptiveSha256 $bytes
    $dir=Join-Path $root $id;$null=[IO.Directory]::CreateDirectory($dir)
    Write-AdaptiveAtomicBytes (Join-Path $dir 'identity.json') $bytes -Replace
    $summary=@{Protocol='3.8';Campaign=$id;Coverage='SINGLE_PRIVATE_STAGED_MODEL_PILOT';Completed=$Complete;TraversalFinished=$Complete
        Candidates=@(@{Name='benchmark-model:latest';Digest=$digest;DeferredProbes=0})
        Qualifications=@(@{Name='benchmark-model:latest';Digest=$digest;Status='BELOW_PERFORMANCE_FLOOR';StopReason='BELOW_PERFORMANCE_FLOOR'
            Prune=$true;QualityEligible=$false;Measurements=@(@{Status='OK';Samples=@(1..2|ForEach-Object {@{Status='OK';Rate=$Rate;OutputTokens=64;DoneReason='length'}});EffectiveProfile=@{Status='VERIFIED';EffectiveKvCache=$Effective;FlashAttention=$true}})
            Screen=@{Context=2048;AllProbesConfirmed=$true;ProbeCount=1;MaximumObservedRate=$Rate}})}
    $data=Get-AdaptiveJsonBytes $summary
    Write-AdaptiveAtomicBytes (Join-Path $dir 'performance-summary.json') $data -Replace
    @{Cache=$Cache;Campaign=$id;SummarySha256=(Get-AdaptiveSha256 $data)}
}
# Construct actual hash-linked current frontier evidence using synthetic observations.
function New-FrontierFileProfile {
    param([string]$FixtureRoot,[string]$FixtureQueue,[string]$FixtureDigest,[string]$FixtureCache,
        [ValidateSet('A','B')][string]$FixturePhase,[double]$FixtureRate,[long]$FixtureRam,$FixtureQueueRecord)
    $fp=Get-AdaptiveFrontierPolicy
    $identity=[ordered]@{Protocol='3.8';Mode='PRIVATE_STAGED_MODEL_PILOT';QueueIdentity=$FixtureQueue;ManifestDigest=$FixtureDigest
        RuntimeProfile=[ordered]@{RequestedKvCache=$FixtureCache;ExecutableSha256=$FixtureQueueRecord.ExecutableSha256}
        Methodology=$fp.Methodology;PolicySha256=$fp.PolicySha256;Hardware=$FixtureQueueRecord.Hardware;Workload=$FixtureQueueRecord.Workload;OllamaVersion=$FixtureQueueRecord.OllamaVersion}
    $identityBytes=Get-AdaptiveJsonBytes $identity;$id=Get-AdaptiveSha256 $identityBytes
    $dir=Join-Path $FixtureRoot $id;$null=[IO.Directory]::CreateDirectory($dir)
    Write-AdaptiveAtomicBytes (Join-Path $dir 'identity.json') $identityBytes -Replace
    $candidate=@{Name='benchmark-model:latest';Digest=$FixtureDigest;MaxContext=$fp.TargetContext;Blocks=24}
    $qualification=Invoke-AdaptiveModelQualification $candidate 4 -Frontier -ScreenOnly:($FixturePhase -ceq 'A') -Measure {
        param($measuredCandidate,$measuredProbe)
        @{Id=$measuredProbe.Id;Context=$measuredProbe.Context;Status='OK';Stable=$true;RetrievalPassed=$false
          EffectiveProfile=@{Status='VERIFIED';EffectiveKvCache=$FixtureCache;FlashAttention=$true};MinFreeRamBytes=$FixtureRam
          Samples=@(1..$measuredProbe.Repeats|ForEach-Object {@{Status='OK';InputTokens=$measuredProbe.InputTarget;OutputTokens=$measuredProbe.OutputTarget;DoneReason='length';Rate=$FixtureRate}})}
    }
    $summary=[ordered]@{Protocol='3.8';Campaign=$id;Coverage='SINGLE_PRIVATE_STAGED_MODEL_PILOT';Completed=$true;TraversalFinished=$true
        PolicySha256=$fp.PolicySha256;EvaluationStage=if($FixturePhase -ceq 'A'){$fp.PhaseA}else{$fp.PhaseB}
        Candidates=@(@{Name='benchmark-model:latest';Digest=$FixtureDigest;DeferredProbes=0});Qualifications=@($qualification)}
    Write-AdaptiveAtomicBytes (Join-Path $dir 'performance-summary.json') (Get-AdaptiveJsonBytes $summary) -Replace
    [ordered]@{Cache=$FixtureCache;Campaign=$id;SummarySha256=(Save-AdaptivePrivateQueueProfileSnapshot $dir)}
}
try {
    $null=[IO.Directory]::CreateDirectory($root)
    $n=@{Digest=$digest;Profiles=@((Make-Profile 'q8_0' 4.8))}
    Assert-Equal (Get-AdaptivePrivateQueueOutcome $root $n $queueId) 'PROFILE_PENDING' 'single cache does not reject'
    $n.Profiles+=@((Make-Profile 'q4_0' 5))
    Assert-Equal (Get-AdaptivePrivateQueueOutcome $root $n $queueId) 'PERFORMANCE_RECORDED' '5 t/s never definitively rejected'
    # Production ordered references and persisted JSON round trip.
    $orderedProfiles=@(foreach($testProfile in $n.Profiles){
        [ordered]@{Cache=$testProfile.Cache;Campaign=$testProfile.Campaign;SummarySha256=$testProfile.SummarySha256}
    })
    $orderedNode=[ordered]@{Digest=$digest;Profiles=$orderedProfiles}
    Assert-Equal (Get-AdaptivePrivateQueueOutcome $root $orderedNode $queueId) 'PERFORMANCE_RECORDED' 'production ordered caches distinct'
    $roundTrip=ConvertFrom-AdaptiveJson ([Text.Encoding]::UTF8.GetString((Get-AdaptiveJsonBytes $orderedNode)))
    Assert-Equal (Get-AdaptivePrivateQueueOutcome $root $roundTrip $queueId) 'PERFORMANCE_RECORDED' 'JSON rehydrated caches distinct'
    Assert-Throws {Get-AdaptivePrivateQueueOutcome $root ([ordered]@{Digest=$digest;Profiles=@($orderedProfiles[0],$orderedProfiles[0])}) $queueId} 'actual duplicate cache rejected'
    Assert-Throws {Get-AdaptivePrivateQueueComparison $root ([ordered]@{Digest=$digest;Profiles=@($orderedProfiles[0],$orderedProfiles[0])}) $queueId} 'comparison duplicate cache rejected'
    Assert-Throws {Assert-AdaptiveUniqueCacheEvidence @([ordered]@{Cache='f16'})} 'unsupported cache rejected'
    Assert-Throws {Assert-AdaptiveUniqueCacheEvidence @([ordered]@{Campaign='fixture'})} 'missing cache rejected'
    Assert-Throws {Assert-AdaptiveUniqueCacheEvidence @([ordered]@{Cache='Q8_0'})} 'case mismatch rejected'
    Assert-AdaptiveUniqueCacheEvidence @()
    $n.Profiles[1]=Make-Profile 'q4_0' 4.9 $false
    Assert-Equal (Get-AdaptivePrivateQueueOutcome $root $n $queueId) 'PERFORMANCE_DEFERRED' 'incomplete profile not rejected'
    $n.Profiles[1]=Make-Profile 'q4_0' 4.9 $true 'q8_0'
    Assert-Throws {Get-AdaptivePrivateQueueOutcome $root $n $queueId} 'incorrect effective cache rejected'
    $n.Profiles[1]=Make-Profile 'q4_0' 4.9
    Assert-Equal (Get-AdaptivePrivateQueueOutcome $root $n $queueId) 'CONFIRMED_REJECTED' 'both exact cache profiles below floor'
    Assert-Throws {Get-AdaptivePrivateQueueOutcome $root $n ('8'*64)} 'different queue identity rejected'
    function New-ReviewedBranchFixture($Name,$Digest,$Size,$Release='v1',$Quant='Q4_K_M'){
        $node=@{Name=$Name;Family='fixture';Digest=$Digest;ParametersB=$Size;Quantization=$Quant;Status='PENDING';InitialStatus='PENDING';Profiles=@();Attempted=$false;EverAttempted=$false;Candidate=@{}}
        $e=[ordered]@{Method='EXPLICIT_REVIEWED_COMPARABLE_BRANCH_V1';ManifestDigest=$Digest;Family='fixture';ParametersB=$Size
            Quantization=$Quant;Release=$Release;Architecture='llama';ModelKind='dense';Tuning='instruct';BackendProfile='PRIVATE_ADAPTIVE_DUAL_CACHE_V1'
            SourceRevision=('https://github.com/example/model/tree/'+('1'*40));SourceSha256=('2'*64);SourceReviewed=$true}
        $node.Review=@{ManifestDigest=$Digest;GeometryVerified=$true;Geometry=@{Architecture='llama';MemoryGeometry=@{}}
            BranchEvidence=$e;BranchEvidenceSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $e))}
        $node
    }
    $ancestor=New-ReviewedBranchFixture 'fixture:3b' $digest 3
    $ancestor.Status='CONFIRMED_REJECTED';$ancestor.Profiles=@($n.Profiles)
    $descendant=New-ReviewedBranchFixture 'fixture:7b' ('3'*64) 7
    $equal=New-ReviewedBranchFixture 'fixture:3b-alt' ('4'*64) 3
    $different=New-ReviewedBranchFixture 'fixture:7b-v2' ('5'*64) 7 'v2'
    $quantized=New-ReviewedBranchFixture 'fixture:7b-q2' ('6'*64) 7 'v1' 'Q2_K'
    $unknownBranch=New-ReviewedBranchFixture 'fixture:8b-unknown' ('7'*64) 8
    $unknownBranch.Review.BranchEvidenceSha256='0'*64
    $priorWork=New-ReviewedBranchFixture 'fixture:9b-resumable' ('8'*64) 9
    $priorWork.EverAttempted=$true
    $branchNodes=@($ancestor,$descendant,$equal,$different,$quantized,$unknownBranch,$priorWork)
    Set-AdaptivePrivateBranchPruning $root $branchNodes $queueId
    Assert-Equal $descendant.Status 'SKIPPED_ANCESTOR_BELOW_FLOOR' 'larger verified branch skipped'
    Assert-Equal $descendant.Profiles.Count 0 'skip is not measured'
    Assert-Equal $descendant.BranchPrune.AncestorProfiles.Count 2 'both immutable profiles retained'
    foreach($independent in @($equal,$different,$quantized,$unknownBranch,$priorWork)){Assert-Equal $independent.Status 'PENDING' 'independent or resumable model preserved'}
    Assert-Equal (Get-AdaptivePrivateBranchInventory $branchNodes).SkippedDescendants 1 'inventory counts skip'
    # Reconstruct the decision on resume, rather than trusting a persisted label.
    $receiptHash=$descendant.BranchPruneSha256
    $descendant.Status='PENDING';$descendant.Remove('BranchPrune');$descendant.Remove('BranchPruneSha256')
    Set-AdaptivePrivateBranchPruning $root $branchNodes $queueId
    Assert-Equal $descendant.BranchPruneSha256 $receiptHash 'same evidence reconstructs same decision'
    $descendant.Status='PENDING';$descendant.Remove('BranchPrune');$descendant.Remove('BranchPruneSha256')
    Assert-Throws {Set-AdaptivePrivateBranchPruning $root $branchNodes ('8'*64)} 'cross queue evidence rejected'
    Assert-Equal $descendant.Status 'PENDING' 'different queue cannot skip'

    # The historical helper reopens the original pinned catalog and review.
    $oldQueue=$queueId
    $oldFixtureNode=New-ReviewedBranchFixture 'fixture:3b' $digest 3
    $oldCandidate=Candidate fixture 3b $digest 3
    $oldReviewRecord=Review $digest
    foreach($field in @('Geometry','BranchEvidence','BranchEvidenceSha256')){$oldReviewRecord[$field]=$oldFixtureNode.Review[$field]}
    $oldCatalogDoc=[ordered]@{SchemaVersion=1;Method='official-remote-metadata-v1';OllamaVersion='0.40.21';Candidates=@($oldCandidate)}
    $catBytes=Get-AdaptiveJsonBytes $oldCatalogDoc;$catHash=Get-AdaptiveSha256 $catBytes
    $oldReviewDoc=[ordered]@{Schema=1;CatalogSha256=$catHash;Reviews=@($oldReviewRecord)}
    $revBytes=Get-AdaptiveJsonBytes $oldReviewDoc;$revHash=Get-AdaptiveSha256 $revBytes
    foreach($dir in @('catalogs','automatic-reviews')){$null=[IO.Directory]::CreateDirectory((Join-Path $root $dir))}
    Write-AdaptiveAtomicBytes (Join-Path $root "catalogs/$catHash.json") $catBytes
    Write-AdaptiveAtomicBytes (Join-Path $root "automatic-reviews/$revHash.json") $revBytes
    $historyIdentity=[ordered]@{Schema=1;Protocol='3.8';CatalogSha256=$catHash;ReviewSha256=$revHash;Hardware=@{RamBytes=16GB}
        SourceSha256=('c'*64);ExecutableSha256=('d'*64);Caches=@('q8_0','q4_0');EndpointPolicy='PRIVATE_LOOPBACK_DYNAMIC_V1'
        ProtectedModelsDirectory='fixture';Workload=(Get-AdaptivePolicy);SelectionPolicy='LEGACY_UNFILTERED';OllamaVersion='0.40.21'}
    $queueId=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $historyIdentity)
    $historyQueueDir=Join-Path $root "private-queues/$queueId"
    $null=[IO.Directory]::CreateDirectory($historyQueueDir)
    Write-AdaptiveAtomicBytes (Join-Path $historyQueueDir 'identity.json') (Get-AdaptiveJsonBytes $historyIdentity)
    $script:historyFixtureIdentity=$historyIdentity
    try{$oldFixtureNode.Profiles=@((Make-Profile 'q8_0' 4.8),(Make-Profile 'q4_0' 4.9))}finally{$script:historyFixtureIdentity=$null}
    $oldFixtureNode.Status='CONFIRMED_REJECTED'
    Set-AdaptivePrivateBranchPruning $root @($oldFixtureNode) $queueId -CrossBatchIdentity $historyIdentity
    $nextIdentity=[ordered]@{}
    foreach($k in $historyIdentity.Keys){$nextIdentity[$k]=$historyIdentity[$k]}
    $nextIdentity.CatalogSha256='e'*64;$nextIdentity.ReviewSha256='f'*64
    $nextQueue=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $nextIdentity)
    $newTarget=New-ReviewedBranchFixture 'fixture:12b' ('b'*64) 12
    Set-AdaptivePrivateBranchPruning $root @($newTarget) $nextQueue -CrossBatchIdentity $nextIdentity
    Assert-Equal $newTarget.Status 'SKIPPED_ANCESTOR_BELOW_FLOOR' 'historical exact scope skips larger reviewed branch'
    Assert-Equal $newTarget.BranchPrune.Method 'VERIFIED_CROSS_BATCH_BRANCH_PRUNE_V1' 'distinct cross-batch receipt'
    Assert-Equal $newTarget.BranchPrune.AncestorQueue $queueId 'original queue ownership preserved'
    Assert-Equal $newTarget.Profiles.Count 0 'historical profiles not transferred'
    $historyScope=Get-AdaptivePrivateBranchHistoryScope $historyIdentity
    $attemptedTarget=New-ReviewedBranchFixture 'fixture:13b-alias' ('3'*64) 13
    Save-AdaptivePrivateBranchAttempt $root $historyScope $attemptedTarget.Digest $queueId
    Set-AdaptivePrivateBranchPruning $root @($attemptedTarget) $nextQueue -CrossBatchIdentity $nextIdentity
    Assert-Equal $attemptedTarget.Status 'PENDING' 'digest attempted in earlier queue remains resumable'
    $changedIdentity=[ordered]@{}
    foreach($k in $nextIdentity.Keys){$changedIdentity[$k]=$nextIdentity[$k]}
    $changedIdentity.ExecutableSha256='2'*64
    $changedQueue=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $changedIdentity)
    $differentRuntime=New-ReviewedBranchFixture 'fixture:14b' ('4'*64) 14
    Set-AdaptivePrivateBranchPruning $root @($differentRuntime) $changedQueue -CrossBatchIdentity $changedIdentity
    Assert-Equal $differentRuntime.Status 'PENDING' 'changed executable invalidates inherited pruning'
    [IO.File]::AppendAllText((Join-Path $root "automatic-reviews/$revHash.json"),' ')
    $tamperedTarget=New-ReviewedBranchFixture 'fixture:15b' ('5'*64) 15
    Set-AdaptivePrivateBranchPruning $root @($tamperedTarget) $nextQueue -CrossBatchIdentity $nextIdentity
    Assert-Equal $tamperedTarget.Status 'PENDING' 'changed historical review prevents pruning'
    # Current-method cross-batch A cut: reopen exact catalog, review, queue and profile files.
    $fp=Get-AdaptiveFrontierPolicy
    $currentDigest='1'*64
    $currentNode=New-ReviewedBranchFixture 'fixture:3b-q2' $currentDigest 3 'v1' 'Q2_K'
    $currentCandidate=Candidate fixture 3b-q2 $currentDigest 3 'Q2_K'
    $currentReview=Review $currentDigest
    foreach($field in @('Geometry','BranchEvidence','BranchEvidenceSha256')){$currentReview[$field]=$currentNode.Review[$field]}
    $largeDigest='9'*64
    $largeNode=New-ReviewedBranchFixture 'fixture:7b-q2' $largeDigest 7 'v1' 'Q2_K'
    $largeCandidate=Candidate fixture 7b-q2 $largeDigest 7 'Q2_K'
    $largeReview=Review $largeDigest
    foreach($field in @('Geometry','BranchEvidence','BranchEvidenceSha256')){$largeReview[$field]=$largeNode.Review[$field]}
    $catDoc=[ordered]@{SchemaVersion=1;Method='official-remote-metadata-v1';OllamaVersion='0.40.21';Candidates=@($currentCandidate,$largeCandidate)}
    $catData=Get-AdaptiveJsonBytes $catDoc;$currentCatHash=Get-AdaptiveSha256 $catData
    $revDoc=[ordered]@{Schema=1;CatalogSha256=$currentCatHash;Reviews=@($currentReview,$largeReview)}
    $revData=Get-AdaptiveJsonBytes $revDoc;$currentRevHash=Get-AdaptiveSha256 $revData
    Write-AdaptiveAtomicBytes (Join-Path $root "catalogs/$currentCatHash.json") $catData
    Write-AdaptiveAtomicBytes (Join-Path $root "automatic-reviews/$currentRevHash.json") $revData
    $currentIdentity=[ordered]@{Schema=1;Protocol='3.8';EvaluationOrder=$fp.Methodology;PolicySha256=$fp.PolicySha256
        CatalogSha256=$currentCatHash;ReviewSha256=$currentRevHash;Hardware=@{RamBytes=16GB};SourceSha256=('c'*64);ExecutableSha256=('d'*64)
        Caches=$fp.Caches;FrontierPolicy=$fp;EndpointPolicy='PRIVATE_LOOPBACK_DYNAMIC_V1';ProtectedModelsDirectory='fixture'
        Workload=(Get-AdaptivePolicy -Frontier);SelectionPolicy='LEGACY_UNFILTERED';OllamaVersion='0.40.21'}
    $currentQueue=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $currentIdentity)
    $currentQueuePath=Join-Path $root "private-queues/$currentQueue";$null=[IO.Directory]::CreateDirectory($currentQueuePath)
    Write-AdaptiveAtomicBytes (Join-Path $currentQueuePath 'identity.json') (Get-AdaptiveJsonBytes $currentIdentity)
    $currentScope=Get-AdaptivePrivateBranchHistoryScope $currentIdentity
    $currentBranches=@(Get-AdaptiveFrontierQueueVariants (New-AdaptivePrivateQueue $catDoc $revDoc))
    Assert-Equal $currentBranches.Count 1 'current branch reconstructed'
    $currentVariant=$currentBranches[0].Variants|Where-Object Digest -ceq $currentDigest
    $largeVariant=$currentBranches[0].Variants|Where-Object Digest -ceq $largeDigest
    $lowReceipt=New-FrontierFileProfile $root $currentQueue $currentDigest $fp.InitialCache 'A' ($fp.MinimumRate-1) 4GB $currentIdentity
    Save-AdaptiveFrontierHistoryCut $root $currentScope $currentQueue $currentVariant $lowReceipt
    $laterQueue='e'*64
    $reopened=Get-AdaptiveFrontierHistoricalCut $root $currentScope $currentVariant.BranchKey $laterQueue ([datetime]::UtcNow.AddMinutes(5))
    Assert-Equal $reopened.Digest $currentDigest 'current A cut reopened from exact bytes'
    Assert-Equal $reopened.Receipt $lowReceipt.SummarySha256 'historical profile identity retained'
    $historyDir=Get-AdaptivePrivateBranchHistoryDirectory $root $currentScope $currentVariant.BranchKey
    $earlierPath=(Get-ChildItem -LiteralPath $historyDir -File -Filter '*.json')[0].FullName
    [IO.File]::SetLastWriteTimeUtc($earlierPath,[datetime]::UtcNow.AddDays(-1))
    $largeReceipt=New-FrontierFileProfile $root $currentQueue $largeDigest $fp.InitialCache 'A' ($fp.MinimumRate-1) 4GB $currentIdentity
    Save-AdaptiveFrontierHistoryCut $root $currentScope $currentQueue $largeVariant $largeReceipt
    foreach($i in 1..129){
        $invalidBytes=Get-AdaptiveJsonBytes @{Schema=0;Fixture=$i}
        $invalidSha=Get-AdaptiveSha256 $invalidBytes
        [IO.File]::WriteAllBytes((Join-Path $historyDir "$invalidSha.json"),$invalidBytes)
    }
    $overflow=Get-AdaptiveFrontierHistoricalCut $root $currentScope $currentVariant.BranchKey $laterQueue ([datetime]::UtcNow.AddMinutes(5))
    Assert-Equal $overflow.Receipt $lowReceipt.SummarySha256 'overflow retains oldest smaller valid historical cut'
    Assert-Equal @(Get-ChildItem -LiteralPath $historyDir -File -Filter '*.json').Count 131 'historical evidence preserved'
    Assert-Equal ($null -eq (Get-AdaptiveFrontierHistoricalCut $root $currentScope $currentVariant.BranchKey $currentQueue ([datetime]::UtcNow.AddMinutes(5)))) $true 'same queue cannot inherit own cut'
    $changedCurrent=[ordered]@{};foreach($field in $currentIdentity.Keys){$changedCurrent[$field]=$currentIdentity[$field]}
    $changedCurrent.SourceSha256='f'*64
    Assert-Equal ($null -eq (Get-AdaptiveFrontierHistoricalCut $root (Get-AdaptivePrivateBranchHistoryScope $changedCurrent) $currentVariant.BranchKey $laterQueue ([datetime]::UtcNow.AddMinutes(5)))) $true 'changed source cannot inherit cut'
    [IO.File]::AppendAllText((Join-Path $root "automatic-reviews/$currentRevHash.json"),' ')
    Assert-Equal ($null -eq (Get-AdaptiveFrontierHistoricalCut $root $currentScope $currentVariant.BranchKey $laterQueue ([datetime]::UtcNow.AddMinutes(5)))) $true 'tampered current review prevents pruning'
    $queueId=$oldQueue

    Write-AdaptivePrivateQueueRejection $root $n $queueId
    Write-AdaptivePrivateQueueRejection $root $n $queueId
    $decision=Get-AdaptiveStageRetentionDecision (Join-Path $root 'download-staging') $digest
    Assert-Equal $decision.Decision.State 'REJECTED' 'durable dual-profile decision'
    $path=Join-Path $root "$($n.Profiles[1].Campaign)/performance-summary.json"
    [IO.File]::AppendAllText($path,' ')
    Assert-Throws {Get-AdaptivePrivateQueueOutcome $root $n $queueId} 'mutated summary rejected'
    # Simulate interruption between replacement of the mutable report and
    # publication of the queue reference. The old receipt must still resolve.
    $partial=Make-Profile 'q4_0' 4.9 $false
    $directory=Join-Path $root $partial.Campaign
    Assert-Equal (Save-AdaptivePrivateQueueProfileSnapshot $directory) $partial.SummarySha256 'snapshot matches original exact bytes'
    $replacement=Make-Profile 'q4_0' 7.0 $true
    Assert-Equal (Get-AdaptivePrivateQueueProfileEvidence $root $partial $digest $queueId).Completed $false 'prior incomplete receipt survives replacement'
    Assert-Equal (Save-AdaptivePrivateQueueProfileSnapshot $directory) $replacement.SummarySha256 'new snapshot independently stored'
    Assert-Equal (Get-AdaptivePrivateQueueProfileEvidence $root $replacement $digest $queueId).Completed $true 'new receipt resolves independently'
    $snapshot=Join-Path $directory "performance-summary-$($partial.SummarySha256).json"
    [IO.File]::AppendAllText($snapshot,' ')
    Assert-Throws {Get-AdaptivePrivateQueueProfileEvidence $root $partial $digest $queueId} 'mutated immutable receipt rejected'
} finally {if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
$root=Join-Path ([IO.Path]::GetTempPath()) ('private-queue-comparison-'+[guid]::NewGuid())
function Make-ComparisonProfile([string]$Cache,[double]$Rate,[long]$Ram) {
    $identity=[ordered]@{Protocol='3.8';Mode='PRIVATE_STAGED_MODEL_PILOT';QueueIdentity=$queueId;ManifestDigest=$digest;RuntimeProfile=@{RequestedKvCache=$Cache}}
    $bytes=Get-AdaptiveJsonBytes $identity;$id=Get-AdaptiveSha256 $bytes
    $dir=Join-Path $root $id;$null=[IO.Directory]::CreateDirectory($dir)
    Write-AdaptiveAtomicBytes (Join-Path $dir 'identity.json') $bytes
    $probe=New-AdaptiveProbe 'context-16384' 0 8 16384
    $samples=@(1..$probe.Repeats|ForEach-Object {@{Status='OK';Rate=$Rate;InputTokens=$probe.InputTarget;OutputTokens=$probe.OutputTarget;DoneReason='length'}})
    $measurement=@{Id=$probe.Id;Context=$probe.Context;Status='OK';Stable=$true;RetrievalPassed=$true;Samples=$samples;MinFreeRamBytes=$Ram
        MedianTtftSec=1;MedianPromptRate=30;EffectiveProfile=@{Status='VERIFIED';EffectiveKvCache=$Cache;FlashAttention=$true}}
    $decision=Get-AdaptiveContextDecision $probe $measurement
    Assert-Equal $decision.QualityEligible $true 'comparison fixture qualified'
    $summary=@{Protocol='3.8';Campaign=$id;Coverage='SINGLE_PRIVATE_STAGED_MODEL_PILOT';Completed=$true;TraversalFinished=$true
        Candidates=@(@{Name='benchmark-model:latest';Digest=$digest;DeferredProbes=0})
        Qualifications=@(@{Name='benchmark-model:latest';Digest=$digest;QualityEligible=$true;QualityContext=16384;QualitySettings=$probe
            Measurements=@($measurement);ContextResults=@(@{Context=16384;BestSettings=$probe;Decision=$decision})})}
    $data=Get-AdaptiveJsonBytes $summary
    Write-AdaptiveAtomicBytes (Join-Path $dir 'performance-summary.json') $data
    @{Cache=$Cache;Campaign=$id;SummarySha256=(Get-AdaptiveSha256 $data)}
}
try {
    $null=[IO.Directory]::CreateDirectory($root)
    $n=@{Digest=$digest;Profiles=@((Make-ComparisonProfile 'q8_0' 12 2GB))}
    $comparison=Get-AdaptivePrivateQueueComparison $root $n $queueId
    Assert-Equal $comparison.Rungs[0].PreferenceScope 'PROVISIONAL_MISSING_OR_INVALID_OTHER_CACHE' 'single-cache preference provisional'
    $n.Profiles+=@((Make-ComparisonProfile 'q4_0' 11.9 3GB))
    $comparison=Get-AdaptivePrivateQueueComparison $root $n $queueId
    Assert-Equal $comparison.Rungs[0].PreferredMeasuredCache 'q4_0' 'near-equivalent faster RAM margin preferred'
    Assert-Equal $comparison.Rungs[0].BothContextEvidenceValid $true 'both independently qualified'
    Assert-Equal $comparison.QualityReplayCandidate.Cache 'q4_0' '16K profile identified'
    Assert-Equal $comparison.QualityReplayCandidate.Status 'RECORDED_NOT_REPLAYED' 'no quality claim'
    Assert-Equal $comparison.QualityComplete $false 'performance never marks quality complete'
    $orderedNode=[ordered]@{Digest=$digest;Profiles=@(foreach($testProfile in $n.Profiles){[ordered]@{Cache=$testProfile.Cache;Campaign=$testProfile.Campaign;SummarySha256=$testProfile.SummarySha256}})}
    $comparison=Get-AdaptivePrivateQueueComparison $root $orderedNode $queueId
    Assert-Equal $comparison.Rungs[0].BothContextEvidenceValid $true 'production ordered comparison rows distinct'
    Assert-Equal $comparison.Rungs[0].PreferredMeasuredCache 'q4_0' 'ordered comparison retains winner'
} finally {if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
$root=Join-Path ([IO.Path]::GetTempPath()) ('private-queue-pressure-'+[guid]::NewGuid())
function New-PressureFixture([string]$Name,[string]$Digest,[bool]$Quality){
    $digest=$Digest
    $profiles=if($Quality){@((Make-ComparisonProfile 'q8_0' 12 2GB),(Make-ComparisonProfile 'q4_0' 12 2GB))}else{@((Make-Profile 'q8_0' 6),(Make-Profile 'q4_0' 6))}
    $dir=Join-Path $root "download-staging/$digest"
    $null=[IO.Directory]::CreateDirectory($dir)
    Write-AdaptiveAtomicBytes (Join-Path $dir 'promotion.json') (Get-AdaptiveJsonBytes @{State='DONE'})
    [ordered]@{Name=$Name;Digest=$digest;Profiles=@($profiles);Status=if($Quality){'QUALITY_PENDING'}else{'PERFORMANCE_RECORDED'}}
}
try {
    $null=[IO.Directory]::CreateDirectory($root)
    $completed=New-PressureFixture 'z-completed' ('a'*64) $false
    $pending=New-PressureFixture 'a-pending' ('b'*64) $true
    $current=New-PressureFixture 'current' ('c'*64) $false
    $rows=@($pending,$completed,$current)
    $script:pressureFree=15GB
    $script:pressureEvents=[Collections.Generic.List[string]]::new()
    $disk={param($directory) $script:pressureFree}
    $evict={param($victim,$bytes,$until)
        $script:pressureEvents.Add($victim.Name)
        $decision=Get-AdaptiveStageRetentionDecision (Join-Path $root 'download-staging') $victim.Digest
        Assert-Equal $decision.Decision.State $(if($victim.Name -ceq 'z-completed'){'COMPLETED'}else{'RETRYABLE'}) 'durable decision before unlink'
        $script:pressureFree+=1GB
        Write-AdaptiveAtomicBytes (Join-Path $root "download-staging/$($victim.Digest)/private-eviction.json") (Get-AdaptiveJsonBytes @{State='DONE'})
        @{Status='PRIVATE_STORE_EVICTED'}
    }
    $out=Invoke-AdaptivePrivateQueueReclamation $root $rows $queueId $current.Digest 1GB ([datetime]::UtcNow.AddMinutes(5)) $evict -DiskFreeBytes $disk
    Assert-Equal $out.Status 'SPACE_AVAILABLE' 'pressure cleared'
    Assert-Equal ($script:pressureEvents -join ',') 'z-completed' 'completed before pending, stop once sufficient'
    Assert-Equal $completed.StorageStatus 'EVICTED_PRIVATE_STORE' 'storage status recorded'
    $out=Invoke-AdaptivePrivateQueueReclamation $root $rows $queueId $current.Digest 2GB ([datetime]::UtcNow.AddMinutes(5)) $evict -DiskFreeBytes $disk
    Assert-Equal $out.Status 'SPACE_AVAILABLE' 'retryable pressure cleared'
    Assert-Equal ($script:pressureEvents -join ',') 'z-completed,a-pending' 'pending only last resort'
    Assert-Equal ([IO.File]::Exists((Join-Path $root "download-staging/retention-decisions/$($current.Digest).json"))) $false 'current target never selected'
    Assert-Equal (Get-AdaptivePrivateQueueOutcome $root $pending $queueId) 'QUALITY_PENDING' 'performance evidence survives storage eviction'
    $finished=New-PressureFixture 'finished-quality' ('d'*64) $true
    $finished.Status='QUALITY_COMPLETED'
    Assert-Equal ($null -eq (Write-AdaptivePrivateQueueRetention $root $finished $queueId)) $true 'status alone cannot authorize completed eviction'
    $verified={param($node) @{FunctionalComplete=$true;ReplaySha256=('1'*64);SummarySha256=('2'*64)
        Functional=@{SummarySha256=('3'*64);CompletionMarkerSha256=('4'*64)}}}
    $decision=Write-AdaptivePrivateQueueRetention $root $finished $queueId $verified
    Assert-Equal $decision.Decision.State 'COMPLETED' 'verified quality enters completed tier'
    Assert-Equal $decision.Decision.PendingWork $false 'no pending work for full quality'
    $rows=@(@{Name='quality-complete';Family='one';Status='QUALITY_PENDING';Attempted=$false})
    $runQuality={param($node,$until) @{Status='HEURISTIC_COMPLETED';FunctionalComplete=$true}}
    Invoke-AdaptivePrivateQueue $rows ([datetime]::UtcNow.AddMinutes(5)) {throw 'unexpected prepare'} {throw 'unexpected performance'} {} {} {} -RunQuality $runQuality
    Assert-Equal $rows[0].Status 'QUALITY_COMPLETED' 'terminal quality state'
    Invoke-AdaptivePrivateQueue $rows ([datetime]::UtcNow.AddMinutes(5)) {throw 'unexpected prepare'} {throw 'unexpected performance'} {} {} {} -RunQuality {throw 'unexpected repeat quality'}
} finally {if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
# Quantization comparison and headroom gates use hash-bound synthetic
# performance evidence, never a fabricated model result.
. (Join-Path $PSScriptRoot '../adaptive/AutoReview.ps1')
$root=Join-Path ([IO.Path]::GetTempPath()) ('private-queue-q5-'+[guid]::NewGuid())
function New-Q5ReferenceProfile([string]$Cache,[long]$LastRam,[int]$LastRate=12,[switch]$MissingRung) {
    $identity=[ordered]@{Protocol='3.8';Mode='PRIVATE_STAGED_MODEL_PILOT';QueueIdentity=$queueId;ManifestDigest=$digest;RuntimeProfile=@{RequestedKvCache=$Cache}}
    $bytes=Get-AdaptiveJsonBytes $identity;$id=Get-AdaptiveSha256 $bytes
    $dir=Join-Path $root $id;$null=[IO.Directory]::CreateDirectory($dir)
    Write-AdaptiveAtomicBytes (Join-Path $dir 'identity.json') $bytes -Replace
    $rungs=[Collections.Generic.List[object]]::new();$measurements=[Collections.Generic.List[object]]::new()
    foreach($ctx in @(2048,4096,8192,16384,32768)){
        if($MissingRung -and $ctx -eq 8192){continue}
        $probe=New-AdaptiveProbe "context-$ctx" 0 8 $ctx
        $rate=if($ctx -eq 32768){$LastRate}else{12}
        $ram=if($ctx -eq 32768){$LastRam}else{4GB}
        $samples=@(1..$probe.Repeats|ForEach-Object {@{Status='OK';Rate=$rate;InputTokens=$probe.InputTarget;OutputTokens=$probe.OutputTarget;DoneReason='length'}})
        $m=@{Id=$probe.Id;Context=$ctx;Status='OK';Stable=$true;RetrievalPassed=$true;Samples=$samples;MinFreeRamBytes=$ram
            EffectiveProfile=@{Status='VERIFIED';EffectiveKvCache=$Cache;FlashAttention=$true}}
        $measurements.Add($m)
        $rungs.Add(@{Context=$ctx;BestSettings=$probe;Outcome='QUALIFIED';Decision=(Get-AdaptiveContextDecision $probe $m)})
    }
    $summary=@{Protocol='3.8';Campaign=$id;Coverage='SINGLE_PRIVATE_STAGED_MODEL_PILOT';Completed=$true;TraversalFinished=$true
        Candidates=@(@{Name='benchmark-model:latest';Digest=$digest;DeferredProbes=0})
        Qualifications=@(@{Name='benchmark-model:latest';Digest=$digest;QualityEligible=$true;QualityContext=16384;MaximumQualifiedContext=32768
            Measurements=$measurements.ToArray();ContextResults=$rungs.ToArray()})}
    $raw=Get-AdaptiveJsonBytes $summary
    Write-AdaptiveAtomicBytes (Join-Path $dir 'performance-summary.json') $raw -Replace
    @{Cache=$Cache;Campaign=$id;SummarySha256=(Get-AdaptiveSha256 $raw)}
}
try {
    $null=[IO.Directory]::CreateDirectory($root)
    $pair=[ordered]@{Method='GGUF_DECLARED_SOURCE_AND_STRUCTURE_V1';Family='one';TagStem='4b-instruct';Architecture='qwen2';ParametersB=4}
    $evidence=@{Key=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $pair));Identity=$pair;Confidence='STRUCTURE_AND_DECLARED_REVISION_MATCH_NOT_WEIGHT_PROOF'}
    $ref=@{Name='one:4b-instruct-q4_K_M';Family='one';Tag='4b-instruct-q4_K_M';Digest=$digest;ParametersB=4;SizeBytes=2GB;Quantization='Q4_K_M';InitialStatus='PENDING';Status='QUALITY_PENDING'
        Review=@{Method='BOUNDED_AUTO_REVIEW_V1';ManifestDigest=$digest;PairEvidence=$evidence;Geometry=@{Architecture='qwen2'}};Profiles=@()}
    $manifest=Get-AdaptiveJsonBytes @{schemaVersion=2;mediaType='application/vnd.docker.distribution.manifest.v2+json'
        config=@{digest=('sha256:'+('1'*64));size=128;mediaType='application/vnd.docker.container.image.v1+json'}
        layers=@(@{digest=('sha256:'+('2'*64));size=3GB;mediaType='application/vnd.ollama.image.model'},
            @{digest=('sha256:'+('3'*64));size=128;mediaType='application/vnd.ollama.image.license'})}
    $parsed=ConvertFrom-AdaptiveRegistryManifest $manifest
    $q5=@{Name='one:4b-instruct-q5_K_M';Family='one';Tag='4b-instruct-q5_K_M';Digest=$parsed.Digest;ParametersB=4;SizeBytes=$parsed.SizeBytes;Quantization='Q5_K_M';InitialStatus='WAITING_Q4_EVIDENCE';Status='WAITING_Q4_EVIDENCE'
        Review=@{Method='BOUNDED_AUTO_REVIEW_V1';ManifestDigest=$parsed.Digest;PairEvidence=$evidence;Geometry=@{Architecture='qwen2'}
            LocalUseApproved=$true;LicenseDigests=$parsed.LicenseDigests;GeometryVerified=$true;Context=2048;ContextBufferBytes=1GB};Profiles=@()}
    $rows=@($ref,$q5)
    Assert-Equal @(Get-AdaptivePrivateWeightComparisons $rows).Count 1 'one structural pair'
    Assert-Equal (Get-AdaptivePrivateQ5Headroom $root $rows $queueId).Eligible $false 'no Q4 evidence'
    $ref.Profiles=@((New-Q5ReferenceProfile 'q8_0' 2GB))
    Assert-Equal (Get-AdaptivePrivateQ5Headroom $root $rows $queueId).Reason 'Q4_HEADROOM_INSUFFICIENT' 'largest qualified rung limits admission'
    $ref.Profiles=@((New-Q5ReferenceProfile 'q8_0' 4GB 9))
    Assert-Equal (Get-AdaptivePrivateQ5Headroom $root $rows $queueId).Eligible $false 'recompute invalid measured rate'
    $ref.Profiles=@((New-Q5ReferenceProfile 'q8_0' 4GB -MissingRung))
    Assert-Equal (Get-AdaptivePrivateQ5Headroom $root $rows $queueId).Eligible $false 'missing rung blocks'
    $ref.Profiles=@((New-Q5ReferenceProfile 'q8_0' 4GB))
    $decision=Get-AdaptivePrivateQ5Headroom $root $rows $queueId
    Assert-Equal $decision.Eligible $true 'valid complete Q4 headroom'
    Assert-Equal $decision.MinimumMeasuredFreeBytes 4GB 'minimum actual memory'
    Assert-Equal $q5.Status 'WAITING_Q4_EVIDENCE' 'diagnostic cannot enable staging'
    $alias=@{};foreach($key in $q5.Keys){$alias[$key]=$q5[$key]}
    $alias.Tag='latest';$alias.Name='one:latest'
    Assert-Equal @(Get-AdaptivePrivateWeightComparisons @($ref,$q5,$alias)).Count 1 'unrelated alias does not duplicate pair'
    $duplicate=@{};foreach($key in $q5.Keys){$duplicate[$key]=$q5[$key]}
    $duplicate.Digest='c'*64;$duplicate.Review=@{Method='BOUNDED_AUTO_REVIEW_V1';ManifestDigest=$duplicate.Digest;PairEvidence=$evidence;Geometry=@{Architecture='qwen2'}}
    Assert-Equal @(Get-AdaptivePrivateWeightComparisons @($ref,$q5,$duplicate)).Count 0 'ambiguous Q5 pair rejected'
    # Admission needs complete Q4 evidence from both caches and a durable
    # receipt. The diagnostic alone never changes eligibility.
    Resolve-AdaptivePrivateQ5Admissions $root $rows $queueId
    Assert-Equal $q5.Status 'WAITING_Q4_EVIDENCE' 'single completed profile does not authorize Q5'
    $ref.Profiles+=@((New-Q5ReferenceProfile 'q4_0' 3GB))
    $q5.Candidate=@{Name=$q5.Name;Family=$q5.Family;Tag=$q5.Tag;Digest=$q5.Digest;SizeBytes=$q5.SizeBytes;Quantization='Q5_K_M'
        Status='REMOTE_REVIEW_REQUIRED';Installed=$false;Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED';TextGeneration=$true;ModelFormat='gguf'}
    . (Join-Path $PSScriptRoot '../adaptive/Hardware.ps1')
    $hw=@{TotalRamBytes=16GB;AvailableRamBytes=10GB;ModelDiskFreeBytes=100GB;ReportDiskFreeBytes=100GB;DedicatedVerified=$false;SharedDiskVolume=$true}
    Assert-Equal (New-AdaptiveStagingPlan $q5.Candidate $manifest $q5.Review $hw 1GB).Status 'WAITING_Q4_EVIDENCE' 'generic review cannot stage Q5'
    $context=@{Root=$root;Nodes=$rows;QueueIdentity=$queueId}
    Assert-Equal ($null -eq (Assert-AdaptivePrivateQ5Authorization $context $q5.Candidate $q5.Review)) $true 'no durable permission'
    Assert-Equal $ref.Profiles.Count 2 'two Q4 profile fixtures'
    $validReferences=@($ref.Profiles)
    $ref.Profiles+=@($validReferences[0])
    Assert-Throws {Get-AdaptivePrivateQ5Headroom $root $rows $queueId} 'duplicate cache cannot provide headroom'
    Assert-Throws {Get-AdaptivePrivateQ5AuthorizationRecord $root $rows $queueId $q5} 'duplicate cache cannot authorize Q5'
    $ref.Profiles=$validReferences
    Assert-Equal (Get-AdaptivePrivateQ5Headroom $root $rows $queueId).Eligible $true 'headroom still confirmed after second cache'
    $headroom=Get-AdaptivePrivateQ5Headroom $root $rows $queueId
    Assert-Equal $headroom.PairKey (Get-AdaptiveReviewedPairKey $q5) 'exact structural key'
    Assert-Equal $headroom.CandidateDigest $q5.Digest 'exact candidate digest'
    Assert-Equal $headroom.ReferenceDigest $ref.Digest 'exact reference digest'
    Assert-Equal ($null -ne (Get-AdaptivePrivateQ5AuthorizationRecord $root $rows $queueId $q5 -Verbose)) $true 'authorization record constructed'
    Resolve-AdaptivePrivateQ5Admissions $root $rows $queueId
    Assert-Equal $q5.Status 'PENDING' 'approved Q5 admitted independently'
    $auth=Assert-AdaptivePrivateQ5Authorization $context $q5.Candidate $q5.Review
    Assert-Equal $auth.Sha256 $q5.Q5AuthorizationSha256 'same durable permission'
    $again=Get-AdaptivePrivateQ5Authorization $root $rows $queueId $q5 -Create
    Assert-Equal $again.Sha256 $auth.Sha256 'idempotent resume'
    Assert-Equal (New-AdaptiveStagingPlan $q5.Candidate $manifest $q5.Review $hw 1GB -ConditionalQ5 $context).Status 'STAGING_ADMITTED' 'durable Q4 evidence authorizes exact Q5 staging plan'
    $lowRam=@{};foreach($field in $hw.Keys){$lowRam[$field]=$hw[$field]};$lowRam.AvailableRamBytes=2GB
    Assert-Equal (New-AdaptiveStagingPlan $q5.Candidate $manifest $q5.Review $lowRam 1GB -ConditionalQ5 $context).Status 'RAM_ADMISSION_DEFERRED' 'authorization does not bypass actual RAM guard'
    $wrong=@{Name=$q5.Name;Digest=$q5.Digest;SizeBytes=4GB}
    Assert-Equal ($null -eq (Assert-AdaptivePrivateQ5Authorization $context $wrong $q5.Review)) $true 'changed candidate size refused'
    $receipt=Join-Path $root "private-queues/$queueId/q5-authorizations/$($auth.Record.PairKey).json"
    [IO.File]::AppendAllText($receipt,' ')
    Assert-Throws {Assert-AdaptivePrivateQ5Authorization $context $q5.Candidate $q5.Review} 'tampered authorization refused'
    # Current frontier Q5 uses the exact B receipt for the initial cache, not legacy or q8-only evidence.
    $fp=Get-AdaptiveFrontierPolicy
    $q5Identity=[ordered]@{EvaluationOrder=$fp.Methodology;PolicySha256=$fp.PolicySha256;ExecutableSha256=('d'*64);Hardware=@{RamBytes=16GB};Workload=(Get-AdaptivePolicy -Frontier);OllamaVersion='0.40.21'}
    $queueId=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $q5Identity)
    $q5QueueDir=Join-Path $root "private-queues/$queueId";$null=[IO.Directory]::CreateDirectory($q5QueueDir)
    Write-AdaptiveAtomicBytes (Join-Path $q5QueueDir 'identity.json') (Get-AdaptiveJsonBytes $q5Identity)
    $ref.Profiles=@((New-Q5ReferenceProfile 'q4_0' 4GB))
    Assert-Equal (Get-AdaptivePrivateQ5Headroom $root $rows $queueId).Eligible $false 'legacy receipt cannot authorize current Q5'
    $ref.Profiles=@((New-FrontierFileProfile $root $queueId $ref.Digest $fp.TargetCache 'B' 12 4GB $q5Identity))
    Assert-Equal (Get-AdaptivePrivateQ5Headroom $root $rows $queueId).Eligible $false 'target cache alone cannot authorize current Q5'
    $ref.Profiles=@((New-FrontierFileProfile $root $queueId $ref.Digest $fp.InitialCache 'B' 12 1GB $q5Identity))
    Assert-Equal (Get-AdaptivePrivateQ5Headroom $root $rows $queueId).Eligible $false 'insufficient measured current Q4 headroom'
    $ref.Profiles=@((New-FrontierFileProfile $root $queueId $ref.Digest $fp.InitialCache 'B' 12 4GB $q5Identity))
    Assert-Equal (Get-AdaptivePrivateQ5Headroom $root $rows $queueId).Eligible $true 'verified current B initial cache permits Q5 headroom'
    Assert-Equal ($null -ne (Get-AdaptivePrivateQ5AuthorizationRecord $root $rows $queueId $q5)) $true 'current Q5 authorization linked to exact profile'
    $verified=$ref.Profiles[0];$ref.Profiles+=@($verified)
    Assert-Throws {Get-AdaptivePrivateQ5AuthorizationRecord $root $rows $queueId $q5} 'duplicate current cache rejected'
    $ref.Profiles=@($verified)
    [IO.File]::AppendAllText((Join-Path $root "$($verified.Campaign)/performance-summary-$($verified.SummarySha256).json"),' ')
    Assert-Throws {Get-AdaptivePrivateQ5AuthorizationRecord $root $rows $queueId $q5} 'modified current receipt cannot authorize Q5'
}finally{if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
Write-Host 'Reviewed private queue controls passed.'

# Selection is independent of legal permission, quantization, geometry and
# source hosting. The explicit mode may not trust a stale status or base name.
function Set-SelectionFixture($Candidate,$Actual,$Labels,$Base='Google'){
    $receipt=[ordered]@{Method='EXPLICIT_REVIEWED_MODEL_SOURCE_V1';Name=$Candidate.Name;ManifestDigest=$Candidate.Digest
        ActualDeveloper=$Actual;BaseDeveloper=$Base;Distributor='Hugging Face';Specialties=@($Labels)
        SourceRevision=('https://huggingface.co/example/model/blob/'+('1'*40)+'/README.md');SourceSha256=('2'*64);SourceReviewed=$true}
    $Candidate.SelectionEvidence=$receipt;$Candidate.SelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $receipt)
}
$general=Candidate new-family 2b ('1'*64) 2
Set-SelectionFixture $general 'IBM' @('GENERAL','VISION')
$coding=Candidate other-family 2b ('2'*64) 2 'Q2_K'
Set-SelectionFixture $coding 'DeepSeek' @('CODING','REASONING')
$specialist=Candidate specialist 2b ('3'*64) 2
Set-SelectionFixture $specialist 'Google' @('EMBEDDING')
$derivative=Candidate derivative 2b ('4'*64) 2
Set-SelectionFixture $derivative 'Unapproved Developer' @('CODING') 'Meta'
$unknownSource=Candidate unknown-source 2b ('5'*64) 2
$invalidSource=Candidate invalid-source 2b ('6'*64) 2
Set-SelectionFixture $invalidSource 'Meta' @('GENERAL')
$invalidSource.SelectionEvidenceSha256='0'*64
$missingSpecialty=Candidate missing-specialty 2b ('7'*64) 2
Set-SelectionFixture $missingSpecialty 'Microsoft' @()
$blockedAlias=Candidate new-family 1b ('1'*64) 2
$selected=@($general,$coding,$specialist,$derivative,$unknownSource,$invalidSource,$missingSpecialty,$blockedAlias)
$selectionCatalog=@{SelectionPolicy='REVIEWED_SOURCE_V1';Candidates=$selected}
$selectionReviews=@{Schema=1;Reviews=@($selected|Where-Object {$_.Name -cne $blockedAlias.Name}|ForEach-Object {Review $_.Digest})}
$selectedNodes=New-AdaptivePrivateQueue $selectionCatalog $selectionReviews
Assert-Equal ($selectedNodes|Where-Object Name -ceq $general.Name).Status 'PENDING' 'general plus vision'
Assert-Equal ($selectedNodes|Where-Object Name -ceq $coding.Name).Status 'PENDING' 'coding plus reasoning Q2 independently'
Assert-Equal ($selectedNodes|Where-Object Name -ceq $specialist.Name).Status 'EXCLUDED_SPECIALTY' 'specialist only excluded'
Assert-Equal ($selectedNodes|Where-Object Name -ceq $derivative.Name).Status 'EXCLUDED_DEVELOPER' 'base developer not actual developer'
foreach($candidate in @($unknownSource,$invalidSource,$missingSpecialty,$blockedAlias)){
    Assert-Equal ($selectedNodes|Where-Object Name -ceq $candidate.Name).Status 'SELECTION_REVIEW_REQUIRED' 'unknown or invalid source retained outside queue'
}
Assert-Equal (@(Get-AdaptiveApprovedDevelopers).Count) 15 'exact approved organizations'

# All eligible ordinary models screen before full qualification.
$stageNodes=New-AdaptivePrivateQueue $catalog $review
$script:stageEvents=[Collections.Generic.List[string]]::new()
$stagePrepare={param($node,$until);@{Status='READY'}}
$stageRun={param($node,$cache,$until,[bool]$screen=$false)
    $phase=if($screen){'screen'}else{'full'}
    $script:stageEvents.Add("$phase|$($node.Name)|$cache")
    @{Status='PERFORMANCE_RECORDED';Profile=@{Cache=$cache;Phase=$phase}}
}
$stageEval={param($node)
    Assert-Equal @($node.Profiles).Count 2 'stage requires both caches'
    if($node.Profiles[0].Phase -ceq 'screen'){
        if($node.Name -ceq 'one:2b'){return 'CONFIRMED_REJECTED'}
        return 'SCREENING_ONLY'
    }
    'PERFORMANCE_RECORDED'
}
$stagePrune={param($rows)
    if(@($rows|Where-Object {$_.Name -ceq 'one:2b' -and $_.Status -ceq 'CONFIRMED_REJECTED'}).Count){
        $desc=$rows|Where-Object Name -ceq 'one:4b'
        Assert-Equal $desc.EverAttempted $false 'descendant never attempted before pruning'
        $desc.Status='SKIPPED_ANCESTOR_BELOW_FLOOR'
    }
}
Invoke-AdaptivePrivateQueue $stageNodes ([datetime]::UtcNow.AddMinutes(5)) $stagePrepare $stageRun $save $stageEval {param($n,$d)} -ScreenFirst -ApplyBranchPruning $stagePrune
Assert-Equal ($script:stageEvents -join ',') 'screen|one:2b|q8_0,screen|one:2b|q4_0,screen|two:3b|q8_0,screen|two:3b|q4_0,full|two:3b|q8_0,full|two:3b|q4_0' 'screen before full and prune before download'
Assert-Equal ($stageNodes|Where-Object Name -ceq 'one:4b').EverAttempted $false 'pruned descendant untouched'
$stageGood=$stageNodes|Where-Object Name -ceq 'two:3b'
Assert-Equal $stageGood.ScreeningProfiles.Count 2 'screen evidence separate'
Assert-Equal $stageGood.Profiles.Count 2 'full evidence separate'
Assert-Equal $stageGood.Profiles[0].Phase 'full' 'screen not promoted to full'
$script:stageEvents.Clear()
$stageNodes=New-AdaptivePrivateQueue $catalog $review
$stageFailure={param($node,$cache,$until,[bool]$screen=$false)
    if($screen -and $node.Name -ceq 'one:2b' -and $cache -ceq 'q4_0'){return @{Status='GENERATION_ERROR_DEFERRED'}}
    & $stageRun $node $cache $until $screen
}
$stageSuccessEval={param($node);if($node.Profiles[0].Phase -ceq 'screen'){'SCREENING_ONLY'}else{'PERFORMANCE_RECORDED'}}
Invoke-AdaptivePrivateQueue $stageNodes ([datetime]::UtcNow.AddMinutes(5)) $stagePrepare $stageFailure $save $stageSuccessEval {param($n,$d)} -ScreenFirst
Assert-Equal ($stageNodes|Where-Object Name -ceq 'one:2b').Status 'GENERATION_ERROR_DEFERRED' 'screen error remains retryable'
Assert-Equal ($stageNodes|Where-Object Name -ceq 'one:4b').Status 'PERFORMANCE_RECORDED' 'screen error does not prune or block later candidate'
Write-Host 'Two-stage private queue controls passed.'

# Phase C receipts: exact replay identity, measured context, technical
# deferral versus cognitive failure, immutable resume and legacy isolation.
. (Join-Path $PSScriptRoot '../adaptive/PrivateQuality.ps1')
$receiptRoot=Join-Path ([IO.Path]::GetTempPath()) ('retrieval-receipt-'+[guid]::NewGuid())
try{
    $null=[IO.Directory]::CreateDirectory($receiptRoot)
    $receiptPolicy=Get-AdaptiveFrontierPolicy
    $receiptProbe=New-AdaptiveProbe 'retrieval-receipt' 0 4 $receiptPolicy.MinimumContext -Frontier
    $receiptPlan=@{Directory=$receiptRoot;ReplaySha256=('a'*64);Replay=@{PolicySha256=$receiptPolicy.PolicySha256;ManifestDigest=('b'*64);Cache=$receiptPolicy.InitialCache;Probe=$receiptProbe}}
    Assert-Equal ($null -eq (Get-AdaptivePrivateRetrievalReceipt $receiptPlan)) $true 'missing receipt is not cognitive result'
    $receiptPath=Join-Path $receiptRoot "retrieval-quality-$($receiptPlan.ReplaySha256).json"
    $receiptDiagnostic=@{Method='INDEPENDENT_CONTEXT_MARKERS_V2';EvidenceValid=$true;Passed=$false;InputTokens=$receiptProbe.InputTarget;OutputTokens=20
        FirstMarkerMatched=$false;LastMarkerMatched=$true;AnswerSha256=('c'*64);ExpectedSha256=('d'*64)}
    $receipt=@{Schema=1;ReplaySha256=$receiptPlan.ReplaySha256;PolicySha256=$receiptPolicy.PolicySha256;Digest=$receiptPlan.Replay.ManifestDigest
        Cache=$receiptPlan.Replay.Cache;Context=$receiptProbe.Context;Status='FAILED';Diagnostic=$receiptDiagnostic}
    $record=@{Sha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $receipt));Receipt=$receipt}
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $record)
    Assert-Equal (Get-AdaptivePrivateRetrievalReceipt $receiptPlan).Status 'FAILED' 'valid cognitive failure resumes independently'
    $legacyPlan=@{Directory=$receiptRoot;ReplaySha256=$receiptPlan.ReplaySha256;Replay=@{Probe=$receiptProbe}}
    Assert-Equal ($null -eq (Get-AdaptivePrivateRetrievalReceipt $legacyPlan)) $true 'legacy receipt path unchanged'
    $receiptDiagnostic.EvidenceValid=$false
    $record.Sha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $receipt)
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $record) -Replace
    Assert-Throws {Get-AdaptivePrivateRetrievalReceipt $receiptPlan} 'technical deferral cannot be persisted as cognitive failure'
}finally{if(Test-Path -LiteralPath $receiptRoot){Remove-Item -LiteralPath $receiptRoot -Recurse -Force}}
