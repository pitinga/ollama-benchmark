#requires -Version 7.2
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../sandbox/Readiness.ps1')
. (Join-Path $PSScriptRoot '../sandbox/Linux.ps1')
. (Join-Path $PSScriptRoot '../sandbox/Windows.ps1')
$count = 0
function Assert-Equal($Actual, $Expected, [string]$Case) {
    if ($Actual -cne $Expected) { throw "${Case}: expected $Expected; got $Actual" }
    $script:count++
}
function Assert-Refused([scriptblock]$Action, [string]$Case) {
    $refused = $false
    try { $null = & $Action } catch { $refused = $true }
    Assert-Equal $refused $true $Case
}
$mount = '59 55 0:24 / /sys/fs/cgroup ro,nosuid,nodev,noexec - cgroup2 cgroup2 rw,nsdelegate'
$linux = @{NonElevated=$true; BubblewrapPresent=$true; CgroupV2=$true; CgroupMountWritable=$true; MemoryPidsControllers=$true}
$ready = New-NativeSandboxReadiness Linux $linux
Assert-Equal $ready.Status 'PREREQUISITES_PRESENT_UNVERIFIED' 'Linux prerequisites'
Assert-Equal $ready.CanExecuteGeneratedCode $false 'Never authorize from prerequisites'
$linux.CgroupMountWritable = $false
$blocked = New-NativeSandboxReadiness Linux $linux
Assert-Equal $blocked.Status 'PREREQUISITES_BLOCKED' 'Read-only cgroup blocks'
Assert-Equal ($blocked.Blockers -join ',') 'CgroupMountWritable' 'Exact blocker'
$linux.CgroupMountWritable = $null
Assert-Equal (New-NativeSandboxReadiness Linux $linux).Status 'PREREQUISITES_BLOCKED' 'Unknown fails closed'
$linux.CgroupMountWritable = 'true'
Assert-Refused { New-NativeSandboxReadiness Linux $linux } 'Reject string boolean'
$linux.Remove('CgroupMountWritable')
Assert-Refused { New-NativeSandboxReadiness Linux $linux } 'Reject missing field'
$linux.CgroupMountWritable = $true
$linux.Extra = $true
Assert-Refused { New-NativeSandboxReadiness Linux $linux } 'Reject extra field'
$win = @{NonElevated=$true; AppContainerApi=$true; JobObjectApi=$true}
Assert-Equal (New-NativeSandboxReadiness Windows $win).CanExecuteGeneratedCode $false 'Windows API is not qualification'
$win.NonElevated = $false
Assert-Equal (New-NativeSandboxReadiness Windows $win).Status 'PREREQUISITES_BLOCKED' 'Elevated account blocked'
Assert-Equal (New-NativeSandboxReadiness Unsupported @{}).Status 'UNSUPPORTED_PLATFORM' 'Unsupported platform'
Assert-Equal (Get-NativeSandboxCgroupMount @($mount)).Writable $false 'VFS read-only overrides superblock'
Assert-Equal (Get-NativeSandboxCgroupMount @($mount.Replace(' ro,nosuid',' rw,nosuid'))).Writable $true 'Read-write mount observed'
Assert-Equal (Get-NativeSandboxCgroupMount @($mount.Replace('cgroup2 cgroup2','cgroup cgroup'))).Present $false 'Legacy cgroup not accepted'
Assert-Equal (Get-NativeSandboxCgroupMount @($mount,$mount)).Writable $null 'Ambiguous mount fails closed'
Assert-Equal (Get-NativeSandboxNonElevated @('Uid:' + "`t1000`t1000`t1000`t1000")) $true 'Non-root uid'
Assert-Equal (Get-NativeSandboxNonElevated @('Uid:' + "`t1000`t0`t0`t1000")) $false 'Effective root uid'
Assert-Equal (Get-NativeSandboxNonElevated @('Name: fixture')) $null 'Missing uid'
Assert-Equal (Get-NativeSandboxNonElevated @('Uid: 1000 1000 0 1000')) $false 'Saved root uid'
if ($IsLinux) {
    $actual = New-NativeSandboxReadiness Linux (Get-NativeSandboxLinuxPrerequisite)
    Assert-Equal $actual.CanExecuteGeneratedCode $false 'Live Linux preflight never authorizes'
} elseif ($IsWindows) {
    $actual = New-NativeSandboxReadiness Windows (Get-NativeSandboxWindowsPrerequisite)
    Assert-Equal $actual.CanExecuteGeneratedCode $false 'Live Windows preflight never authorizes'
}
Write-Output "PASS: $count sandbox readiness assertions"
