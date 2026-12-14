#requires -Version 7.2
# POC only. Prerequisite discovery is never permission to execute candidate code.
function New-NativeSandboxReadiness {
    param(
        [Parameter(Mandatory)][ValidateSet('Windows','Linux','Unsupported')][string]$Platform,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Checks
    )
    $required = switch -CaseSensitive ($Platform) {
        'Windows' { 'NonElevated'; 'AppContainerApi'; 'JobObjectApi' }
        'Linux' { 'NonElevated'; 'BubblewrapPresent'; 'CgroupV2'; 'CgroupMountWritable'; 'MemoryPidsControllers' }
        'Unsupported' { }
        default { throw 'SANDBOX: unknown platform.' }
    }
    $required = @($required | Where-Object { $_ })
    if ($Checks.Count -ne $required.Count -or @($Checks.Keys | Where-Object { $_ -cnotin $required }).Count) {
        throw 'SANDBOX: unexpected prerequisite schema.'
    }
    $normalized = [ordered]@{}
    $blockers = @(foreach ($key in $required) {
        $value = $Checks[$key]
        if ($null -ne $value -and $value -isnot [bool]) { throw 'SANDBOX: invalid prerequisite value.' }
        $normalized[$key] = $value
        if ($value -ne $true) { $key }
    })
    [ordered]@{
        Schema = 1
        Platform = $Platform
        Provider = switch ($Platform) { 'Windows' { 'AppContainer-LPAC-JobObject' }; 'Linux' { 'Bubblewrap-Seccomp-CgroupV2' }; default { 'None' } }
        Status = if ($Platform -ceq 'Unsupported') { 'UNSUPPORTED_PLATFORM' } elseif ($blockers.Count) { 'PREREQUISITES_BLOCKED' } else { 'PREREQUISITES_PRESENT_UNVERIFIED' }
        Checks = $normalized
        Blockers = $blockers
        IsolationVerified = $false
        CanExecuteGeneratedCode = $false
    }
}
