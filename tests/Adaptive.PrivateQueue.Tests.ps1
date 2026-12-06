#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Scheduler','Qualification','Checkpoint','Download','OwnedServer','PrivateQueue')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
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
# Real file-backed profile linkage and two-profile rejection logic, with
# synthetic measurements only. No actual model or network activity.
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$root=Join-Path ([IO.Path]::GetTempPath()) ('private-queue-evidence-'+[guid]::NewGuid())
$queueId='9'*64
$digest='a'*64
function Make-Profile([string]$Cache,[double]$Rate,[bool]$Complete=$true,[string]$Effective=$Cache) {
    $identity=[ordered]@{Protocol='3.8';Mode='PRIVATE_STAGED_MODEL_PILOT';QueueIdentity=$queueId;ManifestDigest=$digest;RuntimeProfile=@{RequestedKvCache=$Cache}}
    $bytes=Get-AdaptiveJsonBytes $identity;$id=Get-AdaptiveSha256 $bytes
    $dir=Join-Path $root $id;$null=[IO.Directory]::CreateDirectory($dir)
    Write-AdaptiveAtomicBytes (Join-Path $dir 'identity.json') $bytes -Replace
    $summary=@{Protocol='3.8';Campaign=$id;Coverage='SINGLE_PRIVATE_STAGED_MODEL_PILOT';Completed=$Complete;TraversalFinished=$Complete
        Candidates=@(@{Name='benchmark-model:latest';Digest=$digest;DeferredProbes=0})
        Qualifications=@(@{Name='benchmark-model:latest';Digest=$digest;Status='BELOW_PERFORMANCE_FLOOR';StopReason='BELOW_PERFORMANCE_FLOOR'
            Prune=$true;QualityEligible=$false;Measurements=@(@{Status='OK';EffectiveProfile=@{Status='VERIFIED';EffectiveKvCache=$Effective;FlashAttention=$true}})
            Screen=@{Context=2048;AllProbesConfirmed=$true;ProbeCount=1;MaximumObservedRate=$Rate}})}
    $data=Get-AdaptiveJsonBytes $summary
    Write-AdaptiveAtomicBytes (Join-Path $dir 'performance-summary.json') $data -Replace
    @{Cache=$Cache;Campaign=$id;SummarySha256=(Get-AdaptiveSha256 $data)}
}
try {
    $null=[IO.Directory]::CreateDirectory($root)
    $n=@{Digest=$digest;Profiles=@((Make-Profile 'q8_0' 4.8))}
    Assert-Equal (Get-AdaptivePrivateQueueOutcome $root $n $queueId) 'PROFILE_PENDING' 'single cache does not reject'
    $n.Profiles+=@((Make-Profile 'q4_0' 5))
    Assert-Equal (Get-AdaptivePrivateQueueOutcome $root $n $queueId) 'PERFORMANCE_RECORDED' '5 t/s never definitively rejected'
    $n.Profiles[1]=Make-Profile 'q4_0' 4.9 $false
    Assert-Equal (Get-AdaptivePrivateQueueOutcome $root $n $queueId) 'PERFORMANCE_DEFERRED' 'incomplete profile not rejected'
    $n.Profiles[1]=Make-Profile 'q4_0' 4.9 $true 'q8_0'
    Assert-Throws {Get-AdaptivePrivateQueueOutcome $root $n $queueId} 'incorrect effective cache rejected'
    $n.Profiles[1]=Make-Profile 'q4_0' 4.9
    Assert-Equal (Get-AdaptivePrivateQueueOutcome $root $n $queueId) 'CONFIRMED_REJECTED' 'both exact cache profiles below floor'
    Assert-Throws {Get-AdaptivePrivateQueueOutcome $root $n ('8'*64)} 'different queue identity rejected'
    Write-AdaptivePrivateQueueRejection $root $n $queueId
    Write-AdaptivePrivateQueueRejection $root $n $queueId
    $decision=Get-AdaptiveStageRetentionDecision (Join-Path $root 'download-staging') $digest
    Assert-Equal $decision.Decision.State 'REJECTED' 'durable dual-profile decision'
    $path=Join-Path $root "$($n.Profiles[1].Campaign)/performance-summary.json"
    [IO.File]::AppendAllText($path,' ')
    Assert-Throws {Get-AdaptivePrivateQueueOutcome $root $n $queueId} 'mutated summary rejected'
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
Write-Host 'Reviewed private queue controls passed.'
