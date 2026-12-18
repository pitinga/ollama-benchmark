#requires -Version 7.2
# Pure model-level ladder orchestration. Injected measurement service must
# enforce exact digest/options, resource admission, deadline, ownership,
# checkpoints and cancellation. No generated code executes in this module.
function New-AdaptiveProbe {
    param([string]$Id,[int]$Gpu,[int]$Threads,[int]$Context,[int]$Batch=0,$UseMMap=$null,$DraftNumPredict=$null,$ExternalDraft=$null,[switch]$Frontier)
    $fp=if($Frontier){Get-AdaptiveFrontierPolicy}
    if($Frontier -and $Context -notin $fp.Contexts){throw 'POLICY: unexpected frontier probe context.'}
    $screen=(!$Frontier -and $Context -eq (Get-AdaptivePolicy).LegacyReviewContext)
    $probe=[ordered]@{
        Id=$Id;Gpu=$Gpu;Threads=$Threads;Context=$Context;Batch=$Batch
        Kind=if($screen){'Screen'}else{'Context'}
        InputTarget=if($Frontier){[int][math]::Floor($Context*$fp.PromptFraction)}elseif($screen){512}else{[int][math]::Floor($Context*0.65)}
        OutputTarget=if($Frontier){$fp.OutputTokens}elseif($screen){64}else{192}
        Repeats=if($Frontier){$fp.Repeats}else{2};Retrieval=(!$screen);Thinking=$false
    }
    if($Frontier){$probe.PolicySha256=$fp.PolicySha256}
    if ($null -ne $UseMMap) {
        if ($UseMMap -isnot [bool]) {throw 'PROFILE: invalid mmap probe option.'}
        $probe.UseMMap=$UseMMap
    }
    if ($null -ne $DraftNumPredict) {
        if (($DraftNumPredict -isnot [int] -and $DraftNumPredict -isnot [long]) -or $DraftNumPredict -notin @(0,2,4,8)){throw 'PROFILE: invalid draft probe option.'}
        $probe.DraftNumPredict=[int]$DraftNumPredict
    }
    if ($ExternalDraft){
        if ($null -eq $DraftNumPredict -or $ExternalDraft.Kind -cnotin @('EXTERNAL_STANDARD','EXTERNAL_EAGLE3') -or
            $ExternalDraft.TargetDigest -cnotmatch '^[a-f0-9]{64}$' -or $ExternalDraft.DraftDigest -cnotmatch '^[a-f0-9]{64}$' -or
            $ExternalDraft.TargetDigest -ceq $ExternalDraft.DraftDigest){throw 'PROFILE: invalid external draft identity.'}
        $probe.DraftKind=$ExternalDraft.Kind;$probe.TargetBlobDigest=$ExternalDraft.TargetDigest;$probe.DraftBlobDigest=$ExternalDraft.DraftDigest
    }
    [pscustomobject]$probe
}
function Get-AdaptiveContextDecision {
    param([Parameter(Mandatory)]$Probe,[Parameter(Mandatory)]$Measurement)
    $isFrontierProbe=[bool]$Probe.PolicySha256
    if($isFrontierProbe -and $Probe.PolicySha256 -cne (Get-AdaptiveFrontierPolicy).PolicySha256){throw 'POLICY: probe identity mismatch.'}
    $decisionPolicy=Get-AdaptivePolicy -Frontier:$isFrontierProbe
    $samples=@($Measurement.Samples)
    $valid=$Measurement.Status -ceq 'OK' -and $Measurement.Id -ceq $Probe.Id -and
        $Measurement.Context -eq $Probe.Context -and $Measurement.Stable -eq $true -and $samples.Count -ge $Probe.Repeats
    foreach ($sample in $samples) {
        if($isFrontierProbe){
            # Independently reject malformed or over-context counters on replay.
            $inputCount=$sample.InputTokens;$outputCount=$sample.OutputTokens
            if(($inputCount -isnot [int] -and $inputCount -isnot [long]) -or
                ($outputCount -isnot [int] -and $outputCount -isnot [long]) -or
                $inputCount -lt 0 -or $outputCount -lt 0 -or
                $inputCount -gt $Probe.Context -or $outputCount -gt ($Probe.Context-$inputCount) -or
                ($sample.Rate -isnot [int] -and $sample.Rate -isnot [long] -and $sample.Rate -isnot [double] -and
                 $sample.Rate -isnot [single] -and $sample.Rate -isnot [decimal])){$valid=$false;continue}
        }
        if ($sample.Status -cne 'OK' -or $sample.InputTokens -lt [math]::Floor($Probe.InputTarget*0.8) -or
            $sample.OutputTokens -lt $Probe.OutputTarget -or $sample.DoneReason -cnotin @('stop','length')) {$valid=$false}
        if ($Probe.DraftNumPredict -gt 0 -and ($null -eq $sample.DraftObservations -or $sample.DraftObservations -lt 1 -or
            $null -eq $sample.DraftGenerated -or $sample.DraftGenerated -lt $sample.DraftObservations -or
            $null -eq $sample.DraftAccepted -or $sample.DraftAccepted -lt 0 -or $sample.DraftAccepted -gt $sample.DraftGenerated)){$valid=$false}
    }
    if ($null -ne $Probe.UseMMap -and ($Measurement.EffectiveProfile.Status -cne 'VERIFIED' -or
        $Measurement.EffectiveProfile.MMapEnabled -isnot [bool] -or $Measurement.EffectiveProfile.MMapEnabled -ne $Probe.UseMMap)) {$valid=$false}
    if ($null -ne $Probe.DraftNumPredict -and !(Test-AdaptiveDraftEvidence $Probe $Measurement.EffectiveProfile $Probe.Repeats)){$valid=$false}
    if ($Probe.DraftNumPredict -gt 0 -and $valid){
        foreach($counter in @('DraftObservations','DraftGenerated','DraftAccepted')){
            if (($samples|ForEach-Object {$_.$counter}|Measure-Object -Sum).Sum -gt $Measurement.EffectiveProfile.$counter){$valid=$false}
        }
    }
    if($isFrontierProbe -and !$valid){
        return [ordered]@{Status='UNCONFIRMED';ValidSamples=0;MinimumRate=$null;MaximumRate=$null;Prune=$false;QualityEligible=$false
            RateEvidenceValid=$false;ContextEvidenceValid=$false;ContextQualified=$false;RetrievalStatus='UNCONFIRMED';RetrievalPassed=$false}
    }
    $retrieval=(!$Probe.Retrieval -or $Measurement.RetrievalPassed -eq $true)
    $retrievalGate=(!$decisionPolicy.RetrievalDecisionEnabled -or $retrieval)
    $d=Get-AdaptiveRateDecision -Samples $samples -ScreeningComplete -RepresentativeContext:$valid -RetrievalPassed:$retrievalGate -Stable:$valid -ContextTokens $Probe.Context -Frontier:$isFrontierProbe
    $d.RateEvidenceValid=[bool]($valid -and $d.ValidSamples -eq $samples.Count)
    $d.ContextEvidenceValid=[bool]($d.RateEvidenceValid -and $retrievalGate)
    if($isFrontierProbe){
        $d.RetrievalStatus=if($Measurement.RetrievalStatus){$Measurement.RetrievalStatus}elseif($retrieval){'PASSED'}else{'FAILED'}
        $d.RetrievalPassed=[bool]$retrieval
    }
    $d.ContextQualified=[bool]($d.ContextEvidenceValid -and $d.MinimumRate -ge $decisionPolicy.QualityMinTokensPerSecond)
    $d.QualityEligible=[bool]($d.QualityEligible -and $d.ContextQualified)
    if (!$d.RateEvidenceValid) {$d.Prune=$false;$d.Status='UNCONFIRMED'}
    $d
}
function Invoke-AdaptiveRungProbe {
    param($Candidate,$Probe,[scriptblock]$Measure)
    $m=& $Measure $Candidate $Probe
    if ($null -eq $m -or $m.Id -cne $Probe.Id -or $m.Context -ne $Probe.Context) {throw 'Measurement identity mismatch.'}
    [pscustomobject]@{Probe=$Probe;Measurement=$m;Decision=(Get-AdaptiveContextDecision $Probe $m)}
}
function Get-AdaptiveRungBest {
    param([object[]]$Rows)
    # Prefer a workload that passes the applicable policy, then the greatest confirmed minimum
    # generation speed; failed measurements never replace a valid baseline.
    $Rows|Sort-Object -Property @{Expression={[int]$_.Decision.ContextEvidenceValid};Descending=$true},
        @{Expression={[int]$_.Decision.RateEvidenceValid};Descending=$true},
        @{Expression={if($_.Decision.RateEvidenceValid){$_.Decision.MinimumRate}else{-1}};Descending=$true},
        @{Expression={$_.Probe.Id};Descending=$false}|Select-Object -First 1
}
function Get-AdaptiveMarginalObservation {
    param($Baseline,$Trial,[string]$LeverGroup)
    $policy=Get-AdaptivePolicy -Frontier:([bool]$Baseline.Probe.PolicySha256)
    if (!$Baseline.Decision.ContextQualified -or !$Trial.Decision.ContextEvidenceValid -or
        $Baseline.Decision.MinimumRate -lt ($policy.QualityMinTokensPerSecond*(1+$policy.MarginalGainFraction)) -or
        $Baseline.Probe.Context -ne $Trial.Probe.Context) {return $null}
    # Never transfer evidence across changes to a different lever, context,
    # or noisy sample. This is speed-oriented search prioritization, not
    # proof that an unmeasured configuration is dominated.
    $fields=switch ($LeverGroup) {
        'gpu' {@('Threads','Batch','UseMMap')}
        'threads' {@('Gpu','Batch','UseMMap')}
        'batch' {@('Gpu','Threads','UseMMap')}
        default {return $null}
    }
    foreach ($field in $fields) {if ($Baseline.Probe.$field -ne $Trial.Probe.$field) {return $null}}
    foreach ($d in @($Baseline.Decision,$Trial.Decision)) {
        if ($d.MinimumRate -le 0 -or ($d.MaximumRate/$d.MinimumRate-1) -gt $policy.MarginalGainFraction) {return $null}
    }
    $baseRam=$Baseline.Measurement.MinFreeRamBytes;$trialRam=$Trial.Measurement.MinFreeRamBytes
    # Resource or latency improvement may still matter. Do not count trials
    # with missing comparable resource metrics toward marginal pruning.
    if ($null -eq $baseRam -or $null -eq $trialRam -or $baseRam -lt 0 -or $trialRam -lt 0) {return $null}
    # TTFT is telemetry only; never drive a search or a tie-break with it.
    $basePrompt=$Baseline.Measurement.MedianPromptRate;$trialPrompt=$Trial.Measurement.MedianPromptRate
    if ($basePrompt -le 0 -or $trialPrompt -le 0) {return $null}
    $values=@($baseRam,$trialRam,$basePrompt,$trialPrompt)
    foreach ($v in $values) {if (![double]::IsFinite([double]$v)) {return $null}}
    $gain=$Trial.Decision.MinimumRate/$Baseline.Decision.MinimumRate-1
    $benefit=($trialRam -gt $baseRam -or $trialPrompt -gt $basePrompt*(1+$policy.MarginalGainFraction))
    [pscustomobject]@{Key=("$LeverGroup/"+(($fields|ForEach-Object {$Baseline.Probe.$_}) -join '/'));Gain=$gain
        Stagnant=($gain -lt $policy.MarginalGainFraction -and !$benefit)}
}
function Select-AdaptiveResourceAwareBest {
    param([object[]]$Rows)
    $best=Get-AdaptiveRungBest $Rows
    if (!$best.Decision.ContextQualified) {return $best}
    $policy=Get-AdaptivePolicy -Frontier:([bool]$best.Probe.PolicySha256)
    $equivalent=@($Rows|Where-Object {$_.Decision.ContextQualified -and
        $_.Decision.MinimumRate -ge $best.Decision.MinimumRate*(1-$policy.MarginalGainFraction)})
    if (@($equivalent|Where-Object {$null -eq $_.Measurement.MinFreeRamBytes -or $_.Measurement.MinFreeRamBytes -lt 0}).Count) {return $best}
    $equivalent|Sort-Object @{Expression={$_.Measurement.MinFreeRamBytes};Descending=$true},
        @{Expression={$_.Decision.MinimumRate};Descending=$true},@{Expression={$_.Probe.Id}}|Select-Object -First 1
}
function Invoke-AdaptiveModelQualification {
    param(
        [Parameter(Mandatory)]$Candidate,
        [Parameter(Mandatory)][int]$LogicalCpus,
        [Parameter(Mandatory)][scriptblock]$Measure,
        [switch]$GpuAvailable,[switch]$EnableVerifiedMMap,[switch]$EnableVerifiedDraft,[switch]$ScreenOnly,[switch]$Frontier
    )
    $policy=Get-AdaptivePolicy -Frontier:$Frontier
    $fp=if($Frontier){Get-AdaptiveFrontierPolicy}
    $firstContext=if($Frontier){$fp.MinimumContext}else{$policy.ContextSteps[0]}
    $contexts=if($Frontier){$fp.Contexts}else{$policy.ContextSteps}
    $floor=if($Frontier){$fp.MinimumRate}else{$policy.PruneBelowTokensPerSecond}
    $qualityMinimum=if($Frontier){$fp.MinimumContext}else{$policy.FunctionalMinContext}
    $maxContext=[int]$Candidate.MaxContext
    $initial=@(Get-AdaptiveInitialConfigurations $LogicalCpus $maxContext -GpuAvailable:$GpuAvailable -InitialContext $firstContext)
    if($Frontier -and $maxContext -lt $firstContext){$initial=@()}
    $all=[System.Collections.Generic.List[object]]::new()
    $result=[ordered]@{Name=$Candidate.Name;Digest=$Candidate.Digest;Status='UNSUPPORTED_PROFILE';StopReason=if($Frontier){'NO_SUPPORTED_MINIMUM_CONTEXT'}else{'NO_SUPPORTED_2K_CONTEXT'};Prune=$false;MinimumRate=$null;MaximumRate=$null;QualityEligible=$false;QualityContext=$null;QualitySettings=$null;MaximumQualifiedContext=$null;Screen=$null;ContextResults=@();Probes=@();Measurements=@()}
    if($Frontier){$result.Methodology=$fp.Methodology;$result.PolicySha256=$fp.PolicySha256}
    if (!$initial.Count) {return $result}
    $previous=$null
    $draftBaseline=if($EnableVerifiedDraft){0}else{$null}
    $externalDraft=$null
    if ($EnableVerifiedDraft -and $Candidate.DraftCapability.LocalDraftVerified -eq $true -and
        $Candidate.DraftCapability.Kind -cin @('EXTERNAL_STANDARD','EXTERNAL_EAGLE3')){
        $externalDraft=$Candidate.DraftCapability.Pair.Evidence
    }
    $draftCapable=($EnableVerifiedDraft -and $Candidate.DraftCapability.LocalDraftVerified -eq $true -and
        ($Candidate.DraftCapability.Kind -ceq 'EMBEDDED_MTP' -or $null -ne $externalDraft))
    foreach ($ctx in $contexts) {
        if ($ctx -gt $maxContext) {$result.StopReason='MODEL_CONTEXT_LIMIT';break}
        $rungDraftCapable=$draftCapable -and (!$externalDraft -or $ctx -le $externalDraft.MaximumContext)
        $ordinaryLimit=$policy.RungTuningMaxAlternatives-$(if($rungDraftCapable){3}else{0})
        $rows=[System.Collections.Generic.List[object]]::new()
        $seen=[System.Collections.Generic.HashSet[string]]::new()
        $seeds=if ($ctx -eq $firstContext) {$initial}else{@($previous.Probe)}
        # Phase A requires one verified repeated pass. Full Phase B retains
        # the applicable optimization alternatives; a cut still requires
        # exhausting the bounded search with valid low evidence.
        $screenWinner=$null
        foreach ($seed in $seeds) {
            $id=if($ctx -eq $firstContext){$seed.Id}else{"context-$ctx"}
            $probe=New-AdaptiveProbe $id $seed.Gpu $seed.Threads $ctx $seed.Batch $seed.UseMMap $draftBaseline $externalDraft -Frontier:$Frontier
            $null=$seen.Add("$($probe.Gpu)/$($probe.Threads)/$($probe.Batch)/$($probe.UseMMap)")
            $row=Invoke-AdaptiveRungProbe $Candidate $probe $Measure
            $rows.Add($row);$all.Add($row)
            if($Frontier -and $ScreenOnly -and $row.Decision.ContextQualified -and $row.Measurement.EffectiveProfile.Status -ceq 'VERIFIED' -and $row.Measurement.EffectiveProfile.EffectiveKvCache -ceq $fp.InitialCache -and $row.Measurement.EffectiveProfile.FlashAttention -eq $true){$screenWinner=$row;break}
            if ($row.Measurement.Status -ceq 'GENERATION_ERROR_DEFERRED'){break}
            if ($probe.Gpu -eq -1 -and $row.Decision.RateEvidenceValid -and $null -ne $row.Measurement.RuntimeGpuBytes -and
                $row.Measurement.RuntimeGpuBytes -eq 0){$GpuAvailable=$false}
        }
        $attempts=0
        $stagnation=@{}
        $skipped=[System.Collections.Generic.List[object]]::new()
        # Bounded coordinate search, independent at every rung including 2K.
        # Each lever changes one setting around the current best measurement.
        # At a proven sub-floor higher rung, do not spend more work; at 2K
        # allow up to two confirmation/rescue probes before branch pruning.
        $levers=@('threads-auto','gpu-hybrid-mid','threads-alternate','gpu-auto','gpu-cpu','gpu-hybrid-high','batch-256','batch-512')
        if ($EnableVerifiedMMap) {$levers=@('threads-auto','gpu-hybrid-mid','mmap-toggle','threads-alternate','gpu-auto','gpu-cpu','gpu-hybrid-high','batch-256','batch-512')}
        foreach ($lever in $levers) {
            if($screenWinner){break}
            if (@($rows|Where-Object {$_.Measurement.Status -cin @('TIME_DEFERRED','GENERATION_ERROR_DEFERRED')}).Count){break}
            if (!$GpuAvailable -and $lever -in @('gpu-hybrid-mid','gpu-hybrid-high','gpu-auto')){continue}
            $validRows=@($rows|Where-Object {$_.Decision.RateEvidenceValid})
            $highest=if($validRows.Count){($validRows|ForEach-Object {$_.Decision.MaximumRate}|Measure-Object -Maximum).Maximum}else{$null}
            $confirmedLow=($validRows.Count -eq $rows.Count -and $null -ne $highest -and $highest -lt $floor)
            # The new floor requires the applicable bounded search, not
            # the legacy two-alternative rescue cutoff.
            if (!$Frontier -and $confirmedLow -and ($ctx -ne $firstContext -or $attempts -ge $policy.BelowFloorConfirmationMaxAlternatives)) {break}
            if ($attempts -ge $ordinaryLimit) {break}
            $best=Get-AdaptiveRungBest $rows.ToArray()
            $g=$best.Probe.Gpu;$threads=$best.Probe.Threads;$batch=$best.Probe.Batch;$mmap=$best.Probe.UseMMap
            $group=($lever -split '-')[0]
            $key=switch ($group) {
                'gpu' {"gpu/$threads/$batch/$mmap"}
                'threads' {"threads/$g/$batch/$mmap"}
                'batch' {"batch/$g/$threads/$mmap"}
                'mmap' {"mmap/$g/$threads/$batch"}
            }
            if ($best.Decision.ContextQualified -and $best.Decision.MinimumRate -ge ($policy.QualityMinTokensPerSecond*(1+$policy.MarginalGainFraction)) -and
                $stagnation[$key] -ge $policy.MarginalStagnationLimit) {
                $skipped.Add([pscustomobject]@{Lever=$lever;Reason='MARGINAL_GAIN_LIMIT';Reference=$best.Probe.Id})
                continue
            }
            if ($lever -eq 'mmap-toggle') {
                $trial=Get-AdaptiveMMapTrial $best
                if (!$trial) {$skipped.Add([pscustomobject]@{Lever=$lever;Reason='MMAP_UNVERIFIED_OR_FORCED';Reference=$best.Probe.Id});continue}
                $mmap=$trial.UseMMap
            }
            switch ($lever) {
                'threads-auto' {$threads=0}
                'threads-alternate' {$threads=if($threads -eq [math]::Min(4,$LogicalCpus)){[math]::Min(8,$LogicalCpus)}else{[math]::Min(4,$LogicalCpus)}}
                'gpu-hybrid-mid' {if($GpuAvailable -and $Candidate.Blocks -gt 1){$g=[int][math]::Floor($Candidate.Blocks/2)}}
                'gpu-hybrid-high' {if($GpuAvailable -and $Candidate.Blocks -gt 1){$g=[int][math]::Max(1,[math]::Floor($Candidate.Blocks*0.75))}}
                'gpu-auto' {if($GpuAvailable){$g=-1}}
                'gpu-cpu' {$g=0}
                'batch-256' {$batch=256}
                'batch-512' {$batch=512}
            }
            if (!$seen.Add("$g/$threads/$batch/$mmap")) {continue}
            $attempts++
            $probe=New-AdaptiveProbe "tune-$ctx-$lever" $g $threads $ctx $batch $mmap $draftBaseline $externalDraft -Frontier:$Frontier
            $row=Invoke-AdaptiveRungProbe $Candidate $probe $Measure
            $rows.Add($row);$all.Add($row)
            if($Frontier -and $ScreenOnly -and $row.Decision.ContextQualified -and $row.Measurement.EffectiveProfile.Status -ceq 'VERIFIED' -and $row.Measurement.EffectiveProfile.EffectiveKvCache -ceq $fp.InitialCache -and $row.Measurement.EffectiveProfile.FlashAttention -eq $true){$screenWinner=$row;break}
            if ($probe.Gpu -gt 0 -and $row.Measurement.Reason -ceq 'PLACEMENT_NOT_HONORED'){$GpuAvailable=$false}
            $observation=Get-AdaptiveMarginalObservation $best $row $group
            if ($null -ne $observation) {
                if ($observation.Stagnant) {$stagnation[$observation.Key]=1+[int]$stagnation[$observation.Key]}
                else {$stagnation[$observation.Key]=0}
            } else {$stagnation[$key]=0}
        }
        # Compare draft 0/2/4/8 at identical winning non-draft options.
        # Keep the original tuning budget (three slots reserved for MTP).
        # Reset to explicit 0 at the next rung; re-evaluate independently.
        $speculative=[Collections.Generic.List[object]]::new()
        if (!$screenWinner -and $EnableVerifiedDraft -and !@($rows|Where-Object {$_.Measurement.Status -cin @('TIME_DEFERRED','GENERATION_ERROR_DEFERRED')}).Count) {
            $reference=Select-AdaptiveResourceAwareBest $rows.ToArray()
            if (!$rungDraftCapable) {$skipped.Add(@{Lever='draft';Reason=if($externalDraft){'DRAFT_CONTEXT_LIMIT'}else{'NO_VERIFIED_EMBEDDED_MTP'};Reference=$reference.Probe.Id})}
            elseif (!$reference.Decision.RateEvidenceValid -or $reference.Decision.MaximumRate -lt $floor){
                $skipped.Add(@{Lever='draft';Reason='BASELINE_UNCONFIRMED_OR_BELOW_FLOOR';Reference=$reference.Probe.Id})
            } else {
                foreach($draftCount in @(2,4,8)){
                    if ($attempts -ge $policy.RungTuningMaxAlternatives){break}
                    $draftProbe=New-AdaptiveProbe "draft-$ctx-$draftCount" $reference.Probe.Gpu $reference.Probe.Threads $ctx $reference.Probe.Batch $reference.Probe.UseMMap $draftCount $externalDraft -Frontier:$Frontier
                    $attempts++
                    $draftRow=Invoke-AdaptiveRungProbe $Candidate $draftProbe $Measure
                    $rows.Add($draftRow);$all.Add($draftRow)
                    if ($draftRow.Measurement.Status -ceq 'GENERATION_ERROR_DEFERRED'){break}
                    $speculative.Add([ordered]@{DraftTokens=$draftCount;Reference=$reference.Probe.Id;Probe=$draftProbe.Id
                        Status=$draftRow.Measurement.Status;RateEvidenceValid=$draftRow.Decision.RateEvidenceValid
                        MinimumRate=if($draftRow.Decision.RateEvidenceValid){$draftRow.Decision.MinimumRate}else{$null}
                        DraftGenerated=$draftRow.Measurement.EffectiveProfile.DraftGenerated;DraftAccepted=$draftRow.Measurement.EffectiveProfile.DraftAccepted
                        DraftObservations=$draftRow.Measurement.EffectiveProfile.DraftObservations})
                }
            }
        }
        $best=if($screenWinner){$screenWinner}else{Select-AdaptiveResourceAwareBest $rows.ToArray()}
        $validRows=@($rows|Where-Object {$_.Decision.RateEvidenceValid})
        $highest=if($validRows.Count){($validRows|ForEach-Object {$_.Decision.MaximumRate}|Measure-Object -Maximum).Maximum}else{$null}
        $confirmedLow=($validRows.Count -eq $rows.Count -and $null -ne $highest -and $highest -lt $floor)
        $hardwareDenied=($Frontier -and $rows.Count -gt 0 -and @($rows|Where-Object {$_.Measurement.Status -ceq 'HARDWARE_INELIGIBLE' -and $_.Measurement.Admission.TotalDeficitBytes -gt 0}).Count -eq $rows.Count)
        $outcome=if($best.Decision.ContextQualified){'QUALIFIED'}elseif($confirmedLow){'BELOW_PERFORMANCE_FLOOR'}elseif($hardwareDenied){'HARDWARE_INELIGIBLE'}elseif(!$validRows.Count -or $validRows.Count -ne $rows.Count){'UNCONFIRMED'}else{'NOT_QUALIFIED'}
        $rung=[pscustomobject]@{Context=$ctx;Outcome=$outcome;Decision=$best.Decision;BestSettings=$best.Probe;TuningAttempts=$attempts;SkippedAlternatives=$skipped.ToArray();SpeculativeTrials=$speculative.ToArray();ProbeCount=$rows.Count;MaximumObservedRate=$highest;AllProbesConfirmed=($validRows.Count -eq $rows.Count)}
        $result.ContextResults+=@($rung)
        if ($ctx -eq $firstContext) {
            $result.Screen=$rung
            $result.Prune=$confirmedLow
            $result.MinimumRate=if($best.Decision.RateEvidenceValid){$best.Decision.MinimumRate}else{$null}
            $result.MaximumRate=$highest
        }
        if (@($rows|Where-Object {$_.Measurement.Status -ceq 'GENERATION_ERROR_DEFERRED'}).Count){
            $result.Prune=$false;$result.StopReason='GENERATION_ERROR_DEFERRED'
            if (!$result.MaximumQualifiedContext){$result.Status='UNCONFIRMED'}
            break
        }
        if (!$best.Decision.ContextQualified) {
            $result.StopReason=$outcome
            $result.Status=if($result.QualityEligible){'QUALIFIED'}elseif($outcome -eq 'NOT_QUALIFIED'){'REDUCED_TUNING_EXHAUSTED'}else{$outcome}
            break
        }
        $result.MaximumQualifiedContext=$ctx
        $result.Status=if($ctx -ge $qualityMinimum){'QUALIFIED'}else{'PERFORMANCE_QUALIFIED'}
        $result.StopReason=if($ctx -eq $contexts[-1]){'MAX_CONTEXT_REACHED'}else{'NEXT_CONTEXT_PENDING'}
        if (($Frontier -and !$ScreenOnly -and $best.Decision.ContextQualified) -or (!$Frontier -and !$result.QualityEligible -and $best.Decision.QualityEligible)) {
            # Frontier quality uses the highest verified context. Legacy
            # fixed-16K handoff remains separately identifiable.
            $result.QualityEligible=$true
            $result.QualityContext=$ctx
            $result.QualitySettings=$best.Probe
        }
        $previous=$best
        if (@($rows|Where-Object {$_.Measurement.Status -cin @('TIME_DEFERRED','GENERATION_ERROR_DEFERRED')}).Count){$result.StopReason='TIME_DEFERRED';break}
        if($ScreenOnly -and $ctx -eq $firstContext){
            $result.StopReason='SCREENING_COMPLETE'
            break
        }
    }
    $result.Probes=@($all.ToArray()|ForEach-Object {$_.Probe})
    $result.Measurements=@($all.ToArray()|ForEach-Object {$_.Measurement})
    $result
}
