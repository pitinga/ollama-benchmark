#requires -Version 7.2
# Read-only, standalone POC. Does not launch any candidate or install a provider.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Readiness.ps1')
if ($IsWindows) {
    . (Join-Path $PSScriptRoot 'Windows.ps1')
    $report = New-NativeSandboxReadiness Windows (Get-NativeSandboxWindowsPrerequisite)
} elseif ($IsLinux) {
    . (Join-Path $PSScriptRoot 'Linux.ps1')
    $report = New-NativeSandboxReadiness Linux (Get-NativeSandboxLinuxPrerequisite)
} else {
    $report = New-NativeSandboxReadiness Unsupported @{}
}
$report | ConvertTo-Json -Depth 5
