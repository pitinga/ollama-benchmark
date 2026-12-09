#requires -Version 7.2
# Advanced profiles for Ollama 0.40.21. Launch arguments are evidence of
# requested runner settings, not proof that attention/cache actually worked.
# Never mutate the desktop server or its persistent environment.
function Get-AdaptiveControlledServerEnvironment {
    param([ValidateSet('q8_0','q4_0')][string]$Cache='q8_0',
        [Parameter(Mandatory)][string]$ModelsDirectory,[ValidateRange(11434,65535)][int]$Port=11434,[switch]$CpuOnly)
    if (![IO.Directory]::Exists($ModelsDirectory)) {throw 'PROFILE: model directory missing.'}
    $environment=[ordered]@{
        OLLAMA_HOST="127.0.0.1:$Port"
        OLLAMA_MODELS=[IO.Path]::GetFullPath($ModelsDirectory)
        OLLAMA_NO_CLOUD='1'
        OLLAMA_VULKAN='1'
        OLLAMA_IGPU_ENABLE='1'
        OLLAMA_FLASH_ATTENTION='1'
        OLLAMA_KV_CACHE_TYPE=$Cache
        OLLAMA_NUM_PARALLEL='1'
        OLLAMA_MAX_LOADED_MODELS='1'
        OLLAMA_KEEP_ALIVE='5m'
        OLLAMA_DEBUG='1'
        LLAMA_ARG_SPEC_DRAFT_CACHE_TYPE_K=$Cache
        LLAMA_ARG_SPEC_DRAFT_CACHE_TYPE_V=$Cache
    }
    if ($CpuOnly) {
        # Explicit CPU-only sessions must not discover optional GPU backends.
        # Ordinary benchmark sessions retain the GPU-enabled default.
        $environment.OLLAMA_VULKAN='0'
        $environment.OLLAMA_IGPU_ENABLE='0'
        foreach($key in @('CUDA_VISIBLE_DEVICES','HIP_VISIBLE_DEVICES','ROCR_VISIBLE_DEVICES','GGML_VK_VISIBLE_DEVICES','GPU_DEVICE_ORDINAL')){$environment[$key]='-1'}
    }
    $environment
}
# Ollama 0.40.21 (llama.cpp b12973) isGPUBuffer counts AMX as GPU,
# but AMX belongs to the CPU backend. Reconcile only exact, fresh log evidence.
# Unknown names and accelerator buffers are never normalized to CPU.
function Get-AdaptiveCpuAmxEvidence {
    param([AllowEmptyString()][string]$FreshLog)
    $result=[ordered]@{Method='OLLAMA_0_40_21_CPU_AMX_V1';Status='UNVERIFIED';Reason='LOG_INCOMPLETE'
        LaunchCount=0;ExplicitCpu=$false;PositiveGpuOffload=$false;BufferNames=@();BufferCount=0
        AmxBytes=0L;UnknownBufferCount=0;AcceleratorBufferCount=0;CpuModel=$false;CpuKv=$false;CpuCompute=$false}
    $launches=@($FreshLog -split '\r?\n'|Where-Object {$_ -match 'msg="starting llama-server"'})
    $result.LaunchCount=$launches.Count
    if($launches.Count -ne 1){$result.Reason='AMBIGUOUS_LAUNCH';return $result}
    $command=Get-AdaptiveRunnerCommand $FreshLog
    if(!$command){$result.Reason='MISSING_COMMAND';return $result}
    $flags=[regex]::Matches($command,'(?:^|\s)(?:-ngl|--gpu-layers|--n-gpu-layers)\s+(\S+)')
    $result.ExplicitCpu=($flags.Count -eq 1 -and $flags[0].Groups[1].Value -ceq '0')
    if($command -match '(?:^|\s)--spec-(?:draft-model|type)(?:\s|$)'){$result.Reason='SPECULATIVE_PROFILE';return $result}
    $offload=[regex]::Matches($FreshLog,'offloaded\s+(\d+)/(\d+)\s+layers to GPU')
    foreach($m in $offload){if($m.Groups[1].Value -cnotmatch '^0+$'){$result.PositiveGpuOffload=$true}}
    if($result.PositiveGpuOffload){$result.Reason='GPU_OFFLOAD_OBSERVED';return $result}
    # No offload summary is emitted when llama_supports_gpu_offload() is false.
    # Require positive CPU model/KV/compute evidence, not absence alone.
    $buffers=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $pattern='(?m)(?:^|\n)[^\n:]*?([A-Za-z_][A-Za-z0-9_]*):\s+(\S+)\s+(layer input|rotation|h_nextn|model|KV|compute|output|RS)\s+buffer size\s*=\s*([\d.]+)\s*MiB'
    foreach($m in [regex]::Matches($FreshLog,$pattern)){
        $component=$m.Groups[1].Value;$name=$m.Groups[2].Value;$kind=$m.Groups[3].Value
        if($name -cnotmatch '^[A-Za-z0-9_]{1,64}$'){$result.UnknownBufferCount++;continue}
        $mib=0.0
        if(![double]::TryParse($m.Groups[4].Value,[Globalization.NumberStyles]::AllowDecimalPoint,[cultureinfo]::InvariantCulture,[ref]$mib) -or
            ![double]::IsFinite($mib) -or $mib -lt 0 -or $mib -gt 1048576){$result.UnknownBufferCount++;continue}
        $bytes=[long][math]::Floor($mib*1MB)
        $knownCpu=$name -cin @('CPU','CPU_Mapped','CPU_REPACK','CPU_KLEIDIAI','BLAS','AMX')
        if(!$knownCpu){
            if($name -cmatch '^(?:CUDA|ROCm|Vulkan|MTL|SYCL|OpenCL|RPC|CANN|Metal)'){$result.AcceleratorBufferCount++}
            else{$result.UnknownBufferCount++}
        }
        $buffers["$component|$name|$kind"]=@{Name=$name;Kind=$kind;Bytes=$bytes;Cpu=$knownCpu}
    }
    $result.BufferCount=$buffers.Count
    $result.BufferNames=@($buffers.Values|ForEach-Object {$_.Name}|Sort-Object -Unique -CaseSensitive)
    foreach($buffer in $buffers.Values){
        if($buffer.Name -ceq 'AMX'){$result.AmxBytes+=$buffer.Bytes}
        if($buffer.Cpu -and $buffer.Bytes -gt 0){
            if($buffer.Kind -ceq 'model'){$result.CpuModel=$true}
            if($buffer.Kind -ceq 'KV'){$result.CpuKv=$true}
            if($buffer.Kind -ceq 'compute'){$result.CpuCompute=$true}
        }
    }
    if($result.UnknownBufferCount -or $result.AcceleratorBufferCount){$result.Reason='NON_CPU_OR_UNKNOWN_BUFFER';return $result}
    if(!$result.CpuModel -or !$result.CpuKv -or !$result.CpuCompute -or $result.AmxBytes -le 0){return $result}
    $result.Status='CPU_AMX_BUFFERS_VERIFIED';$result.Reason='EXACT_BUFFER_RECONCILIATION_REQUIRED'
    $result
}
function Get-AdaptiveRunnerLaunchEvidence {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$FreshLog,
        [ValidateSet('q8_0','q4_0')][string]$RequestedCache,$Probe)
    # Caller must supply only fresh logs from the owned server and this
    # probe, after confirmed idle. Do not trust old/server-config lines.
    $launches=@($FreshLog -split '\r?\n'|Where-Object {$_ -match 'msg="starting llama-server"'})
    $out=[ordered]@{Status='UNVERIFIED';LaunchCount=$launches.Count;RequestedCache=$RequestedCache
        LaunchCache=$null;EffectiveKvCache=$null;FlashAttention=$null;LoadMode=$null;MMapEnabled=$null;MMapForced=$null;DraftTokens=$null;SpecType=$null;DraftState='UNVERIFIED';DraftCache=$null;DraftObservations=0;DraftGenerated=0L;DraftAccepted=0L
        CpuAmxEvidence=(Get-AdaptiveCpuAmxEvidence $FreshLog)}
    if ($launches.Count -ne 1) {return $out}
    $launch=$launches[0]
    $k=[regex]::Match($launch,'(?:^|\s)--cache-type-k\s+(q8_0|q4_0|f16)(?=\s|["]|$)')
    $v=[regex]::Match($launch,'(?:^|\s)--cache-type-v\s+(q8_0|q4_0|f16)(?=\s|["]|$)')
    $fa=[regex]::Match($launch,'(?:^|\s)--flash-attn\s+(on|off|auto)(?=\s|["]|$)')
    $mode=[regex]::Match($launch,'(?:^|\s)--load-mode\s+(mmap|none|dio)(?=\s|["]|$)')
    $draft=[regex]::Match($launch,'(?:^|\s)--spec-draft-n-max\s+(\d+)(?=\s|["]|$)')
    $spec=[regex]::Match($launch,'(?:^|\s)--spec-type\s+(draft-mtp|draft-eagle3)(?=\s|["]|$)')
    if ($mode.Success) {$out.LoadMode=$mode.Groups[1].Value}
    # Actual tensor-loader diagnostic, not just the requested launch arguments.
    $mmapValues=@([regex]::Matches($FreshLog,'(?im)\bload_tensors:[^\r\n]*\bmmap\s*=\s*(true|false|1|0)\b')|ForEach-Object {$_.Groups[1].Value -in @('true','1')}|Select-Object -Unique)
    if ($mmapValues.Count -eq 1) {$out.MMapEnabled=[bool]$mmapValues[0]}
    if ($null -ne $out.MMapEnabled) {$out.MMapForced=($out.LoadMode -in @('mmap','dio'))}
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
        if ($null -ne $Probe.UseMMap) {
            if ($null -eq $out.MMapEnabled) {$out.Status='UNVERIFIED'}
            elseif ($out.MMapEnabled -ne $Probe.UseMMap) {$out.Status='REQUEST_NOT_HONORED'}
            elseif (!$Probe.UseMMap -and $out.LoadMode -cne 'none') {$out.Status='REQUEST_NOT_HONORED'}
        }
    }
    if ($out.Status -ceq 'VERIFIED' -and $null -ne $Probe.DraftNumPredict) {
        $requested=[int]$Probe.DraftNumPredict
        $counts=@([regex]::Matches($FreshLog,'(?m)\bdraft acceptance(?: rate)?\s*=\s*[0-9.]+\s*\(\s*(\d+)\s+accepted\s*/\s*(\d+)\s+generated\s*\)'))
        $initialized=($FreshLog -match '(?m)\bspeculative decoding context initialized\b')
        if ($requested -eq 0) {
            if ($draft.Success -or $spec.Success -or $launch -match '(?:^|\s)--spec-draft-model(?:\s|$)' -or $initialized -or $counts.Count) {
                $out.Status='REQUEST_NOT_HONORED'
            } else {$out.DraftTokens=0;$out.DraftState='DISABLED'}
        } elseif ($requested -cin @(2,4,8)) {
            if (!$draft.Success -or $out.DraftTokens -ne $requested -or $out.SpecType -cne 'draft-mtp' -or
                $launch -match '(?:^|\s)--spec-draft-model(?:\s|$)' -or
                $FreshLog -match '(?im)failed to (initialize speculative decoding context|create MTP context)|speculative decoding not supported by this context') {
                $out.Status='REQUEST_NOT_HONORED'
            } else {
                # Ollama v0.40.21 pins llama.cpp b12973. Match the MTP
                # constructor evidence and actual target/draft KV init.
                $init=[regex]::Match($FreshLog,'(?m)\badding speculative implementation ''draft-mtp''\s*\r?\n[^\r\n]*\bn_max=(\d+)[^\r\n]*\r?\n[^\r\n]*\bcache_k=(q8_0|q4_0|f16),\s*cache_v=(q8_0|q4_0|f16),\s*ctx_tgt=yes,\s*ctx_dft=yes\b')
                if (!$initialized -or !$init.Success -or $actual.Count -lt 4) {$out.Status='UNVERIFIED'}
                elseif ([int]$init.Groups[1].Value -ne $requested -or $init.Groups[2].Value -cne $RequestedCache -or $init.Groups[3].Value -cne $RequestedCache) {$out.Status='REQUEST_NOT_HONORED'}
                else {
                    $out.DraftState='INITIALIZED';$out.DraftCache=$RequestedCache
                    foreach($count in $counts){
                        $accepted=0L;$generated=0L
                        if (![long]::TryParse($count.Groups[1].Value,[ref]$accepted) -or ![long]::TryParse($count.Groups[2].Value,[ref]$generated) -or
                            $generated -le 0 -or $accepted -gt $generated -or $generated -gt 1000000000){$out.Status='UNVERIFIED';break}
                        $out.DraftObservations++;$out.DraftGenerated+=$generated;$out.DraftAccepted+=$accepted
                    }
                    if ($out.DraftObservations -gt 0 -and $out.Status -ceq 'VERIFIED'){$out.DraftState='USED'}
                }
            }
        } else {$out.Status='REQUEST_NOT_HONORED'}
    }
    $out
}
function Get-AdaptiveRunnerCommand {
    param([string]$FreshLog)
    $lines=@($FreshLog -split '\r?\n'|Where-Object {$_ -match 'msg="starting llama-server"'})
    if ($lines.Count -ne 1){return}
    $m=[regex]::Match($lines[0],'\bcmd=("(?:\\.|[^"\\])*")(?=\s|$)')
    if (!$m.Success){return}
    try{$cmd=ConvertFrom-Json -InputObject $m.Groups[1].Value -ErrorAction Stop}catch{return}
    if ($cmd -isnot [string] -or $cmd -match '[\x00-\x1f]'){return}
    $cmd
}
function Test-AdaptiveRunnerBlobArgument {
    param([string]$Command,[string]$Flag,[string]$ExpectedPath)
    if (!$Command -or $Flag -cnotin @('--model','--spec-draft-model') -or
        !$ExpectedPath -or $ExpectedPath -match '[\x00-\x1f"]'){return $false}
    $pattern='(?:^|\s)'+[regex]::Escape($Flag)+'\s+(.+?)(?=\s+--[a-z][a-z0-9-]*(?:\s|$)|$)'
    $hits=[regex]::Matches($Command,$pattern)
    if ($hits.Count -ne 1){return $false}
    $actual=$hits[0].Groups[1].Value
    if ($actual.StartsWith('"') -and $actual.EndsWith('"')){$actual=$actual.Substring(1,$actual.Length-2)}
    [string]::Equals($actual,$ExpectedPath,[StringComparison]::OrdinalIgnoreCase)
}
function Get-AdaptiveExternalRunnerEvidence {
    param([string]$FreshLog,[ValidateSet('q8_0','q4_0')][string]$RequestedCache,$Probe,$Pair,[string]$BlobsDirectory)
    $base=@{}
    if ($null -ne $Probe.UseMMap){$base.UseMMap=$Probe.UseMMap}
    $out=Get-AdaptiveRunnerLaunchEvidence $FreshLog $RequestedCache -Probe $base
    if ($out.Status -cne 'VERIFIED'){return $out}
    $out.Status='REQUEST_NOT_HONORED'
    $e=$Pair.Evidence
    if ($Pair.Method -cne 'EXTERNAL_DRAFT_DUAL_BLOB_VERIFIED_V1' -or
        $Pair.ManifestDigest -cne $e.ManifestDigest -or $Pair.EvidenceSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $e.TargetDigest -cnotmatch '^[a-f0-9]{64}$' -or $e.DraftDigest -cnotmatch '^[a-f0-9]{64}$' -or
        $e.TargetDigest -ceq $e.DraftDigest -or $e.Kind -cnotin @('EXTERNAL_STANDARD','EXTERNAL_EAGLE3') -or
        $null -eq $Probe.DraftNumPredict){return $out}
    $command=Get-AdaptiveRunnerCommand $FreshLog
    if (!(Test-AdaptiveRunnerBlobArgument $command '--model' (Join-Path $BlobsDirectory "sha256-$($e.TargetDigest)"))){return $out}
    $out.TargetBlobDigest=$e.TargetDigest
    $counts=@([regex]::Matches($FreshLog,'(?m)\bdraft acceptance(?: rate)?\s*=\s*[0-9.]+\s*\(\s*(\d+)\s+accepted\s*/\s*(\d+)\s+generated\s*\)'))
    $initialized=($FreshLog -match '(?m)\bspeculative decoding context initialized\b')
    if ($Probe.DraftNumPredict -eq 0){
        if ($command -match '(?:^|\s)--spec-(?:type|draft-model|draft-n-max)(?:\s|$)' -or $initialized -or $counts.Count){return $out}
        $out.DraftTokens=0;$out.DraftState='DISABLED';$out.Status='VERIFIED';return $out
    }
    if ($Probe.DraftNumPredict -cnotin @(2,4,8) -or $Probe.DraftKind -cne $e.Kind -or
        $Probe.DraftBlobDigest -cne $e.DraftDigest -or $Probe.TargetBlobDigest -cne $e.TargetDigest -or
        !(Test-AdaptiveRunnerBlobArgument $command '--spec-draft-model' (Join-Path $BlobsDirectory "sha256-$($e.DraftDigest)"))){return $out}
    $draft=[regex]::Matches($command,'(?:^|\s)--spec-draft-n-max\s+(\d+)(?=\s|$)')
    if ($draft.Count -ne 1 -or $draft[0].Groups[1].Value -cne [string]$Probe.DraftNumPredict){return $out}
    $type=[regex]::Matches($command,'(?:^|\s)--spec-type\s+([a-z0-9-]+)(?=\s|$)')
    $expected=if($e.Kind -ceq 'EXTERNAL_EAGLE3'){'draft-eagle3'}else{'draft-simple'}
    if ($type.Count -gt 1 -or ($type.Count -eq 1 -and $type[0].Groups[1].Value -cne $expected) -or
        ($expected -ceq 'draft-eagle3' -and $type.Count -ne 1) -or
        $FreshLog -match '(?im)failed to (initialize speculative decoding context|load draft model|create MTP context)|speculative decoding not supported by this context'){return $out}
    $constructors=[regex]::Matches($FreshLog,"(?m)\badding speculative implementation '([^']+)'")
    if ($constructors.Count -ne 1 -or $constructors[0].Groups[1].Value -cne $expected){$out.Status='UNVERIFIED';return $out}
    $init=[regex]::Match($FreshLog,"(?m)\badding speculative implementation '$expected'\s*\r?\n[^\r\n]*\bn_max=(\d+)\b")
    if (!$init.Success -or !$initialized){$out.Status='UNVERIFIED';return $out}
    if ($init.Groups[1].Value -cne [string]$Probe.DraftNumPredict){return $out}
    $kvLines=@($FreshLog -split '\r?\n'|Where-Object {$_ -match '(?i)llama_kv_cache' -and
        ($_ -match "type_k\s*=\s*['""]?$RequestedCache['""]?.*type_v\s*=\s*['""]?$RequestedCache" -or
         $_ -match "\bK\s*\($RequestedCache\).*?\bV\s*\($RequestedCache\)")})
    if ($kvLines.Count -lt 2){$out.Status='UNVERIFIED';return $out}
    if ($expected -ceq 'draft-simple'){
        $c=[regex]::Match($FreshLog,"(?m)\badding speculative implementation 'draft-simple'\s*\r?\n[^\r\n]*\bn_max=\d+[^\r\n]*\r?\n[^\r\n]*\bcache_k=(q8_0|q4_0|f16),\s*cache_v=(q8_0|q4_0|f16),\s*ctx_tgt=yes,\s*ctx_dft=yes\b")
        if (!$c.Success){$out.Status='UNVERIFIED';return $out}
        if ($c.Groups[1].Value -cne $RequestedCache -or $c.Groups[2].Value -cne $RequestedCache){return $out}
    } else {
        if ($FreshLog -notmatch '(?m)\bEAGLE3 extract_layers\s*=' -or $FreshLog -notmatch '(?m)\bEAGLE3 n_embd_tgt\s*='){$out.Status='UNVERIFIED';return $out}
    }
    $out.SpecType=$expected;$out.DraftKind=$e.Kind;$out.DraftBlobDigest=$e.DraftDigest
    $out.DraftTokens=[int]$Probe.DraftNumPredict;$out.DraftCache=$RequestedCache;$out.DraftState='INITIALIZED';$out.Status='VERIFIED'
    foreach($count in $counts){
        $accepted=0L;$generated=0L
        if (![long]::TryParse($count.Groups[1].Value,[ref]$accepted) -or ![long]::TryParse($count.Groups[2].Value,[ref]$generated) -or
            $generated -le 0 -or $accepted -gt $generated -or $generated -gt 1000000000){$out.Status='UNVERIFIED';return $out}
        $out.DraftObservations++;$out.DraftGenerated+=$generated;$out.DraftAccepted+=$accepted
    }
    if ($out.DraftObservations -gt 0){$out.DraftState='USED'}
    $out
}
function Test-AdaptiveDraftEvidence {
    param($Probe,$Evidence,[int]$RequiredObservations=0)
    if ($null -eq $Probe.DraftNumPredict){return $true}
    if ($Evidence.Status -cne 'VERIFIED' -or $Evidence.DraftTokens -ne $Probe.DraftNumPredict){return $false}
    if ($Probe.DraftNumPredict -eq 0){
        if ($Probe.DraftKind -and ($Probe.DraftKind -cnotin @('EXTERNAL_STANDARD','EXTERNAL_EAGLE3') -or
            $Probe.TargetBlobDigest -cnotmatch '^[a-f0-9]{64}$' -or $Probe.DraftBlobDigest -cnotmatch '^[a-f0-9]{64}$' -or
            $Probe.TargetBlobDigest -ceq $Probe.DraftBlobDigest -or $Evidence.TargetBlobDigest -cne $Probe.TargetBlobDigest)){return $false}
        return ($Evidence.DraftState -ceq 'DISABLED' -and $Evidence.DraftGenerated -eq 0 -and $Evidence.DraftObservations -eq 0)
    }
    $expected='draft-mtp'
    if ($Probe.DraftKind){
        $expected=switch -CaseSensitive ($Probe.DraftKind){'EXTERNAL_STANDARD'{'draft-simple'};'EXTERNAL_EAGLE3'{'draft-eagle3'};default{return $false}}
        if ($Probe.DraftBlobDigest -cnotmatch '^[a-f0-9]{64}$' -or $Probe.TargetBlobDigest -cnotmatch '^[a-f0-9]{64}$' -or
            $Probe.DraftBlobDigest -ceq $Probe.TargetBlobDigest -or $Evidence.DraftKind -cne $Probe.DraftKind -or
            $Evidence.DraftBlobDigest -cne $Probe.DraftBlobDigest -or $Evidence.TargetBlobDigest -cne $Probe.TargetBlobDigest){return $false}
    }elseif ($Evidence.DraftKind -or $Evidence.DraftBlobDigest){return $false}
    if ($Probe.DraftNumPredict -cnotin @(2,4,8) -or $Evidence.SpecType -cne $expected -or
        $Evidence.DraftCache -cnotin @('q8_0','q4_0') -or $Evidence.DraftCache -cne $Evidence.EffectiveKvCache -or
        $Evidence.DraftState -cnotin @('INITIALIZED','USED')){return $false}
    if ($RequiredObservations -gt 0){
        return ($Evidence.DraftState -ceq 'USED' -and $Evidence.DraftObservations -ge $RequiredObservations -and
            $Evidence.DraftGenerated -ge $Evidence.DraftObservations -and $Evidence.DraftAccepted -ge 0 -and $Evidence.DraftAccepted -le $Evidence.DraftGenerated)
    }
    $true
}
function Get-AdaptivePrivateDraftCapability {
    param($Candidate,[string]$Version,$ExternalPair)
    if ($ExternalPair){
        $e=$ExternalPair.Evidence
        if ($Version -cne '0.40.21' -or $Candidate.Installed -ne $true -or $Candidate.Locality -cne 'LOCAL_VERIFIED' -or
            $Candidate.Digest -cne $ExternalPair.ManifestDigest -or $Candidate.SizeBytes -ne $e.ManifestBytes -or
            $Candidate.Architecture -cne $e.TargetGeometry.Architecture -or $Candidate.Blocks -ne $e.TargetGeometry.Blocks -or
            $ExternalPair.Method -cne 'EXTERNAL_DRAFT_DUAL_BLOB_VERIFIED_V1' -or
            $e.Kind -cnotin @('EXTERNAL_STANDARD','EXTERNAL_EAGLE3') -or
            (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $e)) -cne $ExternalPair.EvidenceSha256){return}
        return [ordered]@{Kind=$e.Kind;LocalDraftVerified=$true;Pair=$ExternalPair;MaximumContext=$e.MaximumContext}
    }
    # Owned server independently hashes the complete one-layer model store.
    # The local /api/show geometry is read before load. Limit support to the
    # explicit, already-accounted MTP geometry in known Qwen hybrids.
    if ($Version -cne '0.40.21' -or $Candidate.Installed -ne $true -or $Candidate.Locality -cne 'LOCAL_VERIFIED' -or
        $Candidate.Architecture -cnotin @('qwen35','qwen35moe') -or $Candidate.HybridGeometry.Kind -cne 'QWEN_GATED_DELTANET' -or
        !(Get-AdaptiveGeometryInteger $Candidate.HybridGeometry.NextNPredictLayers 1 128)){return}
    [ordered]@{Kind='EMBEDDED_MTP';LocalDraftVerified=$true;Source='OWNED_DIGEST_VERIFIED_MODEL_INFO';NextNPredictLayers=[int]$Candidate.HybridGeometry.NextNPredictLayers}
}
function Get-AdaptiveDraftBufferBytes {
    param($Candidate,$Probe,$Estimate)
    if (!$Estimate){return}
    if ($null -eq $Probe.DraftNumPredict -or $Probe.DraftNumPredict -eq 0){return [long]$Estimate.Bytes}
    if ($Candidate.DraftCapability.Kind -cin @('EXTERNAL_STANDARD','EXTERNAL_EAGLE3')){
        $pair=$Candidate.DraftCapability.Pair;$e=$pair.Evidence
        if ($Candidate.DraftCapability.LocalDraftVerified -ne $true -or $Probe.DraftNumPredict -cnotin @(2,4,8) -or
            $Probe.DraftKind -cne $e.Kind -or $Probe.DraftBlobDigest -cne $e.DraftDigest -or $Probe.TargetBlobDigest -cne $e.TargetDigest){return}
        # Do not grant draft cache credit from target-only observations.
        $dual=Get-AdaptiveExternalDraftRungEstimate $e $Probe.Context
        if ($dual){return [long][math]::Max($dual.BufferBytes,([double]$Estimate.Bytes+$dual.DraftBufferBytes+$dual.FeatureBufferBytes))}
        return
    }
    if ($Probe.DraftNumPredict -cnotin @(2,4,8) -or $Candidate.DraftCapability.Kind -cne 'EMBEDDED_MTP' -or
        $Candidate.DraftCapability.LocalDraftVerified -ne $true){return}
    # Embedded MTP shares the target weights in b12973, but creates a second
    # context. Charge another entire conservative context/workspace estimate
    # plus 256 MiB for verification buffers. Live RAM guard remains decisive.
    $bytes=2.0*$Estimate.Bytes+256MB
    if (![double]::IsFinite($bytes) -or $bytes -gt 10TB -or $bytes -le 0){return}
    [long][math]::Ceiling($bytes)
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
        if (($Probe.DraftNumPredict -isnot [int] -and $Probe.DraftNumPredict -isnot [long]) -or $Probe.DraftNumPredict -notin @(0,2,4,8)) {throw 'PROFILE: invalid draft count.'}
        $options.draft_num_predict=[int]$Probe.DraftNumPredict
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

function Read-AdaptiveControlledManifest {
    param([Parameter(Mandatory)][string]$Path,[Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)]$Server,[Parameter(Mandatory)][string]$OllamaVersion,
        [Parameter(Mandatory)][string]$ModelsDirectory)
    $full=[IO.Path]::GetFullPath($Path)
    $dir=[IO.Path]::GetDirectoryName($full)
    $expectedRoot=Join-Path ([IO.Path]::GetFullPath($Root)) 'controlled-server-logs'
    if (![string]::Equals([IO.Path]::GetDirectoryName($dir),$expectedRoot,[StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetFileName($full) -cne 'server.json' -or [IO.Path]::GetFileName($dir) -cnotmatch '^[a-f0-9]{32}$') {
        throw 'PROFILE: expected launcher-owned manifest path.'
    }
    $file=Get-Item -LiteralPath $full -ErrorAction Stop
    if ($file.Length -gt 64KB -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {throw 'PROFILE: invalid manifest file.'}
    $m=Get-Content -LiteralPath $full -Raw|ConvertFrom-Json -AsHashtable
    if ($m.Schema -ne 1 -or $m.Pid -ne $Server.ProcessId -or $m.StartedUtc -cne $Server.StartedUtc -or
        $m.ExecutableSha256 -cne $Server.ExecutableSha256 -or $m.OllamaVersion -cne $OllamaVersion -or
        $m.RequestedKvCache -cnotin @('q8_0','q4_0') -or $m.RequestedFlashAttention -ne $true -or
        ![string]::Equals($m.ModelsDirectory,$ModelsDirectory,[StringComparison]::OrdinalIgnoreCase)) {throw 'PROFILE: manifest does not match running server/model storage.'}
    foreach ($pair in @(@('Stdout','stdout.log'),@('Stderr','stderr.log'))) {
        $expected=Join-Path $dir $pair[1]
        if (![string]::Equals($m[$pair[0]],$expected,[StringComparison]::OrdinalIgnoreCase)) {throw 'PROFILE: unexpected log path.'}
        $info=Get-Item -LiteralPath $expected -ErrorAction Stop
        if ($info.Attributes -band [IO.FileAttributes]::ReparsePoint) {throw 'PROFILE: unexpected log link.'}
    }
    $m
}
function New-AdaptiveLogCursor {
    param([Parameter(Mandatory)]$Manifest)
    $cursor=[ordered]@{}
    foreach ($key in @('Stdout','Stderr')) {
        $file=Get-Item -LiteralPath $Manifest[$key] -ErrorAction Stop
        $cursor[$key]=[long]$file.Length
    }
    $cursor
}
function Read-AdaptiveFreshLog {
    param([Parameter(Mandatory)]$Manifest,[Parameter(Mandatory)]$Cursor)
    $parts=[Collections.Generic.List[string]]::new()
    foreach ($key in @('Stdout','Stderr')) {
        $stream=[IO.FileStream]::new($Manifest[$key],[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
        try {
            $offset=[long]$Cursor[$key]
            $length=$stream.Length-$offset
            if ($offset -lt 0 -or $length -lt 0 -or $length -gt 8MB) {throw 'PROFILE: log rotated or exceeds per-probe budget.'}
            $stream.Position=$offset
            $bytes=[byte[]]::new([int]$length)
            $read=0
            while ($read -lt $bytes.Length) {
                $n=$stream.Read($bytes,$read,$bytes.Length-$read)
                if (!$n) {throw 'PROFILE: log truncated during read.'}
                $read+=$n
            }
            $parts.Add([Text.UTF8Encoding]::new($false,$true).GetString($bytes))
        } finally {$stream.Dispose()}
    }
    $parts -join [Environment]::NewLine
}

# Ollama v0.40.21 passes --load-mode none for use_mmap=false; explicit true
# does not force mmap. Vulkan integrated-GPU load mode may be forced.
# Therefore compare observed default mmap against explicit disable, not
# pretend true is an independent backend mode. Unknown evidence means skip.
function Get-AdaptiveMMapTrial {
    param([Parameter(Mandatory)]$Baseline)
    $evidence=$Baseline.Measurement.EffectiveProfile
    if ($Baseline.Measurement.Status -cne 'OK' -or $evidence.Status -cne 'VERIFIED' -or
        $evidence.MMapEnabled -isnot [bool] -or $evidence.MMapForced -ne $false) {return}
    if ($null -eq $Baseline.Probe.UseMMap -and $evidence.MMapEnabled -eq $true) {
        return [pscustomobject]@{Available=$true;UseMMap=$false}
    }
    if ($Baseline.Probe.UseMMap -eq $false -and $evidence.MMapEnabled -eq $false -and $evidence.LoadMode -ceq 'none') {
        return [pscustomobject]@{Available=$true;UseMMap=$null}
    }
}
