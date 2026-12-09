#requires -Version 7.2
<#
.SYNOPSIS
Collect public upstream source evidence for a pinned independent catalog.
.DESCRIPTION
Read only public HF API metadata and the README at its observed revision.
The inventory never admits a model or establishes the actual developer.
Use RepositoryOffset to collect another bounded slice of the same catalog.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{64}$')][string]$CatalogSha256,
    [Parameter(Mandatory)][string]$OllamaVersion,[ValidateRange(1,60)][int]$Minutes=5,
    [ValidateRange(1,64)][int]$MaximumRepositories=32,[ValidateRange(0,100000)][int]$RepositoryOffset=0,
    [ValidateRange(1,64)][int]$ThrottleLimit=16)
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Catalog','Metadata','Checkpoint','RemoteCatalog','Download','SourceInventory')){
    . (Join-Path $PSScriptRoot "adaptive/$module.ps1")
}
$base=Assert-AdaptiveStagePath (Join-Path $PSScriptRoot 'ollama-benchmark-adaptive')
$catalogPath=Assert-AdaptiveStagePath (Join-Path $base "catalogs/$CatalogSha256.json")
$catalog=Read-AdaptiveRemoteCatalog $catalogPath $CatalogSha256 $OllamaVersion
$inventory=Get-AdaptiveUpstreamSourceInventory $catalog $CatalogSha256 ([datetime]::UtcNow.AddMinutes($Minutes)) -MaximumRepositories $MaximumRepositories -RepositoryOffset $RepositoryOffset -ThrottleLimit $ThrottleLimit
$bytes=Get-AdaptiveJsonBytes $inventory
if($bytes.Length -gt 32MB){throw 'SOURCE: inventory exceeds 32 MiB budget.'}
$root=Assert-AdaptiveStagePath (Join-Path $base 'source-snapshots') -MayNotExist
$null=[IO.Directory]::CreateDirectory($root)
$sha=Get-AdaptiveSha256 $bytes
$path=Assert-AdaptiveStagePath (Join-Path $root "$sha.json") -MayNotExist
if(![IO.File]::Exists($path)){
    if([IO.DriveInfo]::new([IO.Path]::GetPathRoot($path)).AvailableFreeSpace-$bytes.Length -lt (Get-AdaptivePolicy).ReportDiskReserveBytes){throw 'SOURCE: report disk reserve.'}
    Write-AdaptiveAtomicBytes $path $bytes
}
if((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $sha){throw 'SOURCE: saved inventory identity mismatch.'}
Write-Host "Source observation: $path"
Write-Host "SHA256: $sha"
Write-Host "Repositories: $($inventory.RepositoryCount); attempted: $($inventory.AttemptedRepositories); next offset: $($inventory.NextRepositoryOffset)"
$inventory.StatusCounts|Format-Table
if($inventory.NextRepositoryOffset -lt $inventory.RepositoryCount){Write-Host "Next slice: -RepositoryOffset $($inventory.NextRepositoryOffset) (same pinned catalog)."}
Write-Host "Exact model-layer matches: $(@($inventory.VariantModelLayerMatches).Count)"
Write-Host 'Source evidence requires independent review; zero verified actual developers inferred.'
