#requires -Version 7.6
[CmdletBinding()]
param(
    [string]$Root=(Join-Path $PSScriptRoot '..'),
    [string[]]$AdditionalFiles=@(),
    [switch]$RequireExactLts
)
$ErrorActionPreference='Stop'
# Keep the supported LTS baseline separate from the host's current version.
# Parsing alone does not enforce #requires until a script is invoked.
$baseline=[version]'7.6.10'
if ($PSVersionTable.PSVersion -lt $baseline -or
    ($RequireExactLts -and $PSVersionTable.PSVersion.ToString() -cne $baseline.ToString())){
    throw "LTS_HOST: expected compatible PowerShell baseline $baseline; actual $($PSVersionTable.PSVersion)."
}

function Assert-LtsScriptRequirements {
    param($Ast,$ParseErrors,[string]$Label,[version]$Baseline)
    if (@($ParseErrors).Count -gt 0){
        throw "LTS_SYNTAX: $Label : $($ParseErrors[0].Message)"
    }
    $required=$Ast.ScriptRequirements.RequiredPSVersion
    if ($null -ne $required -and $required -gt $Baseline){
        throw "LTS_REQUIREMENT: $Label requires PowerShell $required, exceeding baseline $Baseline."
    }
}

# Positive and negative parser fixtures. These are parsed, never executed.
foreach ($fixture in @(
    @{Code='Write-Output "no requirement"';Accept=$true},
    @{Code='#requires -Version 7.2';Accept=$true},
    @{Code='#requires -Version 7.6';Accept=$true},
    @{Code='#requires -Version 7.6.10';Accept=$true},
    @{Code='#requires -Version 7.6.11';Accept=$false},
    @{Code='#requires -Version 7.7';Accept=$false},
    @{Code='#requires -Version 8.0';Accept=$false}
)){
    $tokens=$null;$parseErrors=$null
    $ast=[System.Management.Automation.Language.Parser]::ParseInput($fixture.Code,[ref]$tokens,[ref]$parseErrors)
    $rejected=$false
    try {Assert-LtsScriptRequirements $ast $parseErrors 'synthetic requirement' $baseline}
    catch {
        if ($_.Exception.Message -notlike 'LTS_REQUIREMENT:*'){throw}
        $rejected=$true
    }
    if ($rejected -eq $fixture.Accept){throw "LTS_FIXTURE: unexpected requirement decision: $($fixture.Code)"}
}

if (!(Test-Path -LiteralPath $Root -PathType Container)){throw "LTS_SCAN: missing scan root $Root"}
$files=@(Get-ChildItem -LiteralPath $Root -Recurse -File -Force |
    Where-Object {$_.Extension -in @('.ps1','.psm1','.psd1')})
if (!$files.Count){throw 'LTS_SCAN: no PowerShell files found.'}
foreach($path in $AdditionalFiles){
    $file=Get-Item -LiteralPath $path
    if ($file.PSIsContainer -or $file.Extension -notin @('.ps1','.psm1','.psd1')){throw "LTS_SCAN: invalid additional file $path"}
    $files+=@($file)
}
$seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach($file in $files){
    if (!$seen.Add($file.FullName)){continue}
    $tokens=$null;$parseErrors=$null
    $ast=[System.Management.Automation.Language.Parser]::ParseFile($file.FullName,[ref]$tokens,[ref]$parseErrors)
    Assert-LtsScriptRequirements $ast $parseErrors $file.FullName $baseline
}
Write-Host "LTS_COMPATIBILITY_PASSED: $($seen.Count) files; declared minimum <= $baseline; host $($PSVersionTable.PSVersion)."
