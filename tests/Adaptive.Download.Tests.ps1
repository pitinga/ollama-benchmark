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
$hw=@{TotalRamBytes=16GB;AvailableRamBytes=10GB;ModelDiskFreeBytes=100GB;ReportDiskFreeBytes=20GB;DedicatedVerified=$false}
Assert-Equal (New-AdaptiveStagingPlan $c $manifest $review $hw 1GB).Status 'STAGING_ADMITTED' 'verified review and budget'
$provisional=@{}+$c;$provisional.TextGeneration=$null;$provisional.CapabilityEvidence='LOCAL_SHOW_REQUIRED';$provisional.MetadataIssue='CONFIG_CAPABILITIES_MISSING';$provisional.ConfigCapabilities=@();$provisional.ConfigDigest=$m.ConfigDigest
$provisionalReview=@{}+$review;$provisionalReview.Method='BOUNDED_AUTO_REVIEW_V1';$provisionalReview.CapabilityPreflight='LOCAL_SHOW_REQUIRED';$provisionalReview.ConfigDigest=$m.ConfigDigest;$provisionalReview.ModelBlobDigest=$weights.digest.Substring(7)
Assert-Equal (New-AdaptiveStagingPlan $provisional $manifest $provisionalReview $hw 1GB).Status 'STAGING_ADMITTED' 'provisional staging with matching review'
Assert-Equal (New-AdaptiveStagingPlan $provisional $manifest $review $hw 1GB).Status 'REMOTE_REVIEW_REQUIRED' 'ordinary review cannot authorize provisional capability'
$provisionalReview.ConfigDigest='f'*64
Assert-Equal (New-AdaptiveStagingPlan $provisional $manifest $provisionalReview $hw 1GB).Status 'REMOTE_REVIEW_REQUIRED' 'different config rejected'
$lowRam=@{}+$hw;$lowRam.AvailableRamBytes=1GB
$denied=New-AdaptiveStagingPlan $c $manifest $review $lowRam 1GB
Assert-Equal $denied.Status 'RAM_ADMISSION_DEFERRED' 'low RAM blocks staging'
Assert-Equal $denied.RamAdmission.AvailableBytes 1GB 'actual RAM sample retained'
Assert-Equal $denied.RamAdmission.RequiredBytes ([long]$m.SizeBytes+2GB) 'model buffers and reserve included'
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
    $lowLive=Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root $deadline -Fetch {throw 'low live RAM must not transfer'} -FreeBytes {1GB} -RamAdmissionDelay {} -ResourceGuard {} -DiskFreeBytes {100GB}
    Assert-Equal $lowLive.Status 'RAM_ADMISSION_DEFERRED' 'current physical memory overrides stale inventory'
    $emergency=Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root $deadline -Fetch {throw 'emergency RAM must not transfer'} -FreeBytes {400MB} -RamAdmissionDelay {throw 'emergency must not wait'} -DiskFreeBytes {100GB}
    Assert-Equal $emergency.Status 'RAM_ADMISSION_DEFERRED' 'emergency before any mutation of ledger'
    Assert-Equal ([IO.File]::Exists((Join-Path $root 'download-staging/ledger.json'))) $false 'no ledger charge for denied RAM'
    $script:stagingRam=1GB;$script:stagingWaits=0
    $out=Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root $deadline -Fetch $fetch -FreeBytes {$script:stagingRam} -RamAdmissionDelay {$script:stagingWaits++;$script:stagingRam=10GB} -ResourceGuard {} -DiskFreeBytes {100GB}
    Assert-Equal $script:stagingWaits 1 'temporary staging pressure recovered without duplicate transfer'
    Assert-Equal $out.Status 'STAGED_NOT_INSTALLED' 'no installed claim'
    Assert-Equal $out.CumulativeAttemptedBytes $m.SizeBytes 'all initiated descriptors charged'
    Assert-Equal $script:calls 3 'one per distinct blob'
    $out=Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root $deadline -Fetch $fetch -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes {100GB}
    Assert-Equal $script:calls 3 'verified existing staging reused'
    # An independent manifest shares config and weights but has a new license.
    $otherLicense=FixtureDescriptor 'Second synthetic license.' 'application/vnd.ollama.image.license'
    $otherRaw=Get-AdaptiveJsonBytes @{schemaVersion=2;mediaType='application/vnd.docker.distribution.manifest.v2+json';config=$cfg;layers=@($weights,$otherLicense)}
    $otherManifest=ConvertFrom-AdaptiveRegistryManifest $otherRaw
    $otherCandidate=@{}+$c;$otherCandidate.Digest=$otherManifest.Digest;$otherCandidate.SizeBytes=$otherManifest.SizeBytes
    $otherReview=@{}+$review;$otherReview.ManifestDigest=$otherManifest.Digest;$otherReview.LicenseDigests=$otherManifest.LicenseDigests
    $otherOut=Invoke-AdaptiveStagedDownload $otherCandidate $otherRaw $otherReview $hw 1GB $root $deadline -Fetch $fetch -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes {100GB}
    Assert-Equal $otherOut.Status 'STAGED_NOT_INSTALLED' 'different manifest staged with reused content'
    Assert-Equal $otherOut.LocalReusedBytes ($cfg.size+$weights.size) 'exact shared blobs reused'
    Assert-Equal $otherOut.NetworkPlannedBytes $otherLicense.size 'only new blob fetched'
    Assert-Equal $script:calls 4 'no duplicate network transfer'
    $otherPath=Join-Path $root "download-staging/$($otherManifest.Digest)/sha256-$(ConvertTo-AdaptiveDigest $weights.digest)"
    $originalPath=Join-Path $root "download-staging/$($m.Digest)/sha256-$(ConvertTo-AdaptiveDigest $weights.digest)"
    [IO.File]::WriteAllText($otherPath,'different copy')
    Assert-Equal (Get-FileHash -LiteralPath $originalPath -Algorithm SHA256).Hash.ToLowerInvariant() (ConvertTo-AdaptiveDigest $weights.digest) 'no shared writable hardlink'
    # Keep the separate corrupt fixture out of the historical transfer tests.
    [IO.File]::Delete((Join-Path $root "download-staging/$($otherManifest.Digest)/staged.json"))
    # A same-length corruption in a selected source is never admitted.
    $thirdLicense=FixtureDescriptor 'Third synthetic license.' 'application/vnd.ollama.image.license'
    $thirdRaw=Get-AdaptiveJsonBytes @{schemaVersion=2;mediaType='application/vnd.docker.distribution.manifest.v2+json';config=$cfg;layers=@($weights,$thirdLicense)}
    $thirdManifest=ConvertFrom-AdaptiveRegistryManifest $thirdRaw
    $thirdCandidate=@{}+$c;$thirdCandidate.Digest=$thirdManifest.Digest;$thirdCandidate.SizeBytes=$thirdManifest.SizeBytes
    $thirdReview=@{}+$review;$thirdReview.ManifestDigest=$thirdManifest.Digest;$thirdReview.LicenseDigests=$thirdManifest.LicenseDigests
    $sourceBytes=[IO.File]::ReadAllBytes($originalPath)
    $badBytes=[byte[]]$sourceBytes.Clone();$badBytes[0]=$badBytes[0] -bxor 1
    [IO.File]::WriteAllBytes($originalPath,$badBytes)
    try {
        Assert-Throws {Invoke-AdaptiveStagedDownload $thirdCandidate $thirdRaw $thirdReview $hw 1GB $root $deadline -Fetch $fetch -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes {100GB}} 'corrupt reusable source refused'
        $thirdDir=Join-Path $root "download-staging/$($thirdManifest.Digest)"
        Assert-Equal ([IO.File]::Exists((Join-Path $thirdDir 'staged.json'))) $false 'no completion receipt after corrupt copy'
        Assert-Equal @(Get-ChildItem -LiteralPath $thirdDir -Filter '*.partial' -File).Count 0 'owned partial cleaned'
        Assert-Equal (Get-FileHash -LiteralPath $originalPath -Algorithm SHA256).Hash.ToLowerInvariant() (Get-AdaptiveSha256 $badBytes) 'source corruption retained for review'
    } finally {[IO.File]::WriteAllBytes($originalPath,$sourceBytes)}
    # Historical ledger above 43 GiB does not block further transfers.
    $ledgerPath=Join-Path $root 'download-staging/ledger.json'
    Write-AdaptiveAtomicBytes $ledgerPath (Get-AdaptiveJsonBytes @{Schema=1;BudgetBytes=43GB;ChargedBytes=43GB;Attempts=@(@{ManifestDigest=('a'*64);Bytes=43GB})}) -Replace
    $out=Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root $deadline -Fetch $fetch -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes {100GB}
    Assert-Equal $out.CumulativeAttemptedBytes 43GB 'legacy telemetry preserved without admission cap'
    $root3=Join-Path $root 'disk-pressure'
    $null=[IO.Directory]::CreateDirectory($root3)
    $before=$script:calls
    $out=Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root3 $deadline -Fetch $fetch -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes {15GB}
    Assert-Equal $out.Status 'DISK_ADMISSION_DEFERRED' 'live staging volume full despite old inventory'
    Assert-Equal $script:calls $before 'no download when disk reserve insufficient'
    $lateRoot=Join-Path $root 'late-disk-pressure'
    $null=[IO.Directory]::CreateDirectory($lateRoot)
    $script:lateCalls=0
    $script:lateBytes=0L
    $lateFetch={param($family,$descriptor,$path,$until,$guard);$script:lateCalls++;$script:lateBytes+=[long]$descriptor.Bytes;[IO.File]::WriteAllBytes($path,$blobMap[$descriptor.Digest])}
    $late=Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $lateRoot $deadline -Fetch $lateFetch -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes {if($script:lateCalls){15GB}else{100GB}}
    Assert-Equal $late.Status 'DISK_ADMISSION_DEFERRED' 'disk drops between descriptors'
    Assert-Equal $script:lateCalls 1 'only admitted descriptor transferred'
    $lateLedger=Get-Content -LiteralPath (Join-Path $lateRoot 'download-staging/ledger.json') -Raw|ConvertFrom-Json
    Assert-Equal $lateLedger.AttemptedBytes $script:lateBytes 'deferred descriptors not charged'
    $late=Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $lateRoot $deadline -Fetch $lateFetch -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes {100GB}
    Assert-Equal $late.Status 'STAGED_NOT_INSTALLED' 'resume after disk recovers'
    Assert-Equal $late.CumulativeAttemptedBytes $m.SizeBytes 'retry does not double charge untouched descriptors'
    Assert-Equal $script:lateCalls 3 'completed blob reused'
    # Simulate a later admission after reclaimed space; no real model deletion.
    $out=Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root3 $deadline -Fetch $fetch -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes {16GB}
    Assert-Equal $out.Status 'STAGED_NOT_INSTALLED' 'admission after disk space recovered'
    Assert-Equal $script:calls ($before+3) 'download continues after space recovered'
    $path=Join-Path $root "download-staging/$($m.Digest)/sha256-$(ConvertTo-AdaptiveDigest $weights.digest)"
    [IO.File]::Delete($path)
    $out=Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root $deadline -Fetch $fetch -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes {100GB}
    Assert-Equal $out.Status 'STAGED_NOT_INSTALLED' 'new bytes after historical cap'
    Assert-Equal $out.CumulativeAttemptedBytes (43GB+$weights.size) 'telemetry above 43 GiB'
    [IO.File]::WriteAllText($path,'corrupt')
    Assert-Throws {Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root $deadline -Fetch $fetch -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes {100GB}} 'corrupt existing blob not overwritten'
    $root2=Join-Path $root 'failure'
    $null=[IO.Directory]::CreateDirectory($root2)
    Assert-Throws {Invoke-AdaptiveStagedDownload $c $manifest $review $hw 1GB $root2 $deadline -Fetch {param($family,$descriptor,$path);[IO.File]::WriteAllText($path,'bad')} -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes {100GB}} 'corrupt transfer stopped'
    $ledger=Get-Content (Join-Path $root2 'download-staging/ledger.json') -Raw|ConvertFrom-Json
    Assert-Equal $ledger.AttemptedBytes ((New-AdaptiveStagingPlan $c $manifest $review $hw 1GB).Descriptors[0].Bytes) 'failed descriptor retained without charging unstarted blobs'
    Assert-Equal @(Get-ChildItem $root2 -Recurse -Filter '*.partial').Count 0 'only own partial file cleaned'
} finally {if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
Write-Host 'Digest-pinned staging tests passed.'
