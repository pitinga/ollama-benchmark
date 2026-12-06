#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Hardware','Checkpoint','RemoteCatalog','Transport','Download')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$blobMap=@{}
function FixtureDescriptor([string]$Text,[string]$Type){
    $bytes=[Text.Encoding]::UTF8.GetBytes($Text)
    $digest=Get-AdaptiveSha256 $bytes
    $blobMap[$digest]=$bytes
    @{digest="sha256:$digest";size=$bytes.Length;mediaType=$Type}
}
$cfg=FixtureDescriptor '{"model_format":"gguf"}' 'application/vnd.docker.container.image.v1+json'
$weights=FixtureDescriptor 'synthetic weights, not a real model' 'application/vnd.ollama.image.model'
$license=FixtureDescriptor 'Synthetic license.' 'application/vnd.ollama.image.license'
$manifest=Get-AdaptiveJsonBytes @{schemaVersion=2;mediaType='application/vnd.docker.distribution.manifest.v2+json';config=$cfg;layers=@($weights,$license)}
$m=ConvertFrom-AdaptiveRegistryManifest $manifest
$c=@{Name='example:q4_K_M';Family='example';Tag='q4_K_M';Status='REMOTE_REVIEW_REQUIRED';Installed=$false;Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED';TextGeneration=$true;ModelFormat='gguf';Quantization='Q4_K_M';Digest=$m.Digest;SizeBytes=$m.SizeBytes}
$review=@{ManifestDigest=$m.Digest;LocalUseApproved=$true;LicenseDigests=$m.LicenseDigests;GeometryVerified=$true;Context=2048;ContextBufferBytes=1GB}
$hw=@{TotalRamBytes=16GB;AvailableRamBytes=10GB;ModelDiskFreeBytes=100GB;ReportDiskFreeBytes=20GB;DownloadRemainingBytes=43GB;DedicatedVerified=$false}
Assert-Equal (New-AdaptiveStagingPlan $c $manifest $review $hw 1GB).Status 'STAGING_ADMITTED' 'verified review and budget'
$review.LocalUseApproved=$false
Assert-Equal (New-AdaptiveStagingPlan $c $manifest $review $hw 1GB).Status 'REMOTE_REVIEW_REQUIRED' 'unreviewed license blocked'
$review.LocalUseApproved=$true;$c.Quantization='Q5_K_M'
Assert-Equal (New-AdaptiveStagingPlan $c $manifest $review $hw 1GB).Status 'WAITING_Q4_EVIDENCE' 'Q5 cannot bypass Q4'
$c.Quantization='Q4_K_M'
$root=Join-Path ([IO.Path]::GetTempPath()) ('adaptive-stage-'+[guid]::NewGuid())
$script:calls=0
try {
    $null=[IO.Directory]::CreateDirectory($root)
    $fetch={param($family,$descriptor,$path,$until,$guard);$script:calls++;[IO.File]::WriteAllBytes($path,$blobMap[$descriptor.Digest])}
    $deadline=[datetime]::UtcNow.AddMinutes(5)
    $out=Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root $deadline -Fetch $fetch -ResourceGuard {}
    Assert-Equal $out.Status 'STAGED_NOT_INSTALLED' 'no installed claim'
    Assert-Equal $out.CumulativeReservedBytes $m.SizeBytes 'precharged entire transfer'
    Assert-Equal $script:calls 3 'one per distinct blob'
    $out=Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root $deadline -Fetch $fetch -ResourceGuard {}
    Assert-Equal $script:calls 3 'verified existing staging reused'
    $path=Join-Path $root "download-staging/$($m.Digest)/sha256-$(ConvertTo-AdaptiveDigest $weights.digest)"
    [IO.File]::WriteAllText($path,'corrupt')
    Assert-Throws {Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root $deadline -Fetch $fetch -ResourceGuard {}} 'corrupt existing blob not overwritten'
    $root2=Join-Path $root 'failure'
    $null=[IO.Directory]::CreateDirectory($root2)
    Assert-Throws {Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root2 $deadline -Fetch {param($family,$descriptor,$path);[IO.File]::WriteAllText($path,'bad')} -ResourceGuard {}} 'corrupt transfer stopped'
    $ledger=Get-Content (Join-Path $root2 'download-staging/ledger.json') -Raw|ConvertFrom-Json
    Assert-Equal $ledger.ChargedBytes $m.SizeBytes 'failed transfer not refunded'
    Assert-Equal @(Get-ChildItem $root2 -Recurse -Filter '*.partial').Count 0 'only own partial file cleaned'
} finally {if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
Write-Host 'Digest-pinned staging tests passed.'
