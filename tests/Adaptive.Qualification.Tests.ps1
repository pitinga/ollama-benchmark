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
Assert-Equal $d.Status 'REDUCED_TUNING' 'exact floor not pruned'
Assert-Equal $d.Prune $false 'exact five'
$d=Invoke-AdaptiveModelQualification $c 12 -GpuAvailable -Measure {param($candidate,$probe);New-TestMeasurement $probe 9.9}
Assert-Equal $d.QualityEligible $false 'no quality below ten'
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
$c.MaxContext=4096
$d=Invoke-AdaptiveModelQualification $c 12 -Measure {param($candidate,$probe);New-TestMeasurement $probe 11}
Assert-Equal $d.QualityContext 4096 'explicit fallback'
Assert-Equal $d.ContextResults[0].Fallback $true 'fallback labeled'
Assert-Equal $d.Probes.Count 2 'CPU endpoint and representative fallback'
$c.MaxContext=1024
$d=Invoke-AdaptiveModelQualification $c 12 -Measure {throw 'must not measure'}
Assert-Equal $d.Status 'UNSUPPORTED_PROFILE' 'unsupported model context'
Write-Host "$script:Checks adaptive qualification assertions passed."
