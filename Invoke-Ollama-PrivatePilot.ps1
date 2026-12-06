#requires -Version 7.2
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ManifestDigest,[Parameter(Mandatory)][string]$OllamaExecutable,
    [string]$ProtectedModelsDirectory,[ValidateSet('q8_0','q4_0')][string]$Cache='q8_0',
    [ValidateRange(11435,65535)][int]$Port=11435,[ValidateRange(0.1,12)][double]$Hours=12,
    [switch]$ExportSanitized,[switch]$EvictConfirmedRejected)
$ErrorActionPreference='Stop'
if (!$IsWindows) {throw 'Private store development pilot requires Windows.'}
foreach($module in @('Policy','Metadata','RemoteCatalog','Hardware','Compression','Scheduler','Qualification','Transport','Advanced','Runtime','Checkpoint','Campaign','Functional','Heuristic','Reports','Download','PrivateStore','OwnedServer')) {
    . (Join-Path $PSScriptRoot "adaptive/$module.ps1")
}
if (!$ProtectedModelsDirectory) {
    $ProtectedModelsDirectory=$env:OLLAMA_MODELS
    if (!$ProtectedModelsDirectory) {$ProtectedModelsDirectory=[Environment]::GetEnvironmentVariable('OLLAMA_MODELS','User')}
    if (!$ProtectedModelsDirectory) {$ProtectedModelsDirectory=[Environment]::GetEnvironmentVariable('OLLAMA_MODELS','Machine')}
    if (!$ProtectedModelsDirectory) {$ProtectedModelsDirectory=Join-Path $HOME '.ollama/models'}
}
$ProtectedModelsDirectory=[IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($ProtectedModelsDirectory))
$root=Join-Path $PSScriptRoot 'ollama-benchmark-adaptive'
$started=[datetime]::UtcNow;$deadline=$started.AddHours($Hours)
$digest=ConvertTo-AdaptiveDigest $ManifestDigest
if (!$digest) {throw 'STORE: exact manifest digest required.'}
$locks=Enter-AdaptiveCampaignLocks $PSScriptRoot
$privatePilotSession=$null
try {
    Assert-AdaptiveNoOutstandingOwnership $root
    $offline={param($models) Test-AdaptivePrivatePilotOffline $root $Port}
    if (!(& $offline $null)) {throw 'SERVER: previous private server or listener requires review.'}
    $prepared=Invoke-AdaptivePrivateStorePromotion $root $digest $ProtectedModelsDirectory $deadline $offline
    if ($prepared.Status -cne 'PRIVATE_STORE_PREPARED_NOT_RUNTIME_VERIFIED') {throw "STORE: $($prepared.Status)"}
    try {
        $privatePilotSession=Start-AdaptiveOwnedServer $root $digest $ProtectedModelsDirectory $OllamaExecutable $deadline -Cache $Cache -Port $Port
        $privatePilotRequest={
            param($path,$body,$timeout,$until,$guard,$wallBudget=0)
            Invoke-AdaptiveOwnedServerRequest $privatePilotSession $path $body $timeout $until $guard $wallBudget
        }
        $privatePilotHardware=Get-AdaptivePilotHardware
        $catalog=Get-AdaptiveInstalledPilotCatalog $deadline -Request $privatePilotRequest
        if (@($catalog.Candidates).Count -ne 1 -or $catalog.Candidates[0].Name -cne 'benchmark-model:latest' -or
            (ConvertTo-AdaptiveDigest $catalog.Candidates[0].Digest) -cne $digest -or
            $catalog.Candidates[0].Quantization -notin @('Q4_K_M','Q3_K_M','Q2_K')) {throw 'CATALOG: unexpected private model or unsupported pilot quantization.'}
        $catalog.Coverage='SINGLE_PRIVATE_STAGED_MODEL_PILOT'
        $catalogHash=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $catalog)
        $source=@(Get-ChildItem (Join-Path $PSScriptRoot 'adaptive') -File|Where-Object Extension -in @('.ps1','.cs')|Sort-Object Name|ForEach-Object {
            [ordered]@{Name=$_.Name;Hash=(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash}
        })
        $source+=@([ordered]@{Name='private-entry';Hash=(Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash})
        $identity=[ordered]@{Protocol='3.8';Hardware=$privatePilotHardware;OllamaVersion=$privatePilotSession.Version;CatalogSha256=$catalogHash
            SourceSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $source));Workload=(Get-AdaptivePolicy)
            RuntimeProfile=[ordered]@{Mode='PRIVATE_STAGED_MODEL_PILOT';ExecutableSha256=$privatePilotSession.ExecutableSha256;RequestedKvCache=$Cache
                RequestedFlashAttention=$true;Backend='OBSERVED_ALLOCATION_ONLY';ProfileVerificationRequired=$true}
            ManifestDigest=$digest;ModelsDirectory=$privatePilotSession.ModelsDirectory;Mode='PRIVATE_STAGED_MODEL_PILOT'}
        $privatePilotStore=New-AdaptiveCampaignStore $root $identity
        $catalogPath=Join-Path $privatePilotStore.Directory 'campaign-catalog.json'
        if (![IO.File]::Exists($catalogPath)) {Write-AdaptiveAtomicBytes $catalogPath (Get-AdaptiveJsonBytes $catalog)}
        if ((Get-FileHash -LiteralPath $catalogPath -Algorithm SHA256).Hash -ine $catalogHash) {throw 'CATALOG: snapshot changed.'}
        $privatePilotCacheEvidence=@{Verified=$false}
        $admit={
            param($candidate,$probe)
            $estimate=if($privatePilotCacheEvidence.Verified) {
                Get-AdaptiveContextBufferEstimate $candidate $probe.Context -EffectiveKvCache $Cache -VerifiedFlashAttention
            }else{Get-AdaptiveContextBufferEstimate $candidate $probe.Context}
            if (!$estimate) {return @{Status='METADATA_REQUIRED'}}
            $disk=Get-AdaptiveDiskBytes $root
            $observed=@{TotalRamBytes=$privatePilotHardware.RamBytes;AvailableRamBytes=(Get-AdaptivePhysicalFreeBytes)
                ModelDiskFreeBytes=$disk;ReportDiskFreeBytes=$disk;SharedDiskVolume=$true;DedicatedVerified=$false;DedicatedShared=$true}
            Get-AdaptiveHardwareAdmission $candidate $observed $estimate.Bytes
        }
        $journal={param($state,$candidate,$probe) Set-AdaptiveOwnershipJournal $privatePilotStore $state $candidate $probe}
        $profileStart={param($candidate,$probe) New-AdaptiveLogCursor $privatePilotSession}
        $profileVerify={param($candidate,$probe,$cursor) Get-AdaptiveRunnerLaunchEvidence (Read-AdaptiveFreshLog $privatePilotSession $cursor) $Cache -Probe $probe}
        $measure={
            param($candidate,$probe)
            Assert-AdaptiveOwnedServer $privatePilotSession
            $measurement=Invoke-AdaptiveRuntimeProbe $candidate $probe $deadline $admit $journal -Request $privatePilotRequest -ProfileStart $profileStart -ProfileVerify $profileVerify
            if ($measurement.Status -ceq 'OK' -and $measurement.EffectiveProfile.Status -ceq 'VERIFIED') {$privatePilotCacheEvidence.Verified=$true}
            elseif ($measurement.Status -ceq 'PROFILE_UNVERIFIED') {$privatePilotCacheEvidence.Verified=$false}
            $measurement
        }
        $performance=Invoke-AdaptivePerformanceCampaign $catalog $privatePilotStore $privatePilotHardware $deadline $measure -SessionStartUtc $started -ExportSanitized:$ExportSanitized -EnableVerifiedMMap
    } finally {
        if ($privatePilotSession) {Stop-AdaptiveOwnedServer $privatePilotSession}
    }
    # Explicit development pilot only. Do not mark a model complete merely
    # because performance finished; quality and comparisons may remain.
    if ($EvictConfirmedRejected -and $deadline -gt [datetime]::UtcNow.AddSeconds(10)) {
        Assert-AdaptiveNoOutstandingOwnership $root
        $decision=Write-AdaptivePrivatePilotRejection $root $digest $privatePilotStore
        if ($decision) {
            $eviction=Invoke-AdaptivePrivateStoreEviction $root $digest $ProtectedModelsDirectory $deadline $offline
            Write-Host "Private model retention: $($eviction.Status)"
        }
    }
    Write-Host "Private pilot results: $($privatePilotStore.Directory)"
} finally {foreach($lock in $locks){$lock.Dispose()}}
