#requires -Version 7.2
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../adaptive/Policy.ps1')
$script:Checks = 0
function Assert-Equal($Actual,$Expected,[string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label : expected $Expected, got $Actual" }
    $script:Checks++
}
function New-Sample([double]$Rate,[string]$Status='OK',[int]$Tokens=64,[string]$Reason='length') {
    @{Rate=$Rate;Status=$Status;OutputTokens=$Tokens;DoneReason=$Reason}
}
$p = Get-AdaptivePolicy
Assert-Equal $p.Protocol '3.8' 'protocol'
Assert-Equal $p.PerformanceWorkload 'RAW_CODE_CONTINUATION_V1' 'versioned performance workload'
Assert-Equal $p.ReserveRamBytes 1073741824 'reserve'
Assert-Equal $p.EmergencyRamBytes 536870912 'floor'
Assert-Equal ($p.OutputRoot -ne $p.HistoricalRoot) $true 'separate roots'
Assert-Equal (Get-AdaptiveRamAction (512MB-1)) 'CANCEL_AND_RECOVER' 'below floor'
Assert-Equal (Get-AdaptiveRamAction 512MB) 'NO_NEW_WORK' 'exact floor'
Assert-Equal (Get-AdaptiveRamAction (1GB-1)) 'NO_NEW_WORK' 'below reserve'
Assert-Equal (Get-AdaptiveRamAction 1GB) 'ADMIT_IF_OTHER_GUARDS_PASS' 'exact reserve'
$slow = @((New-Sample 4.8),(New-Sample 4.9))
$d = Get-AdaptiveRateDecision $slow -ScreeningComplete
Assert-Equal $d.Status 'BELOW_PERFORMANCE_FLOOR' 'confirmed low'
Assert-Equal $d.Prune $true 'confirmed prune'
Assert-Equal (Get-AdaptiveRateDecision $slow).Prune $false 'unfinished screening'
Assert-Equal (Get-AdaptiveRateDecision @((New-Sample 4.9))).Prune $false 'single sample'
Assert-Equal (Get-AdaptiveRateDecision @((New-Sample 4.9),(New-Sample 5)) -ScreeningComplete).Prune $false 'exact 5 not pruned'
Assert-Equal (Get-AdaptiveRateDecision @((New-Sample 5),(New-Sample 5)) -ScreeningComplete).Status 'REDUCED_TUNING' 'exact 5'
Assert-Equal (Get-AdaptiveRateDecision @((New-Sample 9.99),(New-Sample 10)) -RepresentativeContext -RetrievalPassed -Stable).QualityEligible $false 'mixed gate'
$fast = @((New-Sample 10),(New-Sample 10))
Assert-Equal (Get-AdaptiveRateDecision $fast).Status 'NORMAL_ADAPTIVE' 'exact 10'
Assert-Equal (Get-AdaptiveRateDecision $fast).QualityEligible $false 'short context'
Assert-Equal (Get-AdaptiveRateDecision $fast -RepresentativeContext -Stable).QualityEligible $false 'no retrieval'
Assert-Equal (Get-AdaptiveRateDecision $fast -RepresentativeContext -RetrievalPassed).QualityEligible $false 'unstable'
Assert-Equal (Get-AdaptiveRateDecision $fast -RepresentativeContext -RetrievalPassed -Stable -ContextTokens 8192).QualityEligible $false '8K not eligible'
Assert-Equal (Get-AdaptiveRateDecision $fast -RepresentativeContext -RetrievalPassed -Stable -ContextTokens 16384).QualityEligible $true '16K qualified'
Assert-Equal (Get-AdaptiveRateDecision $fast -RepresentativeContext -RetrievalPassed -Stable -ContextTokens 32768).QualityEligible $true '32K qualified'
Assert-Equal (Get-AdaptiveRateDecision @((New-Sample 4.5),(New-Sample 1 'TIMEOUT')) -ScreeningComplete).Prune $false 'timeout not evidence'
Assert-Equal (Get-AdaptiveRateDecision @((New-Sample 4.5),(New-Sample 1 'OK' 10)) -ScreeningComplete).Prune $false 'short response'
Assert-Equal (Get-AdaptiveRateDecision @((New-Sample 4.5),(New-Sample 1 'OK' 64 'unknown')) -ScreeningComplete).Prune $false 'unknown termination'
Assert-Equal (Get-AdaptiveRateDecision @((New-Sample 4.5),(New-Sample ([double]::NaN))) -ScreeningComplete).Prune $false 'invalid rate'
function New-Node([string]$Name,[double]$Size,[string]$Quant='q4_k_m',[string]$Kind='dense',[string]$Status='PENDING',[string]$Release='1') {
    @{Name=$Name;Family='example';Release=$Release;Architecture='arch';ModelKind=$Kind;Tuning='instruct';Quantization=$Quant;BackendProfile='local';ParametersB=$Size;Status=$Status}
}
$a = New-Node 'example:2b' 2
$nodes = @(
    (New-Node 'example:1b' 1)
    (New-Node 'example:2b-alias' 2)
    (New-Node 'example:4b' 4)
    (New-Node 'example:8b' 8)
    (New-Node 'example:8b-q8' 8 'q8_0')
    (New-Node 'example:8b-moe' 8 'q4_k_m' 'moe')
    (New-Node 'example:16b' 16 'q4_k_m' 'dense' 'MEASURED')
    (New-Node 'example:8b-new' 8 'q4_k_m' 'dense' 'PENDING' '2')
    (New-Node 'example:8b-unknown' 8 'unknown')
)
$pruned = @(Get-AdaptivePrunedDescendants $a $d $nodes)
Assert-Equal $pruned.Count 2 'only comparable larger pending nodes'
Assert-Equal ($pruned.Name -join ',') 'example:4b,example:8b' 'pruned names'
Assert-Equal $pruned[0].Status 'SKIPPED_ANCESTOR_BELOW_FLOOR' 'skip reason'
Assert-Equal ($null -eq $pruned[0].Rate) $true 'no invented speed'
Assert-Equal ($null -eq $pruned[0].Quality) $true 'no invented quality'
Assert-Equal @(Get-AdaptivePrunedDescendants $a (Get-AdaptiveRateDecision $fast) $nodes).Count 0 'no prune when fast'
$a.Architecture = 'unknown'
Assert-Equal @(Get-AdaptivePrunedDescendants $a $d $nodes).Count 0 'unknown metadata no inheritance'
Write-Host "$script:Checks adaptive policy assertions passed."
