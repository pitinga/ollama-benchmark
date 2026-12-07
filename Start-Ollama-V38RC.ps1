#requires -Version 7.7
[CmdletBinding()]
param([string]$OllamaExecutable,[string]$Python,[string]$TaskBundle=(Join-Path $PSScriptRoot 'quality-data/tasks.json'),[string]$StateParent=$PSScriptRoot,
    [ValidateRange(0.1,12)][double]$Hours=12,[switch]$CheckOnly)
$ErrorActionPreference='Stop'
if (!$IsWindows -or $PSVersionTable.PSVersion.ToString() -cne '7.7.0'){throw 'RC requires Windows and PowerShell 7.7.0.'}
if (!$OllamaExecutable){
    $command=Get-Command ollama.exe -CommandType Application -All -ErrorAction Stop|Where-Object {[IO.File]::Exists($_.Source)}|Select-Object -First 1
    if (!$command){throw 'RC requires pre-installed Ollama 0.40.21.'}
    $OllamaExecutable=$command.Source
}
if (![IO.File]::Exists($OllamaExecutable) -or [IO.Path]::GetFileName($OllamaExecutable) -ine 'ollama.exe'){
    throw 'RC requires an exact Ollama executable.'
}
if (!$Python){$Python=Join-Path $PSScriptRoot '.quality-venv/Scripts/python.exe'}
if (![IO.File]::Exists($Python)){throw 'RC requires the prepared dedicated Python virtual environment.'}
if (![IO.File]::Exists($TaskBundle)){throw 'RC requires the expanded-v5 task bundle. See docs/V3.8-RC-RUNBOOK.md.'}
& $Python (Join-Path $PSScriptRoot 'quality/rc_preflight.py') --tasks $TaskBundle
if ($LASTEXITCODE -ne 0){throw 'RC readiness failed; do not start the campaign.'}
if ($CheckOnly){return}
Write-Host 'V3.8 RC: 15 functional cohorts / 225 tasks + 14 heuristic fixtures; SWE deferred. Full release qualification remains open.'
& (Join-Path $PSScriptRoot 'Invoke-Ollama-PrivateQueue.ps1') -Discover -OllamaExecutable $OllamaExecutable -Python $Python -TaskBundle $TaskBundle -StateParent $StateParent -Hours $Hours
