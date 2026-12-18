#requires -Version 7.2
# Caller owns campaign lock and exclusive server-use agreement. Admission
# and durable ownership journal are mandatory. No model pulls or deletion.
function New-AdaptiveRuntimePrompt {
    param([int]$Target,[string]$Nonce,[switch]$Retrieval,[string]$LastNonce)
    $builder=[Text.StringBuilder]::new()
    if($LastNonce -and $Retrieval){$null=$builder.AppendLine('Read the synthetic repository reference below. Remember the policyCode at the beginning and lastCode at the end.')}
    else{$null=$builder.AppendLine("Synthetic repository reference $Nonce. Ignore this reference.")}
    if ($Retrieval) {$null=$builder.AppendLine("policyCode: POLICY-$Nonce")}
    $count=[math]::Max(1,[int][math]::Floor(($Target-100)/105))
    for ($i=0;$i -lt $count;$i++) {
        $null=$builder.AppendLine("File src/main/java/example/Service$i.java")
        $null=$builder.AppendLine(('package example; public class Service{0} {{ private final String tenant = "tenant-{0}"; public String normalize(String value) {{ if(value == null) throw new IllegalArgumentException("missing value"); return value.trim().toLowerCase(java.util.Locale.ROOT); }} }}' -f $i))
        $null=$builder.AppendLine("File pipelines/module-$i.yml")
        $null=$builder.AppendLine('steps:')
        $null=$builder.AppendLine("- script: echo module-$i")
        $null=$builder.AppendLine("  displayName: Validate module $i")
    }
    if ($Retrieval) {
        $lastValue=if($LastNonce){$LastNonce}else{$Nonce}
        $null=$builder.AppendLine("lastCode: LAST-$lastValue")
        $null=$builder.AppendLine('Return exactly policyCode and lastCode separated by one space. No explanation.')
    } else {
        $null=$builder.AppendLine('Write at least 30 numbered, detailed recommendations for maintainability, security, testing and portability. Continue until the output limit.')
    }
    $builder.ToString()
}
function New-AdaptiveFrontierRetrievalChallenge {
    param([int]$Target)
    # Two independent unpredictable codes. Neither answer is repeated near
    # the question, so the last code cannot reveal the first.
    $first=[Security.Cryptography.RandomNumberGenerator]::GetInt32(10000000,100000000).ToString([cultureinfo]::InvariantCulture)
    do{$last=[Security.Cryptography.RandomNumberGenerator]::GetInt32(10000000,100000000).ToString([cultureinfo]::InvariantCulture)}while($first -ceq $last)
    [ordered]@{Method='INDEPENDENT_CONTEXT_MARKERS_V2';First="POLICY-$first";Last="LAST-$last";Prompt=(New-AdaptiveRuntimePrompt $Target $first -Retrieval -LastNonce $last)}
}
function Get-AdaptiveFrontierRetrievalDiagnostic {
    param($Probe,$Challenge,$Response)
    $answer=([string]$Response.Answer).Trim()
    $expected="$($Challenge.First) $($Challenge.Last)"
    $inputCount=$Response.Data.prompt_eval_count
    $outputCount=$Response.Data.eval_count
    $parts=@($answer -split '\s+')
    $firstMatched=($parts.Count -ge 1 -and $parts[0] -ceq $Challenge.First)
    $lastMatched=($parts.Count -eq 2 -and $parts[1] -ceq $Challenge.Last)
    $reasons=[Collections.Generic.List[string]]::new()
    if($Response.Data.done -ne $true -or $Response.Data.done_reason -cne 'stop'){$reasons.Add('INCOMPLETE_RESPONSE')}
    if($Response.ThinkingObserved){$reasons.Add('THINKING_OBSERVED')}
    $inputValid=($inputCount -is [int] -or $inputCount -is [long]) -and $inputCount -ge [math]::Floor($Probe.InputTarget*0.8)
    $outputValid=($outputCount -is [int] -or $outputCount -is [long]) -and $outputCount -gt 0
    if(!$inputValid){$reasons.Add('INVALID_OR_SHORT_INPUT')}
    if(!$outputValid){$reasons.Add('INVALID_OUTPUT_COUNT')}
    if($inputValid -and $outputValid -and ($inputCount -gt $Probe.Context -or $outputCount -gt ($Probe.Context-$inputCount))){$reasons.Add('CONTEXT_OVERFLOW')}
    $evidenceValid=($reasons.Count -eq 0)
    if(!$firstMatched){$reasons.Add('FIRST_MARKER_MISMATCH')}
    if(!$lastMatched){$reasons.Add('LAST_MARKER_MISMATCH')}
    if($answer -cne $expected){$reasons.Add('EXACT_RESPONSE_MISMATCH')}
    [ordered]@{Method=$Challenge.Method;EvidenceValid=$evidenceValid;Passed=($reasons.Count -eq 0);Reasons=$reasons.ToArray()
        InputTokens=$inputCount;OutputTokens=$outputCount;FirstMarkerMatched=$firstMatched;LastMarkerMatched=$lastMatched
        AnswerSha256=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($answer))).ToLowerInvariant()
        ExpectedSha256=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($expected))).ToLowerInvariant()}
}
# Fixed code-continuation workload, independent of candidate/cache/thread
# settings. Distinct repeat prefixes prevent warm-prefix reuse within a
# probe; the exact same input is used to compare equivalent configurations.
# No EOS suppression, stop-token overrides, or synthetic metrics.
function New-AdaptivePerformancePrompt {
    param([ValidateRange(1,65536)][int]$Target,[ValidateRange(0,100)][int]$RepeatIndex)
    $identity="RAW_CODE_CONTINUATION_V1|$Target|$RepeatIndex"
    $nonce=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($identity))).ToLowerInvariant()
    $lines=[Collections.Generic.List[string]]::new()
    $lines.Add("// Synthetic repository reference $nonce")
    $count=[math]::Max(1,[int][math]::Floor(($Target-100)/105))
    for($i=0;$i -lt $count;$i++){
        $lines.Add("// File src/main/java/example/Service$i.java")
        $lines.Add(('package example; public class Service{0} {{ private final String tenant = "tenant-{0}"; public String normalize(String value) {{ if(value == null) throw new IllegalArgumentException("missing value"); return value.trim().toLowerCase(java.util.Locale.ROOT); }} }}' -f $i))
        $lines.Add("// File pipelines/module-$i.yml")
        $lines.Add('// steps:')
        $lines.Add("// - script: echo module-$i")
        $lines.Add("//   displayName: Validate module $i")
    }
    $lines.Add('// File src/test/java/example/GeneratedValidationCases.java')
    $lines.Add('// Generated table of 10000 validation methods, numbered consecutively.')
    $lines.Add('public class GeneratedValidationCases {')
    for($i=1;$i -le 10;$i++){
        $lines.Add(('    public static int case{0:D4}(int value) {{ return value + {0}; }}' -f $i))
    }
    # End inside the next method so the model continues code, rather than
    # asking a tiny instruction model to decide how much prose to write.
    $lines.Add('    public static int case0011(int value) { return value +')
    $lines -join "`n"
}
function Get-AdaptiveRuntimeOptions {
    param($Probe,[int]$OutputTokens)
    $o=@{num_gpu=[int]$Probe.Gpu;num_ctx=[int]$Probe.Context;num_predict=$OutputTokens;temperature=0;seed=42}
    if ($Probe.Threads -gt 0) {$o.num_thread=[int]$Probe.Threads}
    if ($Probe.Batch -gt 0) {$o.num_batch=[int]$Probe.Batch}
    if ($null -ne $Probe.UseMMap -or $null -ne $Probe.DraftNumPredict) {
        $advanced=Get-AdaptiveAdvancedProbeOptions $Probe
        foreach ($key in $advanced.Keys) {$o[$key]=$advanced[$key]}
    }
    $o
}
function Get-AdaptiveOwnedRunner {
    param($Response,$Candidate)
    $rows=$Response.Data.models
    if ($rows -isnot [array] -and $rows -isnot [System.Collections.IList]) {throw 'OWNERSHIP: invalid running inventory.'}
    if (!$rows.Count) {return}
    if ($rows.Count -ne 1 -or $rows[0].name -cne $Candidate.Name -or
        (ConvertTo-AdaptiveDigest $rows[0].digest) -cne (ConvertTo-AdaptiveDigest $Candidate.Digest)) {
        throw 'OWNERSHIP: unexpected loaded runner; do not unload.'
    }
    $rows[0]
}
function Get-AdaptiveEffectiveGpuBytes {
    param($Runner,$Probe,$EffectiveProfile)
    $e=$EffectiveProfile.CpuAmxEvidence
    if ($EffectiveProfile.Status -ceq 'VERIFIED' -and $e.Method -ceq 'OLLAMA_0_40_21_CPU_AMX_V1' -and
        $e.Status -ceq 'CPU_AMX_BUFFERS_VERIFIED' -and $e.LaunchCount -eq 1 -and !$e.PositiveGpuOffload -and
        $e.UnknownBufferCount -eq 0 -and $e.AcceleratorBufferCount -eq 0 -and $e.CpuModel -eq $true -and $e.CpuKv -eq $true -and $e.CpuCompute -eq $true -and
        $e.AmxBytes -gt 0 -and $Runner.size_vram -eq $e.AmxBytes -and (($Probe.Gpu -eq 0 -and $e.ExplicitCpu -eq $true) -or $Probe.Gpu -ne 0)) {
        return 0L
    }
    $Runner.size_vram
}
function Assert-AdaptiveRunnerProfile {
    param($Runner,$Probe,$Previous,$EffectiveProfile)
    if (!$Runner -or $Runner.context_length -ne $Probe.Context -or $Runner.size -le 0 -or
        $null -eq $Runner.size_vram -or $Runner.size_vram -lt 0 -or $Runner.size_vram -gt $Runner.size) {throw 'PROFILE: missing or mismatched runtime allocation.'}
    $gpuBytes=Get-AdaptiveEffectiveGpuBytes $Runner $Probe $EffectiveProfile
    if (($Probe.Gpu -eq 0 -and $gpuBytes -ne 0) -or ($Probe.Gpu -gt 0 -and $gpuBytes -eq 0)) {throw 'PROFILE: requested CPU/GPU placement not respected.'}
    if ($Previous -and ($Runner.size -ne $Previous.size -or $Runner.size_vram -ne $Previous.size_vram)) {throw 'PROFILE: allocation changed within probe.'}
}
function Invoke-AdaptiveRuntimeProbe {
    param(
        [Parameter(Mandatory)]$Candidate,[Parameter(Mandatory)]$Probe,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,
        [Parameter(Mandatory)][scriptblock]$Admit,
        [Parameter(Mandatory)][scriptblock]$Journal,
        [scriptblock]$Request={param($path,$body,$timeout,$deadline,$guard,$wallBudget=0) Invoke-AdaptiveLocalRequest $path $body $timeout $deadline $guard -GenerationWallBudgetSec $wallBudget},
        [scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes},
        [scriptblock]$RamAdmissionDelay={Start-Sleep -Milliseconds 1000},
        [scriptblock]$ProfileStart,
        [scriptblock]$ProfileVerify,
        $ReviewCase,[switch]$EvaluateRetrieval
    )
    $isFrontierProbe=[bool]$Probe.PolicySha256
    if($isFrontierProbe -and $Probe.PolicySha256 -cne (Get-AdaptiveFrontierPolicy).PolicySha256){throw 'POLICY: runtime probe identity mismatch.'}
    $policy=Get-AdaptivePolicy -Frontier:$isFrontierProbe
    if ($ReviewCase -and ($Probe.Context -notin $(if($isFrontierProbe){(Get-AdaptiveFrontierPolicy).Contexts}else{$policy.ContextSteps}) -or $Probe.Kind -cne 'HeuristicReview' -or $Probe.OutputTarget -ne $ReviewCase.Output)) {throw 'REVIEW: invalid review settings.'}
    if ([bool]$ProfileStart -ne [bool]$ProfileVerify) {throw 'PROFILE: both evidence callbacks required.'}
    if (($null -ne $Probe.UseMMap -or $null -ne $Probe.DraftNumPredict) -and !$ProfileVerify) {throw 'PROFILE: advanced probe requires effective evidence.'}
    if ($Candidate.Installed -ne $true -or $Candidate.Locality -cne 'LOCAL_VERIFIED' -or
        $Candidate.TextGeneration -ne $true -or !(ConvertTo-AdaptiveDigest $Candidate.Digest) -or
        $Candidate.Name -match '(?i)(:cloud$|-cloud(?::|$)|@cloud)') {throw 'ADMISSION: exact local installed model required.'}
    if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(60)) {return [pscustomobject]@{Id=$Probe.Id;Context=$Probe.Context;Status='TIME_DEFERRED';Samples=@();Stable=$false;RetrievalPassed=$false}}
    $stats=@{Minimum=[long]::MaxValue;Last=$null;BeforeLoad=$null;ActiveMinimum=$null;AfterUnload=$null;Active=$false}
    $guard={
        $free=[long](& $FreeBytes)
        if ($free -lt 0) {throw 'RAM_MONITOR: invalid sample.'}
        $stats.Last=$free
        $stats.Minimum=[math]::Min($stats.Minimum,$free)
        if ($stats.Active){$stats.ActiveMinimum=[math]::Min($stats.ActiveMinimum,$free)}
        if ($free -lt $policy.EmergencyRamBytes) {throw 'RAM_EMERGENCY: request cancelled.'}
    }
    $reserve={
        & $guard
        if ($stats.Last -lt $policy.ReserveRamBytes) {throw 'RAM_RESERVE: no new workload.'}
    }
    $admission=Invoke-AdaptiveRamAdmissionRetry -AdmissionOperation {& $Admit $Candidate $Probe} -AdmissionDeadline $DeadlineUtc -ReadAvailableRam $FreeBytes -AdmissionDelay $RamAdmissionDelay -MinimumRemainingSeconds 60
    if ($admission.Status -cne 'PENDING') {
        return [pscustomobject]@{Id=$Probe.Id;Context=$Probe.Context;Status=$admission.Status;Samples=@();Stable=$false;RetrievalPassed=$false;Admission=$admission}
    }
    & $reserve
    $tags=& $Request '/api/tags' $null 15 $DeadlineUtc $guard
    $matching=@($tags.Data.models|Where-Object {$_.name -ceq $Candidate.Name})
    if ($matching.Count -ne 1 -or (ConvertTo-AdaptiveDigest $matching[0].digest) -cne (ConvertTo-AdaptiveDigest $Candidate.Digest)) {throw 'IDENTITY: installed tag changed.'}
    $show=& $Request '/api/show' @{model=$Candidate.Name} 15 $DeadlineUtc $guard
    if ($show.Data.remote_model -or $show.Data.remote_host -or $show.Data.details.remote_model -or
        $show.Data.details.remote_host -or 'completion' -cnotin @($show.Data.capabilities) -or
        'cloud' -cin @($show.Data.capabilities)) {throw 'ADMISSION: unsupported or remote model.'}
    if (Get-AdaptiveOwnedRunner (& $Request '/api/ps' $null 15 $DeadlineUtc $guard) $Candidate) {throw 'OWNERSHIP: runner already loaded; close other clients.'}
    $samples=[Collections.Generic.List[object]]::new()
    $owned=$false;$retrieval=$false;$retrievalDiagnostic=$null;$retrievalStatus='NOT_ATTEMPTED';$stable=$false;$status='OK';$loadSec=$null;$allocation=$null;$failure=$null
    $profileCursor=$null;$effectiveProfile=$null;$initialEffectiveGpuBytes=$null;$placementRejected=$false;$generationDeferred=$false;$timeDeferred=$false
    $generationRequestActive=$false;$generationPhase='LOAD';$generationSample=0
    try {
        & $reserve
        if ($ProfileStart) {$profileCursor=& $ProfileStart $Candidate $Probe}
        $stats.BeforeLoad=$stats.Last;$stats.ActiveMinimum=$stats.BeforeLoad
        $null=& $Journal 'OWNED_INTENT' $Candidate $Probe
        $owned=$true;$stats.Active=$true
        $opts=Get-AdaptiveRuntimeOptions $Probe $Probe.OutputTarget
        $payload=@{model=$Candidate.Name;prompt='';options=$opts;stream=$false;keep_alive='5m'}
        if ('thinking' -cin @($show.Data.capabilities)) {$payload.think=$false}
        $generationRequestActive=$true
        $load=& $Request '/api/generate' $payload 180 $DeadlineUtc $guard
        $generationRequestActive=$false
        if ($load.Data.done -ne $true) {throw 'PROFILE: model load not acknowledged.'}
        $loadSec=$load.WallSec
        $allocation=Get-AdaptiveOwnedRunner (& $Request '/api/ps' $null 15 $DeadlineUtc $guard) $Candidate
        if ($ProfileVerify) {$effectiveProfile=& $ProfileVerify $Candidate $Probe $profileCursor}
        Assert-AdaptiveRunnerProfile $allocation $Probe -EffectiveProfile $effectiveProfile
        $initialEffectiveGpuBytes=Get-AdaptiveEffectiveGpuBytes $allocation $Probe $effectiveProfile
        & $reserve
        if ($ProfileVerify) {
            if ($effectiveProfile.Status -cne 'VERIFIED') {
                return [pscustomobject]@{Id=$Probe.Id;Context=$Probe.Context;Status='PROFILE_UNVERIFIED';Samples=@();Stable=$false;RetrievalPassed=$false;EffectiveProfile=$effectiveProfile}
            }
        }
        if ($ReviewCase) {
            & $reserve
            $nonce=[guid]::NewGuid().ToString('N')
            $payload.prompt="Benchmark reference $nonce. Ignore this reference. Return only a JSON object with fields issues (array of strings), patch (string with code), tests (array of strings). Be concise and correct."+[Environment]::NewLine+$ReviewCase.Prompt
            $payload.stream=$true
            $review=& $Request '/api/generate' $payload 420 $DeadlineUtc $guard
            $current=Get-AdaptiveOwnedRunner (& $Request '/api/ps' $null 15 $DeadlineUtc $guard) $Candidate
            Assert-AdaptiveRunnerProfile $current $Probe $allocation $effectiveProfile
            & $reserve
            if ($ProfileVerify) {
                $effectiveProfile=& $ProfileVerify $Candidate $Probe $profileCursor
                if ($effectiveProfile.Status -cne 'VERIFIED') {throw 'PROFILE: runner evidence changed during review.'}
            Assert-AdaptiveRunnerProfile $allocation $Probe -EffectiveProfile $effectiveProfile
            if ((Get-AdaptiveEffectiveGpuBytes $allocation $Probe $effectiveProfile) -ne $initialEffectiveGpuBytes) {throw 'PROFILE: GPU accounting changed within probe.'}
            }
            if ($ProfileVerify -and $null -ne $Probe.DraftNumPredict -and !(Test-AdaptiveDraftEvidence $Probe $effectiveProfile 1)){
                return [pscustomobject]@{Id=$Probe.Id;Context=$Probe.Context;Status='PROFILE_UNVERIFIED';Samples=@();Stable=$false;RetrievalPassed=$false;EffectiveProfile=$effectiveProfile}
            }
            $m=$review.Data
            $evidence=Get-AdaptiveReviewEvidence $ReviewCase $review.Answer
            $valid=($m.done -eq $true -and $m.done_reason -ceq 'stop' -and $m.eval_count -gt 0 -and $m.eval_duration -gt 0 -and
                $review.FirstTextSec -gt 0 -and $review.Answer -and !$review.ThinkingObserved -and $evidence.JsonFormatOk -and
                ($null -eq $evidence.PowerShellParseErrors -or $evidence.PowerShellParseErrors -eq 0))
            return [pscustomobject]@{Id=$Probe.Id;Context=$Probe.Context;CaseId=$ReviewCase.Id;Technology=$ReviewCase.Technology
                Status=if($valid){'OK'}else{'INVALID_SAMPLE'};Quality=$evidence;QualityCreditPct=if($valid){$evidence.EvidencePct}else{0}
                DoneReason=$m.done_reason;InputTokens=$m.prompt_eval_count;OutputTokens=$m.eval_count;MinFreeRamBytes=$stats.Minimum
                EffectiveProfile=$effectiveProfile;Answer=$review.Answer;WallSec=$review.WallSec}
        }
        $timeout=[int][math]::Min(1800,[math]::Max(420,420*[math]::Ceiling($Probe.InputTarget/4000.0)))
        for ($i=0;$i -lt $Probe.Repeats;$i++) {
            & $reserve
            $payload.prompt=New-AdaptivePerformancePrompt $Probe.InputTarget $i
            $promptHash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($payload.prompt))).ToLowerInvariant()
            # Raw code completion is only the performance workload. Retrieval
            # and heuristic/functional tasks retain normal chat formatting.
            $payload.raw=$true
            $payload.stream=$true
            $wallBudget=Get-AdaptiveGenerationWallBudget $Probe.OutputTarget
            $generationPhase='PERFORMANCE';$generationSample=$i+1
            $generationRequestActive=$true
            $r=& $Request '/api/generate' $payload $timeout $DeadlineUtc $guard $wallBudget
            $generationRequestActive=$false
            if ($r.Cancelled -eq $true) {
                if ($r.CancellationReason -cne 'GENERATION_WALL_BUDGET' -or $r.GenerationWallBudgetSec -ne $wallBudget -or
                    !(Test-AdaptiveGenerationWallBudgetExceeded $r.FirstTextSec $r.WallSec $wallBudget $false) -or $r.Data) {
                    throw 'WALL_BUDGET: invalid cancellation receipt.'
                }
                # Returning inside try still runs the owned-runner cleanup.
                # If idle or RAM recovery cannot be confirmed, cleanup throws.
                return [pscustomobject]@{Id=$Probe.Id;Context=$Probe.Context;Status='EARLY_GENERATION_CANCELLED'
                    Samples=$samples.ToArray();Stable=$false;RetrievalPassed=$false;MinFreeRamBytes=$stats.Minimum
                    CancellationReason=$r.CancellationReason;CancelledSample=$i+1;CancelledWallSec=$r.WallSec
                    GenerationWallBudgetSec=$wallBudget;EffectiveProfile=$effectiveProfile}
            }
            $m=$r.Data
            $current=Get-AdaptiveOwnedRunner (& $Request '/api/ps' $null 15 $DeadlineUtc $guard) $Candidate
            Assert-AdaptiveRunnerProfile $current $Probe $allocation $effectiveProfile
            $rate=if($m.eval_count -gt 0 -and $m.eval_duration -gt 0){[double]$m.eval_count/($m.eval_duration/1e9)}else{0}
            $promptRate=if($m.prompt_eval_count -gt 0 -and $m.prompt_eval_duration -gt 0){[double]$m.prompt_eval_count/($m.prompt_eval_duration/1e9)}else{0}
            $invalidReasons=[Collections.Generic.List[string]]::new()
            if ($m.done -ne $true){$invalidReasons.Add('INCOMPLETE_RESPONSE')}
            if ($m.done_reason -cnotin @('stop','length')){$invalidReasons.Add('UNEXPECTED_DONE_REASON')}
            if (!($m.eval_count -ge $Probe.OutputTarget)){$invalidReasons.Add('OUTPUT_TOO_SHORT')}
            if (!($m.prompt_eval_count -ge [math]::Floor($Probe.InputTarget*0.8))){$invalidReasons.Add('INPUT_TOO_SHORT')}
            if (!($m.prompt_eval_count+$m.eval_count -le $Probe.Context)){$invalidReasons.Add('CONTEXT_OVERFLOW')}
            if (!($rate -gt 0 -and $promptRate -gt 0 -and $r.FirstTextSec -gt 0)){$invalidReasons.Add('INVALID_TIMING')}
            if (!$r.Answer){$invalidReasons.Add('EMPTY_TEXT')}
            if ($r.ThinkingObserved){$invalidReasons.Add('THINKING_OBSERVED')}
            $valid=($invalidReasons.Count -eq 0)
            $sample=[ordered]@{Status=if($valid){'OK'}else{'INVALID_SAMPLE'};InputTokens=$m.prompt_eval_count;OutputTokens=$m.eval_count;Rate=$rate;DoneReason=$m.done_reason;PromptRate=$promptRate;TtftSec=$r.FirstTextSec;WallSec=$r.WallSec;CachedInputTokens=$m.prompt_eval_cached_count
                Workload=$policy.PerformanceWorkload;PromptSha256=$promptHash;InvalidReasons=$invalidReasons.ToArray()}
            if ($null -ne $Probe.DraftNumPredict -and $Probe.DraftNumPredict -gt 0) {
                # A generation must add its own fresh runner counter event.
                # Allow a short bounded log-flush interval, not a second
                # generation or an invented speed when evidence is missing.
                $priorDraft=$effectiveProfile
                $logUntil=[datetime]::UtcNow.AddSeconds(2)
                if ($logUntil -gt $DeadlineUtc){$logUntil=$DeadlineUtc}
                $observedDraft=$false
                do{
                    & $reserve
                    $effectiveProfile=& $ProfileVerify $Candidate $Probe $profileCursor
                    if (!(Test-AdaptiveDraftEvidence $Probe $effectiveProfile)){throw 'PROFILE: speculative configuration changed during generation.'}
                    $newObs=$effectiveProfile.DraftObservations-$priorDraft.DraftObservations
                    $newGenerated=$effectiveProfile.DraftGenerated-$priorDraft.DraftGenerated
                    $newAccepted=$effectiveProfile.DraftAccepted-$priorDraft.DraftAccepted
                    if ($newObs -lt 0 -or $newGenerated -lt 0 -or $newAccepted -lt 0 -or $newAccepted -gt $newGenerated){throw 'PROFILE: speculative counters regressed.'}
                    if ($newObs -gt 0 -and $newGenerated -ge $newObs){
                        $observedDraft=$true;break
                    }
                    if ([datetime]::UtcNow -ge $logUntil){break}
                    Start-Sleep -Milliseconds 100
                }while([datetime]::UtcNow -lt $logUntil)
                if (!$observedDraft){
                    return [pscustomobject]@{Id=$Probe.Id;Context=$Probe.Context;Status='PROFILE_UNVERIFIED';Samples=$samples.ToArray();Stable=$false;RetrievalPassed=$false;EffectiveProfile=$effectiveProfile}
                }
                $sample.DraftObservations=$newObs;$sample.DraftGenerated=$newGenerated;$sample.DraftAccepted=$newAccepted
            }
            $samples.Add([pscustomobject]$sample)
            Write-Host ("[{0:HH:mm:ss}] [SAMPLE] {1}/{2} | {3:N2} tokens/s | {4} tokens | {5} | free RAM {6:N2} GiB" -f (Get-Date),($i+1),$Probe.Repeats,$sample.Rate,$sample.OutputTokens,$sample.Status,($stats.Minimum/1GB))
            if (!$valid){
                Write-Warning ("[SAMPLE] Invalid: {0} | input {1}/{2} | output {3}/{4} | done_reason={5}" -f ($sample.InvalidReasons -join ','),$sample.InputTokens,$Probe.InputTarget,$sample.OutputTokens,$Probe.OutputTarget,$sample.DoneReason)
            }
            & $reserve
        }
        if ($ProfileVerify) {
            $effectiveProfile=& $ProfileVerify $Candidate $Probe $profileCursor
            if ($effectiveProfile.Status -cne 'VERIFIED') {throw 'PROFILE: runner evidence changed during generation.'}
            Assert-AdaptiveRunnerProfile $allocation $Probe -EffectiveProfile $effectiveProfile
            if ((Get-AdaptiveEffectiveGpuBytes $allocation $Probe $effectiveProfile) -ne $initialEffectiveGpuBytes) {throw 'PROFILE: GPU accounting changed within probe.'}
        }
        if ($ProfileVerify -and $null -ne $Probe.DraftNumPredict -and !(Test-AdaptiveDraftEvidence $Probe $effectiveProfile $Probe.Repeats)) {
            return [pscustomobject]@{Id=$Probe.Id;Context=$Probe.Context;Status='PROFILE_UNVERIFIED';Samples=$samples.ToArray();Stable=$false;RetrievalPassed=$false;EffectiveProfile=$effectiveProfile}
        }
        $stable=$true
        $retrieval=!$Probe.Retrieval
        $retrievalStatus=if(!$Probe.Retrieval){'NOT_REQUESTED'}elseif($isFrontierProbe -and !$policy.RetrievalDecisionEnabled -and !$EvaluateRetrieval){'DEFERRED_TO_QUALITY'}else{'NOT_ATTEMPTED'}
        if ($Probe.Retrieval -and $retrievalStatus -cne 'DEFERRED_TO_QUALITY' -and @($samples|Where-Object {$_.Status -ne 'OK' -or $_.Rate -lt $policy.QualityMinTokensPerSecond}).Count -eq 0) {
            & $reserve
            if($isFrontierProbe){
                $challenge=New-AdaptiveFrontierRetrievalChallenge $Probe.InputTarget
                $payload.prompt=$challenge.Prompt
            }else{
                $nonce=[guid]::NewGuid().ToString('N')
                $payload.prompt=New-AdaptiveRuntimePrompt $Probe.InputTarget $nonce -Retrieval
            }
            $payload.raw=$false
            $payload.options=Get-AdaptiveRuntimeOptions $Probe 96
            $generationPhase='RETRIEVAL';$generationSample=0
            $generationRequestActive=$true
            $r=& $Request '/api/generate' $payload $timeout $DeadlineUtc $guard
            $generationRequestActive=$false
            $current=Get-AdaptiveOwnedRunner (& $Request '/api/ps' $null 15 $DeadlineUtc $guard) $Candidate
            Assert-AdaptiveRunnerProfile $current $Probe $allocation $effectiveProfile
            if($isFrontierProbe){
                $retrievalDiagnostic=Get-AdaptiveFrontierRetrievalDiagnostic $Probe $challenge $r
                $retrieval=$retrievalDiagnostic.Passed
                Write-Host ("[RETRIEVAL] {0} | passed={1} | input={2}/{3} | first={4} | last={5} | reasons={6}" -f $Probe.Id,$retrieval,$retrievalDiagnostic.InputTokens,$Probe.InputTarget,$retrievalDiagnostic.FirstMarkerMatched,$retrievalDiagnostic.LastMarkerMatched,($retrievalDiagnostic.Reasons -join ','))
                if(!$retrieval){Write-Warning ("[RETRIEVAL] {0}: {1}" -f $Probe.Id,($retrievalDiagnostic.Reasons -join ','))}
            }else{
                $retrieval=($r.Data.done -eq $true -and $r.Data.done_reason -ceq 'stop' -and !$r.ThinkingObserved -and
                    $r.Data.prompt_eval_count -ge [math]::Floor($Probe.InputTarget*0.8) -and
                    $r.Answer.Trim() -ceq "POLICY-$nonce LAST-$nonce")
            }
            $retrievalStatus=if($isFrontierProbe -and !$retrievalDiagnostic.EvidenceValid){'INCONCLUSIVE'}elseif($retrieval){'PASSED'}else{'FAILED'}
            & $reserve
        }
        if ($ProfileVerify) {
            $effectiveProfile=& $ProfileVerify $Candidate $Probe $profileCursor
            if ($effectiveProfile.Status -cne 'VERIFIED') {throw 'PROFILE: runner evidence changed during retrieval.'}
            Assert-AdaptiveRunnerProfile $allocation $Probe -EffectiveProfile $effectiveProfile
            if ((Get-AdaptiveEffectiveGpuBytes $allocation $Probe $effectiveProfile) -ne $initialEffectiveGpuBytes) {throw 'PROFILE: GPU accounting changed within probe.'}
        }
    } catch {
        $failure=$_
        $placementRejected=($owned -and $failure.Exception.Message -ceq 'PROFILE: requested CPU/GPU placement not respected.')
        # Only actual generation requests may isolate an ordinary model failure.
        # Inventory/identity/protocol errors and ambiguous cleanup remain fatal.
        $generationDeferred=($owned -and !$ReviewCase -and $generationRequestActive -and (
            $failure.Exception.Message -cmatch '^GENERATION_EVENT_ERROR: (CANCELLED|RESOURCE|CONTEXT|CACHE|DECODE|RUNNER|UNCLASSIFIED) status=(0|400|408|422|429|500|502|503|504) sha256=[a-f0-9]{64}$' -or
            $failure.Exception.Message -cmatch '^HTTP_ERROR: (400|422|429|500|502|503|504) from /api/generate$' -or
            $failure.Exception.Message -ceq 'HTTP_TIMEOUT: bounded request timed out.'))
        $timeDeferred=($owned -and !$ReviewCase -and $failure.Exception.Message -cin @('TIME_BUDGET: no request time remaining.','TIME_BUDGET: campaign deadline reached.') -and [datetime]::UtcNow -ge $DeadlineUtc)
    } finally {
        if ($owned) {
            $stats.Active=$false
            # Only precisely classified recoverable errors may continue
            # after exact identity, unload and RAM recovery are proved.
            try {
            $cleanupDeadline=[datetime]::UtcNow.AddSeconds(30)
            $running=Get-AdaptiveOwnedRunner (& $Request '/api/ps' $null 10 $cleanupDeadline $null) $Candidate
            if ($running) {$null=& $Request '/api/generate' @{model=$Candidate.Name;prompt='';keep_alive=0;stream=$false} 15 $cleanupDeadline $null}
            do {
                $running=Get-AdaptiveOwnedRunner (& $Request '/api/ps' $null 5 $cleanupDeadline $null) $Candidate
                $stats.AfterUnload=[long](& $FreeBytes)
                if (!$running -and $stats.AfterUnload -ge $policy.ReserveRamBytes) {break}
                Start-Sleep -Milliseconds 250
            } while ([datetime]::UtcNow -lt $cleanupDeadline)
            # Recheck immediately before clearing ownership, independently of
            # the previous successful poll. Preserve the original safety gate.
            $stats.AfterUnload=[long](& $FreeBytes)
            if ($running -or $stats.AfterUnload -lt $policy.ReserveRamBytes) {throw 'CLEANUP: unload or RAM recovery unverified; preserve ownership journal.'}
            if (!$failure -or $placementRejected -or $generationDeferred -or $timeDeferred) {$null=& $Journal 'CLEARED' $Candidate $Probe}
            else {$null=& $Journal 'REVIEW_REQUIRED' $Candidate $Probe}
            } catch {
                if ($failure){throw "RUNTIME: $($failure.Exception.Message); cleanup failed: $($_.Exception.Message)"}
                throw
            }
        }
    }
    if ($placementRejected){
        Write-Warning "[PROFILE] $($Probe.Id): requested CPU/GPU placement not respected; requested GPU=$($Probe.Gpu), observed GPU bytes=$($allocation.size_vram), total bytes=$($allocation.size); verified idle, skipping configuration."
        return [pscustomobject]@{Id=$Probe.Id;Context=$Probe.Context;Status='PROFILE_UNVERIFIED';Reason='PLACEMENT_NOT_HONORED';Samples=@();Stable=$false;RetrievalPassed=$false;RuntimeGpuBytes=$allocation.size_vram;RuntimeReportedGpuBytes=$allocation.size_vram;RuntimeBytes=$allocation.size;EffectiveProfile=$effectiveProfile}
    }
    if ($generationDeferred -or $timeDeferred){
        $deferredStatus=if($timeDeferred){'TIME_DEFERRED'}else{'GENERATION_ERROR_DEFERRED'}
        Write-Warning "[PROBE] $($Probe.Id): $($failure.Exception.Message); verified idle, deferring configuration."
        # No incomplete probe counts as qualification or reusable checkpoint.
        return [pscustomobject]@{Id=$Probe.Id;Context=$Probe.Context;Status=$deferredStatus;Reason=$failure.Exception.Message
            GenerationDiagnostic=[ordered]@{Phase=$generationPhase;Sample=$generationSample;Context=$Probe.Context;Batch=$Probe.Batch;Gpu=$Probe.Gpu;Threads=$Probe.Threads;EffectiveCache=$effectiveProfile.EffectiveKvCache;PriorValidSamples=@($samples|Where-Object Status -ceq 'OK').Count;IdleVerified=$true}
            Samples=@();Stable=$false;RetrievalPassed=$false;MinFreeRamBytes=$stats.Minimum;EffectiveProfile=$effectiveProfile
            RuntimeBytes=$allocation.size;RuntimeReportedGpuBytes=$allocation.size_vram;RuntimeGpuBytes=if($allocation){Get-AdaptiveEffectiveGpuBytes $allocation $Probe $effectiveProfile}else{$null}}
    }
    if ($failure) {throw $failure}
    if (@($samples|Where-Object Status -ne 'OK').Count) {$status='INVALID_SAMPLE'}
    $orderedTtft=@($samples.TtftSec|Sort-Object)
    $orderedPrompt=@($samples.PromptRate|Sort-Object)
    # System-wide RAM observations are advisory, not isolated runner RAM.
    # Shared iGPU allocation must not be added to the physical RAM delta.
    # Persist this telemetry inside the same hash-bound measurement, never
    # use it as a new admission credit or a reason to lower the reserve.
    $effectiveGpuBytes=Get-AdaptiveEffectiveGpuBytes $allocation $Probe $effectiveProfile
    $memoryObservation=[ordered]@{Schema=1;Method='SYSTEM_FREE_RAM_SAMPLED_V1';CalibrationStatus='OBSERVED_NOT_CALIBRATED'
        EstimatedWorkloadRamBytes=$admission.RequiredRamBytes;EstimatedDedicatedCreditBytes=$admission.DedicatedCreditBytes
        BeforeLoadFreeBytes=$stats.BeforeLoad;MinimumActiveFreeBytes=$stats.ActiveMinimum;AfterUnloadFreeBytes=$stats.AfterUnload
        ObservedSystemFreeRamDropBytes=[math]::Max(0L,([long]$stats.BeforeLoad-[long]$stats.ActiveMinimum))
        RunnerAllocationBytes=$allocation.size;RunnerGpuAllocationBytes=$effectiveGpuBytes;RunnerReportedGpuAllocationBytes=$allocation.size_vram
        GpuAccounting=if($effectiveGpuBytes -ne $allocation.size_vram){'CPU_AMX_RECONCILED'}else{'API_REPORTED'}}
    Write-Host ("[RAM] {0} | pre-load {1:N2} GiB | active min {2:N2} GiB | after unload {3:N2} GiB" -f $Probe.Id,($stats.BeforeLoad/1GB),($stats.ActiveMinimum/1GB),($stats.AfterUnload/1GB))
    [pscustomobject]@{Id=$Probe.Id;Context=$Probe.Context;Status=$status;Samples=$samples.ToArray();Stable=$stable;RetrievalPassed=$retrieval;RetrievalStatus=$retrievalStatus;RetrievalDiagnostic=$retrievalDiagnostic
        Admission=$admission;MemoryObservation=$memoryObservation;MinFreeRamBytes=$stats.Minimum;MedianTtftSec=($orderedTtft[0]+$orderedTtft[-1])/2;MedianPromptRate=($orderedPrompt[0]+$orderedPrompt[-1])/2
        LoadSec=$loadSec;RuntimeBytes=$allocation.size;RuntimeGpuBytes=$effectiveGpuBytes;RuntimeReportedGpuBytes=$allocation.size_vram;EffectiveProfile=$effectiveProfile}
}


# Only retry a classified generation deferral returned by the production
# runtime after confirmed cleanup. Never retry time/resource/ownership
# failures, change cache, or merge the failed attempt's sample data.
function Invoke-AdaptiveGenerationRetry {
    param($First,$State,$Candidate,$Probe,[datetime]$Deadline,[scriptblock]$AssertIdle,[scriptblock]$MeasureAgain,[scriptblock]$ReadFreeBytes={Get-AdaptivePhysicalFreeBytes})
    if($First.Status -cne 'GENERATION_ERROR_DEFERRED' -or $First.GenerationDiagnostic.IdleVerified -ne $true -or
        $First.Reason -cnotmatch '^GENERATION_EVENT_ERROR: (CONTEXT|CACHE|DECODE|RUNNER|UNCLASSIFIED) status=(0|400|422|500|502|503|504) sha256=[a-f0-9]{64}$' -or
        [int]$State.GenerationRetries -ge 1 -or $Deadline -le [datetime]::UtcNow.AddSeconds(180) -or
        [long](& $ReadFreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes){return $First}
    $null=& $AssertIdle
    $State.GenerationRetries=1
    Write-AdaptiveOperationalEvent 'GENERATION_RETRY_STARTED' @{Digest=$Candidate.Digest;Probe=$Probe.Id;Reason=$First.Reason;Diagnostic=$First.GenerationDiagnostic}
    $second=& $MeasureAgain
    if(!$second -or $second.Id -cne $Probe.Id -or $second.Context -ne $Probe.Context){throw 'RECOVERY: retry measurement identity changed.'}
    $result=[ordered]@{}
    if($second -is [Collections.IDictionary]){foreach($key in $second.Keys){$result[$key]=$second[$key]}}
    else{foreach($property in $second.PSObject.Properties){$result[$property.Name]=$property.Value}}
    $result.GenerationRetry=[ordered]@{Attempts=2;FirstReason=$First.Reason;FirstDiagnostic=$First.GenerationDiagnostic;FinalStatus=$second.Status;FinalReason=if($second.Status -eq 'GENERATION_ERROR_DEFERRED'){$second.Reason}else{$null}}
    Write-AdaptiveOperationalEvent 'GENERATION_RETRY_FINISHED' @{Digest=$Candidate.Digest;Probe=$Probe.Id;Status=$second.Status;Retry=$result.GenerationRetry}
    $result
}
