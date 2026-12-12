#requires -Version 7.2
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'adaptive/Policy.ps1')
$default=Get-AdaptiveFrontierPolicy
if($default.MinimumContext -ne 8192 -or $default.TargetContext -ne 65536 -or $default.MinimumRate -ne 10 -or $default.TuningAlternatives -ne 8 -or $default.TtftDecisionEnabled){throw 'Approved policy defaults changed.'}
# Guard only the active policy consumers, not legacy fixtures, byte buffers,
# historical readers or the configuration's own technical bounds.
foreach($relative in @('adaptive/Frontier.ps1','adaptive/Qualification.ps1','adaptive/FrontierQueue.ps1','adaptive/PrivatePilot.ps1','Invoke-Ollama-PrivateQueue.ps1')){
    $tokens=$null;$errors=$null
    $ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repo $relative),[ref]$tokens,[ref]$errors)
    if($errors.Count){throw "Cannot parse $relative"}
    $magic=@($ast.FindAll({param($node)
        $node -is [System.Management.Automation.Language.ConstantExpressionAst] -and
        $node.Value -is [ValueType] -and $node.Value -in @(2048,4096,8192,16384,32768,65536)
    },$true))
    if($magic.Count){throw "Literal context in active consumer $relative : $($magic.Extent.Text -join ',')"}
}
$tmp=Join-Path ([IO.Path]::GetTempPath()) ("frontier-policy-"+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $tmp
try{
    Copy-Item -LiteralPath (Join-Path $repo 'adaptive/Policy.ps1') -Destination $tmp
    $path=Join-Path $tmp 'benchmark-policy.json'
    $fixture=Get-Content -LiteralPath (Join-Path $repo 'adaptive/benchmark-policy.json') -Raw|ConvertFrom-Json -AsHashtable
    $fixture.MinimumContext=16384;$fixture.TargetContext=32768
    $fixture.MinimumTokensPerSecond=11
    $fixture|ConvertTo-Json -Depth 8|Set-Content -LiteralPath $path -Encoding utf8
    . (Join-Path $tmp 'Policy.ps1')
    foreach($module in @('Scheduler','Qualification','Advanced','Frontier','Functional','Hardware','AutoReview')){. (Join-Path $repo "adaptive/$module.ps1")}
    $p=Get-AdaptiveFrontierPolicy
    if($p.PolicySha256 -ceq $default.PolicySha256 -or ($p.Contexts -join ',') -cne '16384,32768'){throw 'Alternate configuration not independently identified.'}
    $variant=@{Name='fixture:1b';Digest=('a'*64);MaxContext=65536;Blocks=24;BranchKey='fixture';BranchVerified=$true;SizeKey='1';ParametersB=1;Quantization='Q2_K'}
    $measure={param($model,$probe)
        @{Id=$probe.Id;Context=$probe.Context;Status='OK';Stable=$true;RetrievalPassed=$true
          EffectiveProfile=@{Status='VERIFIED';EffectiveKvCache='q4_0';FlashAttention=$true};MedianTtftSec=9999
          Samples=@(1..2|ForEach-Object {@{Status='OK';InputTokens=$probe.InputTarget;OutputTokens=$probe.OutputTarget;DoneReason='length';Rate=12}})}
    }
    $a=Invoke-AdaptiveModelQualification $variant 4 $measure -Frontier -ScreenOnly
    if(($a.ContextResults.Context -join ',') -cne '16384' -or $a.QualityEligible){throw 'Phase A ignored alternate minimum.'}
    $b=Invoke-AdaptiveModelQualification $variant 4 $measure -Frontier
    if(($b.ContextResults.Context -join ',') -cne '16384,32768' -or $b.QualityContext -ne 32768 -or $b.PolicySha256 -cne $p.PolicySha256){throw 'Phase B ignored alternate policy.'}
    $d=Get-AdaptiveFrontierProfileDecision $variant 'q4_0' $b
    if($d.StatusMinimum -cne 'PASS' -or $d.StatusTarget -cne 'PASS' -or $d.LargestQualifiedContext -ne 32768){throw 'Alternate policy evidence rejected.'}
    if(!(Get-AdaptiveFunctionalAdmission $b '0.40.21')){throw 'Alternate phase C admission rejected.'}
    $low={param($model,$probe)
        $m=& $measure $model $probe
        foreach($sample in $m.Samples){$sample.Rate=10.5}
        $m
    }
    $rejected=Invoke-AdaptiveModelQualification $variant 4 $low -Frontier
    if(!$rejected.Prune -or @($rejected.ContextResults).Count -ne 1){throw 'Configured speed floor not enforced.'}
    # The same reviewed GGUF geometry must be estimated at the configured
    # actual context, not at its immutable historical metadata baseline.
    $geometry=@{Architecture='qwen2';SizeBytes=1GB;Blocks=24;KvHeads=4;KeyLength=128;ValueLength=128}
    $baseline=Get-AdaptiveContextBufferEstimate $geometry 2048
    $review=@{Method='BOUNDED_AUTO_REVIEW_V1';GeometryVerified=$true;Context=2048;ContextBufferBytes=$baseline.Bytes
        Geometry=@{MemoryGeometry=$geometry;MaximumContext=32768;ContextBufferBytes=$baseline.Bytes;EstimateMethod=$baseline.Method}}
    $minEstimate=Get-AdaptiveReviewedContextBufferEstimate $review 16384
    $targetEstimate=Get-AdaptiveReviewedContextBufferEstimate $review 32768
    if(!$minEstimate -or !$targetEstimate -or $minEstimate.Bytes -le $baseline.Bytes -or $targetEstimate.Bytes -le $minEstimate.Bytes -or (Get-AdaptiveReviewedContextBufferEstimate $review 8192)){throw 'Memory review ignored alternate policy.'}
    $b.PolicySha256=$default.PolicySha256
    if(Get-AdaptiveFunctionalAdmission $b '0.40.21'){throw 'Mismatched policy allowed functional replay.'}
    $fixture.TargetContext=8192
    $fixture|ConvertTo-Json -Depth 8|Set-Content -LiteralPath $path -Encoding utf8
    $failed=$false;try{Read-AdaptiveFrontierPolicy $path|Out-Null}catch{$failed=$true}
    if(!$failed){throw 'Invalid policy admitted.'}
}finally{
    Remove-Item -LiteralPath $tmp -Recurse -Force
}
Write-Host 'Single policy alternate-context traversal, floor and identity checks passed.'
