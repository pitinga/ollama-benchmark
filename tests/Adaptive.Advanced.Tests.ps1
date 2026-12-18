#requires -Version 7.2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../adaptive/Advanced.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Runtime.ps1')
$checks=0
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label expected $Expected got $Actual"};$script:checks++}
$envPlan=Get-AdaptiveControlledServerEnvironment q4_0 ([IO.Path]::GetTempPath())
Assert-Equal $envPlan.OLLAMA_KV_CACHE_TYPE 'q4_0' 'requested cache'
Assert-Equal $envPlan.OLLAMA_FLASH_ATTENTION '1' 'flash attention requested'
Assert-Equal $envPlan.OLLAMA_NO_CLOUD '1' 'local-only mode'
Assert-Equal $envPlan.OLLAMA_NUM_PARALLEL '1' 'single context'
$launch='time=x level=INFO msg="starting llama-server" cmd="llama-server --cache-type-k q8_0 --cache-type-v q8_0 --flash-attn on --load-mode mmap --spec-type draft-mtp --spec-draft-n-max 4"'
$effective=$launch+[Environment]::NewLine+"llama_kv_cache: type_k = 'q8_0', type_v = 'q8_0'"+[Environment]::NewLine+'llama_context: flash_attn = 1'
$d=Get-AdaptiveRunnerLaunchEvidence $effective q8_0
Assert-Equal $d.Status 'VERIFIED' 'positive runtime evidence'
Assert-Equal $d.LoadMode 'mmap' 'runner load mode'
Assert-Equal $d.DraftTokens 4 'runner draft count'
Assert-Equal ($null -eq $d.MMapEnabled) $true 'launch mode alone not effective mmap evidence'
$forced=Get-AdaptiveRunnerLaunchEvidence ($effective+"`nload_tensors: loading model tensors (mmap = true, direct_io = false)") q8_0
Assert-Equal $forced.MMapEnabled $true 'tensor loader evidence'
Assert-Equal $forced.MMapForced $true 'forced mmap not tunable'
$normalLog=($effective -replace ' --load-mode mmap','')+"`nload_tensors: loading model tensors (mmap = true, direct_io = false)"
$normal=Get-AdaptiveRunnerLaunchEvidence $normalLog q8_0
Assert-Equal (Get-AdaptiveMMapTrial @{Probe=@{};Measurement=@{Status='OK';EffectiveProfile=$normal}}).UseMMap $false 'verified default mmap can be disabled'
Assert-Equal ($null -eq (Get-AdaptiveMMapTrial @{Probe=@{};Measurement=@{Status='OK';EffectiveProfile=$forced}})) $true 'forced mode skipped'
$offLog=($effective -replace ' --load-mode mmap',' --load-mode none')+"`nload_tensors: loading model tensors (mmap = false, direct_io = false)"
$off=Get-AdaptiveRunnerLaunchEvidence $offLog q8_0 -Probe @{UseMMap=$false}
Assert-Equal $off.Status 'VERIFIED' 'disabled mmap effective'
Assert-Equal (Get-AdaptiveRunnerLaunchEvidence $normalLog q8_0 -Probe @{UseMMap=$false}).Status 'REQUEST_NOT_HONORED' 'mmap fallback rejected'
Assert-Equal (Get-AdaptiveRunnerLaunchEvidence ($effective -replace ' --load-mode mmap',' --load-mode none') q8_0 -Probe @{UseMMap=$false}).Status 'UNVERIFIED' 'missing actual mmap evidence'
Assert-Equal (Get-AdaptiveMMapTrial @{Probe=@{UseMMap=$false};Measurement=@{Status='OK';EffectiveProfile=$off}}).Available $true 'return to default can be tested'
Assert-Equal (Get-AdaptiveRunnerLaunchEvidence $launch q8_0).Status 'UNVERIFIED' 'launch alone not sufficient'
Assert-Equal (Get-AdaptiveRunnerLaunchEvidence ($effective -replace "type_v = 'q8_0'","type_v = 'f16'") q8_0).Status 'REQUEST_NOT_HONORED' 'cache fallback'
Assert-Equal (Get-AdaptiveRunnerLaunchEvidence ($effective+[Environment]::NewLine+'flash attention not supported') q8_0).Status 'REQUEST_NOT_HONORED' 'flash fallback'
Assert-Equal (Get-AdaptiveRunnerLaunchEvidence ($launch+[Environment]::NewLine+$effective) q8_0).Status 'UNVERIFIED' 'multiple launches ambiguous'
$probe=@{Gpu=0;Context=2048;Threads=4;Batch=0;UseMMap=$false;DraftNumPredict=0}
$opts=Get-AdaptiveRuntimeOptions $probe 64
Assert-Equal $opts.use_mmap $false 'explicit false serialized'
Assert-Equal $opts.draft_num_predict 0 'explicit draft disable'
$plan=@(Get-AdaptiveAdvancedTrialPlan @{} @{MMapVerified=$true;MMapForced=$true;LocalDraftVerified=$false})
Assert-Equal $plan.Count 0 'no unsupported or forced alternatives'
$plan=@(Get-AdaptiveAdvancedTrialPlan @{} @{MMapVerified=$true;MMapForced=$false;LocalDraftVerified=$true;DraftMemoryAdmitted=$true})
Assert-Equal $plan.Count 6 'bounded independent advanced options'
$tmp=Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($tmp)
try {
    $m=@{Stdout=(Join-Path $tmp 'out.log');Stderr=(Join-Path $tmp 'err.log')}
    [IO.File]::WriteAllText($m.Stdout,'stale output')
    [IO.File]::WriteAllText($m.Stderr,'old evidence')
    $cursor=New-AdaptiveLogCursor $m
    [IO.File]::AppendAllText($m.Stderr,$effective)
    Assert-Equal (Get-AdaptiveRunnerLaunchEvidence (Read-AdaptiveFreshLog $m $cursor) q8_0).Status 'VERIFIED' 'only fresh log evidence'
    [IO.File]::WriteAllText($m.Stderr,'')
    $failed=$false
    try {Read-AdaptiveFreshLog $m $cursor|Out-Null}catch{$failed=$true}
    Assert-Equal $failed $true 'log rotation detected'
} finally {Remove-Item -LiteralPath $tmp -Recurse -Force}
Write-Host "$checks advanced profile assertions passed."

# Exact b12973 logs: options, initialized MTP context, and actual counts
# are distinct evidence. Draft cache must never silently fall back to f16.
$mtpLog=($effective -replace ' --load-mode mmap','')+[Environment]::NewLine+"llama_kv_cache: type_k = 'q8_0', type_v = 'q8_0'"+[Environment]::NewLine+
    "common_speculative_impl_draft_mtp: adding speculative implementation 'draft-mtp'"+[Environment]::NewLine+
    'common_speculative_impl_draft_mtp: - n_max=4, n_min=0, p_min=0.00, n_embd=2048, backend_sampling=1'+[Environment]::NewLine+
    'common_speculative_impl_draft_mtp: - gpu_layers=0, cache_k=q8_0, cache_v=q8_0, ctx_tgt=yes, ctx_dft=yes, devices=[default]'+[Environment]::NewLine+
    'srv load_model: speculative decoding context initialized'
$draftProbe=@{DraftNumPredict=4}
$initialized=Get-AdaptiveRunnerLaunchEvidence $mtpLog q8_0 -Probe $draftProbe
Assert-Equal $initialized.Status 'VERIFIED' 'MTP initialized'
Assert-Equal (Test-AdaptiveDraftEvidence $draftProbe $initialized 2) $false 'launch alone not usage'
$usedLog=$mtpLog+[Environment]::NewLine+'slot print_timings: draft acceptance = 0.50000 (  10 accepted /   20 generated), mean len = 2.00'+[Environment]::NewLine+
    'slot print_timings: draft acceptance = 0.00000 (   0 accepted /   10 generated), mean len = 1.00'
$used=Get-AdaptiveRunnerLaunchEvidence $usedLog q8_0 -Probe $draftProbe
Assert-Equal (Test-AdaptiveDraftEvidence $draftProbe $used 2) $true 'two actual observations'
Assert-Equal $used.DraftGenerated 30 'generated count'
Assert-Equal $used.DraftAccepted 10 'accepted count'
Assert-Equal (Get-AdaptiveRunnerLaunchEvidence ($mtpLog -replace 'cache_v=q8_0','cache_v=f16') q8_0 -Probe $draftProbe).Status 'REQUEST_NOT_HONORED' 'draft f16 refused'
Assert-Equal (Get-AdaptiveRunnerLaunchEvidence ($mtpLog -replace 'n_max=4','n_max=8') q8_0 -Probe $draftProbe).Status 'REQUEST_NOT_HONORED' 'wrong effective count'
$offMtp=$effective -replace ' --spec-type draft-mtp --spec-draft-n-max 4',''
$offEvidence=Get-AdaptiveRunnerLaunchEvidence $offMtp q8_0 -Probe @{DraftNumPredict=0}
Assert-Equal (Test-AdaptiveDraftEvidence @{DraftNumPredict=0} $offEvidence 2) $true 'explicit off baseline'
Assert-Equal (Get-AdaptiveRunnerLaunchEvidence $mtpLog q8_0 -Probe @{DraftNumPredict=0}).Status 'REQUEST_NOT_HONORED' 'implicit draft rejected'
Assert-Equal $envPlan.LLAMA_ARG_SPEC_DRAFT_CACHE_TYPE_K 'q4_0' 'quantized draft K'
Assert-Equal $envPlan.LLAMA_ARG_SPEC_DRAFT_CACHE_TYPE_V 'q4_0' 'quantized draft V'
Assert-Equal (Get-AdaptiveDraftBufferBytes @{DraftCapability=@{Kind='EMBEDDED_MTP';LocalDraftVerified=$true}} @{DraftNumPredict=4} @{Bytes=1GB}) (2GB+256MB) 'additional draft context budget'
Assert-Equal ($null -eq (Get-AdaptiveDraftBufferBytes @{} @{DraftNumPredict=4} @{Bytes=1GB})) $true 'unknown draft cannot admit'


# Synthetic logs match the pinned upstream constructor formats.
$targetDigest='a'*64;$draftDigest='b'*64
$blobs=Join-Path ([IO.Path]::GetTempPath()) 'benchmark private blobs'
$targetPath=Join-Path $blobs "sha256-$targetDigest";$draftPath=Join-Path $blobs "sha256-$draftDigest"
$pair=@{Method='EXTERNAL_DRAFT_DUAL_BLOB_VERIFIED_V1';ManifestDigest=('c'*64);EvidenceSha256=('d'*64)
    Evidence=@{ManifestDigest=('c'*64);Kind='EXTERNAL_STANDARD';TargetDigest=$targetDigest;DraftDigest=$draftDigest}}
function New-ExternalLog([string]$Type,[string]$Target=$targetPath,[string]$Draft=$draftPath,[switch]$Off){
    $cmd="llama-server --model $Target --cache-type-k q8_0 --cache-type-v q8_0 --flash-attn on"
    if (!$Off){
        $cmd+=" --spec-draft-n-max 4 --spec-draft-model $Draft"
        if($Type -ceq 'draft-eagle3'){$cmd+=' --spec-type draft-eagle3'}
    }
    $lines=@('time=x level=INFO msg="starting llama-server" cmd='+(ConvertTo-Json -InputObject $cmd -Compress))
    $lines+=@("llama_kv_cache: type_k = 'q8_0', type_v = 'q8_0'",'llama_context: flash_attn = 1')
    if (!$Off){
        $lines+=@("llama_kv_cache: type_k = 'q8_0', type_v = 'q8_0'","adding speculative implementation '$Type'",'- n_max=4, n_min=0, p_min=0.00')
        if ($Type -ceq 'draft-simple'){$lines+=@('- gpu_layers=0, cache_k=q8_0, cache_v=q8_0, ctx_tgt=yes, ctx_dft=yes, devices=[default]')}
        else{$lines+=@('EAGLE3 extract_layers = [0, 1, 2]','EAGLE3 n_embd_tgt = 2048 (draft n_embd = 2048)')}
        $lines+=@('speculative decoding context initialized','draft acceptance = 0.5 (10 accepted / 20 generated)','draft acceptance = 0.0 (0 accepted / 10 generated)')
    }
    $lines -join [Environment]::NewLine
}
foreach($mode in @('EXTERNAL_STANDARD','EXTERNAL_EAGLE3')){
    $pair.Evidence.Kind=$mode
    $kind=if($mode -ceq 'EXTERNAL_STANDARD'){'draft-simple'}else{'draft-eagle3'}
    $p=@{DraftNumPredict=4;DraftKind=$mode;DraftBlobDigest=$draftDigest;TargetBlobDigest=$targetDigest}
    $log=New-ExternalLog $kind
    $ev=Get-AdaptiveExternalRunnerEvidence $log q8_0 $p $pair $blobs
    Assert-Equal $ev.Status 'VERIFIED' "$mode exact paths and constructor"
    Assert-Equal (Test-AdaptiveDraftEvidence $p $ev 2) $true "$mode actual usage"
    Assert-Equal $ev.DraftGenerated 30 "$mode generated count"
    Assert-Equal (Get-AdaptiveExternalRunnerEvidence (New-ExternalLog $kind -Draft ($draftPath+'x')) q8_0 $p $pair $blobs).Status 'REQUEST_NOT_HONORED' "$mode wrong draft path"
    Assert-Equal (Get-AdaptiveExternalRunnerEvidence (New-ExternalLog $kind -Target ($targetPath+'x')) q8_0 $p $pair $blobs).Status 'REQUEST_NOT_HONORED' "$mode wrong target path"
    Assert-Equal (Get-AdaptiveExternalRunnerEvidence ($log -replace 'q8_0','f16') q8_0 $p $pair $blobs).Status 'REQUEST_NOT_HONORED' "$mode cache fallback"
    Assert-Equal (Get-AdaptiveExternalRunnerEvidence ($log -replace 'draft acceptance =.*','') q8_0 $p $pair $blobs).DraftState 'INITIALIZED' "$mode initialization not usage"
    Assert-Equal (Get-AdaptiveExternalRunnerEvidence (New-ExternalLog $kind -Off) q8_0 @{DraftNumPredict=0} $pair $blobs).Status 'VERIFIED' "$mode exact off baseline"
    Assert-Equal (Get-AdaptiveExternalRunnerEvidence $log q8_0 @{DraftNumPredict=0} $pair $blobs).Status 'REQUEST_NOT_HONORED' "$mode unexpected draft on"
    $p.DraftBlobDigest='e'*64
    Assert-Equal (Test-AdaptiveDraftEvidence $p $ev 2) $false "$mode evidence tied to exact draft"
}
Write-Host 'External runner evidence controls passed.'

# Pinned upstream AMX accounting discrepancy; synthetic log is not live CI evidence.
$cpuAmxLog=@'
time=x level=INFO msg="starting llama-server" cmd="llama-server -ngl 0 --cache-type-k q8_0 --cache-type-v q8_0 --flash-attn on"
load_tensors: CPU_Mapped model buffer size = 80.00 MiB
load_tensors: AMX model buffer size = 51.31 MiB
llama_kv_cache: CPU KV buffer size = 4.00 MiB
llama_context: CPU compute buffer size = 23.00 MiB
llama_kv_cache: type_k = 'q8_0', type_v = 'q8_0'
llama_context: flash_attn = 1
'@
$cpuPlacement=@{Gpu=0;Context=2048}
$cpuProfile=Get-AdaptiveRunnerLaunchEvidence $cpuAmxLog q8_0 -Probe $cpuPlacement
Assert-Equal $cpuProfile.Status 'VERIFIED' 'CPU cache evidence'
Assert-Equal $cpuProfile.CpuAmxEvidence.Status 'CPU_AMX_BUFFERS_VERIFIED' 'positive AMX evidence'
Assert-Equal $cpuProfile.CpuAmxEvidence.AmxBytes 53802434 'same truncation as Go parser'
$apiRunner=@{context_length=2048;size=166136379;size_vram=53802434}
Assert-Equal (Get-AdaptiveEffectiveGpuBytes $apiRunner $cpuPlacement $cpuProfile) 0 'exact CPU AMX reconciliation'
Assert-AdaptiveRunnerProfile $apiRunner $cpuPlacement -EffectiveProfile $cpuProfile
$nl=[Environment]::NewLine
foreach($invalidLog in @(
    ($cpuAmxLog -replace '-ngl 0','-ngl 1'),
    ($cpuAmxLog+$nl+'load_tensors: CUDA0 model buffer size = 1.00 MiB'),
    ($cpuAmxLog+$nl+'load_tensors: UnknownBackend model buffer size = 1.00 MiB'),
    ($cpuAmxLog+$nl+'load_tensors: offloaded 1/30 layers to GPU'),
    ($cpuAmxLog -replace 'CPU compute buffer size = 23.00 MiB','CPU other buffer size = 23.00 MiB'),
    ($cpuAmxLog+$nl+$cpuAmxLog))){
    $badProfile=Get-AdaptiveRunnerLaunchEvidence $invalidLog q8_0 -Probe $cpuPlacement
    Assert-Equal (Get-AdaptiveEffectiveGpuBytes $apiRunner $cpuPlacement $badProfile) 53802434 'no reconciliation without positive unambiguous CPU evidence'
}
$wrongBytes=@{}+$apiRunner;$wrongBytes.size_vram++
Assert-Equal (Get-AdaptiveEffectiveGpuBytes $wrongBytes $cpuPlacement $cpuProfile) 53802435 'unexplained residual VRAM stays raw'
Assert-Equal (Get-AdaptiveEffectiveGpuBytes $apiRunner $cpuPlacement $null) 53802434 'missing logs preserve strict gate'
$gpuPlacement=@{Gpu=12;Context=2048}
$gpuRejected=$false
try{Assert-AdaptiveRunnerProfile $apiRunner $gpuPlacement -EffectiveProfile $cpuProfile}catch{$gpuRejected=$true}
Assert-Equal $gpuRejected $true 'AMX-only cannot qualify as GPU'
$repeated=$cpuAmxLog -replace 'load_tensors: AMX model buffer size = 51.31 MiB',('load_tensors: AMX model buffer size = 1.00 MiB'+$nl+'load_tensors: AMX model buffer size = 51.31 MiB')
Assert-Equal (Get-AdaptiveCpuAmxEvidence $repeated).AmxBytes 53802434 'last component/backend/kind wins'
