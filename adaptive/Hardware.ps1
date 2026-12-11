#requires -Version 7.2
# Admission estimates are conservative and never replace sampled RAM guards.
function Get-AdaptiveHardwareAdmission {
    param(
        [Parameter(Mandatory)]$Candidate,
        [Parameter(Mandatory)]$Hardware,
        [Parameter(Mandatory)][long]$ContextBufferBytes,
        [long]$AdditionalDiskBytes=-1
    )
    $p = Get-AdaptivePolicy
    foreach ($field in @('TotalRamBytes','AvailableRamBytes','ModelDiskFreeBytes','ReportDiskFreeBytes')) {
        if ($null -eq $Hardware.$field -or [long]$Hardware.$field -lt 0) { throw "Missing or invalid hardware field: $field" }
    }
    if ($Hardware.AvailableRamBytes -gt $Hardware.TotalRamBytes -or $ContextBufferBytes -lt 0 -or $AdditionalDiskBytes -lt -1) { throw 'Invalid memory inventory or allocation estimate.' }
    $result = [ordered]@{Status='METADATA_REQUIRED';RequiredRamBytes=$null;DownloadBytes=$null;DedicatedCreditBytes=0;EstimatedOnly=$true
        ModelBytes=$Candidate.SizeBytes;ContextBufferBytes=$ContextBufferBytes;ReserveBytes=$p.ReserveRamBytes
        TotalRamBytes=$Hardware.TotalRamBytes;AvailableRamBytes=$Hardware.AvailableRamBytes;RequiredWithReserveBytes=$null;TotalDeficitBytes=$null;AvailableDeficitBytes=$null}
    if ($Candidate.Locality -ne 'LOCAL_VERIFIED' -or $Candidate.TextGeneration -ne $true -or $null -eq $Candidate.SizeBytes -or $Candidate.SizeBytes -le 0) { return $result }
    if ($Candidate.Digest -cnotmatch '^(sha256:)?[a-f0-9]{64}$') { return $result }
    if ($null -eq $Candidate.Installed -or $Candidate.Installed -isnot [bool]) { return $result }
    $result.DownloadBytes = if ($Candidate.Installed) {0L} else {[long]$Candidate.SizeBytes}
    # Only a single independently verified dedicated device can be credited,
    # and only for a compatible backend with explicit offload capacity evidence.
    # Shared integrated GPU memory always contributes zero additional bytes.
    if ($Hardware.DedicatedVerified -eq $true -and $Hardware.DedicatedShared -eq $false -and
        $Candidate.DedicatedOffloadVerified -eq $true -and $Hardware.DedicatedFreeBytes -gt 0) {
        $result.DedicatedCreditBytes = [long][math]::Min([double]$Candidate.SizeBytes,[double]$Hardware.DedicatedFreeBytes)
    }
    $result.RequiredRamBytes = [long]$Candidate.SizeBytes - $result.DedicatedCreditBytes + $ContextBufferBytes
    $result.RequiredWithReserveBytes=$result.RequiredRamBytes+$p.ReserveRamBytes
    $result.TotalDeficitBytes=[math]::Max(0L,([long]$result.RequiredWithReserveBytes-[long]$Hardware.TotalRamBytes))
    $result.AvailableDeficitBytes=[math]::Max(0L,([long]$result.RequiredWithReserveBytes-[long]$Hardware.AvailableRamBytes))
    if ($result.RequiredRamBytes + $p.ReserveRamBytes -gt $Hardware.TotalRamBytes) { $result.Status='HARDWARE_INELIGIBLE'; return $result }
    if ($Hardware.AvailableRamBytes -lt $p.ReserveRamBytes -or $result.RequiredRamBytes + $p.ReserveRamBytes -gt $Hardware.AvailableRamBytes) { $result.Status='RAM_ADMISSION_DEFERRED'; return $result }
    $needed=if ($AdditionalDiskBytes -ge 0) {$AdditionalDiskBytes}else{$result.DownloadBytes}
    # When staging and reports share a volume, both free-space floors
    # must hold after the write. Use the larger floor, not two counts
    # of the same physical free space.
    $floor=if($Hardware.SharedDiskVolume -eq $true){[math]::Max($p.ModelDiskReserveBytes,$p.ReportDiskReserveBytes)}else{$p.ModelDiskReserveBytes}
    $result.AdditionalDiskBytes=$needed
    if ($Hardware.ReportDiskFreeBytes -lt $p.ReportDiskReserveBytes -or $Hardware.ModelDiskFreeBytes -lt $floor -or
        $needed -gt ($Hardware.ModelDiskFreeBytes - $floor) -or
        ($Hardware.SharedDiskVolume -eq $true -and $needed -gt ($Hardware.ReportDiskFreeBytes-$p.ReportDiskReserveBytes))) {
        $result.Status='DISK_ADMISSION_DEFERRED'; return $result
    }
    $result.Status='PENDING'
    return $result
}


# GGUF metadata may represent layer-wise dimensions as arrays. Use the
# maximum dimension, never an average or an arbitrary first element.
function Get-AdaptiveGeometryInteger {
    param($Value,[int]$Minimum=1,[int]$Maximum=65536)
    if ($null -eq $Value -or $Value -is [string] -or $Value -is [bool] -or
        $Value -is [System.Collections.IEnumerable]) {return}
    try {$n=[double]$Value}catch{return}
    if (![double]::IsFinite($n) -or $n -lt $Minimum -or $n -gt $Maximum -or [math]::Floor($n) -ne $n) {return}
    [int]$n
}
function Get-AdaptiveLayerDimension {
    param($Value,[int]$Blocks)
    if ($Value -is [array] -or $Value -is [System.Collections.IList]) {
        if ($Value.Count -ne $Blocks) {return}
        $maximum=0
        foreach ($v in $Value) {
            $n=Get-AdaptiveGeometryInteger $v 0
            if ($null -eq $n) {return}
            $maximum=[math]::Max($maximum,$n)
        }
        if ($maximum -gt 0) {return [int]$maximum}
        return
    }
    Get-AdaptiveGeometryInteger $Value
}
function Get-AdaptiveQwenHybridGeometry {
    param([Parameter(Mandatory)]$Info,[Parameter(Mandatory)][string]$Architecture)
    if ($Architecture -cnotin @('qwen35','qwen35moe')) {return}
    $blocks=Get-AdaptiveGeometryInteger $Info."$Architecture.block_count" 1 1024
    $inner=Get-AdaptiveGeometryInteger $Info."$Architecture.ssm.inner_size"
    $state=Get-AdaptiveGeometryInteger $Info."$Architecture.ssm.state_size"
    $conv=Get-AdaptiveGeometryInteger $Info."$Architecture.ssm.conv_kernel" 1 128
    $groups=Get-AdaptiveGeometryInteger $Info."$Architecture.ssm.group_count"
    $rank=Get-AdaptiveGeometryInteger $Info."$Architecture.ssm.time_step_rank"
    if (!$blocks -or !$inner -or !$state -or !$conv -or !$groups -or !$rank -or
        [long]$rank*$state -ne $inner -or $groups -gt $rank) {return}
    $nextn=0
    if ($null -ne $Info."$Architecture.nextn_predict_layers") {
        $nextn=Get-AdaptiveGeometryInteger $Info."$Architecture.nextn_predict_layers" 0 ($blocks-1)
        if ($null -eq $nextn) {return}
    }
    $mask=$Info."$Architecture.attention.recurrent_layers"
    if ($null -ne $mask) {
        if (($mask -isnot [array] -and $mask -isnot [System.Collections.IList]) -or $mask.Count -ne $blocks) {return}
        $recurrent=0
        for($i=0;$i -lt $blocks;$i++){
            if ($mask[$i] -isnot [bool]) {return}
            if ($mask[$i]) {
                if ($i -ge $blocks-$nextn) {return}
                $recurrent++
            }
        }
        $attention=$blocks-$recurrent
        $source='explicit-recurrent-mask'
    } else {
        # No inferred interval from name or architecture default. With an
        # explicit interval, count full-attention trunk layers plus all MTP
        # layers; round trunk count upward to avoid understating KV memory.
        $interval=Get-AdaptiveGeometryInteger $Info."$Architecture.full_attention_interval" 2 $blocks
        if (!$interval) {return}
        $trunk=$blocks-$nextn
        $attention=[int][math]::Ceiling($trunk/[double]$interval)+$nextn
        # Also round recurrent count upwards independently, so an incomplete
        # interval cannot understate either memory class.
        $recurrent=$trunk-[int][math]::Floor($trunk/[double]$interval)
        $source='explicit-full-attention-interval-upper-estimate'
    }
    if ($attention -le 0 -or $recurrent -le 0) {return}
    # llama.cpp n_embd_r and n_embd_s for the Gated DeltaNet layout:
    # convolution history and full recurrent state, both costed at 4 bytes.
    # Reserve four rows for single-sequence working/checkpoint state. This is
    # deliberately provisional, not proof of actual backend allocation.
    $convElements=[double]($conv-1)*($inner+2.0*$groups*$state)
    $stateElements=[double]$state*$inner
    $bytes=($convElements+$stateElements)*4.0*4.0*$recurrent
    if (![double]::IsFinite($bytes) -or $bytes -le 0 -or $bytes -gt 10TB) {return}
    [ordered]@{Kind='QWEN_GATED_DELTANET';Source=$source;AttentionBlocks=$attention;RecurrentBlocks=$recurrent
        RecurrentStateBytes=[long][math]::Ceiling($bytes);NextNPredictLayers=$nextn;StateRows=4}
}
function Get-AdaptiveMambaHybridGeometry {
    param($Info,[string]$Architecture)
    if ($Architecture -cnotin @('granitehybrid','jamba','nemotron_h','nemotron_h_moe')){return}
    $blocks=Get-AdaptiveGeometryInteger $Info."$Architecture.block_count" 1 1024
    $inner=Get-AdaptiveGeometryInteger $Info."$Architecture.ssm.inner_size"
    $state=Get-AdaptiveGeometryInteger $Info."$Architecture.ssm.state_size"
    $conv=Get-AdaptiveGeometryInteger $Info."$Architecture.ssm.conv_kernel" 1 128
    $rank=Get-AdaptiveGeometryInteger $Info."$Architecture.ssm.time_step_rank"
    if (!$blocks -or !$inner -or !$state -or !$conv -or !$rank){return}
    $nemotron=$Architecture -cin @('nemotron_h','nemotron_h_moe')
    $groups=1
    if ($Architecture -cne 'jamba'){
        $groups=Get-AdaptiveGeometryInteger $Info."$Architecture.ssm.group_count"
        if (!$groups -or $groups -gt $rank -or $inner % $rank -ne 0 -or $rank % $groups -ne 0){return}
    }
    if (!$nemotron){
        $embedding=Get-AdaptiveGeometryInteger $Info."$Architecture.embedding_length"
        if (!$embedding -or 2*$embedding -ne $inner){return}
    }
    $nextn=0
    if ($null -ne $Info."$Architecture.nextn_predict_layers"){
        $nextn=Get-AdaptiveGeometryInteger $Info."$Architecture.nextn_predict_layers" 0 ($blocks-1)
        if ($null -eq $nextn -or (!$nemotron -and $nextn -ne 0)){return}
    }
    # Pinned llama.cpp b12973: Granite/Jamba use zero KV heads to
    # identify recurrent layers. Nemotron additionally requires n_ff=0
    # and excludes appended MTP layers. No default layer pattern guessed.
    $kv=$Info."$Architecture.attention.head_count_kv"
    if ($kv -isnot [Collections.IList] -or $kv.Count -ne $blocks){return}
    $ff=$Info."$Architecture.feed_forward_length"
    if ($nemotron -and ($ff -isnot [Collections.IList] -or $ff.Count -ne $blocks)){return}
    $mask=$Info."$Architecture.attention.recurrent_layers"
    if ($null -ne $mask -and ($mask -isnot [Collections.IList] -or $mask.Count -ne $blocks)){return}
    $recurrent=0;$attention=0;$other=0
    for($i=0;$i -lt $blocks;$i++){
        $heads=Get-AdaptiveGeometryInteger $kv[$i] 0
        if ($null -eq $heads){return}
        $isRecurrent=$heads -eq 0
        if ($nemotron){
            $nff=Get-AdaptiveGeometryInteger $ff[$i] 0 2147483647
            if ($null -eq $nff){return}
            $isRecurrent=$isRecurrent -and $nff -eq 0 -and $i -lt $blocks-$nextn
        }
        if ($null -ne $mask -and ($mask[$i] -isnot [bool] -or $mask[$i] -ne $isRecurrent)){return}
        if ($isRecurrent){$recurrent++}
        elseif ($heads -gt 0){$attention++}
        else{$other++}
    }
    if (!$recurrent -or !$attention){return}
    # n_embd_r / n_embd_s: cost both at 4 bytes, with four working
    # rows as in the existing Qwen estimate. Jamba Mamba1 is costed
    # conservatively with the extra grouped convolution term too.
    $bytes=([double]($conv-1)*($inner+2.0*$groups*$state)+[double]$state*$inner)*4.0*4.0*$recurrent
    if (![double]::IsFinite($bytes) -or $bytes -le 0 -or $bytes -gt 10TB){return}
    # Charge every non-recurrent layer for attention, including
    # Nemotron feed-forward-only layers: deliberately an upper bound.
    [ordered]@{Kind='MAMBA_HYBRID';Architecture=$Architecture;Source='explicit-layer-kv-and-ffn'
        AttentionBlocks=($attention+$other);RecurrentBlocks=$recurrent;ObservedAttentionBlocks=$attention
        OtherBlocks=$other;RecurrentStateBytes=[long][math]::Ceiling($bytes);StateRows=4;NextNPredictLayers=$nextn}
}
function Get-AdaptiveHybridGeometry {
    param($Info,[string]$Architecture)
    if ($Architecture -cin @('qwen35','qwen35moe')){Get-AdaptiveQwenHybridGeometry $Info $Architecture}
    elseif ($Architecture -cin @('granitehybrid','jamba','nemotron_h','nemotron_h_moe')){Get-AdaptiveMambaHybridGeometry $Info $Architecture}
}
function Get-AdaptiveHeadDimensionFallback {
    param($Info,[string]$Architecture,[int]$Blocks)
    $heads=$Info."$Architecture.attention.head_count"
    $embedding=Get-AdaptiveGeometryInteger $Info."$Architecture.embedding_length"
    if (!$embedding){return}
    if ($heads -is [Collections.IList]){
        if ($Architecture -cnotin @('granitehybrid','jamba','nemotron_h','nemotron_h_moe') -or $heads.Count -ne $Blocks){return}
        $max=0
        foreach($v in $heads){
            $n=Get-AdaptiveGeometryInteger $v 0
            if ($null -eq $n){return}
            if ($n -gt 0){
                if ($embedding % $n -ne 0){return}
                $max=[math]::Max($max,$embedding/$n)
            }
        }
        if ($max -gt 0){return [int]$max}
    }else{
        $n=Get-AdaptiveGeometryInteger $heads
        if ($n -gt 0 -and $embedding % $n -eq 0){return [int]($embedding/$n)}
    }
}
function Get-AdaptiveExpertGeometry {
    param($Info,[string]$Architecture)
    if ($Architecture -cnotin @('qwen3moe','qwen35moe')) {return}
    $count=Get-AdaptiveGeometryInteger $Info."$Architecture.expert_count" 2 65536
    $used=Get-AdaptiveGeometryInteger $Info."$Architecture.expert_used_count" 1 65536
    if (!$count -or !$used -or $used -gt $count) {return}
    # Active parameter count is deliberately not derived from expert ratio.
    # All weights remain in the admission calculation.
    [ordered]@{ExpertCount=$count;ExpertsUsed=$used}
}

function Get-AdaptiveContextBufferEstimate {
    param([Parameter(Mandatory)]$Candidate,[Parameter(Mandatory)][int]$Context,
        [ValidateSet('UNVERIFIED','q8_0','q4_0')][string]$EffectiveKvCache='UNVERIFIED',
        [switch]$VerifiedFlashAttention)
    # Unknown server profile uses a conservative upper estimate only, not a
    # selected f16 test profile. Quantization credit requires verified FA.
    # Runtime buffers are a provisional estimate, not a measured hard limit.
    if ($Context -lt 2048 -or $Context -gt 65536 -or $Candidate.SizeBytes -le 0) {return}
    $blocks=Get-AdaptiveGeometryInteger $Candidate.Blocks 1 1024
    if (!$blocks) {return}
    $heads=Get-AdaptiveLayerDimension $Candidate.KvHeads $blocks
    $key=Get-AdaptiveLayerDimension $Candidate.KeyLength $blocks
    $value=Get-AdaptiveLayerDimension $Candidate.ValueLength $blocks
    foreach ($n in @($blocks,$heads,$key,$value)) {
        if ($null -eq $n -or $n -is [string] -or ![double]::IsFinite([double]$n) -or $n -lt 1 -or $n -gt 65536 -or [math]::Floor([double]$n) -ne $n) {return}
    }
    # Some hybrid/recurrent architectures require additional state. Admit
    # only explicitly supported conventional transformer architectures here.
    $arch=$Candidate.Architecture
    $attentionBlocks=$blocks;$recurrentBytes=0L
    $qwenHybrid=$arch -cin @('qwen35','qwen35moe')
    $mambaHybrid=$arch -cin @('granitehybrid','jamba','nemotron_h','nemotron_h_moe')
    $hybrid=$qwenHybrid -or $mambaHybrid
    if ($qwenHybrid) {
        $g=$Candidate.HybridGeometry
        if ($g.Kind -cne 'QWEN_GATED_DELTANET' -or $g.Source -cnotin @('explicit-recurrent-mask','explicit-full-attention-interval-upper-estimate') -or
            $g.StateRows -ne 4 -or $g.AttentionBlocks -lt 1 -or $g.AttentionBlocks -gt $blocks -or
            $g.RecurrentBlocks -lt 1 -or $g.RecurrentBlocks -gt $blocks -or
            $g.AttentionBlocks+$g.RecurrentBlocks -lt $blocks -or $g.AttentionBlocks+$g.RecurrentBlocks -gt $blocks+1 -or
            $g.RecurrentStateBytes -le 0 -or $g.RecurrentStateBytes -gt 10TB) {return}
        $attentionBlocks=$g.AttentionBlocks;$recurrentBytes=[long]$g.RecurrentStateBytes
    } elseif ($mambaHybrid) {
        $g=$Candidate.HybridGeometry
        if ($g.Kind -cne 'MAMBA_HYBRID' -or $g.Architecture -cne $arch -or $g.Source -cne 'explicit-layer-kv-and-ffn' -or
            $g.StateRows -ne 4 -or $g.AttentionBlocks -lt 1 -or $g.RecurrentBlocks -lt 1 -or
            $g.AttentionBlocks+$g.RecurrentBlocks -ne $blocks -or $g.RecurrentStateBytes -le 0 -or $g.RecurrentStateBytes -gt 10TB -or
            $g.ObservedAttentionBlocks -lt 1 -or $g.OtherBlocks -lt 0 -or $g.ObservedAttentionBlocks+$g.OtherBlocks -ne $g.AttentionBlocks){return}
        $attentionBlocks=$g.AttentionBlocks;$recurrentBytes=[long]$g.RecurrentStateBytes
    } elseif ($arch -cnotin @('llama','qwen2','qwen3','qwen3moe','gemma','gemma2','gemma3','mistral','phi3','phi4','granite')) {return}
    if ($arch -cin @('qwen3moe','qwen35moe')) {
        $e=$Candidate.ExpertGeometry
        if ($e.ExpertCount -lt 2 -or $e.ExpertsUsed -lt 1 -or $e.ExpertsUsed -gt $e.ExpertCount) {return}
    }
    if ($EffectiveKvCache -ne 'UNVERIFIED' -and !$VerifiedFlashAttention) {return}
    # GGML block storage includes scale overhead; round each head dimension
    # up separately, avoiding optimistic fractional block estimates.
    $headBytes=switch ($EffectiveKvCache) {
        'q8_0' {([math]::Ceiling($key/32.0)+[math]::Ceiling($value/32.0))*34}
        'q4_0' {([math]::Ceiling($key/32.0)+[math]::Ceiling($value/32.0))*18}
        default {($key+$value)*2}
    }
    $kv=[double]$Context*$attentionBlocks*$heads*$headBytes
    $buffer=[math]::Ceiling(($kv+$recurrentBytes)*1.25+1GB+0.10*$Candidate.SizeBytes)
    if ($buffer -gt 10TB -or $buffer -le 0) {return}
    [pscustomobject]@{Bytes=[long]$buffer;KvBytes=[long]$kv;RecurrentStateBytes=$recurrentBytes;AttentionBlocks=$attentionBlocks
        Method=if($qwenHybrid){'qwen-hybrid-kv-plus-recurrent-working-state-v1'}elseif($mambaHybrid){'mamba-hybrid-kv-plus-recurrent-working-state-v1'}else{'full-kv-plus-25pct-and-1gib-plus-10pct-weights-v2'}
        EffectiveKvCache=$EffectiveKvCache;ConservativeUnverifiedBound=($EffectiveKvCache -eq 'UNVERIFIED');EstimatedOnly=$true}
}
