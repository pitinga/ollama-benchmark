#requires -Version 7.2
[CmdletBinding()]
param([switch]$PilotInstalledOnly,[switch]$ExclusiveOllama,[switch]$EnableFunctionalPilot,[switch]$EnableHeuristicPilot,[switch]$ExportSanitized,
    [ValidateRange(0.1,12)][double]$Hours=12,[string]$ModelsDirectory,[string]$Python='python',[string]$ControlledServerManifest,[string]$RemoteCatalogPath,[string]$RemoteCatalogSha256)
$ErrorActionPreference='Stop'
if (!$PilotInstalledOnly -or !$ExclusiveOllama) {
    throw 'Development pilot only. Explicitly use -PilotInstalledOnly -ExclusiveOllama after closing other Ollama clients. Not a V3.8 release.'
}
if (!$IsWindows) {throw 'Development pilot requires Windows.'}
if ([bool]$RemoteCatalogPath -ne [bool]$RemoteCatalogSha256) {throw 'CATALOG: both remote snapshot path and SHA256 required.'}
if ($ControlledServerManifest -and $EnableFunctionalPilot) {throw 'PROFILE: functional replay of controlled profiles is not yet validated.'}
foreach ($module in @('Policy','Metadata','RemoteCatalog','Hardware','Compression','Scheduler','Qualification','Transport','Advanced','Runtime','Checkpoint','Campaign','Functional','Heuristic','Reports')) {
    . (Join-Path $PSScriptRoot "adaptive/$module.ps1")
}
$sessionStartUtc=[datetime]::UtcNow
$deadline=$sessionStartUtc.AddHours($Hours)
$root=Join-Path $PSScriptRoot 'ollama-benchmark-adaptive'
if (!$ModelsDirectory) {
    $ModelsDirectory=$env:OLLAMA_MODELS
    if (!$ModelsDirectory) {$ModelsDirectory=[Environment]::GetEnvironmentVariable('OLLAMA_MODELS','User')}
    if (!$ModelsDirectory) {$ModelsDirectory=[Environment]::GetEnvironmentVariable('OLLAMA_MODELS','Machine')}
    if (!$ModelsDirectory) {$ModelsDirectory=Join-Path $HOME '.ollama/models'}
}
$ModelsDirectory=[IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($ModelsDirectory))
$locks=Enter-AdaptiveCampaignLocks $PSScriptRoot
$campaignFailure=$null
try {
    Assert-AdaptiveNoOutstandingOwnership $root
    $server=Get-AdaptivePilotServerIdentity
    $version=(Invoke-AdaptiveLocalRequest '/api/version' $null 15 $deadline).Data.version
    if (!$version) {throw 'PROFILE: missing Ollama version.'}
    $controlled=$null
    if ($ControlledServerManifest) {
        $controlled=Read-AdaptiveControlledManifest $ControlledServerManifest $root $server $version $ModelsDirectory
        $server.Mode='CONTROLLED_SERVER_PILOT'
        $server.RequestedKvCache=$controlled.RequestedKvCache
        $server.RequestedFlashAttention=$true
        $server.ManifestSha256=(Get-FileHash -LiteralPath $ControlledServerManifest -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    $serverProcessIdentity=Get-AdaptivePilotServerIdentity
    if ($serverProcessIdentity.ProcessId -ne $server.ProcessId -or $serverProcessIdentity.StartedUtc -cne $server.StartedUtc) {throw 'PROFILE: server changed during initialization.'}
    $verifiedCacheByDigest=@{}
    $running=(Invoke-AdaptiveLocalRequest '/api/ps' $null 15 $deadline).Data.models
    if (($running -isnot [array] -and $running -isnot [System.Collections.IList]) -or $running.Count) {throw 'OWNERSHIP: Ollama must be idle.'}
    $hardware=Get-AdaptivePilotHardware
    $catalog=Get-AdaptiveInstalledPilotCatalog $deadline
    if ($RemoteCatalogPath) {
        $remote=Read-AdaptiveRemoteCatalog $RemoteCatalogPath $RemoteCatalogSha256 $version
        $catalog=Merge-AdaptiveRemoteCatalog $catalog $remote $RemoteCatalogSha256
    }
    $catalogHash=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $catalog)
    $source=@(Get-AdaptiveStageSourceRecords $PSScriptRoot 'Pilot')
    $source+=@([ordered]@{Name='entry';Hash=(Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash})
    $identity=[ordered]@{Protocol='3.8';Hardware=$hardware;OllamaVersion=$version;CatalogSha256=$catalogHash
        SourceSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $source));Workload=(Get-AdaptivePolicy)
        RuntimeProfile=$server;ModelsDirectory=$ModelsDirectory;Mode='INSTALLED_ONLY_PILOT'}
    $store=New-AdaptiveCampaignStore $root $identity
    $catalogPath=Join-Path $store.Directory 'campaign-catalog.json'
    if (![IO.File]::Exists($catalogPath)) {Write-AdaptiveAtomicBytes $catalogPath (Get-AdaptiveJsonBytes $catalog)}
    if ((Get-FileHash -LiteralPath $catalogPath -Algorithm SHA256).Hash -ine $catalogHash) {throw 'CATALOG: snapshot integrity mismatch.'}
    $admit={
        param($candidate,$probe)
        $estimate=if ($controlled -and $verifiedCacheByDigest[$candidate.Digest] -ceq $controlled.RequestedKvCache) {
            Get-AdaptiveContextBufferEstimate $candidate $probe.Context -EffectiveKvCache $controlled.RequestedKvCache -VerifiedFlashAttention
        } else {Get-AdaptiveContextBufferEstimate $candidate $probe.Context}
        if (!$estimate) {return @{Status='METADATA_REQUIRED'}}
        $available=Get-AdaptivePhysicalFreeBytes
        $observed=@{TotalRamBytes=$hardware.RamBytes;AvailableRamBytes=$available
            ModelDiskFreeBytes=(Get-AdaptiveDiskBytes $ModelsDirectory);ReportDiskFreeBytes=(Get-AdaptiveDiskBytes $root)
            SharedDiskVolume=([IO.Path]::GetPathRoot($ModelsDirectory) -ieq [IO.Path]::GetPathRoot($root));DedicatedVerified=$false;DedicatedShared=$true}
        Get-AdaptiveHardwareAdmission $candidate $observed $estimate.Bytes
    }
    $journal={param($state,$candidate,$probe) Set-AdaptiveOwnershipJournal $store $state $candidate $probe}
    $profileStart={param($candidate,$probe) New-AdaptiveLogCursor $controlled}
    $profileVerify={param($candidate,$probe,$cursor) Get-AdaptiveRunnerLaunchEvidence (Read-AdaptiveFreshLog $controlled $cursor) $controlled.RequestedKvCache -Probe $probe}
    $measure={
        param($candidate,$probe)
        $now=Get-AdaptivePilotServerIdentity
        if ((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $now)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $serverProcessIdentity))) {throw 'PROFILE: server changed.'}
        Write-Host "$($candidate.Name) | context $($probe.Context) | $($probe.Id)"
        if ($controlled) {
            $measurement=Invoke-AdaptiveRuntimeProbe $candidate $probe $deadline $admit $journal -ProfileStart $profileStart -ProfileVerify $profileVerify
            if ($measurement.Status -ceq 'OK' -and $measurement.EffectiveProfile.Status -ceq 'VERIFIED') {$verifiedCacheByDigest[$candidate.Digest]=$controlled.RequestedKvCache}
            elseif ($measurement.Status -ceq 'PROFILE_UNVERIFIED') {$verifiedCacheByDigest.Remove($candidate.Digest)}
            $measurement
        } else {Invoke-AdaptiveRuntimeProbe $candidate $probe $deadline $admit $journal}
    }
    $performance=Invoke-AdaptivePerformanceCampaign $catalog $store $hardware $deadline $measure -SessionStartUtc $sessionStartUtc -ExportSanitized:$ExportSanitized -EnableVerifiedMMap:([bool]$controlled)
    if (($EnableHeuristicPilot -or $EnableFunctionalPilot) -and $performance.TraversalFinished) {
        $reviewMeasure={
            param($candidate,$probe,$case)
            if ((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes (Get-AdaptivePilotServerIdentity))) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $serverProcessIdentity))) {throw 'PROFILE: server changed before review.'}
            if ($controlled) {Invoke-AdaptiveRuntimeProbe $candidate $probe $deadline $admit $journal -ProfileStart $profileStart -ProfileVerify $profileVerify -ReviewCase $case}
            else {Invoke-AdaptiveRuntimeProbe $candidate $probe $deadline $admit $journal -ReviewCase $case}
        }
        Invoke-AdaptiveHeuristicReviews $performance.Qualifications $catalog $store $version $deadline $reviewMeasure
        Write-AdaptiveCampaignReport $store $performance $deadline $sessionStartUtc -ExportSanitized:$ExportSanitized
    }
} catch {
    $campaignFailure=$_.Exception
    throw
} finally {
    Exit-AdaptiveCampaignLocks $locks -PrimaryException $campaignFailure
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
        if ((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes (Get-AdaptivePilotServerIdentity))) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $serverProcessIdentity))) {throw 'PROFILE: server changed before functional handoff.'}
        $result=Invoke-AdaptiveFunctionalBenchmarks $q $version $store.Directory $Python $bundle ([math]::Min(12,$remaining))
        Write-Host "$($q.Name) | functional $($result.Status)"
        # The Python companion has released its locks. Reacquire both before
        # reading or updating the shared campaign report.
        $reportLocks=Enter-AdaptiveCampaignLocks $PSScriptRoot
        $reportFailure=$null
        try {Write-AdaptiveCampaignReport $store $performance $deadline $sessionStartUtc -ExportSanitized:$ExportSanitized}
        catch {$reportFailure=$_.Exception;throw}
        finally {Exit-AdaptiveCampaignLocks $reportLocks -PrimaryException $reportFailure}
        if ($result.ExitCode -ne 0) {break}
    }
}
