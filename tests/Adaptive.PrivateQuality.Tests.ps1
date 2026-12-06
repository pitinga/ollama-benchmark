#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Scheduler','Qualification','Checkpoint','Functional','Heuristic','Download','OwnedServer','PrivateQueue','PrivateQuality')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$root=Join-Path ([IO.Path]::GetTempPath()) ('private-quality-'+[guid]::NewGuid())
$queueId='9'*64;$digest='a'*64
function Make-Profile([string]$Cache,[double]$Rate,[long]$Ram) {
    $identity=[ordered]@{Protocol='3.8';Mode='PRIVATE_STAGED_MODEL_PILOT';QueueIdentity=$queueId;ManifestDigest=$digest;OllamaVersion='0.40.21';RuntimeProfile=@{RequestedKvCache=$Cache}}
    $bytes=Get-AdaptiveJsonBytes $identity;$id=Get-AdaptiveSha256 $bytes
    $dir=Join-Path $root $id;$null=[IO.Directory]::CreateDirectory($dir)
    Write-AdaptiveAtomicBytes (Join-Path $dir 'identity.json') $bytes
    $probes=@();$measurements=@();$rungs=@()
    foreach($ctx in @(2048,4096,8192,16384)){
        $probe=New-AdaptiveProbe "context-$ctx" 0 8 $ctx
        $samples=@(1..$probe.Repeats|ForEach-Object {@{Status='OK';Rate=$Rate;InputTokens=$probe.InputTarget;OutputTokens=$probe.OutputTarget;DoneReason='length'}})
        $measurement=@{Id=$probe.Id;Context=$probe.Context;Status='OK';Stable=$true;RetrievalPassed=$true;Samples=$samples;MinFreeRamBytes=$Ram
            MedianTtftSec=1;MedianPromptRate=30;EffectiveProfile=@{Status='VERIFIED';EffectiveKvCache=$Cache;FlashAttention=$true}}
        $decision=Get-AdaptiveContextDecision $probe $measurement
        $probes+=@($probe);$measurements+=@($measurement);$rungs+=@(@{Context=$ctx;Outcome='QUALIFIED';BestSettings=$probe;Decision=$decision})
    }
    $summary=@{Protocol='3.8';Campaign=$id;Coverage='SINGLE_PRIVATE_STAGED_MODEL_PILOT';Completed=$true;TraversalFinished=$true
        Candidates=@(@{Name='benchmark-model:latest';Digest=$digest;DeferredProbes=0})
        Qualifications=@(@{Name='benchmark-model:latest';Digest=$digest;Prune=$false;MaximumQualifiedContext=16384
            QualityEligible=$true;QualityContext=16384;QualitySettings=$probes[-1];Probes=$probes;Measurements=$measurements;ContextResults=$rungs})}
    $data=Get-AdaptiveJsonBytes $summary
    Write-AdaptiveAtomicBytes (Join-Path $dir 'performance-summary.json') $data
    @{Cache=$Cache;Campaign=$id;SummarySha256=(Get-AdaptiveSha256 $data)}
}
try {
    $null=[IO.Directory]::CreateDirectory($root)
    $node=@{Digest=$digest;Profiles=@((Make-Profile 'q8_0' 12 2GB),(Make-Profile 'q4_0' 11.9 3GB))}
    $plan=Get-AdaptivePrivateQualityPlan $root $node $queueId
    Assert-Equal $plan.Replay.Cache 'q4_0' 'winning cache replayed'
    Assert-Equal $plan.Replay.Probe.Context 16384 'exact context replay'
    $admission=Write-AdaptivePrivateFunctionalAdmission $plan
    Assert-Equal $admission.Status 'ADMISSION_PREPARED_NOT_EXECUTED' 'functional admission is not a score'
    $admissionData=Read-AdaptiveStageJson (Join-Path $plan.Directory $admission.File)
    Assert-Equal $admissionData.schema 2 'private functional schema'
    Assert-Equal $admissionData.replay_sha256 $plan.ReplaySha256 'same replay identity'
    Assert-Equal (Write-AdaptivePrivateFunctionalAdmission $plan).AdmissionSha256 $admission.AdmissionSha256 'immutable admission replay'
    Assert-Equal ($null -eq (Get-AdaptivePrivateHeuristicReceipt $plan)) $true 'no fabricated quality'
    $store=@{Directory=$plan.Directory;IdentityHash=$plan.Replay.Campaign}
    $null=[IO.Directory]::CreateDirectory((Join-Path $store.Directory 'probes'))
    $catalog=@{Candidates=@(@{Name='benchmark-model:latest';Digest=$digest})}
    $script:calls=0
    $measure={
        param($candidate,$probe,$case)
        $script:calls++
        Assert-Equal $probe.Context 16384 'lexical context'
        Assert-Equal $probe.Gpu $plan.Replay.Probe.Gpu 'GPU setting replay'
        Assert-Equal $probe.ReplayEvidenceSha256 $plan.ReplaySha256 'checkpoint binds performance evidence'
        @{Id=$probe.Id;Context=$probe.Context;CaseId=$case.Id;Status='OK';Quality=@{EvidencePct=50}
            EffectiveProfile=@{Status='VERIFIED';EffectiveKvCache='q4_0';FlashAttention=$true}}
    }
    $deadline=[datetime]::UtcNow.AddMinutes(5)
    Invoke-AdaptiveHeuristicReviews @($plan.Qualification) $catalog $store '0.40.21' $deadline $measure -ReplayEvidenceSha256 $plan.ReplaySha256
    $receipt=Get-AdaptivePrivateHeuristicReceipt $plan
    Assert-Equal $receipt.Status 'HEURISTIC_COMPLETED' '14 lexical cases'
    Assert-Equal $receipt.Attempted 14 'all attempted'
    Assert-Equal $receipt.Valid 14 'all valid fixture'
    Assert-Equal $receipt.FunctionalComplete $false 'no functional score'
    Invoke-AdaptiveHeuristicReviews @($plan.Qualification) $catalog $store '0.40.21' $deadline $measure -ReplayEvidenceSha256 $plan.ReplaySha256
    Assert-Equal $script:calls 14 'checkpoints reused'
    $wrong=@{};foreach($key in $plan.Keys){$wrong[$key]=$plan[$key]}
    $wrong.ReplaySha256='8'*64
    Assert-Equal ($null -eq (Get-AdaptivePrivateHeuristicReceipt $wrong)) $true 'different replay not reused'
    # Refuse a fabricated preceding rung even if summary hash is updated.
    $p=Join-Path $plan.Directory 'performance-summary.json'
    $data=Read-AdaptiveStageJson $p
    $data.Qualifications[0].Measurements[0].Samples[0].Rate=1
    $raw=Get-AdaptiveJsonBytes $data
    Write-AdaptiveAtomicBytes $p $raw -Replace
    $node.Profiles[1].SummarySha256=Get-AdaptiveSha256 $raw
    Assert-Throws {Get-AdaptivePrivateQualityPlan $root $node $queueId} 'changed qualification rejected'
    # Verify queue quality dispatch without rerunning performance.
    $rows=@(@{Name='one:2b';Family='one';Status='QUALITY_PENDING';Attempted=$false})
    $script:qualityCalls=0
    Invoke-AdaptivePrivateQueue $rows $deadline {throw 'unexpected prepare'} {throw 'unexpected performance'} {} {} {} -RunQuality {
        param($node,$until)
        $script:qualityCalls++
        @{Status='HEURISTIC_COMPLETED';FunctionalComplete=$false}
    }
    Assert-Equal $script:qualityCalls 1 'quality resumed directly'
    Assert-Equal $rows[0].Quality.Status 'HEURISTIC_COMPLETED' 'receipt stored'
    Assert-Equal $rows[0].Status 'QUALITY_PENDING' 'functional remains pending'
} finally {if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
Write-Host 'Controlled private lexical replay tests passed.'
