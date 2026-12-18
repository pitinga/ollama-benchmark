#requires -Version 7.2
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ManifestDigest,[Parameter(Mandatory)][string]$OllamaExecutable,
    [string]$ProtectedModelsDirectory,[ValidateSet('q8_0','q4_0')][string]$Cache,
    [ValidateRange(11435,65535)][int]$Port=11435,[ValidateRange(0.1,12)][double]$Hours=12,
    [switch]$ExportSanitized,[switch]$EvictConfirmedRejected)
$ErrorActionPreference='Stop'
if($EvictConfirmedRejected){throw 'FRONTIER: manual eviction requires a separate verified retention decision.'}
if (!$IsWindows) {throw 'Private store development pilot requires Windows.'}
foreach($module in @('Policy','Metadata','RemoteCatalog','Hardware','Compression','Scheduler','Qualification','Transport','Advanced','Runtime','Checkpoint','Campaign','Functional','Heuristic','Reports','Download','PrivateStore','OwnedServer')) {
    . (Join-Path $PSScriptRoot "adaptive/$module.ps1")
}
$frontierPolicy=Get-AdaptiveFrontierPolicy
if(!$Cache){$Cache=$frontierPolicy.TargetCache}
if($Cache -cnotin $frontierPolicy.Caches){throw 'POLICY: manual pilot cache is not selected.'}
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
$campaignFailure=$null
try {
    Repair-AdaptiveOfflineServerReceipts $root
    Repair-AdaptiveOfflineProbeJournals $root
    . (Join-Path $PSScriptRoot 'adaptive/PrivatePilot.ps1')
    $out=Invoke-AdaptivePrivatePilotLocked $PSScriptRoot $root $digest $ProtectedModelsDirectory $OllamaExecutable $started $deadline -Cache $Cache -Port $Port -ExportSanitized:$ExportSanitized -EvictConfirmedRejected:$EvictConfirmedRejected -Frontier
    if ($out.Status -cne 'PERFORMANCE_RECORDED') {throw "PILOT: $($out.Status)"}
    Write-Host "Private pilot results: $($out.Store.Directory)"
} catch {
    $campaignFailure=$_.Exception
    throw
} finally {Exit-AdaptiveCampaignLocks $locks -PrimaryException $campaignFailure}
