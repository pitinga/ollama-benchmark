#requires -Version 7.2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../adaptive/Policy.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Scheduler.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Qualification.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Advanced.ps1')
$script:Checks=0
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected, got $Actual"};$script:Checks++}
function New-TestMeasurement($Probe,[double]$Rate,[bool]$Retrieval=$true,[bool]$ShortInput=$false,[string]$Status='OK') {
    @{Id=$Probe.Id;Context=$Probe.Context;Status=$Status;RetrievalPassed=$Retrieval;Stable=$true;Samples=@(1..2|ForEach-Object {
        @{Status='OK';InputTokens=if($ShortInput){100}else{$Probe.InputTarget};OutputTokens=$Probe.OutputTarget;DoneReason='length';Rate=$Rate}
    })}
}
$c=@{Name='example:2b';Digest=('a'*64);MaxContext=65536;Blocks=24}
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {param($candidate,$probe);New-TestMeasurement $probe 4.9}
Assert-Equal $d.Prune $true 'confirmed 2K below floor'
Assert-Equal $d.Probes.Count 4 'two endpoints plus two confirmation probes'
Assert-Equal $d.Status 'BELOW_PERFORMANCE_FLOOR' 'stop at 2K'
Assert-Equal ($d.ContextResults.Context -join ',') '2048' 'no escalation'
Assert-Equal $d.QualityEligible $false 'no quality for slow model'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {param($candidate,$probe);New-TestMeasurement $probe 5}
Assert-Equal $d.Status 'REDUCED_TUNING_EXHAUSTED' 'exact five optimized'
Assert-Equal $d.Prune $false 'exact five not pruned'
Assert-Equal ($d.ContextResults.Context -join ',') '2048' 'no jump at five'
Assert-Equal ($d.ContextResults[0].TuningAttempts -gt 2) $true 'intermediate receives more alternatives'
Assert-Equal ($d.ContextResults[0].TuningAttempts -le 8) $true 'bounded tuning'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {
    param($candidate,$probe)
    if($probe.Id -eq 'auto-gpu'){New-TestMeasurement $probe 4.8 $true $false 'RAM_LIMIT'}else{New-TestMeasurement $probe 4.8}
}
Assert-Equal $d.Prune $false 'failed endpoint not proof of low rate'
Assert-Equal $d.Status 'UNCONFIRMED' 'failure reported'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {
    param($candidate,$probe)
    if($probe.Context -eq 2048 -and $probe.Batch -eq 256){New-TestMeasurement $probe 10}
    elseif($probe.Context -eq 2048){New-TestMeasurement $probe 8.5}
    elseif($probe.Context -eq 4096 -and $probe.Batch -eq 512){New-TestMeasurement $probe 10.5}
    elseif($probe.Context -eq 4096){New-TestMeasurement $probe 9.2}
    elseif($probe.Context -eq 8192 -or $probe.Context -eq 16384){New-TestMeasurement $probe 10}
    else{New-TestMeasurement $probe 9.5}
}
Assert-Equal ($d.ContextResults.Context -join ',') '2048,4096,8192,16384,32768' 'sequential rescue and stop'
Assert-Equal $d.ContextResults[0].BestSettings.Batch 256 '2K winner'
Assert-Equal (@($d.Probes|Where-Object {$_.Id -eq 'context-4096'})[0].Batch) 256 'winner seeds 4K'
Assert-Equal $d.ContextResults[1].BestSettings.Batch 512 'independent 4K optimization'
Assert-Equal (@($d.Probes|Where-Object {$_.Id -eq 'context-8192'})[0].Batch) 512 '4K winner seeds 8K'
Assert-Equal $d.MaximumQualifiedContext 16384 '16K remains highest'
Assert-Equal $d.QualityEligible $true '16K unlocks functional'
Assert-Equal $d.QualityContext 16384 'fixed qualified functional cohort'
Assert-Equal $d.StopReason 'NOT_QUALIFIED' '32K failed gate'
Assert-Equal $d.Prune $false 'later context failure not family pruning'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {param($candidate,$probe);New-TestMeasurement $probe 10}
Assert-Equal ($d.ContextResults.Context -join ',') '2048,4096,8192,16384,32768,65536' 'all six rungs'
Assert-Equal $d.MaximumQualifiedContext 65536 '64K qualified'
Assert-Equal $d.StopReason 'MAX_CONTEXT_REACHED' '64K ceiling'
Assert-Equal $d.QualityContext 16384 'quality starts at 16K'
Assert-Equal (@($d.ContextResults|Where-Object {$_.TuningAttempts -eq 0}).Count) 0 'optimize each rung even when already fast'
Assert-Equal (@($d.ContextResults|Where-Object {$_.TuningAttempts -gt 8}).Count) 0 'per-rung cap'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {
    param($candidate,$probe)
    if($probe.Context -eq 8192){New-TestMeasurement $probe 4.9}else{New-TestMeasurement $probe 11}
}
Assert-Equal ($d.ContextResults.Context -join ',') '2048,4096,8192' 'stop on slow higher rung'
Assert-Equal $d.ContextResults[-1].TuningAttempts 0 'confirmed sub-floor stops higher rung'
Assert-Equal $d.MaximumQualifiedContext 4096 'previous qualified rung preserved'
Assert-Equal $d.Prune $false 'no family pruning at higher context'
Assert-Equal $d.QualityEligible $false '4K not functional'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {
    param($candidate,$probe)
    New-TestMeasurement $probe 15 ($probe.Context -lt 16384)
}
Assert-Equal $d.MaximumQualifiedContext 8192 'retrieval gate at 16K'
Assert-Equal $d.QualityEligible $false 'fast retrieval failure not functional'
Assert-Equal ($d.ContextResults.Context -join ',') '2048,4096,8192,16384' 'no jump after invalid retrieval'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {
    param($candidate,$probe)
    New-TestMeasurement $probe 15 $true ($probe.Context -eq 4096)
}
Assert-Equal $d.MaximumQualifiedContext 2048 'short actual workload invalid'
Assert-Equal $d.QualityEligible $false 'no short input quality'
# A display adapter hint does not establish actual GPU allocation.
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {
    param($candidate,$probe)
    if($probe.Gpu -gt 0){throw 'forced GPU must not be scheduled after auto CPU evidence'}
    $m=New-TestMeasurement $probe 12
    $m.RuntimeGpuBytes=0L
    $m
}
Assert-Equal $d.MaximumQualifiedContext 65536 'CPU path progresses after auto GPU allocates zero'
Assert-Equal (@($d.Probes|Where-Object {$_.Gpu -gt 0}).Count) 0 'no forced hybrid without observed GPU allocation'
# Explicit comparable measurements allow skipping only stagnant lever groups.
$c.MaxContext=2048
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {
    param($candidate,$probe)
    $m=New-TestMeasurement $probe 12
    $m.MinFreeRamBytes=2GB;$m.MedianTtftSec=1.0;$m.MedianPromptRate=100.0
    $m
}
Assert-Equal (@($d.ContextResults[0].SkippedAlternatives|Where-Object {$_.Reason -eq 'MARGINAL_GAIN_LIMIT'}).Count -gt 0) $true 'confirmed marginal directions skipped'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {
    param($candidate,$probe)
    $m=New-TestMeasurement $probe 9.9
    $m.MinFreeRamBytes=2GB;$m.MedianTtftSec=1.0;$m.MedianPromptRate=100.0
    $m
}
Assert-Equal $d.ContextResults[0].SkippedAlternatives.Count 0 'near threshold never skip marginal alternatives'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {
    param($candidate,$probe)
    New-TestMeasurement $probe 12
}
Assert-Equal $d.ContextResults[0].SkippedAlternatives.Count 0 'no marginal pruning without comparable resource metrics'
$base=[pscustomobject]@{Probe=(New-AdaptiveProbe 'base' -1 6 2048);Decision=@{ContextQualified=$true;MinimumRate=12;MaximumRate=12;ContextEvidenceValid=$true};Measurement=@{MinFreeRamBytes=2GB}}
$efficient=[pscustomobject]@{Probe=(New-AdaptiveProbe 'efficient' -1 4 2048);Decision=@{ContextQualified=$true;MinimumRate=11.9;MaximumRate=11.9;ContextEvidenceValid=$true};Measurement=@{MinFreeRamBytes=3GB}}
foreach ($row in @($base,$efficient)) {$row.Decision.RateEvidenceValid=$true}
Assert-Equal (Select-AdaptiveResourceAwareBest @($base,$efficient)).Probe.Id 'efficient' 'equivalent qualified rate favors free RAM'
$c.MaxContext=8192
$d=Invoke-AdaptiveModelQualification $c 12 -Measure {param($candidate,$probe);New-TestMeasurement $probe 12}
Assert-Equal $d.MaximumQualifiedContext 8192 'native 8K limit'
Assert-Equal $d.QualityEligible $false 'no quality fallback'
Assert-Equal $d.StopReason 'MODEL_CONTEXT_LIMIT' 'native limit explicit'
$c.MaxContext=16384
$d=Invoke-AdaptiveModelQualification $c 12 -Measure {param($candidate,$probe);New-TestMeasurement $probe 10}
Assert-Equal $d.QualityEligible $true 'native 16K qualifies'
Assert-Equal $d.StopReason 'MODEL_CONTEXT_LIMIT' 'no unsupported rung'
$c.MaxContext=1024
$d=Invoke-AdaptiveModelQualification $c 12 -Measure {throw 'must not measure'}
Assert-Equal $d.Status 'UNSUPPORTED_PROFILE' 'unsupported 2K context'
# Only an observed default mmap mode can be varied in the controlled pilot.
$c.MaxContext=4096
$d=Invoke-AdaptiveModelQualification $c 12 -EnableVerifiedMMap -Measure {
    param($candidate,$probe)
    $explicit=$probe.UseMMap -eq $false
    $m=New-TestMeasurement $probe $(if($explicit){12}else{9})
    $m.EffectiveProfile=@{Status='VERIFIED';MMapEnabled=(!$explicit);MMapForced=$false;LoadMode=if($explicit){'none'}else{$null}}
    $m
}
Assert-Equal $d.MaximumQualifiedContext 4096 'mmap rescue enables next rung'
Assert-Equal $d.ContextResults[0].BestSettings.UseMMap $false 'mmap disabled winner'
Assert-Equal ($d.Probes|Where-Object Id -eq 'context-4096').UseMMap $false 'winning mmap carried into next rung'
Assert-Equal (@($d.ContextResults|Where-Object TuningAttempts -gt 8).Count) 0 'advanced alternatives inside original budget'
$d=Invoke-AdaptiveModelQualification $c 12 -EnableVerifiedMMap -Measure {
    param($candidate,$probe)
    $m=New-TestMeasurement $probe 9
    $m.EffectiveProfile=@{Status='VERIFIED';MMapEnabled=$true;MMapForced=$true;LoadMode='mmap'}
    $m
}
Assert-Equal (@($d.Probes|Where-Object {$null -ne $_.UseMMap}).Count) 0 'forced mmap never varied'
Assert-Equal (@($d.ContextResults[0].SkippedAlternatives|Where-Object Reason -eq 'MMAP_UNVERIFIED_OR_FORCED').Count) 1 'skip documented'
Write-Host "$script:Checks adaptive ladder assertions passed."

$c=@{Name='example:mtp';Digest=('a'*64);MaxContext=16384;Blocks=24;DraftCapability=@{Kind='EMBEDDED_MTP';LocalDraftVerified=$true}}
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -EnableVerifiedDraft -Measure {
    param($candidate,$probe)
    $rate=if($probe.DraftNumPredict -eq 4){14}else{12}
    $m=New-TestMeasurement $probe $rate
    $m.MinFreeRamBytes=2GB
    if($probe.DraftNumPredict -gt 0){foreach($sample in $m.Samples){$sample.DraftObservations=1;$sample.DraftGenerated=50;$sample.DraftAccepted=20}}
    $m.EffectiveProfile=@{Status='VERIFIED';EffectiveKvCache='q8_0';DraftTokens=$probe.DraftNumPredict
        DraftState=if($probe.DraftNumPredict -eq 0){'DISABLED'}else{'USED'}
        SpecType=if($probe.DraftNumPredict -gt 0){'draft-mtp'}else{$null}
        DraftCache=if($probe.DraftNumPredict -gt 0){'q8_0'}else{$null}
        DraftObservations=if($probe.DraftNumPredict -gt 0){2}else{0}
        DraftGenerated=if($probe.DraftNumPredict -gt 0){100}else{0};DraftAccepted=if($probe.DraftNumPredict -gt 0){40}else{0}}
    $m
}
Assert-Equal ($d.ContextResults.Context -join ',') '2048,4096,8192,16384' 'draft sequential qualification'
Assert-Equal $d.QualitySettings.DraftNumPredict 4 'measured winning draft replayed'
foreach($rung in $d.ContextResults){
    Assert-Equal ($rung.SpeculativeTrials.DraftTokens -join ',') '2,4,8' 'three controlled draft counts'
    Assert-Equal ($rung.TuningAttempts -le 8) $true 'same bounded rung budget'
    $trial=@($d.Probes|Where-Object {$_.Id -ceq $rung.SpeculativeTrials[0].Probe})[0]
    $baseline=@($d.Probes|Where-Object {$_.Id -ceq $rung.SpeculativeTrials[0].Reference})[0]
    Assert-Equal $baseline.DraftNumPredict 0 'explicit no-draft reference'
    Assert-Equal "$($trial.Gpu)/$($trial.Threads)/$($trial.Batch)/$($trial.UseMMap)" "$($baseline.Gpu)/$($baseline.Threads)/$($baseline.Batch)/$($baseline.UseMMap)" 'single lever comparison'
}
$c.DraftCapability=$null
$d=Invoke-AdaptiveModelQualification $c 12 -EnableVerifiedDraft -Measure {
    param($candidate,$probe)
    $m=New-TestMeasurement $probe 12
    $m.EffectiveProfile=@{Status='VERIFIED';DraftTokens=0;DraftState='DISABLED';DraftGenerated=0;DraftObservations=0}
    $m
}
Assert-Equal @($d.Probes|Where-Object {$_.DraftNumPredict -gt 0}).Count 0 'unsupported model never tries positive draft'
Assert-Equal $d.QualitySettings.DraftNumPredict 0 'unsupported model still qualifies without draft'


# The external auxiliary may have a shorter native context than the target.
# Above that ceiling, retain the ordinary target-only adaptive ladder.
$external=@{Kind='EXTERNAL_STANDARD';TargetDigest=('b'*64);DraftDigest=('c'*64);MaximumContext=4096}
$c=@{Name='example:external';Digest=('a'*64);MaxContext=16384;Blocks=24
    DraftCapability=@{Kind='EXTERNAL_STANDARD';LocalDraftVerified=$true;Pair=@{Evidence=$external}}}
$d=Invoke-AdaptiveModelQualification $c 12 -EnableVerifiedDraft -Measure {
    param($candidate,$probe)
    $rate=if($probe.DraftNumPredict -eq 4){14}else{12}
    $m=New-TestMeasurement $probe $rate
    $m.MinFreeRamBytes=3GB
    if($probe.DraftNumPredict -gt 0){foreach($sample in $m.Samples){$sample.DraftObservations=1;$sample.DraftGenerated=50;$sample.DraftAccepted=20}}
    $m.EffectiveProfile=@{Status='VERIFIED';EffectiveKvCache='q8_0';DraftTokens=$probe.DraftNumPredict
        TargetBlobDigest=$probe.TargetBlobDigest;DraftState=if($probe.DraftNumPredict -eq 0){'DISABLED'}else{'USED'}
        SpecType=if($probe.DraftNumPredict -gt 0){'draft-simple'}else{$null}
        DraftKind=if($probe.DraftNumPredict -gt 0){$probe.DraftKind}else{$null}
        DraftBlobDigest=if($probe.DraftNumPredict -gt 0){$probe.DraftBlobDigest}else{$null}
        DraftCache=if($probe.DraftNumPredict -gt 0){'q8_0'}else{$null}
        DraftObservations=if($probe.DraftNumPredict -gt 0){2}else{0}
        DraftGenerated=if($probe.DraftNumPredict -gt 0){100}else{0};DraftAccepted=if($probe.DraftNumPredict -gt 0){40}else{0}}
    $m
}
Assert-Equal $d.MaximumQualifiedContext 16384 'target-only ladder continues beyond draft ceiling'
Assert-Equal $d.ContextResults[0].BestSettings.DraftNumPredict 4 'measured external draft wins at 2K'
Assert-Equal $d.ContextResults[1].BestSettings.DraftNumPredict 4 'measured external draft wins at 4K'
Assert-Equal @($d.Probes|Where-Object {$_.Context -gt 4096 -and $_.DraftNumPredict -gt 0}).Count 0 'no positive trials above auxiliary limit'
Assert-Equal $d.QualitySettings.DraftNumPredict 0 '16K target-only winner replayed'
Assert-Equal $d.QualitySettings.TargetBlobDigest $external.TargetDigest 'baseline retains exact target identity'
Assert-Equal @($d.ContextResults[2].SkippedAlternatives|Where-Object Reason -eq 'DRAFT_CONTEXT_LIMIT').Count 1 'explicit context deferral'
Write-Host 'External adaptive ladder controls passed.'
$c=@{Name='example:deferred';Digest=('a'*64);MaxContext=16384;Blocks=24}
$d=Invoke-AdaptiveModelQualification $c 8 -Measure {
    param($candidate,$probe)
    if ($probe.Context -ge 4096){return @{Id=$probe.Id;Context=$probe.Context;Status='GENERATION_ERROR_DEFERRED';Samples=@();Stable=$false;RetrievalPassed=$false}}
    New-TestMeasurement $probe 12
}
Assert-Equal $d.StopReason 'GENERATION_ERROR_DEFERRED' 'stop ladder at server error'
Assert-Equal $d.MaximumQualifiedContext 2048 'preserve earlier complete rung'
Assert-Equal $d.Prune $false 'no inherited prune from error'
Assert-Equal @($d.Probes|Where-Object Context -eq 4096).Count 1 'no repeated error tuning'

# Screening is the exact 2K rung of the full qualification, not a new
# workload or permission to prune after an incomplete endpoint.
$c=@{Name='example:screen-first';Digest=('a'*64);MaxContext=16384;Blocks=24}
$screen=Invoke-AdaptiveModelQualification $c 8 -ScreenOnly -Measure {param($candidate,$probe);New-TestMeasurement $probe 20}
$full=Invoke-AdaptiveModelQualification $c 8 -Measure {param($candidate,$probe);New-TestMeasurement $probe 20}
Assert-Equal $screen.StopReason 'SCREENING_COMPLETE' 'screen stops before 4K'
Assert-Equal $screen.MaximumQualifiedContext 2048 'screen context'
Assert-Equal $screen.QualityEligible $false 'screen cannot qualify for quality'
Assert-Equal @($screen.Probes|Where-Object Context -ne 2048).Count 0 'no deep probes in screen'
Assert-Equal (ConvertTo-Json -InputObject @($screen.Probes) -Depth 8 -Compress) (ConvertTo-Json -InputObject @($full.Probes|Where-Object Context -eq 2048) -Depth 8 -Compress) 'full traversal reuses exact 2K probe keys'
$slow=Invoke-AdaptiveModelQualification $c 8 -ScreenOnly -GpuAvailable -Measure {param($candidate,$probe);New-TestMeasurement $probe 4.9}
Assert-Equal $slow.Prune $true 'screen keeps confirmed below-floor decision'
Assert-Equal $slow.Probes.Count 4 'all required endpoints and rescue probes retained'
$failedScreen=Invoke-AdaptiveModelQualification $c 8 -ScreenOnly -Measure {param($candidate,$probe);@{Id=$probe.Id;Context=$probe.Context;Status='GENERATION_ERROR_DEFERRED';Samples=@();Stable=$false;RetrievalPassed=$false}}
Assert-Equal $failedScreen.Prune $false 'failed screen is never below-floor evidence'
Assert-Equal $failedScreen.StopReason 'GENERATION_ERROR_DEFERRED' 'defer not completed screen'
Write-Host 'Two-stage screening controls passed.'

# New methodology qualification lane: only 8K/64K, verified 10 t/s,
# no quality eligibility for Phase A and no TTFT influence.
$fc=@{Name='example:frontier';Digest=('f'*64);MaxContext=65536;Blocks=24}
$fa=Invoke-AdaptiveModelQualification $fc 8 -Frontier -ScreenOnly -Measure {param($candidate,$probe);New-TestMeasurement $probe 10}
Assert-Equal ($fa.ContextResults.Context -join ',') '8192' 'Phase A 8K only'
Assert-Equal $fa.MaximumQualifiedContext 8192 'Phase A exact minimum threshold'
Assert-Equal $fa.QualityEligible $false 'Phase A not functional admission'
$fp=Get-AdaptiveFrontierPolicy
Assert-Equal $fa.Methodology $fp.Methodology 'new policy identity'
Assert-Equal $fa.PolicySha256 $fp.PolicySha256 'exact configuration identity'
$fb=Invoke-AdaptiveModelQualification $fc 8 -Frontier -Measure {param($candidate,$probe);New-TestMeasurement $probe 12}
Assert-Equal ($fb.ContextResults.Context -join ',') '8192,65536' 'Phase B only two contexts'
Assert-Equal $fb.QualityContext 65536 'largest verified quality context'
$cognitiveFailure=Invoke-AdaptiveModelQualification $fc 8 -Frontier -Measure {param($candidate,$probe);New-TestMeasurement $probe 12 $false}
Assert-Equal $cognitiveFailure.MaximumQualifiedContext 65536 'cognitive failure does not stop context performance search'
Assert-Equal $cognitiveFailure.QualityEligible $true 'performance-qualified model admitted for real cognitive evaluation'
Assert-Equal $cognitiveFailure.ContextResults[-1].Decision.RetrievalStatus 'FAILED' 'cognitive failure remains visible'
$fbFallback=Invoke-AdaptiveModelQualification $fc 8 -Frontier -Measure {param($candidate,$probe);New-TestMeasurement $probe $(if($probe.Context -eq 8192){12}else{9})}
Assert-Equal $fbFallback.QualityContext 8192 '64K failure preserves 8K'
$slow8=Invoke-AdaptiveModelQualification $fc 8 -Frontier -ScreenOnly -Measure {param($candidate,$probe);New-TestMeasurement $probe 9.99}
Assert-Equal $slow8.Prune $true 'new confirmed below-10 floor'
Assert-Equal ($slow8.ContextResults.Context -join ',') '8192' 'slow 8K never tries 64K'
$recovery8=Invoke-AdaptiveModelQualification $fc 8 -Frontier -ScreenOnly -Measure {param($candidate,$probe);New-TestMeasurement $probe $(if($probe.Batch -eq 512){10}else{9})}
Assert-Equal $recovery8.Prune $false 'retain all applicable rescue alternatives'
Assert-Equal $recovery8.MaximumQualifiedContext 8192 'last batch alternative passes'
$unknown8=Invoke-AdaptiveModelQualification $fc 8 -Frontier -ScreenOnly -Measure {param($candidate,$probe);New-TestMeasurement $probe 8 $true $true}
Assert-Equal $unknown8.Prune $false 'invalid workload cannot prune'
$probeA=New-AdaptiveProbe 'ttft-a' 0 8 8192 0
$probeB=New-AdaptiveProbe 'ttft-b' 0 4 8192 0
$mA=New-TestMeasurement $probeA 20;$mB=New-TestMeasurement $probeB 20
foreach($m in @($mA,$mB)){$m.MinFreeRamBytes=2GB;$m.MedianPromptRate=100}
$mA.MedianTtftSec=100;$mB.MedianTtftSec=0.01
$rowA=@{Probe=$probeA;Measurement=$mA;Decision=(Get-AdaptiveContextDecision $probeA $mA)}
$rowB=@{Probe=$probeB;Measurement=$mB;Decision=(Get-AdaptiveContextDecision $probeB $mB)}
$before=Get-AdaptiveMarginalObservation $rowA $rowB 'threads'
$mA.MedianTtftSec=0.01;$mB.MedianTtftSec=100
$after=Get-AdaptiveMarginalObservation $rowA $rowB 'threads'
Assert-Equal $before.Stagnant $after.Stagnant 'TTFT is informational only'
Assert-Equal $before.Stagnant $true 'identical rate RAM prompt throughput stagnant despite TTFT'
Write-Host '8K/64K qualification and TTFT controls passed.'

# Verified early Phase A pass, with full representative evidence.
$fastScreen=Invoke-AdaptiveModelQualification $fc 8 -Frontier -ScreenOnly -GpuAvailable -Measure {
    param($candidate,$probe)
    $m=New-TestMeasurement $probe 12
    $m.EffectiveProfile=@{Status='VERIFIED';EffectiveKvCache=(Get-AdaptiveFrontierPolicy).InitialCache;FlashAttention=$true}
    $m
}
Assert-Equal $fastScreen.Probes.Count 1 'verified early A pass'
Assert-Equal $fastScreen.StopReason 'SCREENING_COMPLETE' 'verified pass terminal'
Assert-Equal $fastScreen.QualityEligible $false 'no early quality admission'
$unverifiedScreen=Invoke-AdaptiveModelQualification $fc 8 -Frontier -ScreenOnly -GpuAvailable -Measure {
    param($candidate,$probe)
    $m=New-TestMeasurement $probe 12
    $m.EffectiveProfile=@{Status='UNVERIFIED';EffectiveKvCache=(Get-AdaptiveFrontierPolicy).InitialCache;FlashAttention=$true}
    $m
}
Assert-Equal ($unverifiedScreen.Probes.Count -gt 1) $true 'no early stop on unverified cache'

# Independent replay must not qualify impossible or coerced token counters.
$boundsProbe=New-AdaptiveProbe 'frontier-counter-bounds' 0 4 $fp.MinimumContext -Frontier
foreach($invalidInput in @($boundsProbe.Context,'5300',$true,5300.5)){
    $badMeasurement=New-TestMeasurement $boundsProbe 12
    $badMeasurement.Samples[0].InputTokens=$invalidInput
    $boundsDecision=Get-AdaptiveContextDecision $boundsProbe $badMeasurement
    Assert-Equal $boundsDecision.RateEvidenceValid $false 'invalid frontier input evidence'
    Assert-Equal $boundsDecision.Prune $false 'invalid evidence never prunes'
    Assert-Equal $boundsDecision.ContextQualified $false 'invalid evidence never qualifies'
}
$badMeasurement=New-TestMeasurement $boundsProbe 12
$badMeasurement.Samples[0].Rate='not numeric'
Assert-Equal (Get-AdaptiveContextDecision $boundsProbe $badMeasurement).ContextQualified $false 'malformed frontier rate fails closed'
