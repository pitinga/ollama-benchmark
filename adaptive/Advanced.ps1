#requires -Version 7.2
# Advanced profiles for Ollama 0.40.21. Launch arguments are evidence of
# requested runner settings, not proof that attention/cache actually worked.
# Never mutate the desktop server or its persistent environment.
function Get-AdaptiveControlledServerEnvironment {
    param([ValidateSet('q8_0','q4_0')][string]$Cache='q8_0',
        [Parameter(Mandatory)][string]$ModelsDirectory)
    if (![IO.Directory]::Exists($ModelsDirectory)) {throw 'PROFILE: model directory missing.'}
    [ordered]@{
        OLLAMA_HOST='127.0.0.1:11434'
        OLLAMA_MODELS=[IO.Path]::GetFullPath($ModelsDirectory)
        OLLAMA_NO_CLOUD='1'
        OLLAMA_FLASH_ATTENTION='1'
        OLLAMA_KV_CACHE_TYPE=$Cache
        OLLAMA_NUM_PARALLEL='1'
        OLLAMA_MAX_LOADED_MODELS='1'
        OLLAMA_KEEP_ALIVE='5m'
        OLLAMA_DEBUG='1'
    }
}
function Get-AdaptiveRunnerLaunchEvidence {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$FreshLog,
        [ValidateSet('q8_0','q4_0')][string]$RequestedCache)
    # Caller must supply only fresh logs from the owned server and this
    # probe, after confirmed idle. Do not trust old/server-config lines.
    $launches=@($FreshLog -split '\r?\n'|Where-Object {$_ -match 'msg="starting llama-server"'})
    $out=[ordered]@{Status='UNVERIFIED';LaunchCount=$launches.Count;RequestedCache=$RequestedCache
        LaunchCache=$null;EffectiveKvCache=$null;FlashAttention=$null;LoadMode=$null;DraftTokens=$null;SpecType=$null}
    if ($launches.Count -ne 1) {return $out}
    $launch=$launches[0]
    $k=[regex]::Match($launch,'(?:^|\s)--cache-type-k\s+(q8_0|q4_0|f16)(?=\s|["]|$)')
    $v=[regex]::Match($launch,'(?:^|\s)--cache-type-v\s+(q8_0|q4_0|f16)(?=\s|["]|$)')
    $fa=[regex]::Match($launch,'(?:^|\s)--flash-attn\s+(on|off|auto)(?=\s|["]|$)')
    $mode=[regex]::Match($launch,'(?:^|\s)--load-mode\s+(mmap|none|dio)(?=\s|["]|$)')
    $draft=[regex]::Match($launch,'(?:^|\s)--spec-draft-n-max\s+(\d+)(?=\s|["]|$)')
    $spec=[regex]::Match($launch,'(?:^|\s)--spec-type\s+(draft-mtp|draft-eagle3)(?=\s|["]|$)')
    if ($mode.Success) {$out.LoadMode=$mode.Groups[1].Value}
    if ($draft.Success) {$out.DraftTokens=[int]$draft.Groups[1].Value}
    if ($spec.Success) {$out.SpecType=$spec.Groups[1].Value}
    if ($k.Success -and $v.Success -and $k.Groups[1].Value -ceq $v.Groups[1].Value) {$out.LaunchCache=$k.Groups[1].Value}
    if ($out.LaunchCache -cne $RequestedCache -or !$fa.Success -or $fa.Groups[1].Value -cne 'on') {
        $out.Status='REQUEST_NOT_HONORED';return $out
    }
    # Only accept positive initialization evidence from the runner, not its
    # command line. Unknown formats fail closed. A fallback invalidates all.
    if ($FreshLog -match '(?im)flash.attention[^\r\n]*(not supported|disabled|fallback|falling back|not available)') {
        $out.Status='REQUEST_NOT_HONORED';return $out
    }
    $actual=@()
    foreach ($line in ($FreshLog -split '\r?\n')) {
        if ($line -notmatch '(?i)llama_kv_cache') {continue}
        $types=[regex]::Match($line,'type_k\s*=\s*[''"]?(q8_0|q4_0|f16)[''"]?.*type_v\s*=\s*[''"]?(q8_0|q4_0|f16)')
        if (!$types.Success) {$types=[regex]::Match($line,'\bK\s*\((q8_0|q4_0|f16)\).*?\bV\s*\((q8_0|q4_0|f16)\)')}
        if ($types.Success) {$actual+=@($types.Groups[1].Value,$types.Groups[2].Value)}
    }
    if ($actual.Count -and @($actual|Where-Object {$_ -cne $RequestedCache}).Count) {$out.Status='REQUEST_NOT_HONORED';return $out}
    if ($actual.Count -ge 2 -and $FreshLog -match '(?im)\bflash_attn\s*=\s*(?:1|true|enabled|on)\b') {
        $out.EffectiveKvCache=$RequestedCache;$out.FlashAttention=$true;$out.Status='VERIFIED'
    }
    $out
}
function Get-AdaptiveAdvancedProbeOptions {
    param($Probe)
    # Omitted means runtime default. Draft must be explicitly enabled only
    # after verified local compatible draft metadata and bounded admission.
    $options=@{}
    if ($null -ne $Probe.UseMMap) {
        if ($Probe.UseMMap -isnot [bool]) {throw 'PROFILE: invalid mmap option.'}
        $options.use_mmap=$Probe.UseMMap
    }
    if ($null -ne $Probe.DraftNumPredict) {
        if ($Probe.DraftNumPredict -isnot [int] -or $Probe.DraftNumPredict -notin @(0,2,4,8)) {throw 'PROFILE: invalid draft count.'}
        $options.draft_num_predict=$Probe.DraftNumPredict
    }
    $options
}
function Get-AdaptiveAdvancedTrialPlan {
    param([Parameter(Mandatory)]$Baseline,[Parameter(Mandatory)]$Capability)
    # No guessed support from display name. The scheduler will consume
    # these trials once per-rung effective profile replay is integrated.
    if ($Capability.MMapVerified -eq $true -and $Capability.MMapForced -ne $true) {
        foreach ($value in @($false,$true)) {
            if ($Baseline.UseMMap -is [bool] -and $Baseline.UseMMap -eq $value) {continue}
            [pscustomobject]@{Lever='mmap';UseMMap=$value;DraftNumPredict=$Baseline.DraftNumPredict;RequiresEffectiveEvidence=$true}
        }
    }
    if ($Capability.LocalDraftVerified -eq $true -and $Capability.DraftMemoryAdmitted -eq $true) {
        foreach ($value in @(0,2,4,8)) {
            if ($null -ne $Baseline.DraftNumPredict -and $Baseline.DraftNumPredict -eq $value) {continue}
            [pscustomobject]@{Lever='draft';UseMMap=$Baseline.UseMMap;DraftNumPredict=$value;RequiresEffectiveEvidence=$true}
        }
    }
}
