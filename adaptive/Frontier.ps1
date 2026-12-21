#requires -Version 7.2
# Pure, bounded A/B/C search for one independently reviewed comparable branch.
# The caller owns admission, measurement, immutable checkpoint persistence,
# and actual functional sandbox. Never infer cross-weight pairing from tags.
function Get-AdaptiveFrontierProfileDecision {
    param([Parameter(Mandatory)]$Variant,[ValidateSet('q4_0','q8_0')][string]$Cache,
        [Parameter(Mandatory)]$Qualification,[switch]$ScreenOnly)
    $p=Get-AdaptiveFrontierPolicy
    if($Cache -cnotin $p.Caches){throw 'FRONTIER: cache not selected by policy.'}
    if($Qualification.Methodology -cne $p.Methodology -or $Qualification.PolicySha256 -cne $p.PolicySha256 -or (!$env:ADAPTIVE_REUSED_SERVER -and $Qualification.Digest -cne $Variant.Digest)){
        throw 'FRONTIER: qualification identity mismatch.'
    }
    $rungs=@($Qualification.ContextResults)
    $allowed=if($ScreenOnly){@($p.MinimumContext)}else{$p.Contexts}
    if(@($Qualification.Probes|Where-Object {$_.Context -notin $allowed -or $_.Context -notin @($rungs.Context)}).Count -or @($Qualification.Measurements|Where-Object {$_.Context -notin $allowed -or $_.Context -notin @($rungs.Context)}).Count){throw 'FRONTIER: unexpected probe context.'}
    if($rungs.Count -gt 2 -or ($rungs.Count -and $rungs[0].Context -ne $p.MinimumContext) -or
        ($rungs.Count -eq 2 -and $rungs[1].Context -ne $p.TargetContext) -or ($ScreenOnly -and $rungs.Count -gt 1)){
        throw 'FRONTIER: invalid context order.'
    }
    $results=@(foreach($rung in $rungs){
        $ctx=[int]$rung.Context
        $probes=@($Qualification.Probes|Where-Object {$_.Context -eq $ctx})
        $measured=@($Qualification.Measurements|Where-Object {$_.Context -eq $ctx})
        if(!$probes.Count -or $probes.Count -ne $rung.ProbeCount -or $measured.Count -ne $probes.Count -or
            @($probes|ForEach-Object {$_.Id}|Sort-Object -Unique).Count -ne $probes.Count){throw 'FRONTIER: invalid rung measurements.'}
        $rows=@(foreach($probe in $probes){
            if($probe.PolicySha256 -cne $p.PolicySha256 -or $probe.InputTarget -ne [int][math]::Floor($ctx*$p.PromptFraction) -or $probe.OutputTarget -ne $p.OutputTokens -or
                $probe.Repeats -ne $p.Repeats -or $probe.Retrieval -ne $true -or $probe.Thinking -ne $false){
                throw 'FRONTIER: nonrepresentative workload.'
            }
            $m=@($measured|Where-Object {$_.Id -ceq $probe.Id})
            if($m.Count -ne 1){throw 'FRONTIER: ambiguous probe measurement.'}
            $d=Get-AdaptiveContextDecision $probe $m[0]
            $verified=($m[0].EffectiveProfile.Status -ceq 'VERIFIED' -and
                $m[0].EffectiveProfile.EffectiveKvCache -ceq $Cache -and $m[0].EffectiveProfile.FlashAttention -eq $true)
            [ordered]@{Probe=$probe;Measurement=$m[0];Decision=$d;Verified=$verified}
        })
        $valid=@($rows|Where-Object {$_.Verified -and $_.Decision.RateEvidenceValid})
        $winningProbeJson=ConvertTo-Json -InputObject $rung.BestSettings -Depth 16 -Compress
        $winner=@($valid|Where-Object {$_.Decision.ContextQualified -and $_.Probe.Id -ceq $rung.BestSettings.Id -and
            (ConvertTo-Json -InputObject $_.Probe -Depth 16 -Compress) -ceq $winningProbeJson})
        $maximum=if($valid.Count){($valid|ForEach-Object {$_.Decision.MaximumRate}|Measure-Object -Maximum).Maximum}else{$null}
        $deferred=@($rows|Where-Object {$_.Measurement.Status -match 'DEFERRED|UNCONFIRMED|PROFILE_UNVERIFIED|METADATA_REQUIRED|EARLY_GENERATION_CANCELLED'}).Count
        $confirmedLow=($valid.Count -eq $rows.Count -and $null -ne $maximum -and $maximum -lt $p.MinimumRate -and
            $rung.AllProbesConfirmed -eq $true -and $rung.Outcome -ceq 'BELOW_PERFORMANCE_FLOOR' -and !$deferred)
        if($ctx -eq $p.MinimumContext -and $confirmedLow -and $Qualification.Prune -ne $true){$confirmedLow=$false}
        $hardwareDenied=($rows.Count -gt 0 -and @($rows|Where-Object {$_.Measurement.Status -ceq 'HARDWARE_INELIGIBLE' -and $_.Measurement.Admission.TotalDeficitBytes -gt 0}).Count -eq $rows.Count)
        $status=if($winner.Count -eq 1){'PASS'}elseif($confirmedLow){'BELOW_FLOOR'}elseif($hardwareDenied){'RESOURCE_INELIGIBLE'}elseif($valid.Count -eq $rows.Count -and $valid.Count -gt 0 -and !$deferred){'NOT_QUALIFIED'}else{'UNCONFIRMED'}
        [ordered]@{Context=$ctx;Status=$status;MaximumRate=$maximum
            RetrievalStatus=if($winner.Count -eq 1){$winner[0].Decision.RetrievalStatus}else{'NOT_QUALIFIED'}
            MinimumRate=if($winner.Count -eq 1){$winner[0].Decision.MinimumRate}else{$null}
            Probe=if($winner.Count -eq 1){$winner[0].Probe}else{$null}
            MedianTtftSec=if($winner.Count -eq 1){$winner[0].Measurement.MedianTtftSec}else{$null}
            MedianPromptRate=if($winner.Count -eq 1){$winner[0].Measurement.MedianPromptRate}else{$null}
            MinFreeRamBytes=if($winner.Count -eq 1){$winner[0].Measurement.MinFreeRamBytes}else{$null}
            Complete=(!$deferred);ObservedProbes=$rows.Count}
    })
    if($results.Count -eq 2 -and $results[0].Status -cne 'PASS'){throw 'FRONTIER: target context without verified minimum pass.'}
    [ordered]@{Methodology=$p.Methodology;PolicySha256=$p.PolicySha256;Digest=$Variant.Digest;Cache=$Cache;Rungs=$results
        StatusMinimum=if($results.Count){$results[0].Status}else{'UNCONFIRMED'}
        StatusTarget=if($results.Count -eq 2){$results[1].Status}elseif($ScreenOnly){'NOT_REQUESTED'}elseif($Qualification.StopReason -ceq 'MODEL_CONTEXT_LIMIT'){'UNSUPPORTED_CONTEXT'}elseif($results.Count -and $results[0].Status -ceq 'PASS'){'UNCONFIRMED'}else{'NOT_ELIGIBLE'}
        LargestQualifiedContext=if(@($results|Where-Object {$_.Status -ceq 'PASS'}).Count){(@($results|Where-Object {$_.Status -ceq 'PASS'})[-1]).Context}else{$null}}
}
function Get-AdaptiveFrontierFinalists {
    param([object[]]$Profiles=@())
    # Keep the best independently verified weight at each size/cache/context.
    # Never infer programming quality from size, precision, context or TTFT.
    $policy=Get-AdaptiveFrontierPolicy
    $best=@{}
    foreach($frontierProfile in @($Profiles|Where-Object {$_.Phase -ceq 'B' -and $_.Terminal -ne $false})){
        foreach($rung in @($frontierProfile.Decision.Rungs|Where-Object {$_.Status -ceq 'PASS'})){
            $variant=$frontierProfile.Variant
            $key="$($variant.BranchKey)|$($variant.SizeKey)|$($frontierProfile.Cache)|$($rung.Context)"
            $weightIndex=[array]::IndexOf([object[]]$policy.Weights,[object]$variant.Quantization)
            if($weightIndex -lt 0){throw 'FRONTIER: invalid finalist weight.'}
            $old=$best[$key]
            if(!$old -or $weightIndex -gt $old.WeightIndex){
                $best[$key]=[ordered]@{BranchKey=$variant.BranchKey;SizeKey=$variant.SizeKey;ParametersB=$variant.ParametersB
                    Name=$variant.Name;Digest=$variant.Digest;Quantization=$variant.Quantization;Cache=$frontierProfile.Cache
                    Context=$rung.Context;WeightIndex=$weightIndex;MinimumRate=$rung.MinimumRate;Probe=$rung.Probe
                    MedianTtftSec=$rung.MedianTtftSec;MedianPromptRate=$rung.MedianPromptRate;MinFreeRamBytes=$rung.MinFreeRamBytes
                    RetrievalStatus=$rung.RetrievalStatus;Receipt=$frontierProfile.Receipt;QualityStatus='FUNCTIONAL_PENDING'}
            }
        }
    }
    # An exact configuration is evaluated functionally only at its highest
    # qualified context. Different sizes/weights/caches remain competitors.
    $unique=@{}
    foreach($row in $best.Values){
        $key="$($row.Digest)|$($row.Cache)"
        if(!$unique[$key] -or $row.Context -gt $unique[$key].Context){$unique[$key]=$row}
    }
    @($unique.Values|Sort-Object @{Expression={$_.ParametersB};Descending=$true},
        @{Expression={$_.Context};Descending=$true},@{Expression={$_.WeightIndex};Descending=$true},@{Expression={$_.Cache}})
}
function Invoke-AdaptiveFrontierSearch {
    param([Parameter(Mandatory)][object[]]$Variants,
        [Parameter(Mandatory)][scriptblock]$MeasureProfile,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,
        [scriptblock]$Save={param($state)},[string[]]$PreviouslyAttemptedDigests=@(),$HistoricalCut)
    $p=Get-AdaptiveFrontierPolicy
    if(!$Variants.Count){throw 'FRONTIER: empty reviewed branch.'}
    $branch=[string]$Variants[0].BranchKey
    $bySize=@{};$digests=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($v in $Variants){
        if(!$branch -or $v.BranchKey -cne $branch -or $v.BranchVerified -ne $true -or
            $v.SizeKey -isnot [string] -or !$v.SizeKey -or $v.Digest -cnotmatch '^[a-f0-9]{64}$' -or
            $v.Quantization -cnotin $p.Weights -or ![double]::IsFinite([double]$v.ParametersB) -or
            $v.ParametersB -le 0 -or !$digests.Add($v.Digest)){throw 'FRONTIER: invalid or unreviewed variant identity.'}
        if(!$bySize.ContainsKey($v.SizeKey)){$bySize[$v.SizeKey]=[ordered]@{SizeKey=$v.SizeKey;ParametersB=$v.ParametersB;Variants=@{}}}
        $size=$bySize[$v.SizeKey]
        if($size.ParametersB -ne $v.ParametersB -or $size.Variants.ContainsKey($v.Quantization)){throw 'FRONTIER: ambiguous same-size weight pairing.'}
        $size.Variants[$v.Quantization]=$v
    }
    $sizes=@($bySize.Values|Sort-Object @{Expression={$_.ParametersB}},@{Expression={$_.SizeKey}})
    if(@($sizes|ForEach-Object {$_.ParametersB}|Sort-Object -Unique).Count -ne $sizes.Count){throw 'FRONTIER: ambiguous parameter order.'}
    $state=[ordered]@{Methodology=$p.Methodology;PolicySha256=$p.PolicySha256;BranchKey=$branch;Phase='A';PhaseA=@();Profiles=@();AdmissionOutcomes=@();Finalists=@()
        MaximumAchieved=$false;Completed=$false;FunctionalComplete=$false;Unresolved=@();StopReason='IN_PROGRESS'}
    # The service must return an immutable, exact source/hardware/cache-bound
    # receipt plus qualification. It may reuse matching saved checkpoints.
    $getProfile={param($variant,$cache,$stage,[bool]$screen)
        if([datetime]::UtcNow.AddSeconds(90) -ge $DeadlineUtc){return $null}
        $receipt=& $MeasureProfile $variant $cache $stage $screen $DeadlineUtc
        if(!$receipt){return $null}
        if($receipt.AdmissionStatus -ceq 'RESOURCE_INELIGIBLE'){
            if(@($receipt).Count -ne 1 -or $receipt.Digest -cne $variant.Digest -or $receipt.Cache -cne $cache -or
                $receipt.TotalRamBytes -le 0 -or $receipt.RequiredRamBytes -le $receipt.TotalRamBytes){throw 'FRONTIER: invalid resource admission evidence.'}
            return [ordered]@{Variant=$variant;Cache=$cache;Phase=$stage;AdmissionStatus=$receipt.AdmissionStatus;RequiredRamBytes=$receipt.RequiredRamBytes;TotalRamBytes=$receipt.TotalRamBytes;Terminal=$true}
        }
        if(!$receipt.Qualification){return $null}
        if(@($receipt).Count -ne 1 -or $receipt.Digest -cne $variant.Digest -or $receipt.Cache -cne $cache -or
            $receipt.EvidenceSha256 -cnotmatch '^[a-f0-9]{64}$'){throw 'FRONTIER: invalid profile receipt binding.'}
        $decision=Get-AdaptiveFrontierProfileDecision $variant $cache $receipt.Qualification -ScreenOnly:$screen
        [ordered]@{Variant=$variant;Cache=$cache;Phase=$stage;Decision=$decision;Receipt=$receipt.EvidenceSha256;Terminal=($receipt.Terminal -ne $false)}
    }
    $survivors=[Collections.Generic.List[object]]::new()
    $cut=$null
    if($HistoricalCut){
        if($HistoricalCut.BranchKey -cne $branch -or $HistoricalCut.Digest -cnotmatch '^[a-f0-9]{64}$' -or
            $HistoricalCut.Receipt -cnotmatch '^[a-f0-9]{64}$' -or $HistoricalCut.Queue -cnotmatch '^[a-f0-9]{64}$' -or
            $HistoricalCut.HistorySha256 -cnotmatch '^[a-f0-9]{64}$' -or
            ![double]::IsFinite([double]$HistoricalCut.ParametersB) -or $HistoricalCut.ParametersB -le 0){throw 'FRONTIER: invalid historical cut locator.'}
        $cut=$HistoricalCut
    }
    foreach($size in $sizes){
        if($cut -and $size.ParametersB -gt $cut.ParametersB -and !@($size.Variants.Values|Where-Object {$_.Digest -cin $PreviouslyAttemptedDigests}).Count){
            $pruned=[ordered]@{SizeKey=$size.SizeKey;ParametersB=$size.ParametersB;Status='PRUNED_COMPARABLE_DESCENDANT';AncestorDigest=$cut.Digest;AncestorReceipt=$cut.Receipt}
            if($cut.Queue){$pruned.AncestorQueue=$cut.Queue;$pruned.HistorySha256=$cut.HistorySha256}
            $state.PhaseA+=@($pruned)
            $null=& $Save $state
            continue
        }
        $variant=$size.Variants[$p.InitialWeight]
        if(!$variant){
            $state.PhaseA+=@([ordered]@{SizeKey=$size.SizeKey;ParametersB=$size.ParametersB;Status='MISSING_Q2_K'})
            $state.Unresolved+=@("$($size.SizeKey):MISSING_Q2_K")
            $null=& $Save $state
            continue
        }
        if([datetime]::UtcNow.AddSeconds(90) -ge $DeadlineUtc){$state.StopReason='TIME_BUDGET';$null=& $Save $state;return $state}
        $frontierProfile=& $getProfile $variant $p.InitialCache 'A' $true
        $status=if($frontierProfile.AdmissionStatus){$frontierProfile.AdmissionStatus}elseif($frontierProfile -and $frontierProfile.Terminal){$frontierProfile.Decision.StatusMinimum}else{'UNCONFIRMED'}
        $state.PhaseA+=@([ordered]@{SizeKey=$size.SizeKey;ParametersB=$size.ParametersB;Digest=$variant.Digest;Status=$status;Receipt=$frontierProfile.Receipt})
        if($frontierProfile.AdmissionStatus){$state.AdmissionOutcomes+=@($frontierProfile)}elseif($frontierProfile){$state.Profiles+=@($frontierProfile)}
        if($status -ceq 'PASS'){$survivors.Add($size)}
        elseif($status -ceq 'BELOW_FLOOR'){if(!$cut -or $size.ParametersB -lt $cut.ParametersB){$cut=@{Digest=$variant.Digest;Receipt=$frontierProfile.Receipt;ParametersB=$size.ParametersB}}}
        elseif($status -cnotin @('NOT_QUALIFIED','RESOURCE_INELIGIBLE')){$state.Unresolved+=@("$($size.SizeKey):A_UNCONFIRMED")}
        $null=& $Save $state
    }
    if(!$survivors.Count){
        $state.StopReason=if($state.Unresolved.Count){'PHASE_A_UNRESOLVED'}else{'NO_QUALIFIED_SIZE'}
        $state.Completed=($state.Unresolved.Count -eq 0)
        $null=& $Save $state
        return $state
    }
    $state.Phase='B';$null=& $Save $state
    foreach($size in @($survivors.ToArray()|Sort-Object @{Expression={$_.ParametersB};Descending=$true})){
        foreach($cache in $p.Caches){
            foreach($weight in $p.Weights){
                if([datetime]::UtcNow.AddSeconds(90) -ge $DeadlineUtc){
                    $state.StopReason='TIME_BUDGET';$state.Finalists=@(Get-AdaptiveFrontierFinalists $state.Profiles);$null=& $Save $state;return $state
                }
                $variant=$size.Variants[$weight]
                if(!$variant){$state.Unresolved+=@("$($size.SizeKey):$cache/${weight}:MISSING_VARIANT");continue}
                # A's Q4_0/Q2_K 8K probe checkpoints must be reused by the
                # full profile callback where exact identities match.
                $frontierProfile=& $getProfile $variant $cache 'B' $false
                if(!$frontierProfile){$state.Unresolved+=@("$($size.SizeKey):$cache/${weight}:UNCONFIRMED");continue}
                if($frontierProfile.AdmissionStatus){$state.AdmissionOutcomes+=@($frontierProfile);$null=& $Save $state;continue}
                $state.Profiles+=@($frontierProfile)
                $state.Finalists=@(Get-AdaptiveFrontierFinalists $state.Profiles)
                $null=& $Save $state
                if(!$frontierProfile.Terminal){$state.Unresolved+=@("$($size.SizeKey):$cache/${weight}:INCOMPLETE_RECEIPT");continue}
                if($frontierProfile.Decision.StatusMinimum -ceq 'BELOW_FLOOR'){break}
                if($frontierProfile.Decision.StatusMinimum -cin @('NOT_QUALIFIED','RESOURCE_INELIGIBLE')){continue}
                if($frontierProfile.Decision.StatusMinimum -cne 'PASS'){$state.Unresolved+=@("$($size.SizeKey):$cache/${weight}:MINIMUM_CONTEXT_UNCONFIRMED");continue}
                if($frontierProfile.Decision.StatusTarget -eq 'UNCONFIRMED'){$state.Unresolved+=@("$($size.SizeKey):$cache/${weight}:TARGET_CONTEXT_UNCONFIRMED")}
                if($cache -ceq $p.TargetCache -and $weight -ceq $p.TargetWeight -and $frontierProfile.Decision.StatusTarget -ceq 'PASS'){
                    $state.MaximumAchieved=$true;break
                }
            }
            if($state.MaximumAchieved){break}
        }
        if($state.MaximumAchieved){break}
    }
    $state.Finalists=@(Get-AdaptiveFrontierFinalists $state.Profiles)
    # The caller's isolated functional evaluator consumes this plan once per
    # configuration at the largest qualified context. No synthetic score.
    $state.Phase=if($state.Finalists.Count){'C'}else{'B'}
    $state.StopReason=if($state.MaximumAchieved){'MAXIMUM_TARGET_ACHIEVED'}elseif(!$state.Finalists.Count){'NO_QUALIFIED_FINALIST'}else{'FRONTIER_SEARCH_EXHAUSTED'}
    $state.Completed=($state.Unresolved.Count -eq 0)
    $null=& $Save $state
    $state
}
