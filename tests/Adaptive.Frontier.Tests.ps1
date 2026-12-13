#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Scheduler','Qualification','Advanced','Frontier')){
    . (Join-Path $PSScriptRoot "../adaptive/$module.ps1")
}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected, got $Actual"}}
function New-FrontierFixture($size,$q,$digest){
    @{Name="fixture:$size-$q";BranchKey='reviewed-branch-fixture';BranchVerified=$true;SizeKey=[string]$size;ParametersB=[double]$size;Quantization=$q;Digest=$digest;MaxContext=65536;Blocks=24}
}
$variants=@();$i=1
foreach($size in @(0.5,1.5,7,15,20)){
    foreach($q in (Get-AdaptiveFrontierPolicy).Weights){$variants+=@(New-FrontierFixture $size $q ($i.ToString('x64')));$i++}
}
$script:events=[Collections.Generic.List[string]]::new()
$service={
    param($variant,$cache,$stage,$screen,$deadline)
    $script:events.Add("$stage/$($variant.SizeKey)/$cache/$($variant.Quantization)")
    $candidate=@{Name=$variant.Name;Digest=$variant.Digest;MaxContext=65536;Blocks=24}
    $qualification=Invoke-AdaptiveModelQualification $candidate 8 -Frontier -ScreenOnly:$screen -Measure {
        param($model,$probe)
        $rate=if($variant.ParametersB -ge 15){9}
        elseif($variant.ParametersB -eq 7 -and $variant.Quantization -eq 'Q5_K_M'){8}
        elseif($variant.ParametersB -eq 7 -and $probe.Context -eq 65536 -and $variant.Quantization -ne 'Q2_K'){8}
        else{12}
        @{Id=$probe.Id;Context=$probe.Context;Status='OK';Stable=$true;RetrievalPassed=$true
          EffectiveProfile=@{Status='VERIFIED';EffectiveKvCache=$cache;FlashAttention=$true}
          MedianTtftSec=100;MedianPromptRate=50;MinFreeRamBytes=2GB
          Samples=@(1..2|ForEach-Object {@{Status='OK';InputTokens=$probe.InputTarget;OutputTokens=$probe.OutputTarget;DoneReason='length';Rate=$rate}})}
    }
    @{Digest=$variant.Digest;Cache=$cache;EvidenceSha256=$variant.Digest;Qualification=$qualification}
}
$result=Invoke-AdaptiveFrontierSearch $variants $service ([datetime]::UtcNow.AddMinutes(5))
Assert-Equal ($result.PhaseA.Status -join ',') 'PASS,PASS,PASS,BELOW_FLOOR,PRUNED_COMPARABLE_DESCENDANT' 'ascending size and confirmed cut'
Assert-Equal ($script:events[0..3] -join ',') 'A/0.5/q4_0/Q2_K,A/1.5/q4_0/Q2_K,A/7/q4_0/Q2_K,A/15/q4_0/Q2_K' 'A only Q2 Q4'
Assert-Equal $script:events[4] 'B/7/q4_0/Q2_K' 'largest survivor first'
Assert-Equal @($script:events|Where-Object {$_ -match '^B/0.5/'}).Count 0 'maximum stops smaller nodes'
Assert-Equal @($script:events|Where-Object {$_ -match '/20/'}).Count 0 'pruned size never measured'
Assert-Equal $result.MaximumAchieved $true 'maximum requires 64K Q8 Q5'
Assert-Equal $result.Completed $true 'complete frontier'
Assert-Equal $result.Phase 'C' 'functional handoff'
Assert-Equal $result.FunctionalComplete $false 'functional work not claimed'
Assert-Equal @($result.Finalists|Where-Object {$_.ParametersB -eq 0.5}).Count 0 'A-only smaller model not functional finalist'
Assert-Equal @($result.Finalists|Where-Object {$_.ParametersB -eq 7 -and $_.Context -eq 8192}).Count 2 '8K higher-precision competitors retained'
Assert-Equal @($result.Finalists|Where-Object {$_.ParametersB -eq 1.5 -and $_.Cache -eq 'q8_0' -and $_.Quantization -eq 'Q5_K_M' -and $_.Context -eq 65536}).Count 1 '64K maximum finalist'
Assert-Equal @($result.Finalists|Group-Object -Property {"$($_.Digest)/$($_.Cache)"}|Where-Object Count -gt 1).Count 0 'functional once per exact cache and weight'
Assert-Equal @($result.Finalists|Where-Object QualityStatus -ne 'FUNCTIONAL_PENDING').Count 0 'no synthetic score'
$missing=@($variants|Where-Object {!($_.ParametersB -eq 1.5 -and $_.Quantization -ceq 'Q2_K')})
$script:events.Clear()
$missingResult=Invoke-AdaptiveFrontierSearch $missing $service ([datetime]::UtcNow.AddMinutes(5))
Assert-Equal $missingResult.PhaseA[1].Status 'MISSING_Q2_K' 'missing quantization not a speed failure'
Assert-Equal $missingResult.PhaseA[2].Status 'PASS' 'missing smaller node not pruned'
Assert-Equal $missingResult.Completed $false 'missing candidate reported'
$script:events.Clear()
$invalid={param($variant,$cache,$stage,$screen,$deadline)
    $r=& $service $variant $cache $stage $screen $deadline
    if($stage -eq 'A' -and $variant.ParametersB -eq 15){
        foreach($m in $r.Qualification.Measurements){$m.EffectiveProfile.Status='UNVERIFIED'}
    }
    $r
}
$invalidResult=Invoke-AdaptiveFrontierSearch $variants $invalid ([datetime]::UtcNow.AddMinutes(5))
Assert-Equal $invalidResult.PhaseA[3].Status 'UNCONFIRMED' 'invalid effective cache not cut'
Assert-Equal $invalidResult.PhaseA[4].Status 'BELOW_FLOOR' 'later node evaluated independently'
$script:events.Clear()
$partial={param($variant,$cache,$stage,$screen,$deadline)
    $r=& $service $variant $cache $stage $screen $deadline
    if(($stage -eq 'A' -and $variant.ParametersB -eq 0.5) -or $stage -eq 'B'){$r.Terminal=$false}
    $r
}
$partialResult=Invoke-AdaptiveFrontierSearch $variants $partial ([datetime]::UtcNow.AddMinutes(5))
Assert-Equal $partialResult.PhaseA[0].Status 'UNCONFIRMED' 'partial A receipt cannot advance'
Assert-Equal $partialResult.MaximumAchieved $false 'partial B receipt cannot stop search'
Assert-Equal $partialResult.Finalists.Count 0 'partial B receipt cannot authorize functional evaluation'
Assert-Equal $partialResult.Completed $false 'partial receipts require resume'
# Cognitive retrieval failure is neither a speed cut nor a reason to
# fabricate a functional score. Keep measured finalists for Phase C.
$script:events.Clear()
$noRetrieval={param($variant,$cache,$stage,$screen,$deadline)
    $r=& $service $variant $cache $stage $screen $deadline
    foreach($m in $r.Qualification.Measurements){$m.RetrievalPassed=$false}
    $r.Qualification.Prune=$false
    $r
}
$onlySmall=@($variants|Where-Object {$_.ParametersB -eq 0.5})
$noRetrievalResult=Invoke-AdaptiveFrontierSearch $onlySmall $noRetrieval ([datetime]::UtcNow.AddMinutes(5))
Assert-Equal $noRetrievalResult.PhaseA[0].Status 'PASS' 'retrieval failure does not block performance'
Assert-Equal $noRetrievalResult.Phase 'C' 'performance finalists proceed to cognitive evaluation'
Assert-Equal ($noRetrievalResult.Finalists.Count -gt 0) $true 'performance finalists retained'
Assert-Equal $noRetrievalResult.FunctionalComplete $false 'no synthetic quality score'
Assert-Equal @($noRetrievalResult.Finalists|Where-Object RetrievalStatus -ne 'FAILED').Count 0 'failed cognitive evidence remains visible'
$failed=$false;$variants[-1].BranchVerified=$false
try{Invoke-AdaptiveFrontierSearch $variants $service ([datetime]::UtcNow.AddMinutes(5))|Out-Null}catch{$failed=$true}
Assert-Equal $failed $true 'no unreviewed branch proof'
Write-Host 'Frontier A/B/C scheduling, precision, context, and finalist tests passed.'

# Historical cut never removes equal/smaller sizes or previously attempted digests.
$script:events.Clear()
$variants[-1].BranchVerified=$true
$history=@{BranchKey=$variants[0].BranchKey;ParametersB=1.5;Digest=('a'*64);Receipt=('b'*64);Queue=('c'*64);HistorySha256=('d'*64)}
$attemptedDigest=(@($variants|Where-Object {$_.ParametersB -eq 7 -and $_.Quantization -ceq 'Q2_K'}))[0].Digest
$cross=Invoke-AdaptiveFrontierSearch $variants $service ([datetime]::UtcNow.AddMinutes(5)) -HistoricalCut $history -PreviouslyAttemptedDigests @($attemptedDigest)
Assert-Equal ($cross.PhaseA.Status -join ',') 'PASS,PASS,PASS,PRUNED_COMPARABLE_DESCENDANT,PRUNED_COMPARABLE_DESCENDANT' 'historical cut preserves equal and attempted sizes'
Assert-Equal $cross.PhaseA[3].AncestorQueue $history.Queue 'historical queue locator retained'
Assert-Equal $cross.PhaseA[3].HistorySha256 $history.HistorySha256 'historical immutable locator retained'
$history.BranchKey='other'
$failed=$false
try{Invoke-AdaptiveFrontierSearch $variants $service ([datetime]::UtcNow.AddMinutes(5)) -HistoricalCut $history|Out-Null}catch{$failed=$true}
Assert-Equal $failed $true 'historical proof cannot cross branch'
