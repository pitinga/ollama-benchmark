#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Hardware','Checkpoint','RemoteCatalog','Transport','Download','PrivateStore')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$root=Join-Path ([IO.Path]::GetTempPath()) ('adaptive-private-store-'+[guid]::NewGuid())
$deadline=[datetime]::UtcNow.AddMinutes(5)
$disk={param($directory) 16GB}
$free={10GB}
$offline={param($models) $true}
$script:fixtureBlobs=@{}
function New-StageFixture([string]$Name){
    $items=@()
    $types=@('application/vnd.docker.container.image.v1+json','application/vnd.ollama.image.model','application/vnd.ollama.image.license')
    $i=0
    foreach($text in @('{"model_format":"gguf"}',"fixture-$Name",'fixture license')){
        $bytes=[Text.Encoding]::UTF8.GetBytes($text);$sha=Get-AdaptiveSha256 $bytes
        $script:fixtureBlobs[$sha]=$bytes
        $items+=@{digest="sha256:$sha";size=$bytes.Length;mediaType=$types[$i]};$i++
    }
    $raw=Get-AdaptiveJsonBytes @{schemaVersion=2;mediaType='application/vnd.docker.distribution.manifest.v2+json';config=$items[0];layers=@($items[1],$items[2])}
    $m=ConvertFrom-AdaptiveRegistryManifest $raw
    $dir=Join-Path $root "download-staging/$($m.Digest)"
    $null=[IO.Directory]::CreateDirectory($dir)
    Initialize-AdaptiveStageOwnership $dir $m.Digest $raw
    foreach($desc in $m.Descriptors){[IO.File]::WriteAllBytes((Join-Path $dir "sha256-$($desc.Digest)"),$script:fixtureBlobs[$desc.Digest])}
    Write-AdaptiveAtomicBytes (Join-Path $dir 'staged.json') (Get-AdaptiveJsonBytes @{Schema=1;Status='STAGED_NOT_INSTALLED';ManifestDigest=$m.Digest;Bytes=$m.SizeBytes;Descriptors=$m.Descriptors})
    [ordered]@{Digest=$m.Digest;Directory=$dir;Manifest=$m}
}
try {
    $null=[IO.Directory]::CreateDirectory($root)
    $protected=Join-Path $root 'user-models'
    $null=[IO.Directory]::CreateDirectory($protected)
    [IO.File]::WriteAllText((Join-Path $protected 'foreign'),'user data')
    # Keep private benchmark root separate from protected user storage.
    $root=Join-Path $root 'benchmark'
    $a=New-StageFixture 'normal'
    Assert-Throws {Invoke-AdaptivePrivateStorePromotion $root $a.Digest $protected $deadline {param($models) $false} -DiskFreeBytes $disk -FreeBytes $free} 'offline guard required'
    Assert-Throws {Invoke-AdaptivePrivateStorePromotion $root $a.Digest $root $deadline $offline -DiskFreeBytes $disk -FreeBytes $free} 'overlapping model storage rejected'
    $out=Invoke-AdaptivePrivateStorePromotion $root $a.Digest $protected $deadline $offline -DiskFreeBytes {15GB} -FreeBytes $free
    Assert-Equal $out.Status 'DISK_ADMISSION_DEFERRED' 'metadata disk reserve'
    $out=Invoke-AdaptivePrivateStorePromotion $root $a.Digest $protected $deadline $offline -DiskFreeBytes $disk -FreeBytes $free
    $layout=Get-AdaptivePrivateStoreLayout $root $a.Digest
    Assert-Equal $out.Status 'PRIVATE_STORE_PREPARED_NOT_RUNTIME_VERIFIED' 'offline store prepared'
    Assert-Equal $out.WeightCopyBytes 0 'no full weight copy'
    Assert-Equal @(Get-ChildItem -LiteralPath $a.Directory -Filter 'sha256-*' -File).Count 0 'source blobs moved'
    Assert-Equal @(Get-ChildItem -LiteralPath $layout.Blobs -File).Count 3 'all private blobs present'
    Assert-Equal (Get-FileHash -LiteralPath $layout.Manifest -Algorithm SHA256).Hash.ToLowerInvariant() $a.Digest 'exact manifest published'
    Assert-Equal (Read-AdaptiveStageJson (Join-Path $a.Directory 'staged.json')).Status 'PROMOTED' 'stage receipt accurate'
    $again=Invoke-AdaptivePrivateStorePromotion $root $a.Digest $protected $deadline $offline -DiskFreeBytes $disk -FreeBytes $free
    Assert-Equal $again.TransactionId $out.TransactionId 'idempotent replay'
    # A second manifest may reuse exact blobs from an already promoted store.
    # It still needs its own review, full disk space and independent files.
    $reuseFixture=New-StageFixture 'reuse'
    $reuseRaw=[IO.File]::ReadAllBytes((Join-Path $reuseFixture.Directory 'manifest.json'))
    foreach($file in [IO.Directory]::EnumerateFiles($reuseFixture.Directory,'sha256-*')){[IO.File]::Delete($file)}
    [IO.File]::Delete((Join-Path $reuseFixture.Directory 'staged.json'))
    $reuseCandidate=@{Name='fixture:reuse';Family='fixture';Tag='reuse';Status='REMOTE_REVIEW_REQUIRED';Installed=$false;Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED';TextGeneration=$true;ModelFormat='gguf';Quantization='Q4_K_M';Digest=$reuseFixture.Digest;SizeBytes=$reuseFixture.Manifest.SizeBytes}
    $reuseReview=@{ManifestDigest=$reuseFixture.Digest;LocalUseApproved=$true;LicenseDigests=$reuseFixture.Manifest.LicenseDigests;GeometryVerified=$true;Context=2048;ContextBufferBytes=1GB}
    $reuseHw=@{TotalRamBytes=16GB;AvailableRamBytes=10GB;ModelDiskFreeBytes=100GB;ReportDiskFreeBytes=100GB;DedicatedVerified=$false}
    $reuseFetch={param($family,$desc,$path,$until,$guard) if($desc.MediaType -cne 'application/vnd.ollama.image.model'){throw 'shared promoted blob fetched unnecessarily'};[IO.File]::WriteAllBytes($path,$script:fixtureBlobs[$desc.Digest])}
    Assert-Throws {Invoke-AdaptiveStagedDownload $reuseCandidate $reuseRaw $reuseReview $reuseHw 1GB $root $deadline -Fetch {throw 'must not fetch'} -FreeBytes $free -ResourceGuard {} -DiskFreeBytes $disk -ProtectedModelsDirectory $protected -AssertOffline {param($models) $false}} 'offline proof required for promoted reuse'
    $reused=Invoke-AdaptiveStagedDownload $reuseCandidate $reuseRaw $reuseReview $reuseHw 1GB $root $deadline -Fetch $reuseFetch -FreeBytes $free -ResourceGuard {} -DiskFreeBytes $disk -ProtectedModelsDirectory $protected -AssertOffline $offline
    Assert-Equal $reused.Status 'STAGED_NOT_INSTALLED' 'reuse promoted content'
    Assert-Equal ($reused.LocalReusedBytes -gt 0) $true 'local transfer measured'
    Assert-Equal @(Get-ChildItem -LiteralPath $layout.Blobs -File).Count 3 'source model preserved'
    $metadata=Join-Path $layout.ModelsDirectory 'metadata'
    $null=[IO.Directory]::CreateDirectory($metadata)
    $modelDesc=@($a.Manifest.Descriptors|Where-Object MediaType -ceq 'application/vnd.ollama.image.model')[0]
    $cache=Join-Path $metadata "sha256-$($modelDesc.Digest).json"
    [IO.File]::WriteAllText($cache,'{"ollama_version":"0.40.21","kv":{"general.architecture":"llama"}}')
    $again=Invoke-AdaptivePrivateStorePromotion $root $a.Digest $protected $deadline $offline -DiskFreeBytes $disk -FreeBytes $free
    Assert-Equal $again.TransactionId $out.TransactionId 'warm promotion permits known derived cache'
    $unknown=Join-Path $metadata "sha256-$('f'*64).json"
    [IO.File]::WriteAllText($unknown,'{}')
    Assert-Throws {Clear-AdaptivePrivateMetadataCache $layout $a.Manifest {}} 'unknown metadata file blocks cleanup'
    Assert-Equal ([IO.File]::Exists($cache)) $true 'known cache untouched when tree invalid'
    Assert-Equal ([IO.File]::Exists($unknown)) $true 'unknown file untouched'
    [IO.File]::Delete($unknown)
    $unexpected=Join-Path $metadata 'nested'
    $null=[IO.Directory]::CreateDirectory($unexpected)
    Assert-Throws {Clear-AdaptivePrivateMetadataCache $layout $a.Manifest {}} 'unexpected metadata subtree refused'
    [IO.Directory]::Delete($unexpected)
    Assert-Throws {Clear-AdaptivePrivateMetadataCache $layout $a.Manifest {throw 'fixture active server'}} 'offline guard required for cache reset'
    Assert-Equal ([IO.File]::Exists($cache)) $true 'active guard preserves cache'
    Clear-AdaptivePrivateMetadataCache $layout $a.Manifest {}
    Assert-Equal ([IO.File]::Exists($cache)) $false 'derived cache reset before relaunch'
    Assert-Equal (Get-FileHash -LiteralPath $layout.Manifest -Algorithm SHA256).Hash.ToLowerInvariant() $a.Digest 'manifest unaffected by reset'
    Assert-Equal @(Get-ChildItem -LiteralPath $layout.Blobs -File).Count 3 'all private blobs preserved'
    $alias=Join-Path ([IO.Path]::GetDirectoryName($layout.Manifest)) 'foreign-alias'
    [IO.File]::WriteAllText($alias,'unknown')
    Assert-Throws {Invoke-AdaptivePrivateStorePromotion $root $a.Digest $protected $deadline $offline -DiskFreeBytes $disk -FreeBytes $free} 'extra alias prevents replay'
    Assert-Equal ([IO.File]::Exists($alias)) $true 'unknown alias preserved'
    $b=New-StageFixture 'interrupted'
    Assert-Throws {Invoke-AdaptivePrivateStorePromotion $root $b.Digest $protected $deadline $offline -DiskFreeBytes $disk -FreeBytes $free -MoveBlob {param($from,$to) [IO.File]::Move($from,$to,$false);throw 'fixture interruption'}} 'crash after exact move'
    $bl=Get-AdaptivePrivateStoreLayout $root $b.Digest
    Assert-Equal ([IO.File]::Exists($bl.Manifest)) $false 'manifest absent until all verified'
    Assert-Equal (Read-AdaptiveStageJson (Join-Path $b.Directory 'promotion.json')).State 'INTENT' 'durable promotion intent'
    $out=Invoke-AdaptivePrivateStorePromotion $root $b.Digest $protected $deadline $offline -DiskFreeBytes $disk -FreeBytes $free
    Assert-Equal $out.Status 'PRIVATE_STORE_PREPARED_NOT_RUNTIME_VERIFIED' 'interrupted move recovered'
    Assert-Equal @(Get-ChildItem -LiteralPath $bl.Blobs -File).Count 3 'all moved exactly once'
    $c=New-StageFixture 'foreign'
    $cl=Get-AdaptivePrivateStoreLayout $root $c.Digest
    $null=[IO.Directory]::CreateDirectory($cl.Directory)
    Assert-Throws {Invoke-AdaptivePrivateStorePromotion $root $c.Digest $protected $deadline $offline -DiskFreeBytes $disk -FreeBytes $free} 'preexisting destination never claimed'
    Assert-Equal @(Get-ChildItem -LiteralPath $c.Directory -Filter 'sha256-*' -File).Count 3 'staging preserved on foreign destination'
    # Private eviction requires actual checkpoint-bound decisions.
    $decisionRoot=Join-Path $root 'download-staging/retention-decisions'
    $null=[IO.Directory]::CreateDirectory($decisionRoot)
    $evidenceRoot=Join-Path $root 'checkpoints'
    $null=[IO.Directory]::CreateDirectory($evidenceRoot)
    $evidencePath=Join-Path $evidenceRoot 'b.json'
    Write-AdaptiveAtomicBytes $evidencePath (Get-AdaptiveJsonBytes @{Digest=$b.Digest;Fixture=$true})
    $retentionDecision=@{Schema=1;ManifestDigest=$b.Digest;Storage='PRIVATE_STAGING_ONLY';State='COMPLETED';Protected=$false
        PendingWork=$false;Resumable=$false;Noncompetitive=$true;LastUsedUtc=[datetime]::UtcNow.ToString('o')
        CheckpointPath='checkpoints/b.json';CheckpointSha256=(Get-FileHash -LiteralPath $evidencePath -Algorithm SHA256).Hash.ToLowerInvariant()}
    $decisionPath=Join-Path $decisionRoot "$($b.Digest).json"
    Write-AdaptiveAtomicBytes $decisionPath (Get-AdaptiveJsonBytes $retentionDecision)
    $out=Invoke-AdaptivePrivateStoreEviction $root $b.Digest $protected $deadline $offline -DiskFreeBytes $disk -FreeBytes $free
    Assert-Equal $out.Status 'PRIVATE_STORE_RETAINED' 'completed model retained without pressure'
    Assert-Throws {Invoke-AdaptivePrivateStoreEviction $root $b.Digest $protected $deadline {param($models) $false} -AdditionalBytes 2GB -DiskFreeBytes $disk -FreeBytes $free} 'active server blocks eviction'
    Assert-Equal @(Get-ChildItem -LiteralPath $bl.Blobs -File).Count 3 'active guard preserves blobs'
    Assert-Throws {Invoke-AdaptivePrivateStoreEviction $root $b.Digest $protected $deadline $offline -AdditionalBytes 2GB -DiskFreeBytes $disk -FreeBytes $free -RemoveFile {param($path) [IO.File]::Delete($path);throw 'interrupted eviction'}} 'crash after manifest removal'
    Assert-Equal ([IO.File]::Exists($bl.Manifest)) $false 'manifest removed before weights'
    Assert-Equal @(Get-ChildItem -LiteralPath $bl.Blobs -File).Count 3 'weights survive first interrupted unlink'
    $out=Invoke-AdaptivePrivateStoreEviction $root $b.Digest $protected $deadline $offline -DiskFreeBytes $disk -FreeBytes $free
    Assert-Equal $out.Status 'PRIVATE_STORE_EVICTED' 'interrupted eviction completed without current pressure'
    Assert-Equal @(Get-ChildItem -LiteralPath $bl.Blobs -File).Count 0 'only owned weights removed'
    Assert-Equal ([IO.File]::Exists($evidencePath)) $true 'checkpoint preserved'
    Assert-Equal (Read-AdaptiveStageJson (Join-Path $b.Directory 'staged.json')).Status 'EVICTED_PRIVATE_STORE' 'eviction receipt'
    $out=Invoke-AdaptivePrivateStoreEviction $root $b.Digest $protected $deadline $offline -DiskFreeBytes $disk -FreeBytes $free
    Assert-Equal $out.Status 'PRIVATE_STORE_EVICTED' 'idempotent eviction'
    Assert-Throws {Invoke-AdaptivePrivateStoreRearm $root $b.Digest $protected $deadline {param($models) $false} -FreeBytes $free} 'active server blocks rearm'
    $out=Invoke-AdaptivePrivateStoreRearm $root $b.Digest $protected $deadline $offline -FreeBytes $free
    Assert-Equal $out.Status 'PRIVATE_STORE_REARMED' 'completed variant rearmed'
    Assert-Equal ([IO.File]::Exists($decisionPath)) $false 'old decision archived'
    Assert-Equal ([IO.File]::Exists((Join-Path $b.Directory 'private-eviction.json'))) $false 'old eviction archived'
    $again=Invoke-AdaptivePrivateStoreRearm $root $b.Digest $protected $deadline $offline -FreeBytes $free
    Assert-Equal $again.TransactionId $out.TransactionId 'idempotent rearm'
    $candidate=@{Name='fixture:q4_K_M';Family='fixture';Tag='q4_K_M';Status='REMOTE_REVIEW_REQUIRED';Installed=$false;Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED';TextGeneration=$true;ModelFormat='gguf';Quantization='Q4_K_M';Digest=$b.Digest;SizeBytes=$b.Manifest.SizeBytes}
    $review=@{ManifestDigest=$b.Digest;LocalUseApproved=$true;LicenseDigests=$b.Manifest.LicenseDigests;GeometryVerified=$true;Context=2048;ContextBufferBytes=1GB}
    $hw=@{TotalRamBytes=16GB;AvailableRamBytes=10GB;ModelDiskFreeBytes=100GB;ReportDiskFreeBytes=100GB;DedicatedVerified=$false}
    $fetch={param($family,$desc,$path,$until,$guard) [IO.File]::WriteAllBytes($path,$script:fixtureBlobs[$desc.Digest])}
    $raw=[IO.File]::ReadAllBytes((Join-Path $b.Directory 'manifest.json'))
    $download=Invoke-AdaptiveStagedDownload $candidate $raw $review $hw 1GB $root $deadline -Fetch $fetch -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes $disk
    Assert-Equal $download.Status 'STAGED_NOT_INSTALLED' 'digest-pinned redownload'
    $out=Invoke-AdaptivePrivateStorePromotion $root $b.Digest $protected $deadline $offline -DiskFreeBytes $disk -FreeBytes $free
    Assert-Equal $out.Status 'PRIVATE_STORE_PREPARED_NOT_RUNTIME_VERIFIED' 'promoted after redownload'
    Assert-Equal @(Get-ChildItem -LiteralPath $bl.Blobs -File).Count 3 'private blobs restored'
    Assert-Equal ([IO.File]::Exists($evidencePath)) $true 'historical checkpoint untouched'
    Assert-Equal (Get-FileHash -LiteralPath $bl.Manifest -Algorithm SHA256).Hash.ToLowerInvariant() $b.Digest 'same immutable model'
    Assert-Equal ([IO.File]::Exists((Join-Path $protected 'foreign'))) $true 'user data untouched'
} finally {
    $testRoot=[IO.Path]::GetDirectoryName($root)
    if ([IO.Path]::GetFileName($testRoot) -like 'adaptive-private-store-*' -and (Test-Path -LiteralPath $testRoot)) {Remove-Item -LiteralPath $testRoot -Recurse -Force}
}
Write-Host 'Private store promotion tests passed.'
