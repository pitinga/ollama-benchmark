#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Metadata','Checkpoint','Functional','Reports')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Candidate($Name,$Digest,$Status,$Family='private-family'){
    [ordered]@{Name=$Name;Digest=$Digest;Family=$Family;Status=$Status;ParametersB=2;Quantization='Q4_K_M';SizeBytes=2GB;DeferredProbes=0}
}
function Qualification($Candidate,$Seconds) {
    [ordered]@{Name=$Candidate.Name;Digest=$Candidate.Digest;QualityEligible=$false;MaximumQualifiedContext=2048
        ContextResults=@(@{Context=2048;Outcome='QUALIFIED';BestSettings=@{Id='cpu';Gpu=0;Threads=4;Batch=0};ProbeCount=1;Decision=@{RateEvidenceValid=$true;MinimumRate=11}})
        Measurements=@(@{Id='cpu';Context=2048;Status='OK';MinFreeRamBytes=2GB;MedianPromptRate=120;MedianTtftSec=2;ElapsedSec=$Seconds;Answer='SECRET GENERATED ANSWER'})}
}
$c1=Candidate 'private-model:first' ('a'*64) 'PERFORMANCE_QUALIFIED'
$c2=Candidate 'private-model:second' ('b'*64) 'PERFORMANCE_QUALIFIED'
$c3=Candidate 'private-model:pruned' ('c'*64) 'SKIPPED_ANCESTOR_BELOW_FLOOR';$c3.PrunedBy=$c1.Name
$c4=Candidate 'private-model:pending' ('d'*64) 'PENDING'
$c5=Candidate 'private-model:unknown' ('e'*64) 'METADATA_REQUIRED'
$p=[ordered]@{Protocol='3.8';Campaign=('f'*64);Coverage='INSTALLED_ONLY';TraversalFinished=$false;Completed=$false
    Candidates=@($c1,$c2,$c3,$c4,$c5);Qualifications=@((Qualification $c1 10),(Qualification $c2 30))}
$report=New-AdaptiveReport $p
Assert-Equal $report.StatusCounts.Total 5 'total rows'
Assert-Equal $report.StatusCounts.Measured 2 'measured count'
Assert-Equal $report.StatusCounts.Blocked 1 'metadata blocker'
Assert-Equal $report.Timing.MeasuredProbeElapsedSec 40 'elapsed time'
Assert-Equal $report.Timing.RemainingPerformanceRange.LowerSec 10 'empirical lower range'
Assert-Equal $report.Timing.RemainingPerformanceRange.UpperSec 30 'empirical upper range'
Assert-Equal $report.GlobalCoverageComplete $false 'no global coverage claim'
Assert-Equal ($null -eq $report.Timing.SessionRemainingSec) $true 'omitted deadline remains missing'
$timed=New-AdaptiveReport $p -DeadlineUtc ([datetime]::UtcNow.AddHours(1)) -SessionStartUtc ([datetime]::UtcNow.AddMinutes(-1))
Assert-Equal ($timed.Timing.SessionRemainingSec -gt 3500) $true 'explicit deadline'
Assert-Equal ($timed.Timing.SessionElapsedSec -ge 60) $true 'explicit elapsed time'
$skipped=$report.Models|Where-Object Status -eq 'SKIPPED_ANCESTOR_BELOW_FLOOR'
Assert-Equal $skipped.Rungs.Count 0 'no fabricated skipped metrics'
Assert-Equal ($null -eq $skipped.MaximumQualifiedContext) $true 'missing context remains missing'
Assert-Equal $skipped.PrunedBy $c1.Name 'local prune source'
$public=New-AdaptiveReport $p -Sanitized
$json=ConvertTo-Json -InputObject $public -Depth 50
Assert-Equal ($json -match 'private-model|private-family|SECRET GENERATED ANSWER|aaaaaa') $false 'sanitized output'
Assert-Equal (($public.Models|Where-Object Status -eq 'SKIPPED_ANCESTOR_BELOW_FLOOR').PrunedBy -match '^model-') $true 'sanitized prune relation'
$root=Join-Path ([IO.Path]::GetTempPath()) ('adaptive-report-'+[guid]::NewGuid())
try {
    $null=[IO.Directory]::CreateDirectory($root)
    $store=@{Directory=$root;IdentityHash=$p.Campaign}
    Write-AdaptiveCampaignReport $store $p
    Assert-Equal ([IO.File]::Exists((Join-Path $root 'campaign-report.json'))) $true 'local JSON'
    Assert-Equal ([IO.File]::Exists((Join-Path $root 'public-summary.json'))) $false 'opt-in only'
    Write-AdaptiveCampaignReport $store $p -ExportSanitized
    Assert-Equal ([IO.File]::Exists((Join-Path $root 'public-summary.md'))) $true 'public Markdown'
    Assert-Equal ((Get-Content (Join-Path $root 'public-summary.md') -Raw) -match 'private-model|SECRET GENERATED') $false 'public report excludes private fields'
} finally {if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
Write-Host 'Adaptive report tests passed.'

# CAT-07: ordered dictionary rows must produce nonempty, exact state counts.
$admissionRows=@(
    [ordered]@{Name='qwen2.5:0.5b';Family='qwen2.5';QueueStatus='PENDING'},
    [ordered]@{Name='qwen2.5:1.5b';Family='qwen2.5';QueueStatus='PENDING'},
    [ordered]@{Name='gemma3:1b';Family='gemma3';QueueStatus='REMOTE_REVIEW_REQUIRED'},
    [ordered]@{Name='gemma3:4b';Family='gemma3';QueueStatus='PENDING'}
)
$aggregate=Get-AdaptiveAdmissionInventorySummary $admissionRows
Assert-Equal $aggregate.Observed 4 'CAT-07 full inventory'
Assert-Equal $aggregate.QueueCounts.Count 2 'CAT-07 distinct nonempty states'
Assert-Equal (@($aggregate.QueueCounts|Where-Object {$_.Status -ceq 'PENDING'})[0].Count) 3 'CAT-07 exact pending count'
Assert-Equal $aggregate.FamilySummary.Count 2 'CAT-07 family count'
Assert-Equal $aggregate.FamilySummary[1].Observed 2 'CAT-07 qwen family count'
$admissionRows[0].QueueStatus=''
$failed=$false;try{Get-AdaptiveAdmissionInventorySummary $admissionRows|Out-Null}catch{$failed=$true}
Assert-Equal $failed $true 'CAT-07 reject empty status'
$admissionRows[0].QueueStatus='PENDING'
$failed=$false;try{Get-AdaptiveAdmissionInventorySummary (@($admissionRows)+@($admissionRows[0]))|Out-Null}catch{$failed=$true}
Assert-Equal $failed $true 'CAT-07 reject duplicate rows'
