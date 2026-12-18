#requires -Version 7.2
function Get-NativeSandboxCgroupMount {
    param([string[]]$MountInfo)
    $mounts = @(foreach ($line in $MountInfo) {
        $halves = $line -split ' - ',2
        if ($halves.Count -ne 2) { continue }
        $fields = $halves[0] -split ' '
        if ($fields.Count -lt 6 -or $fields[4] -cne '/sys/fs/cgroup') { continue }
        $fs = $halves[1] -split ' '
        if ($fs.Count -lt 3) { continue }
        [ordered]@{ Type=$fs[0]; VfsOptions=($fields[5] -split ','); SuperOptions=($fs[2] -split ',') }
    })
    if ($mounts.Count -gt 1) { return @{Present=$null; Writable=$null} }
    if ($mounts.Count -eq 0) { return @{Present=$null; Writable=$null} }
    $mount = $mounts[0]
    if ($mount.Type -cne 'cgroup2') { return @{Present=$false; Writable=$false} }
    $writable = if ('ro' -cin $mount.VfsOptions -or 'ro' -cin $mount.SuperOptions) { $false }
        elseif ('rw' -cin $mount.VfsOptions -and 'rw' -cin $mount.SuperOptions) { $true } else { $null }
    @{Present=$true; Writable=$writable}
}
function Get-NativeSandboxNonElevated {
    param([string[]]$ProcessStatus)
    $uid = @($ProcessStatus | Where-Object { $_ -cmatch '^Uid:' })
    if ($uid.Count -ne 1 -or $uid[0] -cnotmatch '^Uid:\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s*$') { return $null }
    return ('0' -cnotin @($Matches[1],$Matches[2],$Matches[3],$Matches[4]))
}
function Get-NativeSandboxLinuxPrerequisite {
    if (!$IsLinux) { throw 'SANDBOX: Linux inventory on a different platform.' }
    $checks = @{NonElevated=$null; BubblewrapPresent=$null; CgroupV2=$null; CgroupMountWritable=$null; MemoryPidsControllers=$null}
    try { $checks.NonElevated = Get-NativeSandboxNonElevated ([IO.File]::ReadAllLines('/proc/self/status')) } catch { $checks.NonElevated = $null }
    # Observe standard installation paths only. Presence is not package provenance or executable admission.
    $checks.BubblewrapPresent = [bool](@('/usr/bin/bwrap','/bin/bwrap','/usr/local/bin/bwrap') | Where-Object { [IO.File]::Exists($_) })
    try {
        $mount = Get-NativeSandboxCgroupMount ([IO.File]::ReadAllLines('/proc/self/mountinfo'))
        $checks.CgroupV2 = $mount.Present
        $checks.CgroupMountWritable = $mount.Writable
    } catch { $checks.CgroupV2 = $null; $checks.CgroupMountWritable = $null }
    if ($checks.CgroupV2 -eq $true) {
        try {
            $controllers = [IO.File]::ReadAllText('/sys/fs/cgroup/cgroup.controllers').Trim() -split '\s+'
            $checks.MemoryPidsControllers = ('memory' -cin $controllers -and 'pids' -cin $controllers)
        } catch { $checks.MemoryPidsControllers = $null }
    }
    # A writable mount and controllers do not prove delegation or actual limits.
    $checks
}
