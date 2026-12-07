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
$hybridInfo=@{'general.architecture'='qwen35';'qwen35.context_length'=65536;'qwen35.block_count'=24
    'qwen35.attention.head_count_kv'=2;'qwen35.attention.head_count'=8;'qwen35.embedding_length'=2048
    'qwen35.attention.key_length'=256;'qwen35.attention.value_length'=256;'qwen35.ssm.inner_size'=2048
    'qwen35.ssm.state_size'=128;'qwen35.ssm.conv_kernel'=4;'qwen35.ssm.group_count'=16
    'qwen35.ssm.time_step_rank'=16;'qwen35.full_attention_interval'=4}
$g=Get-AdaptiveQwenHybridGeometry $hybridInfo 'qwen35'
Assert-Equal $g.AttentionBlocks 6 'hybrid attention layers'
Assert-Equal $g.RecurrentBlocks 18 'hybrid recurrent layers'
Assert-Equal $g.RecurrentStateBytes (18L*4*4*(3*(2048+2*16*128)+128*2048)) 'full recurrent and convolution state with working rows'
$hybridTag=@{name='qwen3.5:2b';digest=('d'*64);size=2GB;details=@{quantization_level='Q4_K_M';parameter_size='2B'}}
$hc=(Get-AdaptiveInstalledPilotCatalog ([datetime]::UtcNow.AddMinutes(5)) -Request {
    param($path,$body,$timeout,$deadline)
    if($path -eq '/api/tags'){@{Data=@{models=@($hybridTag)}}}
    else{@{Data=@{capabilities=@('completion');model_info=$hybridInfo}}}
}).Candidates[0]
Assert-Equal $hc.Status 'PENDING' 'hybrid catalog admission estimate'
$hy=Get-AdaptiveContextBufferEstimate $hc 16384 -EffectiveKvCache q4_0 -VerifiedFlashAttention
Assert-Equal $hy.KvBytes (16384L*6*2*16*18) 'hybrid quantized attention only'
Assert-Equal $hy.RecurrentStateBytes $g.RecurrentStateBytes 'recurrent state not quantized'
Assert-Equal ($hy.Bytes -gt $hy.KvBytes+$g.RecurrentStateBytes) $true 'compute buffer retained'
$hybridInfo['qwen35.attention.recurrent_layers']=@(for($i=0;$i -lt 24;$i++){($i+1)%4 -ne 0})
Assert-Equal (Get-AdaptiveQwenHybridGeometry $hybridInfo 'qwen35').Source 'explicit-recurrent-mask' 'mask preferred'
$hybridInfo['qwen35.attention.recurrent_layers']=@($true,$false)
Assert-Equal ($null -eq (Get-AdaptiveQwenHybridGeometry $hybridInfo 'qwen35')) $true 'malformed mask rejected'
$hybridInfo.Remove('qwen35.attention.recurrent_layers')
$hybridInfo.Remove('qwen35.full_attention_interval')
Assert-Equal ($null -eq (Get-AdaptiveQwenHybridGeometry $hybridInfo 'qwen35')) $true 'unknown layer geometry deferred'
Assert-Equal (Get-AdaptiveLayerDimension @(0,4,0,8) 4) 8 'layer dimensions maximum'
Assert-Equal ($null -eq (Get-AdaptiveLayerDimension @(1,2) 4)) $true 'invalid array length'
$moe=@{Architecture='qwen3moe';Blocks=24;KvHeads=4;KeyLength=128;ValueLength=128;SizeBytes=12GB
    ExpertGeometry=(Get-AdaptiveExpertGeometry @{'qwen3moe.expert_count'=64;'qwen3moe.expert_used_count'=8} 'qwen3moe')}
Assert-Equal ($null -ne (Get-AdaptiveContextBufferEstimate $moe 2048)) $true 'MoE geometry supported'
$moe.Locality='LOCAL_VERIFIED';$moe.TextGeneration=$true;$moe.Installed=$true;$moe.Digest='e'*64
$memory=@{TotalRamBytes=16GB;AvailableRamBytes=10GB;ModelDiskFreeBytes=100GB;ReportDiskFreeBytes=10GB}
Assert-Equal (Get-AdaptiveHardwareAdmission $moe $memory (Get-AdaptiveContextBufferEstimate $moe 2048).Bytes).Status 'RAM_ADMISSION_DEFERRED' 'all MoE weights charged'
$moe.ExpertGeometry.ExpertsUsed=65
Assert-Equal ($null -eq (Get-AdaptiveContextBufferEstimate $moe 2048)) $true 'invalid expert routing rejected'
# Explicit layer-wise Mamba hybrids, as defined by pinned llama.cpp.
foreach($arch in @('granitehybrid','jamba','nemotron_h','nemotron_h_moe')){
    $info=@{'general.architecture'=$arch}
    $info["$arch.context_length"]=65536;$info["$arch.block_count"]=4
    $info["$arch.embedding_length"]=2048;$info["$arch.attention.head_count"]=@(0,16,0,8)
    $info["$arch.attention.head_count_kv"]=@(0,4,0,2)
    $info["$arch.ssm.inner_size"]=4096;$info["$arch.ssm.state_size"]=128
    $info["$arch.ssm.conv_kernel"]=4;$info["$arch.ssm.time_step_rank"]=32
    $info["$arch.ssm.group_count"]=8
    $info["$arch.feed_forward_length"]=@(0,8192,8192,8192)
    $g=Get-AdaptiveHybridGeometry $info $arch
    $nemotron=$arch -like 'nemotron*'
    Assert-Equal $g.RecurrentBlocks $(if($nemotron){1}else{2}) "$arch recurrent layout"
    Assert-Equal $g.AttentionBlocks $(if($nemotron){3}else{2}) "$arch upper attention bound"
    Assert-Equal (Get-AdaptiveHeadDimensionFallback $info $arch 4) 256 "$arch largest head dimension"
    $candidate=@{Architecture=$arch;Blocks=4;KvHeads=4;KeyLength=256;ValueLength=256;SizeBytes=2GB;HybridGeometry=$g}
    $estimate=Get-AdaptiveContextBufferEstimate $candidate 16384 -EffectiveKvCache q4_0 -VerifiedFlashAttention
    Assert-Equal $estimate.KvBytes (16384L*$g.AttentionBlocks*4*16*18) "$arch quantized KV"
    Assert-Equal ($estimate.RecurrentStateBytes -gt 0) $true "$arch recurrent state charged"
    $info["$arch.attention.recurrent_layers"]=@($false,$false,$false,$false)
    Assert-Equal ($null -eq (Get-AdaptiveHybridGeometry $info $arch)) $true "$arch contradictory mask rejected"
    $info.Remove("$arch.attention.recurrent_layers")
    $info["$arch.attention.head_count_kv"]=4
    Assert-Equal ($null -eq (Get-AdaptiveHybridGeometry $info $arch)) $true "$arch unknown layer layout deferred"
}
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
