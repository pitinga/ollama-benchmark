#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach ($module in @('Policy','Metadata','Hardware','Compression','Scheduler','Qualification','Checkpoint','Campaign','Functional','Reports')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
$script:checks=0
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"};$script:checks++}
$tag=@{name='example:2b';digest=('a'*64);size=2GB;details=@{quantization_level='Q4_K_M';parameter_size='2B'}}
$f16=@{name='z-example:f16';digest=('c'*64);size=4GB;details=@{quantization_level='F16';parameter_size='2B'}}
$show=@{capabilities=@('completion');model_info=@{'general.architecture'='qwen2';'qwen2.context_length'=8192;'qwen2.block_count'=24;'qwen2.attention.head_count_kv'=4;'qwen2.attention.head_count'=16;'qwen2.embedding_length'=2048}}
$catalog=Get-AdaptiveInstalledPilotCatalog ([datetime]::UtcNow.AddMinutes(5)) -Request {
    param($path,$body,$timeout,$deadline)
    if($path -eq '/api/tags'){@{Data=@{models=@($tag,@{name='test:cloud';digest=('b'*64);size=100},$f16)}}}
    else{@{Data=$show}}
}
$c=$catalog.Candidates[0]
Assert-Equal $c.Status 'PENDING' 'verified installed metadata'
Assert-Equal $catalog.Candidates[1].Status 'EXCLUDED_REMOTE' 'remote excluded'
Assert-Equal $catalog.Candidates[2].Status 'EXCLUDED_WEIGHT_QUANTIZATION' 'FP16 weights excluded'
Assert-Equal $c.KeyLength 128 'key length from embedding and heads'
$estimate=Get-AdaptiveContextBufferEstimate $c 2048
Assert-Equal $estimate.KvBytes (2048L*24*4*256*2) 'unverified conservative cache bound'
$q8=Get-AdaptiveContextBufferEstimate $c 2048 -EffectiveKvCache q8_0 -VerifiedFlashAttention
$q4=Get-AdaptiveContextBufferEstimate $c 2048 -EffectiveKvCache q4_0 -VerifiedFlashAttention
Assert-Equal $q8.KvBytes (2048L*24*4*8*34) 'q8 block storage'
Assert-Equal $q4.KvBytes (2048L*24*4*8*18) 'q4 block storage'
Assert-Equal ($null -eq (Get-AdaptiveContextBufferEstimate $c 2048 -EffectiveKvCache q8_0)) $true 'no unverified cache credit'
Assert-Equal ((Get-AdaptiveContextBufferEstimate $c 8192).Bytes -gt $estimate.Bytes) $true 'context buffer increases'
$root=Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
try {
    $identity=[ordered]@{Protocol='3.8';Hardware=@{CPU='mock'};OllamaVersion='0.40.21';CatalogSha256=('a'*64);SourceSha256=('b'*64);Workload=@{Version=1};RuntimeProfile=@{Mode='mock'}}
    $store=New-AdaptiveCampaignStore $root $identity
    $script:calls=0
    $measure={param($candidate,$probe);$script:calls++;@{Id=$probe.Id;Context=$probe.Context;Status='OK';Stable=$true;RetrievalPassed=$true;Samples=@(1..2|ForEach-Object {@{Status='OK';Rate=12;InputTokens=$probe.InputTarget;OutputTokens=$probe.OutputTarget;DoneReason='length'}})}}
    $hw=@{LogicalCpus=4;GpuAvailable=$false}
    $out=Invoke-AdaptivePerformanceCampaign $catalog $store $hw ([datetime]::UtcNow.AddMinutes(10)) $measure
    Assert-Equal $out.Completed $true 'campaign finished'
    Assert-Equal $out.TraversalFinished $true 'queue traversal finished'
    Assert-Equal ([IO.File]::Exists((Join-Path $store.Directory 'campaign-report.md'))) $true 'local report written'
    Assert-Equal ([IO.File]::Exists((Join-Path $store.Directory 'public-summary.json'))) $false 'no default public export'
    Assert-Equal $out.Qualifications[0].MaximumQualifiedContext 8192 'context limit respected'
    Assert-Equal $out.Qualifications[0].QualityEligible $false 'no quality before 16K'
    $n=$script:calls
    $out=Invoke-AdaptivePerformanceCampaign $catalog $store $hw ([datetime]::UtcNow.AddMinutes(10)) $measure
    Assert-Equal $script:calls $n 'campaign replays probe checkpoints'
    $identity.OllamaVersion='deferred-test'
    $other=New-AdaptiveCampaignStore $root $identity
    $out=Invoke-AdaptivePerformanceCampaign $catalog $other $hw ([datetime]::UtcNow.AddMinutes(10)) {param($candidate,$probe);@{Id=$probe.Id;Context=$probe.Context;Status='RAM_ADMISSION_DEFERRED';Samples=@();Stable=$false;RetrievalPassed=$false}}
    Assert-Equal $out.TraversalFinished $true 'deferred traversal finished'
    Assert-Equal $out.Completed $false 'deferred probes not completed'
    Set-AdaptiveOwnershipJournal $store 'OWNED_INTENT' $c @{Id='probe'}
    $failed=$false;try{Assert-AdaptiveNoOutstandingOwnership $root}catch{$failed=$true}
    Assert-Equal $failed $true 'global unresolved journal blocks other campaigns'
} finally {if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
Write-Host "$script:checks adaptive campaign assertions passed."
