#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Advanced','Transport','Checkpoint','OwnedServer')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action}catch{$failed=$true};Assert-Equal $failed $true $Label}
$root=Join-Path ([IO.Path]::GetTempPath()) ('owned-server-test-'+[guid]::NewGuid())
$null=[IO.Directory]::CreateDirectory($root)
try {
    $envBefore=$env:OLLAMA_HOST
    $profile=Get-AdaptiveControlledServerEnvironment q4_0 $root -Port 11435
    Assert-Equal $profile.OLLAMA_HOST '127.0.0.1:11435' 'private loopback endpoint'
    Assert-Equal $profile.OLLAMA_KV_CACHE_TYPE 'q4_0' 'quantized KV only'
    Assert-Equal $profile.OLLAMA_NO_CLOUD '1' 'cloud disabled'
    Assert-Equal $env:OLLAMA_HOST $envBefore 'parent environment unchanged'
    $digest='a'*64
    $sample=@{Status='OK';EffectiveProfile=@{Status='VERIFIED'}}
    $summary=@{Protocol='3.8';Coverage='SINGLE_PRIVATE_STAGED_MODEL_PILOT';Completed=$true;TraversalFinished=$true
        Candidates=@(@{Name='benchmark-model:latest';Digest=$digest;DeferredProbes=0})
        Qualifications=@(@{Name='benchmark-model:latest';Digest=$digest;Status='BELOW_PERFORMANCE_FLOOR';StopReason='BELOW_PERFORMANCE_FLOOR'
            Prune=$true;QualityEligible=$false;Measurements=@($sample);Screen=@{Context=2048;AllProbesConfirmed=$true;ProbeCount=1;MaximumObservedRate=4.5}})}
    Assert-Equal (Get-AdaptivePrivatePilotRejection $summary $digest).State 'REJECTED' 'confirmed low speed eviction decision'
    $sample.EffectiveProfile.Status='UNVERIFIED'
    Assert-Equal ($null -eq (Get-AdaptivePrivatePilotRejection $summary $digest)) $true 'unknown cache never authorizes rejection'
    $sample.EffectiveProfile.Status='VERIFIED';$summary.Qualifications[0].QualityEligible=$true
    Assert-Equal ($null -eq (Get-AdaptivePrivatePilotRejection $summary $digest)) $true 'pending quality retained'
    $summary.Qualifications[0].QualityEligible=$false;$summary.Completed=$false
    Assert-Equal ($null -eq (Get-AdaptivePrivatePilotRejection $summary $digest)) $true 'incomplete campaign retained'
    $summary.Completed=$true;$summary.Qualifications[0].Screen.MaximumObservedRate=5
    Assert-Equal ($null -eq (Get-AdaptivePrivatePilotRejection $summary $digest)) $true 'floor is strict less than five'
    if ($IsWindows) {
        Initialize-AdaptiveOwnedJob
        $job=[AdaptiveBenchmark.OwnedJob]::new()
        $process=$null
        try {
            $info=[Diagnostics.ProcessStartInfo]::new()
            $info.FileName=Join-Path $PSHOME 'pwsh.exe'
            $info.UseShellExecute=$false;$info.CreateNoWindow=$true
            foreach($arg in @('-NoProfile','-NonInteractive','-Command','Start-Sleep -Seconds 60')){$info.ArgumentList.Add($arg)}
            $process=[Diagnostics.Process]::Start($info)
            $job.Assign($process)
            Assert-Equal $job.Contains($process) $true 'exact process job membership'
            Assert-Equal ($job.ActiveCount() -ge 1) $true 'active process count'
            $receipt=@{Pid=$process.Id;StartedUtcTicks=$process.StartTime.ToUniversalTime().Ticks.ToString([cultureinfo]::InvariantCulture)}
            $roundTrip=ConvertFrom-AdaptiveJson ([Text.Encoding]::UTF8.GetString((Get-AdaptiveJsonBytes $receipt)))
            $hash=(Get-FileHash -LiteralPath $process.Path -Algorithm SHA256).Hash.ToLowerInvariant()
            Assert-AdaptiveOwnedChildIdentity $job $process $roundTrip $process.Path $hash
            $wrong=@{}+$roundTrip;$wrong.StartedUtcTicks='1'
            Assert-Throws {Assert-AdaptiveOwnedChildIdentity $job $process $wrong $process.Path $hash} 'reject wrong creation time'
            $wrong=@{}+$roundTrip;$wrong.Pid=$process.Id+1
            Assert-Throws {Assert-AdaptiveOwnedChildIdentity $job $process $wrong $process.Path $hash} 'reject wrong PID'
            Assert-Throws {Assert-AdaptiveOwnedChildIdentity $job $process $roundTrip $process.Path ('a'*64)} 'reject wrong executable hash'
            Assert-Throws {Assert-AdaptiveOwnedChildIdentity $job $process $roundTrip 'C:\foreign.exe' $hash} 'reject wrong executable path'
            $job.Dispose()
            Assert-Equal $process.WaitForExit(10000) $true 'kill on close stops owned process'
        } finally {
            $job.Dispose()
            if ($process) {if (!$process.HasExited) {$process.Kill()};$process.Dispose()}
        }
    }
} finally {Remove-Item -LiteralPath $root -Recurse -Force}
Write-Host 'Owned server environment and Windows job controls passed.'
