#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Scheduler','Qualification','Advanced','Checkpoint','PrivateQueue','AutoReview','Frontier','FrontierQueue')){
    . (Join-Path $PSScriptRoot "../adaptive/$module.ps1")
}
function Assert-FrontierQueue($actual,$expected,$label){if($actual -cne $expected){throw "$label : $actual != $expected"}}
function New-QueueFixture($size,$q,$id){
    [ordered]@{Name="fixture:$size-$q";Family='fixture';Tag="$size-$q";Digest=$id.ToString('x64');ParametersB=$size;Quantization=$q
        InitialStatus='PENDING';Status='PENDING';Review=@{};Candidate=@{};SelectionDecision=@{};Profiles=@();ScreeningProfiles=@()}
}
$nodes=@((New-QueueFixture 1 'Q2_K' 1),(New-QueueFixture 7 'Q2_K' 2),(New-QueueFixture 1 'Q4_K_M' 3))
$branches=@(Get-AdaptiveFrontierQueueVariants $nodes)
Assert-FrontierQueue $branches.Count 3 'unreviewed sizes isolated'
Assert-FrontierQueue @($branches|Where-Object HasQ2).Count 2 'Q2-only screening eligible'
$r=@{Family='fixture';Name='a';Digest='a';Cache='q4_0';Context=8192;Quantization='Q2_K';Quality=@{FunctionalComplete=$true;Functional=@{Complete=$true;BundleSha256=('a'*64);Profile='fixture';Suites=@(@{Suite='coding';Scheduled=15;Attempted=15;Passed=7})}}}
$b=@{};foreach($k in $r.Keys){$b[$k]=$r[$k]}
$b.Name='b';$b.Quality=@{FunctionalComplete=$true;Functional=@{Complete=$true;BundleSha256=('a'*64);Profile='fixture';Suites=@(@{Suite='coding';Scheduled=15;Attempted=15;Passed=9})}}
$rank=@(Get-AdaptiveFrontierFamilyRanking @($r,$b))
Assert-FrontierQueue $rank.Count 1 'same cohort'
Assert-FrontierQueue $rank[0].Winners[0].Name 'b' 'functional winner'
$b.Quality.Functional.Suites[0].Attempted=14
$rank=@(Get-AdaptiveFrontierFamilyRanking @($r,$b))
Assert-FrontierQueue $rank[0].Candidates.Count 1 'incomplete score excluded'
$entry=Get-Content -LiteralPath (Join-Path $PSScriptRoot '../Invoke-Ollama-PrivateQueue.ps1') -Raw
if($entry -match '(?m)^\s*Invoke-AdaptivePrivateQueue \$nodes' -or $entry -match 'SCREENING_2K|SCREEN_THEN_FULL_V1' -or $entry -notmatch 'Invoke-AdaptiveFrontierQueue' -or $entry -notmatch '-ScreenOnly:\$screenOnly -Frontier'){throw 'Legacy production queue regression.'}
# Exercise actual adapter traversal even without a real Ollama runner.
# This service explicitly denies downloads; it must only be called for A/Q2.
$script:attemptedNames=[Collections.Generic.List[string]]::new()
$script:lastStates=@()
$deny={param($node,$until) $script:attemptedNames.Add($node.Name);@{Status='RAM_ADMISSION_DEFERRED'}}
$save={param($rows,$states,$quality,$ranking,$progress) $script:lastStates=@($states);$script:lastProgress=$progress}
Invoke-AdaptiveFrontierQueue 'unused' ('a'*64) $nodes ([datetime]::UtcNow.AddMinutes(5)) $deny {throw 'unexpected inference'} $save {throw 'unexpected quality'} {throw 'unexpected Q5'}
Assert-FrontierQueue $script:attemptedNames.Count 2 'only A Q2 attempts'
Assert-FrontierQueue @($script:lastStates|Where-Object {$_.PhaseA.Status -contains 'MISSING_Q2_K'}).Count 1 'missing Q2 explicit'
Assert-FrontierQueue $nodes[2].Status 'FRONTIER_MISSING_Q2_K' 'missing Q2 status visible'
Write-Host 'Frontier production adapter and ranking regression passed.'

# Within the same priority class, an unattempted branch must receive
# its opportunity before a deferred already attempted singleton.
$nodes[0].EverAttempted=$true
$nodes[1].EverAttempted=$false
$script:attemptedNames.Clear()
Invoke-AdaptiveFrontierQueue 'unused' ('a'*64) $nodes ([datetime]::UtcNow.AddMinutes(5)) $deny {throw 'unexpected inference'} $save {throw 'unexpected quality'} {throw 'unexpected Q5'}
Assert-FrontierQueue $script:attemptedNames[0] $nodes[1].Name 'unattempted comparable-priority branch first'
Write-Host 'Frontier branch fairness controls passed.'

# Current frontier history must vary only by catalog/review identity.
$fp=Get-AdaptiveFrontierPolicy
$scopeFixture=[ordered]@{Schema=1;Protocol='3.8';EvaluationOrder=$fp.Methodology;PolicySha256=$fp.PolicySha256
    CatalogSha256=('1'*64);ReviewSha256=('2'*64);SourceSha256=('3'*64);ExecutableSha256=('4'*64)
    Hardware=@{RamBytes=8GB};Workload=(Get-AdaptivePolicy -Frontier);EndpointPolicy='PRIVATE_LOOPBACK_DYNAMIC_V1'
    SelectionPolicy='REVIEWED_SOURCE_V1';Caches=$fp.Caches;FrontierPolicy=$fp;OllamaVersion='0.40.21'}
$firstScope=Get-AdaptivePrivateBranchHistoryScope $scopeFixture
Assert-FrontierQueue ($firstScope -cmatch '^[a-f0-9]{64}$') $true 'current frontier has a valid history scope'
$scopeFixture.CatalogSha256='5'*64;$scopeFixture.ReviewSha256='6'*64
Assert-FrontierQueue (Get-AdaptivePrivateBranchHistoryScope $scopeFixture) $firstScope 'compatible batches share history'
$scopeFixture.ExecutableSha256='7'*64
Assert-FrontierQueue ((Get-AdaptivePrivateBranchHistoryScope $scopeFixture) -cne $firstScope) $true 'changed executable invalidates inherited history'
$scopeFixture.PolicySha256='8'*64
Assert-FrontierQueue ($null -eq (Get-AdaptivePrivateBranchHistoryScope $scopeFixture)) $true 'incompatible benchmark policy cannot inherit history'

# A proven physical RAM deficit is terminal admission evidence, never a speed cut.
$physicalNodes=@((New-QueueFixture 1 'Q2_K' 11),(New-QueueFixture 7 'Q2_K' 12))
$physical={param($node,$until) @{Status='HARDWARE_INELIGIBLE';RequiredRamBytes=9GB;TotalRamBytes=8GB}}
Invoke-AdaptiveFrontierQueue 'unused' ('a'*64) $physicalNodes ([datetime]::UtcNow.AddMinutes(5)) $physical {throw 'ineligible model reached inference'} $save {throw 'unexpected quality'} {throw 'unexpected Q5'}
Assert-FrontierQueue @($script:lastStates|Where-Object {$_.PhaseA[0].Status -ceq 'RESOURCE_INELIGIBLE' -and $_.Completed -and !$_.Finalists.Count}).Count 2 'permanent physical deficit completes candidate without inference'
Assert-FrontierQueue @($script:lastStates|Where-Object {$_.PhaseA.Status -contains 'PRUNED_COMPARABLE_DESCENDANT'}).Count 0 'RAM deficit is not speed pruning'
$frontierAdapter=Get-Content -LiteralPath (Join-Path $PSScriptRoot '../adaptive/FrontierQueue.ps1') -Raw
if($frontierAdapter -match '\$n\.FrontierFinalist' -or $frontierAdapter -match '(?m)^function Get-AdaptiveFrontierReceipt'){throw 'Frontier dependency/state boundary regression.'}

Assert-FrontierQueue $script:lastProgress.BatchPerformanceComplete $true 'all planned physical outcomes complete batch performance'
Assert-FrontierQueue $script:lastProgress.BatchQualityComplete $false 'no qualified finalist never implies functional completion'
Assert-FrontierQueue $script:lastProgress.GlobalCoverageComplete $false 'partial catalog not globally complete'
$planned=@(@{Key='branch-a'},@{Key='branch-b'})
$finalist=@{Digest=('1'*64);Cache='q4_0';Context=8192;Receipt=('2'*64)}
$observed=@(@{BranchKey='branch-a';Completed=$true;Unresolved=@();Finalists=@($finalist)},@{BranchKey='branch-b';Completed=$true;Unresolved=@();Finalists=@()})
$scored=@{Digest=$finalist.Digest;Cache=$finalist.Cache;Context=$finalist.Context;Receipt=$finalist.Receipt
    Quality=@{FunctionalComplete=$true;Functional=@{Complete=$true};Retrieval=@{Status='FAILED'}}}
Assert-FrontierQueue (Get-AdaptiveFrontierBatchProgress $planned @($observed[0]) @($scored)).BatchPerformanceComplete $false 'missing branch not complete'
Assert-FrontierQueue (Get-AdaptiveFrontierBatchProgress $planned $observed @()).BatchQualityComplete $false 'missing quality receipt not complete'
Assert-FrontierQueue (Get-AdaptiveFrontierBatchProgress $planned $observed @($scored)).BatchQualityComplete $true 'all exact finalist receipts complete even with failed retrieval'
Assert-FrontierQueue (Get-AdaptiveFrontierBatchProgress $planned $observed @($scored,$scored)).BatchQualityComplete $false 'duplicate quality receipt rejected'
