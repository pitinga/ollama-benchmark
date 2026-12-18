#requires -Version 7.2
# Select independently admitted compressed variants, never infer a new tag or
# inherit a reference model's measurements. The caller must verify metadata,
# resource admission, digest and run the full ladder for each returned row.
function Get-AdaptiveCompressionCandidates {
    param([Parameter(Mandatory)]$Reference,[object[]]$Candidates=@())
    $policy=Get-AdaptivePolicy
    if ($Reference.Quantization -ine $policy.ReferenceWeightQuantization) {return}
    $identity=@('Family','Release','Architecture','ModelKind','Tuning','BackendProfile')
    foreach ($field in $identity) {
        if ([string]::IsNullOrWhiteSpace([string]$Reference.$field) -or $Reference.$field -in @('unknown','unspecified','?')) {return}
    }
    if ($Reference.ModelKind -notin @('dense','moe') -or $Reference.ParametersB -le 0) {return}
    if ($Reference.ModelKind -eq 'moe' -and ($Reference.ActiveParametersB -le 0 -or $Reference.ActiveParametersB -gt $Reference.ParametersB)) {return}
    $referenceDigest=ConvertTo-AdaptiveDigest $Reference.Digest
    if (!$referenceDigest) {return}
    $eligible=@(foreach ($c in $Candidates) {
        if ($c.Quantization -notin $policy.CompressionComparisonQuantizations -or $c.Status -cne 'PENDING' -or
            $c.Locality -cne 'LOCAL_VERIFIED' -or $c.TextGeneration -ne $true -or $c.SizeBytes -le 0) {continue}
        $digest=ConvertTo-AdaptiveDigest $c.Digest
        if (!$digest -or $digest -ceq $referenceDigest -or $c.ParametersB -ne $Reference.ParametersB) {continue}
        $same=$true
        foreach ($field in $identity) {if ($c.$field -ine $Reference.$field) {$same=$false;break}}
        if (!$same -or ($Reference.ModelKind -eq 'moe' -and $c.ActiveParametersB -ne $Reference.ActiveParametersB)) {continue}
        [pscustomobject]@{Candidate=$c;Digest=$digest;ReferenceName=$Reference.Name;ReferenceDigest=$referenceDigest;RequiresIndependentQualification=$true}
    })
    $seen=[System.Collections.Generic.HashSet[string]]::new()
    foreach ($entry in ($eligible|Sort-Object @{Expression={if($_.Candidate.Installed -eq $true){0}else{1}}},@{Expression={if($_.Candidate.Quantization -ieq 'Q3_K_M'){0}else{1}}},@{Expression={$_.Candidate.SizeBytes}},@{Expression={$_.Candidate.Name}})) {
        if ($seen.Add($entry.Digest)) {$entry}
    }
}

function Get-AdaptiveQuantizationPairKey {
    param($Candidate)
    $copy=[ordered]@{}
    foreach ($field in @('Family','Release','Architecture','ModelKind','Tuning','BackendProfile','ParametersB','ActiveParametersB')) {$copy[$field]=$Candidate.$field}
    $copy.Quantization='comparison'
    $branch=Get-ComparableBranchKey $copy
    if (!$branch) {return}
    "$branch/$([double]$copy.ParametersB)"
}
function Get-AdaptiveQ5Decision {
    param([Parameter(Mandatory)]$Reference,[Parameter(Mandatory)]$Candidate,[Parameter(Mandatory)]$Qualification)
    $policy=Get-AdaptivePolicy
    $decision=[ordered]@{Admitted=$false;Reason='Q4_EVIDENCE_REQUIRED';MinimumMeasuredFreeBytes=$null;RequiredFreeBytes=$null}
    $key=Get-AdaptiveQuantizationPairKey $Reference
    if (!$key -or $key -cne (Get-AdaptiveQuantizationPairKey $Candidate) -or
        $Reference.Quantization -ine $policy.ReferenceWeightQuantization -or $Candidate.Quantization -ine $policy.ConditionalWeightQuantization -or
        $Candidate.Locality -cne 'LOCAL_VERIFIED' -or $Candidate.TextGeneration -ne $true -or
        $Reference.SizeBytes -le 0 -or $Candidate.SizeBytes -le $Reference.SizeBytes) {return $decision}
    $refDigest=ConvertTo-AdaptiveDigest $Reference.Digest
    $candidateDigest=ConvertTo-AdaptiveDigest $Candidate.Digest
    if (!$refDigest -or !$candidateDigest -or $refDigest -ceq $candidateDigest -or
        (ConvertTo-AdaptiveDigest $Qualification.Digest) -cne $refDigest -or $Qualification.Name -cne $Reference.Name -or
        $Qualification.QualityEligible -ne $true -or $Qualification.QualityContext -ne 16384) {return $decision}
    # Require valid measured headroom at every qualified rung, including
    # the highest context that the reference actually qualified.
    $rungs=@($Qualification.ContextResults|Where-Object {$_.Outcome -ceq 'QUALIFIED'})
    $expected=@($policy.ContextSteps|Where-Object {$_ -le $Qualification.MaximumQualifiedContext})
    if ($Qualification.MaximumQualifiedContext -lt 16384 -or ($rungs.Context -join ',') -cne ($expected -join ',')) {return $decision}
    $minimum=[long]::MaxValue
    foreach ($rung in $rungs) {
        $m=@($Qualification.Measurements|Where-Object {$_.Id -ceq $rung.BestSettings.Id -and $_.Context -eq $rung.Context})
        if ($m.Count -ne 1 -or $m[0].Status -cne 'OK' -or $m[0].Stable -ne $true -or
            $rung.Decision.ContextQualified -ne $true -or $rung.Decision.MinimumRate -lt 10 -or
            $null -eq $m[0].MinFreeRamBytes -or $m[0].MinFreeRamBytes -lt $policy.ReserveRamBytes -or
            ![double]::IsFinite([double]$m[0].MinFreeRamBytes)) {return $decision}
        $minimum=[math]::Min($minimum,[long]$m[0].MinFreeRamBytes)
    }
    # Same model architecture/profile: budget the actual extra manifest
    # bytes, proportional overhead, reserve, and an additional safety margin.
    $delta=[double]$Candidate.SizeBytes-[double]$Reference.SizeBytes
    $required=[long][math]::Ceiling($delta*1.10+$policy.ReserveRamBytes+$policy.ConditionalWeightMarginBytes)
    $decision.MinimumMeasuredFreeBytes=$minimum;$decision.RequiredFreeBytes=$required
    $decision.Admitted=($minimum -ge $required)
    $decision.Reason=if($decision.Admitted){'Q4_HEADROOM_CONFIRMED'}else{'Q4_HEADROOM_INSUFFICIENT'}
    $decision
}
function Resolve-AdaptiveQ5Queue {
    param([object[]]$Candidates,[object[]]$Qualifications)
    # Only one conditional Q5 variant per verified Q4 counterpart group.
    # Called after ordinary queue exhausted; unknown metadata never guesses.
    $seen=[Collections.Generic.HashSet[string]]::new()
    foreach ($candidate in @($Candidates|Where-Object Status -eq 'WAITING_Q4_EVIDENCE'|Sort-Object SizeBytes,Name)) {
        $key=Get-AdaptiveQuantizationPairKey $candidate
        $refs=@($Candidates|Where-Object {$key -and $_.Quantization -ieq 'Q4_K_M' -and (Get-AdaptiveQuantizationPairKey $_) -ceq $key -and $_.QualityEligible -eq $true})
        $decision=@{Admitted=$false;Reason='Q4_EVIDENCE_REQUIRED'}
        if ($refs.Count -eq 1) {
            $ref=$refs[0]
            $evidence=@($Qualifications|Where-Object {$_.Name -ceq $ref.Name})
            if ($evidence.Count -eq 1) {$decision=Get-AdaptiveQ5Decision $ref $candidate $evidence[0]}
        }
        if ($decision.Admitted -and !$seen.Add($key)) {$decision=@{Admitted=$false;Reason='Q5_COMPARISON_LIMIT'}}
        $candidate.Q5Decision=$decision
        $candidate.Status=if($decision.Admitted){'PENDING'}else{'SKIPPED_CONDITIONAL_Q5'}
    }
}
