#requires -Version 7.6
[CmdletBinding()]
param([string]$OllamaExecutable,[string]$Python,[string]$TaskBundle=(Join-Path $PSScriptRoot 'quality-data/tasks.json'),[string]$StateParent=$PSScriptRoot,
    [ValidateRange(0.1,12)][double]$Hours=12,[switch]$CheckOnly,[switch]$WithFunctional,
    [string]$CatalogPath,[string]$CatalogSha256,[string]$ReviewPath,[string]$ReviewSha256,
    [string]$AlpineImageTag,[string]$AlpineImageSha256)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$pinned=@(@($CatalogPath,$CatalogSha256,$ReviewPath,$ReviewSha256)|Where-Object {$_}).Count
if($pinned -notin @(0,4) -or ($pinned -and $CheckOnly)){throw 'RC: supply all four pinned input parameters only for execution.'}
$queueInputs=if($pinned){@{CatalogPath=$CatalogPath;CatalogSha256=$CatalogSha256;ReviewPath=$ReviewPath;ReviewSha256=$ReviewSha256}}else{@{Discover=$true}}
if (!$IsWindows -or $PSVersionTable.PSVersion.ToString() -cnotin @('7.6.10','7.7.0')){throw 'RC requires Windows and PowerShell 7.6.10 (LTS) or the previously tested 7.7.0.'}
if (!$OllamaExecutable){
    $command=Get-Command ollama.exe -CommandType Application -All -ErrorAction Stop|Where-Object {[IO.File]::Exists($_.Source)}|Select-Object -First 1
    if (!$command){throw 'RC requires pre-installed Ollama 0.40.21.'}
    $OllamaExecutable=$command.Source
}
if (![IO.File]::Exists($OllamaExecutable) -or [IO.Path]::GetFileName($OllamaExecutable) -ine 'ollama.exe'){
    throw 'RC requires an exact Ollama executable.'
}
# Always check the actual local resource/ownership prerequisites; no external
# evaluator processes are launched in the default mode.
foreach($module in @('Policy','Metadata','Transport','Checkpoint','Download','PrivateStore','OwnedServer','AlpineImage')){
    . (Join-Path $PSScriptRoot "adaptive/$module.ps1")
}
$OllamaExecutable=Assert-AdaptiveStagePath $OllamaExecutable
$StateParent=Assert-AdaptiveStagePath $StateParent -MayNotExist
$stateRoot=Assert-AdaptiveStagePath (Join-Path $StateParent 'ollama-benchmark-adaptive') -MayNotExist
$protected=$env:OLLAMA_MODELS
if (!$protected){$protected=[Environment]::GetEnvironmentVariable('OLLAMA_MODELS','User')}
if (!$protected){$protected=[Environment]::GetEnvironmentVariable('OLLAMA_MODELS','Machine')}
if (!$protected){$protected=Join-Path $HOME '.ollama/models'}
$protected=[IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($protected))
$null=Assert-AdaptiveSeparateStorePath $stateRoot $protected
if ($CheckOnly){Assert-AdaptiveNoOutstandingOwnership $stateRoot}
if (@(Get-AdaptivePrivatePortListeners 11435).Count){Write-Host '[SERVER] Preferred private port occupied; execution will select an alternative without stopping the listener.'}
$policy=Get-AdaptivePolicy
$freeRam=Get-AdaptivePhysicalFreeBytes
$freeDisk=[IO.DriveInfo]::new([IO.Path]::GetPathRoot($stateRoot)).AvailableFreeSpace
if ($freeRam -lt $policy.ReserveRamBytes){throw 'RC: physical RAM reserve not available.'}
if ($freeDisk -lt [math]::Max($policy.ModelDiskReserveBytes,$policy.ReportDiskReserveBytes)){throw 'RC: disk reserve not available.'}
if ($CheckOnly -and [IO.Directory]::Exists($stateRoot)){
    # Inspect existing session receipts without attempting to clear them.
    $logs=Assert-AdaptiveStagePath (Join-Path $stateRoot 'owned-server-logs') -MayNotExist
    if ([IO.Directory]::Exists($logs)){
        foreach($dir in [IO.Directory]::EnumerateDirectories($logs)){
            $receipt=Assert-AdaptiveStagePath (Join-Path $dir 'session.json') -MayNotExist
            if (![IO.File]::Exists($receipt) -or (Read-AdaptiveStageJson $receipt).State -cne 'STOPPED'){
                throw 'RC: unresolved private server receipt; explicit recovery required.'
            }
        }
    }
}
# Alpine golden image: fetch from GitHub Releases on first functional run,
# SHA256-verify, content-address cache. No embedded image in the PS1.
$alpineImagePath=$null
if ($WithFunctional){
    $alpineCacheRoot=Join-Path $stateRoot 'alpine-image-cache'
    $alpineImagePath=Assert-AdaptiveAlpineImageCached -CacheRoot $alpineCacheRoot -Tag $AlpineImageTag -ExpectedSha256 $AlpineImageSha256
    Write-Host "[ALPINE] Golden image ready: $alpineImagePath"
}
if (!$WithFunctional){
    [ordered]@{Status='PERFORMANCE_HEURISTIC_PREFLIGHT_PASSED';Mode='NO_DOCKER';PythonRequired=$false;DockerRequired=$false
        FreeRamBytes=$freeRam;FreeDiskBytes=$freeDisk;OllamaExecutable=$OllamaExecutable;HeuristicFixtures=14
        FunctionalStatus='FUNCTIONAL_DEFERRED_NO_SANDBOX';FunctionalScheduled=225;SweDeferred=105;FullQualityComplete=$false}|ConvertTo-Json -Compress
    if ($CheckOnly){return}
    Write-Host 'V3.8 RC: performance/context + eligible heuristic assessments; functional execution deferred (no sandbox).'
    & (Join-Path $PSScriptRoot 'Invoke-Ollama-PrivateQueue.ps1') @queueInputs -OllamaExecutable $OllamaExecutable -Python '' -TaskBundle '' -StateParent $StateParent -Hours $Hours
    return
}
if (!$Python){$Python=Join-Path $PSScriptRoot '.quality-venv/Scripts/python.exe'}
if (![IO.File]::Exists($Python)){throw 'RC requires the prepared dedicated Python virtual environment.'}
if (![IO.File]::Exists($TaskBundle)){throw 'RC requires the expanded-v5 task bundle. See docs/V3.8-RC-RUNBOOK.md.'}
& $Python (Join-Path $PSScriptRoot 'quality/rc_preflight.py') --tasks $TaskBundle
if ($LASTEXITCODE -ne 0){throw 'RC readiness failed; do not start the campaign.'}
if ($CheckOnly){return}
Write-Host 'V3.8 RC: 15 functional cohorts / 225 tasks + 14 heuristic fixtures; SWE deferred. Full release qualification remains open.'
if ($alpineImagePath){$env:ALPINE_IMAGE_PATH=$alpineImagePath}
& (Join-Path $PSScriptRoot 'Invoke-Ollama-PrivateQueue.ps1') @queueInputs -OllamaExecutable $OllamaExecutable -Python $Python -TaskBundle $TaskBundle -StateParent $StateParent -Hours $Hours -AlpineImagePath $alpineImagePath
