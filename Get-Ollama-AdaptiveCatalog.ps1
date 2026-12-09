#requires -Version 7.2
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OllamaVersion,[ValidateRange(1,60)][int]$Minutes=20,
    [ValidateRange(1,100000)][int]$MaximumManifests=100000,[ValidateRange(1,64)][int]$ThrottleLimit=16)
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Catalog','Metadata','Checkpoint','RemoteCatalog','Download')) {. (Join-Path $PSScriptRoot "adaptive/$module.ps1")}
$root=Join-Path $PSScriptRoot 'ollama-benchmark-adaptive/catalogs'
$null=[IO.Directory]::CreateDirectory($root)
$deadline=[datetime]::UtcNow.AddMinutes($Minutes)
$discoveryDeadline=[datetime]::UtcNow.AddMinutes($Minutes/2)
$discovery=Get-OfficialLibraryDiscovery -Deadline $discoveryDeadline -ThrottleLimit $ThrottleLimit
$catalog=Get-AdaptiveRemoteCatalog $discovery $OllamaVersion $deadline $MaximumManifests -ThrottleLimit $ThrottleLimit -AllowCapabilityPreflight -MetadataCacheDirectory (Join-Path $PSScriptRoot 'ollama-benchmark-adaptive/metadata-blobs')
$bytes=Get-AdaptiveJsonBytes $catalog
if ($bytes.Length -gt 64MB) {throw 'CATALOG: snapshot exceeds 64 MiB local metadata budget.'}
$sha=Get-AdaptiveSha256 $bytes
$path=Join-Path $root "$sha.json"
if (![IO.File]::Exists($path)) {Write-AdaptiveAtomicBytes $path $bytes}
if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $sha) {throw 'CATALOG: saved snapshot mismatch.'}
Write-Host "Remote catalog snapshot: $path"
Write-Host "SHA256: $sha"
Write-Host "Observed tags: $($catalog.DiscoveredTags); manifest attempts: $($catalog.ManifestAttempts)"
$catalog.Candidates|Group-Object Status|Select-Object Name,Count|Format-Table
