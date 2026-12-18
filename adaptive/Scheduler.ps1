#requires -Version 7.2
# Deterministic decision helpers: scheduler integration and actual measurements
# must provide complete, profile-bound configuration evidence.
function Get-AdaptiveInitialConfigurations {
    param([Parameter(Mandatory)][int]$LogicalCpus,[Parameter(Mandatory)][int]$MaxContext,[switch]$GpuAvailable,[int]$InitialContext=(Get-AdaptivePolicy).ContextSteps[0])
    if ($LogicalCpus -lt 1 -or $MaxContext -lt $InitialContext) { return }
    $ctx = $InitialContext
    # CPU 8 / auto GPU 6 are capped starting priors, not universal optima.
    if ($GpuAvailable) {
        [pscustomobject]@{Id='auto-gpu';Gpu=-1;Threads=[math]::Min(6,$LogicalCpus);Context=$ctx;Batch=0}
    }
    [pscustomobject]@{Id='cpu';Gpu=0;Threads=[math]::Min(8,$LogicalCpus);Context=$ctx;Batch=0}
}
function Get-AdaptiveScreenDecision {
    param(
        [Parameter(Mandatory)][string[]]$RequiredIds,
        [object[]]$Measurements = @(),
        [switch]$BoundedSearchFinished
    )
    if (!$RequiredIds.Count -or @($RequiredIds|Sort-Object -Unique).Count -ne $RequiredIds.Count) { throw 'Unique required configuration IDs are mandatory.' }
    $rows = @()
    $incomplete = $false
    foreach ($id in $RequiredIds) {
        $matching = @($Measurements|Where-Object {$_.Id -ceq $id})
        if ($matching.Count -ne 1) { $incomplete=$true;continue }
        $m = $matching[0]
        # Any failed sample makes this configuration non-confirmatory.
        if ($m.Status -cne 'OK') { $incomplete=$true;continue }
        $d = Get-AdaptiveRateDecision -Samples @($m.Samples) -ScreeningComplete
        if ($d.ValidSamples -ne @($m.Samples).Count -or $d.Status -eq 'UNCONFIRMED') { $incomplete=$true;continue }
        $rows += [pscustomobject]@{Id=$id;Decision=$d}
    }
    $winner = $rows | Sort-Object -Property @{Expression={$_.Decision.MinimumRate};Descending=$true}, @{Expression={$_.Id};Descending=$false} | Select-Object -First 1
    $status='UNCONFIRMED'
    $prune=$false
    if ($winner) {
        if ($winner.Decision.MinimumRate -ge 10) {$status='NORMAL_ADAPTIVE'}
        elseif (!$incomplete -and $BoundedSearchFinished -and @($rows|Where-Object {!$_.Decision.Prune}).Count -eq 0) {
            $status='BELOW_PERFORMANCE_FLOOR';$prune=$true
        } else {$status='REDUCED_TUNING'}
    }
    [ordered]@{Status=$status;Prune=$prune;QualityEligible=$false;WinnerId=$winner.Id;MinimumRate=$winner.Decision.MinimumRate;MaximumRate=$winner.Decision.MaximumRate;AllRequiredConfirmed=(!$incomplete);Configurations=$rows}
}
function Get-AdaptiveNextCandidate {
    param([object[]]$Candidates=@(),[object[]]$FamilyHistory=@(),[string]$PreferredInitialDeveloper)
    # Fairness: least recently served family, then smallest comparable size.
    # Unknown metadata is not treated as evidence for inherited pruning.
    $eligible=@($Candidates | Where-Object {$_.Status -ceq 'PENDING'})
    if (!$eligible.Count) {return}
    # Owner priority applies once, at the start of a fresh queue, only
    # to verified selection decisions. Then ordinary family fairness
    # resumes. No family or candidate is removed from the queue.
    if(!$FamilyHistory.Count -and $PreferredInitialDeveloper){
        $preferred=@($eligible|Where-Object {$_.SelectionDecision.Status -ceq 'SELECTION_CANDIDATE' -and
            $_.SelectionDecision.ActualDeveloper -ceq $PreferredInitialDeveloper -and
            $_.SelectionDecision.Confidence -cne 'TEMPORARY_NAME_ONLY_NOT_WEIGHT_PROOF'})
        if($preferred.Count){$eligible=$preferred}
    }
    $byFamily=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach($member in $eligible){
        $family=[string]$member.Family
        if (!$byFamily.ContainsKey($family)){$byFamily.Add($family,[Collections.Generic.List[object]]::new())}
        $byFamily[$family].Add($member)
    }
    $groups=@(foreach($family in $byFamily.Keys){
        $last=-1
        for($i=0;$i -lt $FamilyHistory.Count;$i++){if($FamilyHistory[$i] -ceq $family){$last=$i}}
        $smallest=($byFamily[$family].ToArray()|ForEach-Object {if ($null -eq $_.ParametersB -or $_.ParametersB -le 0){[double]::PositiveInfinity}else{[double]$_.ParametersB}}|Measure-Object -Minimum).Minimum
        [pscustomobject]@{Name=$family;Last=$last;Smallest=$smallest;Candidates=$byFamily[$family].ToArray()}
    })
    $groups=@($groups|Sort-Object Last,Smallest,Name)
    $groups[0].Candidates | Sort-Object -Property @{Expression={if ($null -eq $_.ParametersB -or $_.ParametersB -le 0){[double]::PositiveInfinity}else{[double]$_.ParametersB}}},@{Expression={switch ($_.Quantization) {'Q4_K_M'{0} 'Q3_K_M'{1} 'Q2_K'{2} 'Q5_K_M'{3} default{4}}}},@{Expression={[string]$_.Name}} | Select-Object -First 1
}
