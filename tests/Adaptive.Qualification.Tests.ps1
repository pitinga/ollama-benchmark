#requires -Version 7.2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../adaptive/Policy.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Scheduler.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Qualification.ps1')
$script:Checks=0
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected, got $Actual"};$script:Checks++}
function New-TestMeasurement($Probe,[double]$Rate,[bool]$Retrieval=$true,[bool]$ShortInput=$false,[string]$Status='OK') {
    @{Id=$Probe.Id;Context=$Probe.Context;Status=$Status;RetrievalPassed=$Retrieval;Stable=$true;Samples=@(1..2|ForEach-Object {
        @{Status='OK';InputTokens=if($ShortInput){100}else{$Probe.InputTarget};OutputTokens=$Probe.OutputTarget;DoneReason='length';Rate=$Rate}
    })}
}
$c=@{Name='example:2b';Digest=('a'*64);MaxContext=32768;Blocks=24}
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {param($candidate,$probe);New-TestMeasurement $probe 4.9}
Assert-Equal $d.Prune $true 'all endpoints and rescue confirmed slow'
Assert-Equal $d.Probes.Count 4 'bounded probes'
Assert-Equal $d.QualityEligible $false 'no quality for slow'
Assert-Equal $d.ContextResults.Count 0 'no context escalation for slow'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {param($candidate,$probe);New-TestMeasurement $probe 5}
Assert-Equal $d.Status 'REDUCED_TUNING_EXHAUSTED' 'exact floor gets representative tuning'
Assert-Equal $d.Prune $false 'exact five'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {param($candidate,$probe);New-TestMeasurement $probe 9.9}
Assert-Equal $d.QualityEligible $false 'no quality below ten'
Assert-Equal $d.Status 'REDUCED_TUNING_EXHAUSTED' 'limited representative tuning exhausted'
Assert-Equal ($d.RepresentativeTuningAttempts -gt 0) $true 'intermediate receives additional tuning'
Assert-Equal ($d.RepresentativeTuningAttempts -le 5) $true 'bounded alternatives'
Assert-Equal (@($d.ContextResults|Where-Object {$_.Context -gt 8192}).Count) 0 'no larger contexts below gate'
Assert-Equal (@($d.ContextResults|Where-Object {$_.Context -ne 8192}).Count) 0 'fixed 8K tuning'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {param($candidate,$probe)
    if($probe.Id -eq 'auto-gpu'){New-TestMeasurement $probe 4.8 $true $false 'RAM_LIMIT'}else{New-TestMeasurement $probe 4.8}
}
Assert-Equal $d.Prune $false 'RAM failure is not proof of low rate'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {param($candidate,$probe)
    if($probe.Kind -eq 'Context' -and $probe.Context -eq 16384){New-TestMeasurement $probe 9.8}else{New-TestMeasurement $probe 10}
}
Assert-Equal $d.Status 'QUALIFIED' 'representative context confirmed'
Assert-Equal $d.QualityContext 8192 'quality at representative not larger context'
Assert-Equal $d.Probes.Count 4 'two endpoints then 8K and 16K'
Assert-Equal $d.ContextResults.Count 2 'no escalation after failed 16K'
Assert-Equal $d.ContextResults[1].Decision.QualityEligible $false 'failed large context'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {param($candidate,$probe);New-TestMeasurement $probe 11 $false}
Assert-Equal $d.Status 'CONTEXT_NOT_QUALIFIED' 'retrieval failure'
Assert-Equal $d.QualityEligible $false 'no quality without retrieval'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {param($candidate,$probe);New-TestMeasurement $probe 11 $true ($probe.Kind -eq 'Context')}
Assert-Equal $d.QualityEligible $false 'short actual context rejected'
# Intermediate short-screen result can be rescued at 8K, then unlock
# quality and larger contexts using the exact winning options.
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {
    param($candidate,$probe)
    if($probe.Kind -eq 'Screen'){New-TestMeasurement $probe 8.8}
    elseif($probe.Id -eq 'tune-8192-batch-256'){New-TestMeasurement $probe 10}
    elseif($probe.Context -gt 8192){New-TestMeasurement $probe 9.5}
    else{New-TestMeasurement $probe 9.2}
}
Assert-Equal $d.Status 'QUALIFIED' 'intermediate rescued at 8K'
Assert-Equal $d.QualityEligible $true 'quality unlocked only after rescue'
Assert-Equal $d.QualitySettings.Batch 256 'winning batch retained'
Assert-Equal ($d.QualitySettings.Context) 8192 'quality context unchanged'
Assert-Equal (@($d.Probes|Where-Object {$_.Context -eq 16384})[0].Batch) 256 'larger context uses winner'
Assert-Equal (@($d.Probes|Where-Object {$_.Context -eq 32768}).Count) 0 'stop after slower 16K'
# Short-screen fast model with slow 8K also gets the bounded rescue.
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {
    param($candidate,$probe)
    if($probe.Kind -eq 'Screen'){New-TestMeasurement $probe 11}
    elseif($probe.Id -eq 'tune-8192-batch-512'){New-TestMeasurement $probe 10.2}
    else{New-TestMeasurement $probe 9.1}
}
Assert-Equal $d.QualityEligible $true 'fast short screen rescued at representative context'
Assert-Equal $d.QualitySettings.Batch 512 'second batch alternative'
# An invalid high-speed result must not replace a valid baseline or unlock quality.
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {
    param($candidate,$probe)
    if($probe.Id -like 'tune-*'){New-TestMeasurement $probe 15 $false}
    else{New-TestMeasurement $probe 8.5}
}
Assert-Equal $d.QualityEligible $false 'fast retrieval failures do not qualify'
Assert-Equal $d.RepresentativeBestDecision.MinimumRate 8.5 'valid baseline retained'
Assert-Equal (@($d.Probes|Where-Object {$_.Context -gt 8192}).Count) 0 'no escalation on invalid result'
$c.MaxContext=4096
$d=Invoke-AdaptiveModelQualification $c 12 -Measure {param($candidate,$probe);New-TestMeasurement $probe 11}
Assert-Equal $d.QualityContext 4096 'explicit fallback'
Assert-Equal $d.ContextResults[0].Fallback $true 'fallback labeled'
Assert-Equal $d.Probes.Count 2 'CPU endpoint and representative fallback'
$c.MaxContext=1024
$d=Invoke-AdaptiveModelQualification $c 12 -Measure {throw 'must not measure'}
Assert-Equal $d.Status 'UNSUPPORTED_PROFILE' 'unsupported model context'
Write-Host "$script:Checks adaptive qualification assertions passed."
