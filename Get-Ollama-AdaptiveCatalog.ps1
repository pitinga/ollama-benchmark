#requires -Version 7.2
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OllamaVersion,[ValidateRange(1,60)][int]$Minutes=20,
    [ValidateRange(1,100000)][int]$MaximumManifests=100000,[ValidateRange(1,64)][int]$ThrottleLimit=16,
    [ValidatePattern('^[a-f0-9]{64}$')][string]$ResumeCatalogSha256,
    [string]$SelectionEvidencePath,[ValidatePattern('^[a-f0-9]{64}$')][string]$SelectionEvidenceSha256,
    [switch]$EnforceReviewedSelection,[switch]$PassThru)
$ErrorActionPreference='Stop'
# Preserve strict selection by default, including explicit -EnforceReviewedSelection:$false.
if(!$PSBoundParameters.ContainsKey('EnforceReviewedSelection')){$EnforceReviewedSelection=$true}
foreach($module in @('Policy','Catalog','Metadata','Checkpoint','RemoteCatalog','Download','SourceInventory')) {. (Join-Path $PSScriptRoot "adaptive/$module.ps1")}
$base=Assert-AdaptiveStagePath (Join-Path $PSScriptRoot 'ollama-benchmark-adaptive') -MayNotExist
$root=Assert-AdaptiveStagePath (Join-Path $base 'catalogs') -MayNotExist
$discoveryRoot=Assert-AdaptiveStagePath (Join-Path $base 'discovery-snapshots') -MayNotExist
$null=[IO.Directory]::CreateDirectory($root);$null=[IO.Directory]::CreateDirectory($discoveryRoot)
if([bool]$SelectionEvidencePath -ne [bool]$SelectionEvidenceSha256){throw 'CATALOG: evidence path and SHA256 are required together.'}
$evidence=$null
if($SelectionEvidencePath){
    $evidenceFile=Get-Item -LiteralPath (Assert-AdaptiveStagePath $SelectionEvidencePath)
    if($evidenceFile.PSIsContainer -or $evidenceFile.Length -gt 4MB){throw 'CATALOG: selection evidence exceeds 4 MiB or is not a file.'}
    $raw=[IO.File]::ReadAllBytes($evidenceFile.FullName)
    if((Get-AdaptiveSha256 $raw) -cne $SelectionEvidenceSha256){throw 'CATALOG: selection evidence SHA256 mismatch.'}
    $evidence=ConvertFrom-AdaptiveJson ([Text.UTF8Encoding]::new($false,$true).GetString($raw))
    if($evidence.Schema -ne 1 -or $evidence.Reviews -isnot [Collections.IList]){throw 'CATALOG: invalid selection evidence schema.'}
}
$deadline=[datetime]::UtcNow.AddMinutes($Minutes)
$previous=$null;$priorNames=@();$priorSweepAttempts=@{}
$policy=if($EnforceReviewedSelection){'REVIEWED_SOURCE_V1'}else{'OBSERVE_REVIEWED_SOURCE_V1'}
if($ResumeCatalogSha256){
    $previous=Read-AdaptiveRemoteCatalog (Assert-AdaptiveStagePath (Join-Path $root "$ResumeCatalogSha256.json")) $ResumeCatalogSha256 $OllamaVersion
    if($previous.InventoryContract -cne 'COMPLETE_METADATA_V2'){throw 'CATALOG: previous snapshot used the admission-only contract; start a fresh complete inventory.'}
    if($previous.DiscoverySnapshotSha256 -cnotmatch '^[a-f0-9]{64}$' -or $previous.SelectionPolicy -cne $policy -or
        [string]$previous.SelectionEvidenceDocumentSha256 -cne [string]$SelectionEvidenceSha256){throw 'CATALOG: resume requires the same discovery and selection policy/evidence.'}
    $discoverySha=$previous.DiscoverySnapshotSha256
    $discovery=Read-OfficialCatalogSnapshot (Assert-AdaptiveStagePath (Join-Path $discoveryRoot "$discoverySha.json")) $discoverySha
    $priorNames=@(Get-AdaptiveResolvedSweepNames $previous)
    foreach($row in $previous.Candidates){$priorSweepAttempts[$row.Name]=[long]$row.SweepAttempts}
}else{
    $discoveryDeadline=[datetime]::UtcNow.AddMinutes($Minutes/2)
    $discovery=Get-OfficialLibraryDiscovery -Deadline $discoveryDeadline -ThrottleLimit $ThrottleLimit -CollectSourceHints
    $discoveryBytes=Get-AdaptiveJsonBytes $discovery
    if($discoveryBytes.Length -gt 32MB){throw 'CATALOG: discovery snapshot exceeds budget.'}
    $discoverySha=Get-AdaptiveSha256 $discoveryBytes
    $discoveryPath=Assert-AdaptiveStagePath (Join-Path $discoveryRoot "$discoverySha.json") -MayNotExist
    if (![IO.File]::Exists($discoveryPath)){
        if([IO.DriveInfo]::new([IO.Path]::GetPathRoot($discoveryPath)).AvailableFreeSpace-$discoveryBytes.Length -lt (Get-AdaptivePolicy).ReportDiskReserveBytes){throw 'CATALOG: report disk reserve.'}
        Write-AdaptiveAtomicBytes $discoveryPath $discoveryBytes
    }
    $null=Read-OfficialCatalogSnapshot $discoveryPath $discoverySha
}
$metadataDeadline=if($EnforceReviewedSelection -and !$SelectionEvidencePath){$deadline.AddSeconds(-30)}else{$deadline}
$catalog=Get-AdaptiveRemoteCatalog $discovery $OllamaVersion $metadataDeadline $MaximumManifests -ThrottleLimit $ThrottleLimit -AllowCapabilityPreflight -MetadataCacheDirectory (Join-Path $base 'metadata-blobs') -PriorAttemptedNames $priorNames -SkipPriorAttempted -PriorSweepAttempts $priorSweepAttempts -CompleteInventory
$catalog.FamilySourceHints=$discovery.FamilySourceHints
$catalog=Merge-AdaptiveCatalogSweep $catalog $previous $discoverySha $ResumeCatalogSha256
if($EnforceReviewedSelection -and !$SelectionEvidencePath){
    $catalog=Set-AdaptiveAutomaticReviewedSelection $catalog $deadline
}else{$catalog=Set-AdaptiveCatalogSelectionEvidence $catalog $evidence $SelectionEvidenceSha256 -EnforceReviewedSelection:$EnforceReviewedSelection}
$bytes=Get-AdaptiveJsonBytes $catalog
if ($bytes.Length -gt 64MB) {throw 'CATALOG: snapshot exceeds 64 MiB local metadata budget.'}
$sha=Get-AdaptiveSha256 $bytes
$path=Assert-AdaptiveStagePath (Join-Path $root "$sha.json") -MayNotExist
if (![IO.File]::Exists($path)) {
    if([IO.DriveInfo]::new([IO.Path]::GetPathRoot($path)).AvailableFreeSpace-$bytes.Length -lt (Get-AdaptivePolicy).ReportDiskReserveBytes){throw 'CATALOG: report disk reserve.'}
    Write-AdaptiveAtomicBytes $path $bytes
}
if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $sha) {throw 'CATALOG: saved snapshot mismatch.'}
# Revalidate even the last batch (which otherwise may never be reopened).
$null=Read-AdaptiveRemoteCatalog $path $sha $OllamaVersion
Write-Host "Remote catalog snapshot: $path"
Write-Host "SHA256: $sha"
Write-Host "Discovery SHA256: $discoverySha"
Write-Host "Observed tags: $($catalog.DiscoveredTags); resolved: $($catalog.SweepResolvedTags); manifest attempts (batch / sweep): $($catalog.ManifestAttempts) / $($catalog.SweepManifestAttempts)"
Write-Host "Verified manifests: $($catalog.SweepManifestObserved); configs: $($catalog.SweepConfigVerified); complete metadata: $($catalog.SweepCollectedTags); cloud-name policy skips: $($catalog.SweepCloudNameSkipped)"
$sizeWarnings=@($catalog.Candidates|Where-Object ConfigSizeMismatch -eq $true)
Write-Host "Verified config size discrepancies: $($sizeWarnings.Count) tags / $(@($sizeWarnings.ConfigDigest|Sort-Object -Unique).Count) config digests"
Write-Host "Metadata coverage: $($catalog.SweepCoverage); discovery coverage: $($catalog.DiscoveryCoverage); selection: $($catalog.SelectionPolicy)"
$csv=Export-AdaptiveCatalogCsv $catalog (Join-Path $root "$sha.csv") $sha
Write-Host "CSV: $($csv.Path); rows: $($csv.Rows); SHA256: $($csv.Sha256)"
if(!$PassThru){
    $catalog.Candidates|Group-Object Status|Select-Object Name,Count|Format-Table
    $catalog.Candidates|Group-Object SelectionStatus|Select-Object Name,Count|Format-Table
}
if(!$catalog.MetadataSweepComplete){Write-Host "Resume frozen discovery: -ResumeCatalogSha256 $sha (retain same evidence and policy parameters). New run without resume refreshes tags."}

if($PassThru){[ordered]@{Path=$path;Sha256=$sha;DiscoverySha256=$discoverySha;MetadataSweepComplete=$catalog.MetadataSweepComplete;DiscoveryCoverage=$catalog.DiscoveryCoverage;ObservedTags=$catalog.DiscoveredTags;ResolvedTags=$catalog.SweepResolvedTags;CollectedTags=$catalog.SweepCollectedTags;ManifestObserved=$catalog.SweepManifestObserved;ConfigVerified=$catalog.SweepConfigVerified;LicenseVerified=$catalog.SweepLicenseVerified;CloudNameSkipped=$catalog.SweepCloudNameSkipped;InventoryCounts=$catalog.InventoryCounts;ConfigSizeMismatchTags=$sizeWarnings.Count;ConfigSizeMismatchDigests=@($sizeWarnings.ConfigDigest|Sort-Object -Unique).Count;SweepManifestAttempts=$catalog.SweepManifestAttempts;Csv=$csv}}
