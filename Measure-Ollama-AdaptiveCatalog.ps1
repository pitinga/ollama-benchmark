#requires -Version 7.2
[CmdletBinding()]
param([Parameter(Mandatory)][string]$DiscoveryPath,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{64}$')][string]$DiscoverySha256,
    [Parameter(Mandatory)][ValidateSet(1,8,16,32)][int]$ThrottleLimit,
    [Parameter(Mandatory)][string]$OutputPath,
    [ValidateRange(20,120)][int]$Seconds=90)
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Catalog','Metadata','Checkpoint','RemoteCatalog','Download')){
    . (Join-Path $PSScriptRoot "adaptive/$module.ps1")
}
$discovery=Read-OfficialCatalogSnapshot (Assert-AdaptiveStagePath $DiscoveryPath) $DiscoverySha256
# Same deterministic 32-family sample in every isolated process. This
# measures a live registry sample, not whole-catalog scaling.
$sample=@($discovery.Candidates|Where-Object {$_.Name -notmatch '(?i)(:cloud$|-cloud(?::|$)|@cloud)'}|
    Sort-Object {$_.Name}|Group-Object Family|Sort-Object Name|Select-Object -First 32|ForEach-Object {$_.Group[0]})
if(!$sample.Count){throw 'MEASURE: empty sample.'}
$discovery.Candidates=$sample
$proc=Get-Process -Id $PID;$before=$proc.TotalProcessorTime.TotalSeconds
# Count actual HTTP response payload bytes read (not TLS/header overhead).
# Shared bags are thread-safe; only this isolated measurement enables them.
$telemetry=@{BodyBytes=[Collections.Concurrent.ConcurrentBag[long]]::new();Requests=[Collections.Concurrent.ConcurrentBag[int]]::new();Retries=[Collections.Concurrent.ConcurrentBag[int]]::new()}
$clock=[Diagnostics.Stopwatch]::StartNew()
$catalog=Get-AdaptiveRemoteCatalog $discovery '0.40.21' ([datetime]::UtcNow.AddSeconds($Seconds)) $sample.Count -ThrottleLimit $ThrottleLimit -AllowCapabilityPreflight -CompleteInventory -NetworkTelemetry $telemetry
$clock.Stop()
$proc=Get-Process -Id $PID
$rows=@(foreach($row in $catalog.Candidates){
    [ordered]@{Name=$row.Name;Status=$row.Status;Digest=$row.Digest;ConfigDigest=$row.ConfigDigest;LicenseDigests=@($row.LicenseDigests);MetadataIssue=$row.MetadataIssue;LicenseMetadataIssue=$row.LicenseMetadataIssue;InventoryStatus=$row.InventoryStatus;ConfigVerified=$row.ConfigVerified;ConfigBytes=$row.ConfigBytes;ConfigVerifiedBytes=$row.ConfigVerifiedBytes;ConfigSizeMismatch=$row.ConfigSizeMismatch;LicensesVerified=$row.LicensesVerified}
})
$record=[ordered]@{Schema=1;Method='LIVE_FROZEN_SAMPLE_V1';DiscoverySha256=$DiscoverySha256;Throttle=$ThrottleLimit
    PowerShellVersion=$PSVersionTable.PSVersion.ToString();Observed=$sample.Count;ManifestAttempts=$catalog.ManifestAttempts;Resolved=@(Get-AdaptiveResolvedSweepNames $catalog).Count
    WallSeconds=$clock.Elapsed.TotalSeconds;CpuSeconds=$proc.TotalProcessorTime.TotalSeconds-$before
    ProcessPeakWorkingSetBytes=$proc.PeakWorkingSet64;ConfigCacheHits=$catalog.ConfigCacheHits
    StageSeconds=$catalog.ParallelStages;NetworkRetryCount=$telemetry.Retries.Count;NetworkBytes=[long](($telemetry.BodyBytes.ToArray()|Measure-Object -Sum).Sum)
    NetworkRequestCount=$telemetry.Requests.Count;NetworkMeasurementScope='HTTP_METADATA_BODY_BYTES_AND_EXACT_RANGE_RETRIES_NO_TRANSPORT_OVERHEAD'
    RowIdentitySha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $rows));Rows=$rows}
$path=Assert-AdaptiveStagePath $OutputPath -MayNotExist
if([IO.File]::Exists($path)){throw 'MEASURE: refusing to replace measurement.'}
Write-AdaptiveAtomicBytes $path (Get-AdaptiveJsonBytes $record)
Write-Host "Metadata sample: throttle=$ThrottleLimit, resolved=$($record.Resolved)/$($record.Observed), wall=$($record.WallSeconds)s"
