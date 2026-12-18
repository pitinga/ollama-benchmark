#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Hardware','Checkpoint','RemoteCatalog','Transport','Download')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$root=Join-Path ([IO.Path]::GetTempPath()) ('adaptive-retention-'+[guid]::NewGuid())
$deadline=[datetime]::UtcNow.AddMinutes(5)
$script:fakeFree=100GB
$disk={param($directory) $script:fakeFree}
$script:blobMap=@{}
function New-Fixture([string]$Name,[string]$State,[bool]$Protected=$false,[bool]$Pending=$false,[bool]$Resumable=$false,[bool]$Noncompetitive=$false) {
    $cfg=[Text.Encoding]::UTF8.GetBytes('{"model_format":"gguf"}')
    $weight=[Text.Encoding]::UTF8.GetBytes("owned synthetic $Name")
    $license=[Text.Encoding]::UTF8.GetBytes('fixture license')
    $items=@()
    $types=@('application/vnd.docker.container.image.v1+json','application/vnd.ollama.image.model','application/vnd.ollama.image.license')
    $i=0
    foreach($bytes in @($cfg,$weight,$license)){
        $sha=Get-AdaptiveSha256 $bytes;$script:blobMap[$sha]=$bytes
        $items+=@{digest="sha256:$sha";size=$bytes.Length;mediaType=$types[$i]};$i++
    }
    $raw=Get-AdaptiveJsonBytes @{schemaVersion=2;mediaType='application/vnd.docker.distribution.manifest.v2+json';config=$items[0];layers=@($items[1],$items[2])}
    $m=ConvertFrom-AdaptiveRegistryManifest $raw
    $dir=Join-Path $stage $m.Digest
    $null=[IO.Directory]::CreateDirectory($dir)
    Initialize-AdaptiveStageOwnership $dir $m.Digest $raw
    foreach($desc in $m.Descriptors){[IO.File]::WriteAllBytes((Join-Path $dir "sha256-$($desc.Digest)"),$script:blobMap[$desc.Digest])}
    $checkpoint=Join-Path $root "checkpoints/$Name.json"
    Write-AdaptiveAtomicBytes $checkpoint (Get-AdaptiveJsonBytes @{Digest=$m.Digest;Fixture=$true})
    $decision=[ordered]@{Schema=1;ManifestDigest=$m.Digest;Storage='PRIVATE_STAGING_ONLY';State=$State
        Protected=$Protected;PendingWork=$Pending;Resumable=$Resumable;Noncompetitive=$Noncompetitive
        LastUsedUtc=[datetime]::UtcNow.ToString('o');CheckpointPath="checkpoints/$Name.json"
        CheckpointSha256=(Get-FileHash -LiteralPath $checkpoint -Algorithm SHA256).Hash.ToLowerInvariant()}
    Write-AdaptiveAtomicBytes (Join-Path $stage "retention-decisions/$($m.Digest).json") (Get-AdaptiveJsonBytes $decision)
    [ordered]@{Digest=$m.Digest;Directory=$dir;Manifest=$m;Raw=$raw;Checkpoint=$checkpoint;Decision=$decision}
}
function Count-Blobs($Fixture){@([IO.Directory]::EnumerateFiles($Fixture.Directory,'sha256-*')).Count}
try {
    $stage=Join-Path $root 'download-staging'
    foreach($dir in @($stage,(Join-Path $stage 'retention-decisions'),(Join-Path $root 'checkpoints'))){$null=[IO.Directory]::CreateDirectory($dir)}
    $reject=New-Fixture 'rejected' 'REJECTED'
    $completed=New-Fixture 'complete' 'COMPLETED' $false $false $false $true
    $top=New-Fixture 'top' 'COMPLETED' $true
    $retry=New-Fixture 'retry' 'RETRYABLE' $false $true $true
    $unowned=New-Fixture 'legacy' 'REJECTED'
    [IO.File]::Delete((Join-Path $unowned.Directory 'stage-owner.json'))
    $foreign=Join-Path $root 'user-model.gguf';[IO.File]::WriteAllText($foreign,'user owned')
    $unknown=Join-Path $reject.Directory 'unknown.bin';[IO.File]::WriteAllText($unknown,'not owned')
    $out=Invoke-AdaptiveStageReclamation $root $deadline -DiskFreeBytes $disk -SafetyGuard {}
    Assert-Equal $out.Events.Count 1 'immediate rejected only'
    Assert-Equal (Count-Blobs $reject) 0 'rejected blobs deleted'
    Assert-Equal (Count-Blobs $completed) 3 'completed retained absent pressure'
    Assert-Equal (Count-Blobs $retry) 3 'retry retained absent pressure'
    Assert-Equal (Count-Blobs $unowned) 3 'legacy not claimed'
    Assert-Equal ([IO.File]::Exists($unknown)) $true 'unknown file retained'
    Assert-Equal ([IO.File]::Exists($foreign)) $true 'outside file retained'
    Assert-Equal ([IO.File]::Exists($reject.Checkpoint)) $true 'checkpoint retained'
    Assert-Equal (Read-AdaptiveStageJson (Join-Path $reject.Directory 'staged.json')).Status 'EVICTED' 'receipt not claiming availability'
    $script:fakeFree=15GB
    $remove={param($path) [IO.File]::Delete($path);$script:fakeFree+=1MB}
    $out=Invoke-AdaptiveStageReclamationLocked $stage 1MB '' $deadline $disk {} $remove
    Assert-Equal $out.Status 'SPACE_AVAILABLE' 'actual free-space rechecked'
    Assert-Equal (Count-Blobs $completed) 0 'completed noncompetitive first'
    Assert-Equal (Count-Blobs $retry) 3 'stop once enough space'
    Assert-Equal (Count-Blobs $top) 3 'protected retained'
    # Simulate a process crash after unlink, with a durable intent.
    $crash=New-Fixture 'crash' 'REJECTED'
    Assert-Throws {Invoke-AdaptiveStageReclamationLocked $stage 0 '' $deadline $disk {} {param($path) [IO.File]::Delete($path);throw 'fixture interruption'}} 'interrupted unlink'
    Assert-Equal (Read-AdaptiveStageJson (Join-Path $crash.Directory 'eviction.json')).State 'INTENT' 'intent survives interruption'
    $out=Invoke-AdaptiveStageReclamation $root $deadline -DiskFreeBytes $disk -SafetyGuard {}
    Assert-Equal (Count-Blobs $crash) 0 'remaining blobs recovered'
    Assert-Equal (Read-AdaptiveStageJson (Join-Path $crash.Directory 'eviction.json')).State 'DONE' 'recovery complete'
    # A completed model's interrupted eviction must finish even when
    # current free space has recovered.
    $interrupted=New-Fixture 'interrupted-complete' 'COMPLETED'
    $script:fakeFree=15GB
    Assert-Throws {Invoke-AdaptiveStageReclamationLocked $stage 1MB '' $deadline $disk {} {param($path) [IO.File]::Delete($path);throw 'interrupted completed eviction'}} 'completed eviction crash'
    $script:fakeFree=100GB
    $out=Invoke-AdaptiveStageReclamation $root $deadline -DiskFreeBytes $disk -SafetyGuard {}
    Assert-Equal (Count-Blobs $interrupted) 0 'completed eviction recovered without disk pressure'
    $partial=New-Fixture 'partial' 'COMPLETED' $true
    $descriptor=$partial.Manifest.Descriptors[0]
    $partialPath=Join-Path $partial.Directory "sha256-$($descriptor.Digest).$([guid]::NewGuid().ToString('N')).partial"
    $unknownPartial=Join-Path $partial.Directory 'unregistered.partial'
    Start-AdaptiveStageTransferIntent $partial.Directory $partial.Digest $descriptor $partialPath
    [IO.File]::WriteAllText($partialPath,'x')
    [IO.File]::WriteAllText($unknownPartial,'foreign')
    $out=Invoke-AdaptiveStageReclamation $root $deadline -DiskFreeBytes $disk -SafetyGuard {}
    Assert-Equal ([IO.File]::Exists($partialPath)) $false 'abandoned recorded partial cleaned'
    Assert-Equal ([IO.File]::Exists($unknownPartial)) $true 'unregistered partial preserved'
    Assert-Equal (Count-Blobs $partial) 3 'protected final blobs preserved'
    Assert-Equal (Read-AdaptiveStageJson (Join-Path $partial.Directory 'transfer-intent.json')).State 'CLEARED' 'partial intent cleared'
    # A changed checkpoint prevents deleting any of its staged bytes.
    $changed=New-Fixture 'changed' 'REJECTED'
    [IO.File]::AppendAllText($changed.Checkpoint,'tampered')
    Assert-Throws {Invoke-AdaptiveStageReclamation $root $deadline -DiskFreeBytes $disk -SafetyGuard {}} 'checkpoint identity gate'
    Assert-Equal (Count-Blobs $changed) 3 'changed checkpoint retained'
    [IO.File]::Delete((Join-Path $stage "retention-decisions/$($changed.Digest).json"))
    # Integrate with real staged-download admission using a fake disk reading.
    $evict=New-Fixture 'pressure' 'COMPLETED' $false $false $false $true
    $next=New-Fixture 'next' 'COMPLETED' $true
    # Retain manifest metadata but remove synthetic next blobs to emulate a fresh transfer.
    foreach($file in [IO.Directory]::EnumerateFiles($next.Directory,'sha256-*')){[IO.File]::Delete($file)}
    $script:pressureDir=$evict.Directory
    $pressureDisk={param($directory) if(@([IO.Directory]::EnumerateFiles($script:pressureDir,'sha256-*')).Count){15GB}else{16GB}}
    $candidate=@{Name='next:q4_K_M';Family='next';Tag='q4_K_M';Status='REMOTE_REVIEW_REQUIRED';Installed=$false;Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED';TextGeneration=$true;ModelFormat='gguf';Quantization='Q4_K_M';Digest=$next.Digest;SizeBytes=$next.Manifest.SizeBytes}
    $review=@{ManifestDigest=$next.Digest;LocalUseApproved=$true;LicenseDigests=$next.Manifest.LicenseDigests;GeometryVerified=$true;Context=2048;ContextBufferBytes=1GB}
    $hw=@{TotalRamBytes=16GB;AvailableRamBytes=10GB;ModelDiskFreeBytes=100GB;ReportDiskFreeBytes=100GB;DedicatedVerified=$false}
    $fetch={param($family,$desc,$path,$until,$guard) [IO.File]::WriteAllBytes($path,$script:blobMap[$desc.Digest])}
    $out=Invoke-AdaptiveStagedDownload $candidate $next.Raw $review $hw 1GB $root $deadline -Fetch $fetch -FreeBytes {10GB} -ResourceGuard {} -DiskFreeBytes $pressureDisk
    Assert-Equal $out.Status 'STAGED_NOT_INSTALLED' 'download admission reclaims owned staging'
    Assert-Equal (Count-Blobs $evict) 0 'pressure eviction'
    Assert-Equal (Count-Blobs $next) 3 'next model staged'
    Assert-Equal (Count-Blobs $top) 3 'protected shared content unaffected'
} finally {if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
Write-Host 'Private staging retention tests passed.'
