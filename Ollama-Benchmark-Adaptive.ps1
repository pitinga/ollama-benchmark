#requires -Version 7.2
[CmdletBinding()]
param([switch]$PilotInstalledOnly,[switch]$ExclusiveOllama,[switch]$EnableFunctionalPilot,
    [ValidateRange(0.1,12)][double]$Hours=12,[string]$ModelsDirectory,[string]$Python='python')
$ErrorActionPreference='Stop'
if (!$PilotInstalledOnly -or !$ExclusiveOllama) {
    throw 'Development pilot only. Explicitly use -PilotInstalledOnly -ExclusiveOllama after closing other Ollama clients. Not a V3.8 release.'
}
if (!$IsWindows) {throw 'Development pilot requires Windows.'}
foreach ($module in @('Policy','Metadata','Hardware','Compression','Scheduler','Qualification','Transport','Runtime','Checkpoint','Campaign','Functional')) {
    . (Join-Path $PSScriptRoot "adaptive/$module.ps1")
}
$deadline=[datetime]::UtcNow.AddHours($Hours)
$root=Join-Path $PSScriptRoot 'ollama-benchmark-adaptive'
if (!$ModelsDirectory) {
    $ModelsDirectory=$env:OLLAMA_MODELS
    if (!$ModelsDirectory) {$ModelsDirectory=[Environment]::GetEnvironmentVariable('OLLAMA_MODELS','User')}
    if (!$ModelsDirectory) {$ModelsDirectory=[Environment]::GetEnvironmentVariable('OLLAMA_MODELS','Machine')}
    if (!$ModelsDirectory) {$ModelsDirectory=Join-Path $HOME '.ollama/models'}
}
$ModelsDirectory=[IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($ModelsDirectory))
$locks=Enter-AdaptiveCampaignLocks $PSScriptRoot
try {
    Assert-AdaptiveNoOutstandingOwnership $root
    $server=Get-AdaptivePilotServerIdentity
    $version=(Invoke-AdaptiveLocalRequest '/api/version' $null 15 $deadline).Data.version
    if (!$version) {throw 'PROFILE: missing Ollama version.'}
    $running=(Invoke-AdaptiveLocalRequest '/api/ps' $null 15 $deadline).Data.models
    if (($running -isnot [array] -and $running -isnot [System.Collections.IList]) -or $running.Count) {throw 'OWNERSHIP: Ollama must be idle.'}
    $hardware=Get-AdaptivePilotHardware
    $catalog=Get-AdaptiveInstalledPilotCatalog $deadline
    $catalogHash=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $catalog)
    $source=@(Get-ChildItem (Join-Path $PSScriptRoot 'adaptive') -Filter '*.ps1' -File|Sort-Object Name|ForEach-Object {
        [ordered]@{Name=$_.Name;Hash=(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash}
    })
    $source+=@([ordered]@{Name='entry';Hash=(Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash})
    $identity=[ordered]@{Protocol='3.8';Hardware=$hardware;OllamaVersion=$version;CatalogSha256=$catalogHash
        SourceSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $source));Workload=(Get-AdaptivePolicy)
        RuntimeProfile=$server;ModelsDirectory=$ModelsDirectory;Mode='INSTALLED_ONLY_PILOT'}
    $store=New-AdaptiveCampaignStore $root $identity
    $catalogPath=Join-Path $store.Directory 'installed-catalog.json'
    if (![IO.File]::Exists($catalogPath)) {Write-AdaptiveAtomicBytes $catalogPath (Get-AdaptiveJsonBytes $catalog)}
    if ((Get-FileHash -LiteralPath $catalogPath -Algorithm SHA256).Hash -ine $catalogHash) {throw 'CATALOG: snapshot integrity mismatch.'}
    $admit={
        param($candidate,$probe)
        $estimate=Get-AdaptiveContextBufferEstimate $candidate $probe.Context
        if (!$estimate) {return @{Status='METADATA_REQUIRED'}}
        $available=Get-AdaptivePhysicalFreeBytes
        $observed=@{TotalRamBytes=$hardware.RamBytes;AvailableRamBytes=$available
            ModelDiskFreeBytes=(Get-AdaptiveDiskBytes $ModelsDirectory);ReportDiskFreeBytes=(Get-AdaptiveDiskBytes $root)
            DownloadRemainingBytes=0;DedicatedVerified=$false;DedicatedShared=$true}
        Get-AdaptiveHardwareAdmission $candidate $observed $estimate.Bytes
    }
    $journal={param($state,$candidate,$probe) Set-AdaptiveOwnershipJournal $store $state $candidate $probe}
    $measure={
        param($candidate,$probe)
        $now=Get-AdaptivePilotServerIdentity
        if ((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $now)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $server))) {throw 'PROFILE: server changed.'}
        Write-Host "$($candidate.Name) | context $($probe.Context) | $($probe.Id)"
        Invoke-AdaptiveRuntimeProbe $candidate $probe $deadline $admit $journal
    }
    $performance=Invoke-AdaptivePerformanceCampaign $catalog $store $hardware $deadline $measure
} finally {
    foreach ($lock in $locks) {$lock.Dispose()}
}
Write-Host "Performance results: $($store.Directory)"
# Functional companion takes both locks itself. Do not launch automatically
# until the operator explicitly requests this experimental three-suite pilot.
if ($EnableFunctionalPilot -and $performance.TraversalFinished) {
    $bundle=Join-Path $PSScriptRoot 'quality-data/tasks.json'
    if (![IO.File]::Exists($bundle)) {throw 'QUALITY: prepare trusted task bundle first.'}
    foreach ($q in @($performance.Qualifications|Where-Object {$_.QualityEligible -eq $true})) {
        $remaining=($deadline-[datetime]::UtcNow).TotalHours
        if ($remaining -le 0.05) {break}
        if ((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes (Get-AdaptivePilotServerIdentity))) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $server))) {throw 'PROFILE: server changed before functional handoff.'}
        $result=Invoke-AdaptiveFunctionalBenchmarks $q $version $store.Directory $Python $bundle ([math]::Min(12,$remaining))
        Write-Host "$($q.Name) | functional $($result.Status)"
        if ($result.ExitCode -ne 0) {break}
    }
}
