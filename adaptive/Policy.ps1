#requires -Version 7.2
# Pure V3.8 policy. No API calls, filesystem mutation or historical migration.
function Get-AdaptivePolicy {
    [ordered]@{
        Protocol = '3.8'
        ReserveRamBytes = [long]1GB
        EmergencyRamBytes = [long](0.5GB)
        ModelDiskReserveBytes = [long]15GB
        ReportDiskReserveBytes = [long]5GB
        PruneBelowTokensPerSecond = 5.0
        QualityMinTokensPerSecond = 10.0
        MinimumConfirmationSamples = 2
        QuickOutputTokens = 64
        PerformanceWorkload = 'RAW_CODE_CONTINUATION_V1'
        GenerationWallBudgetMultiplier = 2.0
        GenerationWallBudgetGraceSec = 15.0
        ContextSteps = @(2048,4096,8192,16384,32768,65536)
        FunctionalMinContext = 16384
        CompressionComparisonQuantizations = @('Q3_K_M','Q2_K')
        ReferenceWeightQuantization = 'Q4_K_M'
        ConditionalWeightQuantization = 'Q5_K_M'
        AllowedWeightQuantizations = @('Q4_K_M','Q3_K_M','Q2_K','Q5_K_M')
        ConditionalWeightMarginBytes = [long]256MB
        PreferredKvCache = 'q8_0'
        AlternativeKvCache = 'q4_0'
        RungTuningMaxAlternatives = 8
        MarginalGainFraction = 0.02
        MarginalStagnationLimit = 2
        BelowFloorConfirmationMaxAlternatives = 2
        OutputRoot = 'ollama-benchmark-adaptive'
        HistoricalRoot = 'ollama-benchmark-overnight'
    }
}
function Get-AdaptiveRamAction {
    param([Parameter(Mandatory)][long]$AvailableBytes)
    $policy = Get-AdaptivePolicy
    if ($AvailableBytes -lt 0) { throw 'Invalid available physical memory.' }
    if ($AvailableBytes -lt $policy.EmergencyRamBytes) { return 'CANCEL_AND_RECOVER' }
    if ($AvailableBytes -lt $policy.ReserveRamBytes) { return 'NO_NEW_WORK' }
    return 'ADMIT_IF_OTHER_GUARDS_PASS'
}
# A RAM deferral is transient, not proof of hardware incompatibility.
# Re-run the full admission callback rather than trusting an older estimate.
# The callback must be read-only; no load, transfer, eviction or journal intent
# is allowed here. Emergency pressure, other denials and deadline stop retry.
function Invoke-AdaptiveRamAdmissionRetry {
    param([Parameter(Mandatory)][scriptblock]$AdmissionOperation,
        [Parameter(Mandatory)][datetime]$AdmissionDeadline,
        [Parameter(Mandatory)][scriptblock]$ReadAvailableRam,
        [scriptblock]$AdmissionDelay={Start-Sleep -Milliseconds 1000},
        [ValidateRange(0,3)][int]$MaxRetries=3,
        [ValidateRange(0,300)][int]$MinimumRemainingSeconds=90)
    $admissionDecision=& $AdmissionOperation
    for($retry=0;$retry -lt $MaxRetries;$retry++){
        if ($admissionDecision.Status -cne 'RAM_ADMISSION_DEFERRED' -or
            $AdmissionDeadline -le [datetime]::UtcNow.AddSeconds($MinimumRemainingSeconds+1)){break}
        if ((Get-AdaptiveRamAction ([long](& $ReadAvailableRam))) -ceq 'CANCEL_AND_RECOVER'){break}
        if ($retry -eq 0){Write-Host '[RAM] Temporary admission pressure; checking again with at most three one-second waits before deferring.'}
        $null=& $AdmissionDelay
        if ($AdmissionDeadline -le [datetime]::UtcNow.AddSeconds($MinimumRemainingSeconds) -or
            (Get-AdaptiveRamAction ([long](& $ReadAvailableRam))) -ceq 'CANCEL_AND_RECOVER'){break}
        $admissionDecision=& $AdmissionOperation
    }
    $admissionDecision
}
function Get-AdaptiveRateDecision {
    param(
        [object[]]$Samples = @(),
        [switch]$ScreeningComplete,
        [switch]$RepresentativeContext,
        [switch]$RetrievalPassed,
        [switch]$Stable,
        [int]$ContextTokens = 0
    )
    # Samples must describe repeated measurements of an identical configuration.
    # Do not use incomplete or failed measurements as zero-rate observations.
    $policy = Get-AdaptivePolicy
    $rates = @()
    foreach ($sample in $Samples) {
        if ($sample.Status -cne 'OK' -or $sample.OutputTokens -lt $policy.QuickOutputTokens) { continue }
        if ($sample.DoneReason -cnotin @('stop','length')) { continue }
        if ($null -eq $sample.Rate) { continue }
        $rate = [double]$sample.Rate
        if (![double]::IsFinite($rate) -or $rate -le 0) { continue }
        $rates += $rate
    }
    $decision = [ordered]@{
        Status = 'UNCONFIRMED'; ValidSamples = $rates.Count
        MinimumRate = $null; MaximumRate = $null; Prune = $false; QualityEligible = $false
    }
    if ($rates.Count -lt $policy.MinimumConfirmationSamples) { return $decision }
    $decision.MinimumRate = ($rates | Measure-Object -Minimum).Minimum
    $decision.MaximumRate = ($rates | Measure-Object -Maximum).Maximum
    # A caller must have exhausted bounded endpoint/rescue probes before pruning.
    if ($decision.MaximumRate -lt $policy.PruneBelowTokensPerSecond) {
        if ($ScreeningComplete) {
            $decision.Status = 'BELOW_PERFORMANCE_FLOOR'
            $decision.Prune = $true
        } else { $decision.Status = 'REDUCED_TUNING' }
    } elseif ($decision.MinimumRate -ge $policy.QualityMinTokensPerSecond) {
        $decision.Status = 'NORMAL_ADAPTIVE'
        $decision.QualityEligible = [bool]($ContextTokens -ge $policy.FunctionalMinContext -and $ContextTokens -in $policy.ContextSteps -and $RepresentativeContext -and $RetrievalPassed -and $Stable)
    } else { $decision.Status = 'REDUCED_TUNING' }
    return $decision
}
function Get-ComparableBranchKey {
    param([Parameter(Mandatory)]$Candidate)
    # Never infer dense/MoE, release, tuning or backend from parameter count alone.
    # Unknown metadata makes the candidate a singleton; it cannot inherit pruning.
    $parts = @()
    foreach ($field in @('Family','Release','Architecture','ModelKind','Tuning','Quantization','BackendProfile')) {
        $value = [string]$Candidate.$field
        if ([string]::IsNullOrWhiteSpace($value) -or $value -in @('unknown','unspecified','?')) { return $null }
        $parts += $value.Trim().ToLowerInvariant()
    }
    if ($Candidate.ModelKind -notin @('dense','moe')) { return $null }
    if ($null -eq $Candidate.ParametersB) { return $null }
    $size = [double]$Candidate.ParametersB
    if (![double]::IsFinite($size) -or $size -le 0) { return $null }
    if ($Candidate.ModelKind -eq 'moe') {
        # Different active parameter counts are not assumed monotonic.
        if ($null -eq $Candidate.ActiveParametersB) { return $null }
        $active = [double]$Candidate.ActiveParametersB
        if (![double]::IsFinite($active) -or $active -le 0 -or $active -gt $size) { return $null }
        $parts += $active.ToString('R',[cultureinfo]::InvariantCulture)
    }
    ConvertTo-Json -InputObject $parts -Compress
}
function Get-AdaptivePrunedDescendants {
    param(
        [Parameter(Mandatory)]$Ancestor,
        [Parameter(Mandatory)]$Decision,
        [object[]]$Candidates = @()
    )
    if (!$Decision.Prune -or $Decision.Status -cne 'BELOW_PERFORMANCE_FLOOR') { return }
    $branch = Get-ComparableBranchKey $Ancestor
    if (!$branch) { return }
    foreach ($candidate in $Candidates) {
        if ($candidate.Status -cne 'PENDING') { continue }
        if ((Get-ComparableBranchKey $candidate) -cne $branch) { continue }
        if ([double]$candidate.ParametersB -le [double]$Ancestor.ParametersB) { continue }
        [pscustomobject]@{
            Name = $candidate.Name
            Status = 'SKIPPED_ANCESTOR_BELOW_FLOOR'
            Ancestor = $Ancestor.Name
            AncestorMinimumRate = $Decision.MinimumRate
            AncestorMaximumRate = $Decision.MaximumRate
            BranchKey = $branch
            Rate = $null
            Quality = $null
        }
    }
}

function Get-AdaptiveGenerationWallBudget {
    param([int]$OutputTokens)
    $p=Get-AdaptivePolicy
    if ($OutputTokens -notin @(64,192)) {throw 'WALL_BUDGET: unsupported performance workload.'}
    # Operational wall budget, NOT a proof of API eval_count/eval_duration.
    [double]($p.GenerationWallBudgetMultiplier*$OutputTokens/$p.PruneBelowTokensPerSecond+$p.GenerationWallBudgetGraceSec)
}
