#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Advanced','Transport','OwnedServer')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
$root=Join-Path ([IO.Path]::GetTempPath()) ('owned-server-test-'+[guid]::NewGuid())
$null=[IO.Directory]::CreateDirectory($root)
try {
    $envBefore=$env:OLLAMA_HOST
    $profile=Get-AdaptiveControlledServerEnvironment q4_0 $root -Port 11435
    Assert-Equal $profile.OLLAMA_HOST '127.0.0.1:11435' 'private loopback endpoint'
    Assert-Equal $profile.OLLAMA_KV_CACHE_TYPE 'q4_0' 'quantized KV only'
    Assert-Equal $profile.OLLAMA_NO_CLOUD '1' 'cloud disabled'
    Assert-Equal $env:OLLAMA_HOST $envBefore 'parent environment unchanged'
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
            $job.Dispose()
            Assert-Equal $process.WaitForExit(10000) $true 'kill on close stops owned process'
        } finally {
            $job.Dispose()
            if ($process) {if (!$process.HasExited) {$process.Kill()};$process.Dispose()}
        }
    }
} finally {Remove-Item -LiteralPath $root -Recurse -Force}
Write-Host 'Owned server environment and Windows job controls passed.'
