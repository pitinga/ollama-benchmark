#requires -Version 7.2
# Admission estimates are conservative and never replace sampled RAM guards.
function Get-AdaptiveHardwareAdmission {
    param(
        [Parameter(Mandatory)]$Candidate,
        [Parameter(Mandatory)]$Hardware,
        [Parameter(Mandatory)][long]$ContextBufferBytes
    )
    $p = Get-AdaptivePolicy
    foreach ($field in @('TotalRamBytes','AvailableRamBytes','ModelDiskFreeBytes','ReportDiskFreeBytes','DownloadRemainingBytes')) {
        if ($null -eq $Hardware.$field -or [long]$Hardware.$field -lt 0) { throw "Missing or invalid hardware field: $field" }
    }
    if ($Hardware.AvailableRamBytes -gt $Hardware.TotalRamBytes -or $ContextBufferBytes -lt 0) { throw 'Invalid memory inventory or allocation estimate.' }
    $result = [ordered]@{Status='METADATA_REQUIRED';RequiredRamBytes=$null;DownloadBytes=$null;DedicatedCreditBytes=0;EstimatedOnly=$true}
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
    if ($result.RequiredRamBytes + $p.ReserveRamBytes -gt $Hardware.TotalRamBytes) { $result.Status='HARDWARE_INELIGIBLE'; return $result }
    if ($Hardware.AvailableRamBytes -lt $p.ReserveRamBytes -or $result.RequiredRamBytes + $p.ReserveRamBytes -gt $Hardware.AvailableRamBytes) { $result.Status='RAM_ADMISSION_DEFERRED'; return $result }
    if ($Hardware.ReportDiskFreeBytes -lt 5GB -or $Hardware.ModelDiskFreeBytes -lt 15GB -or
        $result.DownloadBytes -gt ($Hardware.ModelDiskFreeBytes - 15GB)) { $result.Status='DISK_ADMISSION_DEFERRED'; return $result }
    if ($result.DownloadBytes -gt $Hardware.DownloadRemainingBytes) { $result.Status='DOWNLOAD_BUDGET_DEFERRED'; return $result }
    $result.Status='PENDING'
    return $result
}

function Get-AdaptiveContextBufferEstimate {
    param([Parameter(Mandatory)]$Candidate,[Parameter(Mandatory)][int]$Context,
        [ValidateSet('UNVERIFIED','q8_0','q4_0')][string]$EffectiveKvCache='UNVERIFIED',
        [switch]$VerifiedFlashAttention)
    # Unknown server profile uses a conservative upper estimate only, not a
    # selected f16 test profile. Quantization credit requires verified FA.
    # Runtime buffers are a provisional estimate, not a measured hard limit.
    if ($Context -lt 2048 -or $Context -gt 65536 -or $Candidate.SizeBytes -le 0) {return}
    $blocks=$Candidate.Blocks;$heads=$Candidate.KvHeads
    $key=$Candidate.KeyLength;$value=$Candidate.ValueLength
    foreach ($n in @($blocks,$heads,$key,$value)) {
        if ($null -eq $n -or $n -is [string] -or ![double]::IsFinite([double]$n) -or $n -lt 1 -or $n -gt 65536 -or [math]::Floor([double]$n) -ne $n) {return}
    }
    # Some hybrid/recurrent architectures require additional state. Admit
    # only explicitly supported conventional transformer architectures here.
    if ($Candidate.Architecture -notin @('llama','qwen2','qwen3','gemma2','gemma3','mistral','phi3','phi4','granite')) {return}
    if ($EffectiveKvCache -ne 'UNVERIFIED' -and !$VerifiedFlashAttention) {return}
    # GGML block storage includes scale overhead; round each head dimension
    # up separately, avoiding optimistic fractional block estimates.
    $headBytes=switch ($EffectiveKvCache) {
        'q8_0' {([math]::Ceiling($key/32.0)+[math]::Ceiling($value/32.0))*34}
        'q4_0' {([math]::Ceiling($key/32.0)+[math]::Ceiling($value/32.0))*18}
        default {($key+$value)*2}
    }
    $kv=[double]$Context*$blocks*$heads*$headBytes
    $buffer=[math]::Ceiling($kv*1.25+1GB+0.10*$Candidate.SizeBytes)
    if ($buffer -gt 10TB -or $buffer -le 0) {return}
    [pscustomobject]@{Bytes=[long]$buffer;KvBytes=[long]$kv;Method='full-kv-plus-25pct-and-1gib-plus-10pct-weights-v2';EffectiveKvCache=$EffectiveKvCache;ConservativeUnverifiedBound=($EffectiveKvCache -eq 'UNVERIFIED');EstimatedOnly=$true}
}
