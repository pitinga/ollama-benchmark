#requires -Version 7.2
function Test-NativeSandboxSystemExport {
    param([Parameter(Mandatory)][ValidateSet('userenv.dll','kernel32.dll')][string]$Library,
        [Parameter(Mandatory)][string[]]$Exports)
    $handle = [IntPtr]::Zero
    try {
        $path = Join-Path ([Environment]::SystemDirectory) $Library
        if (![Runtime.InteropServices.NativeLibrary]::TryLoad($path,[ref]$handle)) { return $false }
        foreach ($name in $Exports) {
            $address = [IntPtr]::Zero
            if (![Runtime.InteropServices.NativeLibrary]::TryGetExport($handle,$name,[ref]$address)) { return $false }
        }
        return $true
    } catch { return $null } finally {
        if ($handle -ne [IntPtr]::Zero) { [Runtime.InteropServices.NativeLibrary]::Free($handle) }
    }
}
function Get-NativeSandboxWindowsPrerequisite {
    if (!$IsWindows) { throw 'SANDBOX: Windows inventory on a different platform.' }
    $nonElevated = $null
    $identity = $null
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        $nonElevated = !$identity.IsSystem -and !$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { $nonElevated = $null } finally { if ($identity) { $identity.Dispose() } }
    $profile = Test-NativeSandboxSystemExport 'userenv.dll' @('CreateAppContainerProfile','DeleteAppContainerProfile')
    $launch = Test-NativeSandboxSystemExport 'kernel32.dll' @('CreateProcessW','InitializeProcThreadAttributeList','UpdateProcThreadAttribute','DeleteProcThreadAttributeList')
    $appContainer = if ($profile -eq $false -or $launch -eq $false) { $false } elseif ($profile -eq $true -and $launch -eq $true) { $true } else { $null }
    @{NonElevated=$nonElevated; AppContainerApi=$appContainer; JobObjectApi=(Test-NativeSandboxSystemExport 'kernel32.dll' @('CreateJobObjectW','SetInformationJobObject','AssignProcessToJobObject','TerminateJobObject','QueryInformationJobObject'))}
    # Export availability is not proof of LPAC, ACLs, network isolation or resource enforcement.
}
