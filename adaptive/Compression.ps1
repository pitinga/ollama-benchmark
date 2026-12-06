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
