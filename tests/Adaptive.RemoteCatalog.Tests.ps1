#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Catalog','Checkpoint','RemoteCatalog','Download')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$cfg=Get-AdaptiveJsonBytes @{model_format='gguf';model_family='qwen2';model_type='3B';file_type='Q4_K_M';capabilities=@('completion');context_length=32768;requires='0.40.0'}
$fixtureLicenseBytes=[Text.Encoding]::UTF8.GetBytes('Local fixture license; review required.')
$cd=Get-AdaptiveSha256 $cfg;$ld=Get-AdaptiveSha256 $fixtureLicenseBytes
$manifest=@{Digest=('a'*64);SizeBytes=2GB;HasLocalWeightLayer=$true;ConfigDigest=$cd;ConfigBytes=$cfg.Length;LicenseDigests=@($ld)
    Descriptors=@(@{Digest=$cd;Bytes=$cfg.Length;MediaType='application/vnd.docker.container.image.v1+json'},@{Digest=$ld;Bytes=$fixtureLicenseBytes.Length;MediaType='application/vnd.ollama.image.license'})}
$c=[ordered]@{Name='one:latest';Family='one';Tag='latest';Locality='UNVERIFIED'}
$d=ConvertFrom-AdaptiveRemoteConfig $c $manifest $cfg '0.40.21'
Assert-Equal $d.Status 'REMOTE_REVIEW_REQUIRED' 'public metadata never admits model'
Assert-Equal $d.Locality 'REMOTE_LOCAL_WEIGHTS_VERIFIED' 'local weights evidence'
Assert-Equal $d.LicenseStatus 'REVIEW_REQUIRED' 'license not inferred'
Assert-Equal $d.ParametersB 3 'config parameter size'
Assert-Equal ($null -eq $d.Architecture) $true 'not inferred GGUF architecture'
Assert-Equal (ConvertFrom-AdaptiveRemoteConfig $c $manifest $cfg '0.39.0').Status 'EXCLUDED_VERSION_REQUIREMENT' 'minimum version'
Assert-Throws {ConvertFrom-AdaptiveRemoteConfig $c $manifest ([byte[]](1,2,3)) '0.40.21'} 'tampered config'
Assert-Equal (Test-AdaptiveRegistryBlobUri ([uri]"https://registry.ollama.ai/v2/library/one/blobs/sha256:$cd") $cd) $true 'exact registry blob'
Assert-Equal (Test-AdaptiveRegistryBlobUri ([uri]"https://example.com/v2/library/one/blobs/sha256:$cd") $cd) $false 'foreign host rejected'
Assert-Equal (Test-AdaptiveRegistryBlobUri ([uri]"https://dd20bb891979d25aebc8bec07b2b3bbc.r2.cloudflarestorage.com/ollama/docker/registry/v2/blobs/sha256/$($cd.Substring(0,2))/$cd/data?signature=fixture") $cd) $true 'specific object store'
Assert-Equal (Test-AdaptiveRegistryBlobUri ([uri]"https://dd20bb891979d25aebc8bec07b2b3bbc.r2.cloudflarestorage.com/ollama/docker/registry/v2/blobs/sha256/$(if($cd.StartsWith('00')){'ff'}else{'00'})/$cd/data") $cd) $false 'wrong object path'
$script:requested=[Collections.Generic.List[string]]::new()
$discovery=@{SchemaVersion=1;Method='official-html-links-v1';Coverage='PARTIAL';Candidates=@($c,@{Name='one:q4_k_m';Family='one';Tag='q4_k_m'},@{Name='two:latest';Family='two';Tag='latest'},@{Name='three:cloud';Family='three';Tag='cloud'})}
# Explicit regression at the actual failing callback boundary. Force a
# boxed-byte array even if an upstream helper later preserves byte[].
$boxedConfig=[object[]]$cfg
$boxedDescriptor=$manifest.Descriptors[0]
$boxedFetcher={param($family,$descriptor,$deadline);return ,$boxedConfig}
$boxedBytes=Get-AdaptiveCachedMetadataBlob $null 'one' $boxedDescriptor ([datetime]::UtcNow.AddMinutes(1)) $boxedFetcher
Assert-Equal ($boxedBytes -is [byte[]]) $true 'boxed byte callback normalized losslessly'
Assert-Equal (Get-AdaptiveSha256 $boxedBytes) $cd 'boxed callback exact digest'
$enumeratingFetcher={param($family,$descriptor,$deadline);[byte[]]$cfg}
$enumeratedBytes=Get-AdaptiveCachedMetadataBlob $null 'one' $boxedDescriptor ([datetime]::UtcNow.AddMinutes(1)) $enumeratingFetcher
Assert-Equal ($enumeratedBytes -is [byte[]]) $true 'enumerating callback normalized'
Assert-Equal (Get-AdaptiveSha256 $enumeratedBytes) $cd 'enumerated callback exact digest'
$nativeFetcher={param($family,$descriptor,$deadline);return ,([byte[]]$cfg)}
Assert-Equal (Get-AdaptiveSha256 (Get-AdaptiveCachedMetadataBlob $null 'one' $boxedDescriptor ([datetime]::UtcNow.AddMinutes(1)) $nativeFetcher)) $cd 'native byte array unchanged'
# Reject types that could be silently coerced into the same valid hash.
$integers=[object[]]@($cfg|ForEach-Object {[int]$_})
Assert-Throws {Get-AdaptiveCachedMetadataBlob $null 'one' $boxedDescriptor ([datetime]::UtcNow.AddMinutes(1)) {return ,$integers}} 'integer array not silently coerced'
$strings=[object[]]@($cfg|ForEach-Object {[string]$_})
Assert-Throws {Get-AdaptiveCachedMetadataBlob $null 'one' $boxedDescriptor ([datetime]::UtcNow.AddMinutes(1)) {return ,$strings}} 'string array not silently coerced'
$wrongBoxed=[object[]]$boxedConfig.Clone();$wrongBoxed[0]=[byte]($wrongBoxed[0] -bxor 1)
Assert-Throws {Get-AdaptiveCachedMetadataBlob $null 'one' $boxedDescriptor ([datetime]::UtcNow.AddMinutes(1)) {return ,$wrongBoxed}} 'boxed bytes still require exact digest'
$oneByte=[byte[]](65)
$oneByteDescriptor=@{Bytes=1;Digest=(Get-AdaptiveSha256 $oneByte);MediaType='application/vnd.ollama.image.license'}
Assert-Equal (Get-AdaptiveSha256 (Get-AdaptiveCachedMetadataBlob $null 'one' $oneByteDescriptor ([datetime]::UtcNow.AddMinutes(1)) { [byte]65 })) $oneByteDescriptor.Digest 'single byte callback supported'
Write-Host 'Metadata callback byte representation controls passed.'
$catalog=Get-AdaptiveRemoteCatalog $discovery '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 2 -ManifestFetcher {
    param($family,$tag,$deadline)
    $script:requested.Add("$($family):$tag")
    $manifest
} -BlobFetcher {param($family,$descriptor,$deadline);if($descriptor.Digest -ceq $cd){return ,$cfg};return ,$fixtureLicenseBytes}
Assert-Equal ($script:requested -join ',') 'one:latest,two:latest' 'fair family budget'
Assert-Equal $catalog.Candidates.Count 4 'unvisited tags retained'
Assert-Equal ($catalog.Candidates|Where-Object Name -ceq 'one:latest').RegistryManifestUrl 'https://registry.ollama.ai/v2/library/one/manifests/latest' 'bounded catalog retains verified registry origin'
Assert-Equal $catalog.LicenseTexts.Count 1 'license stored only once per digest'
Assert-Equal $catalog.ConfigCacheHits 1 'config deduplicated by exact digest'
Assert-Equal $catalog.ConfigCacheBytes $cfg.Length 'bounded cache byte accounting'
Assert-Equal $catalog.DistinctManifestDigests 1 'distinct manifest inventory'
Assert-Equal $catalog.ManifestAliasGroups[0].Names.Count 2 'alias evidence without admission change'
Assert-Equal $catalog.ThrottleLimit 1 'fixture callback stays serial'
Assert-Equal $catalog.MetadataSweepComplete $false 'incomplete budget explicit'
Assert-Equal $catalog.LicenseBlobBytes $fixtureLicenseBytes.Length 'deduplicated license metadata budget'
Assert-Equal (@($catalog.Candidates|Where-Object {$_.Status -eq 'REMOTE_REVIEW_REQUIRED'}).Count) 2 'verified config candidates'
Assert-Equal (@($catalog.Candidates|Where-Object {$_.Status -eq 'REMOTE_METADATA_REQUIRED'}).Count) 1 'budget unknown retained'
Assert-Equal (@($catalog.Candidates|Where-Object {$_.Status -eq 'EXCLUDED_REMOTE'}).Count) 1 'cloud excluded'
$local=@{Candidates=@(@{Name='one:latest';Family='one';Tag='latest';Status='PENDING';Installed=$true;Digest=('b'*64)})}
$catalog.Candidates[2].Status='PENDING';$catalog.Candidates[2].Installed=$true
$combined=Merge-AdaptiveRemoteCatalog $local $catalog ('c'*64)
Assert-Equal ($combined.Candidates|Where-Object {$_.Name -eq 'one:latest'}).Digest ('b'*64) 'installed digest authoritative'
Assert-Equal (@($combined.Candidates|Where-Object {$_.Status -eq 'PENDING'}).Count) 1 'remote cannot authorize work'
$root=Join-Path ([IO.Path]::GetTempPath()) ('remote-catalog-'+[guid]::NewGuid())
try {
    $null=[IO.Directory]::CreateDirectory($root)
    $path=Join-Path $root 'catalog.json'
    $bytes=Get-AdaptiveJsonBytes $catalog
    Write-AdaptiveAtomicBytes $path $bytes
    $sha=Get-AdaptiveSha256 $bytes
    Assert-Equal (Read-AdaptiveRemoteCatalog $path $sha '0.40.21').Candidates.Count 4 'immutable snapshot'
    Assert-Throws {Read-AdaptiveRemoteCatalog $path ('d'*64) '0.40.21'} 'wrong digest'
    Assert-Throws {Read-AdaptiveRemoteCatalog $path $sha '0.39.0'} 'wrong server version'
} finally {if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
# Legacy review is explicit and bound to the exact immutable config and
# manifest. Missing or malformed capabilities are never inferred by default.
$legacy=Get-AdaptiveJsonBytes @{model_format='gguf';model_family='llama';model_type='135M';file_type='Q2_K'}
$lm=@{Digest=('e'*64);SizeBytes=88MB;HasLocalWeightLayer=$true;ConfigDigest=(Get-AdaptiveSha256 $legacy);ConfigBytes=$legacy.Length;LicenseDigests=@($ld)}
$lc=@{Name='smollm2:135m-instruct-q2_K';Family='smollm2';Tag='135m-instruct-q2_K'}
$lr=@{Name=$lc.Name;ManifestDigest=$lm.Digest;ConfigDigest=$lm.ConfigDigest;Source="https://ollama.com/library/$($lc.Name)";CompletionReviewed=$true}
Assert-Equal (ConvertFrom-AdaptiveRemoteConfig $lc $lm $legacy '0.40.21').Status 'REMOTE_METADATA_REQUIRED' 'no inferred legacy capabilities'
Assert-Equal (ConvertFrom-AdaptiveRemoteConfig $lc $lm $legacy '0.40.21').MetadataIssue 'CONFIG_CAPABILITIES_MISSING' 'explicit legacy metadata diagnostic'
$reviewed=ConvertFrom-AdaptiveRemoteConfig $lc $lm $legacy '0.40.21' $lr
Assert-Equal $reviewed.Status 'REMOTE_REVIEW_REQUIRED' 'explicit legacy review metadata only'
Assert-Equal $reviewed.CapabilityEvidence 'EXPLICIT_IMMUTABLE_LEGACY_REVIEW' 'record legacy provenance'
$pending=ConvertFrom-AdaptiveRemoteConfig $lc $lm $legacy '0.40.21' -AllowCapabilityPreflight
Assert-Equal $pending.Status 'REMOTE_REVIEW_REQUIRED' 'missing capabilities may enter staging review only'
Assert-Equal ($null -eq $pending.TextGeneration) $true 'completion remains unknown'
Assert-Equal $pending.CapabilityEvidence 'LOCAL_SHOW_REQUIRED' 'requires real local show'
$wrong=@{}+$lr;$wrong.ManifestDigest='f'*64
Assert-Equal (ConvertFrom-AdaptiveRemoteConfig $lc $lm $legacy '0.40.21' $wrong).Status 'REMOTE_METADATA_REQUIRED' 'wrong manifest refused'
foreach($caps in @(@{capabilities=@('embedding')},@{capabilities='completion'},@{remote_host='https://example.com'})){
    $payload=@{model_format='gguf';model_family='llama';model_type='135M';file_type='Q2_K'}+$caps
    $bytes=Get-AdaptiveJsonBytes $payload
    $newManifest=@{}+$lm;$newManifest.ConfigDigest=Get-AdaptiveSha256 $bytes;$newManifest.ConfigBytes=$bytes.Length
    $newReview=@{}+$lr;$newReview.ConfigDigest=$newManifest.ConfigDigest
    $row=ConvertFrom-AdaptiveRemoteConfig $lc $newManifest $bytes '0.40.21' $newReview
    Assert-Equal ($row.Status -ceq 'REMOTE_REVIEW_REQUIRED') $false 'explicit review cannot override declared incompatible capability'
    $row=ConvertFrom-AdaptiveRemoteConfig $lc $newManifest $bytes '0.40.21' -AllowCapabilityPreflight
    Assert-Equal ($row.Status -ceq 'REMOTE_REVIEW_REQUIRED') $false 'provisional route cannot override incompatible capability'
}
$single=@{SchemaVersion=1;Method='official-html-links-v1';Coverage='PARTIAL';Candidates=@($c)}
$bad=Get-AdaptiveRemoteCatalog $single '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher {throw 'private url'} 
Assert-Equal $bad.Candidates[0].MetadataIssue 'REGISTRY_MANIFEST_UNAVAILABLE_OR_INVALID' 'manifest category without raw exception'
Assert-Equal ($bad.Candidates[0].MetadataErrorSha256 -cmatch '^[a-f0-9]{64}$') $true 'safe hashed diagnostic'
Assert-Equal ((ConvertTo-Json $bad -Depth 20) -match 'private url') $false 'raw exception absent'
$noWeights=@{}+$manifest;$noWeights.HasLocalWeightLayer=$false
$noLocal=Get-AdaptiveRemoteCatalog $single '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher {$noWeights}
Assert-Equal $noLocal.Candidates[0].Status 'UNSUPPORTED_PROFILE' 'unknown local layer not labeled cloud'
Assert-Equal $noLocal.Candidates[0].MetadataIssue 'NO_RECOGNIZED_LOCAL_WEIGHT_LAYER' 'locality diagnosis'
$bad=Get-AdaptiveRemoteCatalog $single '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher {$manifest} -BlobFetcher {throw 'private url'}
Assert-Equal $bad.Candidates[0].MetadataIssue 'REGISTRY_CONFIG_FETCH_UNAVAILABLE_OR_INVALID' 'config category without raw exception'
$missingLicense=Get-AdaptiveRemoteCatalog $single '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher {$manifest} -BlobFetcher {param($f,$d,$u);if($d.Digest -ceq $cd){return ,$cfg};throw 'fixture license unavailable'}
Assert-Equal $missingLicense.Candidates[0].Status 'REMOTE_REVIEW_REQUIRED' 'license text unavailable remains candidate'
Assert-Equal $missingLicense.Candidates[0].LicenseMetadataIssue 'REGISTRY_LICENSE_FETCH_UNAVAILABLE_OR_INVALID' 'license failure visible'
$script:requested.Clear()
$priority=@{SchemaVersion=1;Method='official-html-links-v1';Coverage='PARTIAL';Candidates=@(
    @{Name='aaa:70b-q4_k_m';Family='aaa';Tag='70b-q4_k_m'},
    @{Name='bbb:latest';Family='bbb';Tag='latest'},
    @{Name='zzz:135m-instruct-q2_K';Family='zzz';Tag='135m-instruct-q2_K'})}
$null=Get-AdaptiveRemoteCatalog $priority '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher {param($f,$t,$u);$script:requested.Add("$($f):$t");throw 'fixture'}
Assert-Equal $script:requested[0] 'zzz:135m-instruct-q2_K' 'small quantized candidate first'
$script:requested.Clear()
$null=Get-AdaptiveRemoteCatalog $priority '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -PriorAttemptedNames @('zzz:135m-instruct-q2_K') -ManifestFetcher {param($f,$t,$u);$script:requested.Add("$($f):$t");throw 'fixture'}
Assert-Equal $script:requested[0] 'aaa:70b-q4_k_m' 'retry prioritizes unattempted'
$seed=Get-AdaptiveKnownBootstrapReview
Assert-Equal $seed.ManifestDigest '888e2e49aff1c1ff0c073a0c46afa26f54f4fad02f31bb5ad911b0124830852b' 'immutable bootstrap identity'
$script:requested.Clear()
$skippedBatch=Get-AdaptiveRemoteCatalog $priority '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 10 -PriorAttemptedNames @('zzz:135m-instruct-q2_K') -SkipPriorAttempted -ManifestFetcher {param($f,$t,$u);$script:requested.Add("$($f):$t");throw 'fixture'}
Assert-Equal ($script:requested -ccontains 'zzz:135m-instruct-q2_K') $false 'prior batch tag not fetched again'
Assert-Equal ($skippedBatch.Candidates|Where-Object Name -ceq 'zzz:135m-instruct-q2_K').MetadataIssue 'PRIOR_BATCH_ATTEMPTED' 'previous metadata attempt remains visible'
Write-Host 'Remote metadata and merge tests passed.'

# Local cache files with synthetic public registry metadata. Mutable tags
# must still resolve manifests on every fresh sweep; only blobs are reused.
$cacheRoot=Join-Path ([IO.Path]::GetTempPath()) ('metadata-cache-'+[guid]::NewGuid())
try{
    $script:blobReads=0;$script:manifestReads=0
    $cachedManifest={param($f,$t,$u);$script:manifestReads++;$manifest}
    $cachedBlob={param($f,$d,$u);$script:blobReads++;if($d.Digest -ceq $cd){return ,$cfg};return ,$fixtureLicenseBytes}
    $cacheDisk=[IO.DriveInfo]::new([IO.Path]::GetPathRoot($cacheRoot)).AvailableFreeSpace
    if($cacheDisk -gt (Get-AdaptivePolicy).ReportDiskReserveBytes+1MB){
        $cold=Get-AdaptiveRemoteCatalog $single '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher $cachedManifest -BlobFetcher $cachedBlob -MetadataCacheDirectory $cacheRoot
        Assert-Equal $cold.MetadataCache.Writes 2 'verified config and license persisted'
        Assert-Equal $script:blobReads 2 'cold metadata fetched twice'
        $warm=Get-AdaptiveRemoteCatalog $single '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher $cachedManifest -BlobFetcher {throw 'unexpected network blob'} -MetadataCacheDirectory $cacheRoot
        Assert-Equal $warm.MetadataCache.Hits 2 'warm exact digest cache'
        Assert-Equal $script:manifestReads 2 'mutable tag resolved again'
        Assert-Equal $warm.StatusCounts.REMOTE_REVIEW_REQUIRED 1 'all statuses reconciled'
        $path=Join-Path $cacheRoot "$cd.bin"
        $changed=[byte[]]$cfg.Clone();$changed[0]=$changed[0] -bxor 1
        [IO.File]::WriteAllBytes($path,$changed)
        $corrupt=Get-AdaptiveRemoteCatalog $single '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher $cachedManifest -BlobFetcher {throw 'unexpected network blob'} -MetadataCacheDirectory $cacheRoot
        Assert-Equal $corrupt.Candidates[0].Status 'REMOTE_METADATA_REQUIRED' 'corrupt config is not trusted'
        Assert-Equal $corrupt.Candidates[0].MetadataIssue 'REGISTRY_CONFIG_FETCH_UNAVAILABLE_OR_INVALID' 'cache integrity diagnostic'
    }else{
        Write-Host 'Cache write fixture deferred: disk reserve not available.'
        $empty=New-AdaptiveMetadataCache $cacheRoot
        Assert-Equal $empty.Writes 0 'empty cache counters'
    }
}finally{if(Test-Path -LiteralPath $cacheRoot){Remove-Item -LiteralPath $cacheRoot -Recurse -Force}}

# Frozen standalone sweep: first batch resolves one family, next batch
# resolves the remaining tags, and the aggregate retains the first result.
$twoTags=@{SchemaVersion=1;Method='official-html-links-v1';Coverage='OBSERVED_PAGES_ONLY';Candidates=@(
    @{Name='one:latest';Family='one';Tag='latest'},@{Name='two:latest';Family='two';Tag='latest'})}
$fetchCount=[Collections.Generic.List[string]]::new()
$sweepFetcher={param($family,$tag,$until);$fetchCount.Add($family);$manifest}
$sweepBlob={param($family,$desc,$until);if($desc.Digest -ceq $cd){return ,$cfg};return ,$fixtureLicenseBytes}
$firstSweep=Get-AdaptiveRemoteCatalog $twoTags '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher $sweepFetcher -BlobFetcher $sweepBlob
$firstSweep=Merge-AdaptiveCatalogSweep $firstSweep $null ('c'*64) ''
Assert-Equal $firstSweep.SweepResolvedTags 1 'first sweep incomplete'
$nextSweep=Get-AdaptiveRemoteCatalog $twoTags '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher $sweepFetcher -BlobFetcher $sweepBlob -PriorAttemptedNames @(Get-AdaptiveResolvedSweepNames $firstSweep) -SkipPriorAttempted
$nextSweep=Merge-AdaptiveCatalogSweep $nextSweep $firstSweep ('c'*64) ('d'*64)
Assert-Equal ($fetchCount -join ',') 'one,two' 'resolved manifest not queried again'
Assert-Equal $nextSweep.SweepResolvedTags 2 'cumulative coverage'
Assert-Equal $nextSweep.SweepManifestAttempts 2 'cumulative requests'
Assert-Equal $nextSweep.MetadataSweepComplete $true 'complete observed tags'
Assert-Equal $nextSweep.LicenseTexts.Count 1 'license union deduplicates'
$nextSweep=Set-AdaptiveCatalogSelectionEvidence $nextSweep $null ''
Assert-Equal $nextSweep.DistinctManifestDigests 1 'cumulative aliases'
Assert-Equal $nextSweep.ManifestAliasGroups[0].Names.Count 2 'both aliases retained'
Assert-Equal $nextSweep.SelectionCounts.SELECTION_REVIEW_REQUIRED 2 'unknown developer visible'
Assert-Equal $nextSweep.FamilySummary.Count 2 'per-family inventory'
Assert-Throws {Merge-AdaptiveCatalogSweep $nextSweep $firstSweep ('e'*64) ('d'*64)} 'different discovery cannot resume'

# A persistent failure cannot starve unvisited tags on a small budget.
$script:retrySweepNames=[Collections.Generic.List[string]]::new()
$retryFetcher={param($family,$tag,$until);$script:retrySweepNames.Add($family);if($family -ceq 'one'){throw 'fixture unavailable'};$manifest}
$failureSweep=Get-AdaptiveRemoteCatalog $twoTags '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher $retryFetcher -BlobFetcher $sweepBlob
$failureSweep=Merge-AdaptiveCatalogSweep $failureSweep $null ('f'*64) ''
Assert-Equal $failureSweep.SweepResolvedTags 0 'failure not resolved'
$attemptCounts=@{}
foreach($row in $failureSweep.Candidates){$attemptCounts[$row.Name]=$row.SweepAttempts}
$fairSweep=Get-AdaptiveRemoteCatalog $twoTags '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher $retryFetcher -BlobFetcher $sweepBlob -PriorSweepAttempts $attemptCounts
$fairSweep=Merge-AdaptiveCatalogSweep $fairSweep $failureSweep ('f'*64) ('a'*64)
Assert-Equal ($script:retrySweepNames -join ',') 'one,two' 'unvisited before retry'
Assert-Equal ($fairSweep.Candidates|Where-Object Name -ceq 'one:latest').MetadataIssue 'REGISTRY_MANIFEST_UNAVAILABLE_OR_INVALID' 'last failure retained'
Assert-Equal ($fairSweep.Candidates|Where-Object Name -ceq 'one:latest').SweepAttempts 1 'attempt count preserved'
Assert-Equal $fairSweep.SweepResolvedTags 1 'successful second row retained'
Assert-Equal $fairSweep.MetadataSweepComplete $false 'failure prevents complete coverage'

# The resumed inventory must not equate an arbitrary pre-labelled remote
# row with the explicit cloud-name policy when no manifest was examined.
$unverifiedRemote=@{Candidates=@(@{Name='one:latest';Status='EXCLUDED_REMOTE';MetadataAttempted=$false},@{Name='two:cloud';Status='EXCLUDED_REMOTE';MetadataAttempted=$false})}
Assert-Equal (@(Get-AdaptiveResolvedSweepNames $unverifiedRemote) -join ',') 'two:cloud' 'only explicit cloud-name hint resolved without manifest'

# Exact manifest descriptor exported without requesting the weights.
$weightManifest=@{}+$manifest
$weightManifest.Descriptors=@($manifest.Descriptors)+@(@{Digest=('7'*64);Bytes=1GB;MediaType='application/vnd.ollama.image.model'})
$weightCatalog=Get-AdaptiveRemoteCatalog $single '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher {$weightManifest} -BlobFetcher $sweepBlob
Assert-Equal $weightCatalog.Candidates[0].ModelWeightDescriptors.Count 1 'model weight descriptor exported'
Assert-Equal $weightCatalog.Candidates[0].ModelWeightDescriptors[0].Digest ('7'*64) 'weight digest from manifest'
Assert-Equal $weightCatalog.Candidates[0].ModelWeightDescriptors[0].Bytes 1GB 'weight bytes exact'

# CAT-07 all observed tags, even an incomplete metadata row, survive CSV.
$reportRoot=Join-Path ([IO.Path]::GetTempPath()) ('catalog-csv-'+[guid]::NewGuid())
try{
    $null=[IO.Directory]::CreateDirectory($reportRoot)
    $exportCatalog=Update-AdaptiveCatalogInventory @{Candidates=@(
        @{Name='one:latest';Family='one';Tag='latest';Status='REMOTE_REVIEW_REQUIRED';Digest=('a'*64);SizeBytes=2GB},
        @{Name='two:latest';Family='two';Tag='latest';Status='REMOTE_METADATA_REQUIRED';MetadataIssue='BUDGET_DEFERRED'})}
    if([IO.DriveInfo]::new([IO.Path]::GetPathRoot($reportRoot)).AvailableFreeSpace -gt (Get-AdaptivePolicy).ReportDiskReserveBytes+1MB){
        $csvPath=Join-Path $reportRoot 'catalog.csv'
        $csv=Export-AdaptiveCatalogCsv $exportCatalog $csvPath ('a'*64)
        Assert-Equal $csv.Rows 2 'all observed tags exported'
        Assert-Equal (@(Import-Csv -LiteralPath $csvPath|Where-Object MetadataStatus -ceq 'REMOTE_METADATA_REQUIRED').Count) 1 'unresolved row retained'
        Assert-Equal (Export-AdaptiveCatalogCsv $exportCatalog $csvPath ('a'*64)).Sha256 $csv.Sha256 'immutable export repeat'
        [IO.File]::AppendAllText($csvPath,'tampered')
        Assert-Throws {Export-AdaptiveCatalogCsv $exportCatalog $csvPath ('a'*64)} 'tampered CSV refused'
    }
}finally{if(Test-Path -LiteralPath $reportRoot){Remove-Item -LiteralPath $reportRoot -Recurse -Force}}

# CAT-01 regression: 256 real snapshot rows repeat an identical config
# layer (alfred/deepseek-llm etc.). Identical duplicates are valid references;
# conflicting lengths/media types remain invalid. The original list survives.
$duplicateManifest=@{}+$manifest
$duplicateManifest.Descriptors=@($manifest.Descriptors)+@($manifest.Descriptors[0])
Assert-Equal (Get-AdaptiveExactConfigDescriptor $duplicateManifest).Digest $cd 'identical config reference accepted'
$conflictManifest=@{}+$duplicateManifest
$conflictManifest.Descriptors=@($duplicateManifest.Descriptors)+@(@{Digest=$cd;Bytes=$cfg.Length+1;MediaType='application/vnd.docker.container.image.v1+json'})
Assert-Throws {Get-AdaptiveExactConfigDescriptor $conflictManifest} 'conflicting descriptor size rejected'
$wrongMedia=@{}+$duplicateManifest
$wrongMedia.Descriptors=@($duplicateManifest.Descriptors)+@(@{Digest=$cd;Bytes=$cfg.Length;MediaType='application/vnd.ollama.image.model'})
Assert-Throws {Get-AdaptiveExactConfigDescriptor $wrongMedia} 'conflicting descriptor type rejected'
$invCfg=Get-AdaptiveJsonBytes @{model_format='gguf';model_family='qwen2';model_type='3B';file_type='Q5_K_M'}
$invDigest=Get-AdaptiveSha256 $invCfg
$invManifest=@{Digest=('9'*64);SizeBytes=3GB;HasLocalWeightLayer=$true;ConfigDigest=$invDigest;ConfigBytes=$invCfg.Length;LicenseDigests=@($ld)
    Descriptors=@(@{Digest=$invDigest;Bytes=$invCfg.Length;MediaType='application/vnd.docker.container.image.v1+json'},@{Digest=$invDigest;Bytes=$invCfg.Length;MediaType='application/vnd.docker.container.image.v1+json'},$manifest.Descriptors[1])}
$invDiscovery=@{SchemaVersion=1;Method='official-html-links-v1';Coverage='OBSERVED_PAGES_ONLY';Candidates=@(
    @{Name='qwen-fixture:q5';Family='qwen-fixture';Tag='q5'},@{Name='qwen-fixture:cloud';Family='qwen-fixture';Tag='cloud'})}
$invFetcher={param($family,$tag,$until);$invManifest}
$invBlob={param($family,$desc,$until);if($desc.Digest -ceq $invDigest){return ,$invCfg};return ,$fixtureLicenseBytes}
$inventory=Get-AdaptiveRemoteCatalog $invDiscovery '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher $invFetcher -BlobFetcher $invBlob -AllowCapabilityPreflight -CompleteInventory
$inventory=Merge-AdaptiveCatalogSweep $inventory $null ('c'*64) ''
$invRow=$inventory.Candidates|Where-Object Name -ceq 'qwen-fixture:q5'
Assert-Equal $invRow.Status 'REMOTE_METADATA_REQUIRED' 'missing capability still blocks admission'
Assert-Equal $invRow.MetadataIssue 'CONFIG_CAPABILITIES_MISSING' 'review diagnostic preserved'
Assert-Equal $invRow.InventoryStatus 'COLLECTED' 'verified configuration is collected, not necessarily admissible'
Assert-Equal $invRow.ConfigVerified $true 'exact config checked'
Assert-Equal (Get-AdaptiveSha256 ([Convert]::FromBase64String($invRow.ConfigBase64))) $invDigest 'raw config preserved'
Assert-Equal $invRow.ManifestDescriptorCount 3 'duplicate reference preserved'
Assert-Equal $inventory.ManifestDescriptorSets[$invRow.Digest].Descriptors.Count 3 'full descriptors preserved once per manifest'
Assert-Equal $invRow.LicensesVerified $true 'collect license even for blocked variant'
Assert-Equal $inventory.SweepCollectedTags 1 'actual metadata collected'
Assert-Equal $inventory.SweepCloudNameSkipped 1 'cloud policy distinct'
Assert-Equal $inventory.SweepResolvedTags 2 'observed scope reconciled'
Assert-Equal $inventory.MetadataSweepComplete $true 'collection complete does not imply admission'
$resumed=Get-AdaptiveRemoteCatalog $invDiscovery '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher {throw 'must not repeat resolved manifest'} -BlobFetcher {throw 'must not repeat blob'} -CompleteInventory -PriorAttemptedNames @(Get-AdaptiveResolvedSweepNames $inventory) -SkipPriorAttempted
$resumed=Merge-AdaptiveCatalogSweep $resumed $inventory ('c'*64) ('d'*64)
Assert-Equal $resumed.ManifestAttempts 0 'resume skips verified collected row'
Assert-Equal $resumed.SweepManifestAttempts 1 'cumulative manifest attempts'
Assert-Equal $resumed.SweepCollectedTags 1 'complete inventory retained'
$badInventory=Get-AdaptiveRemoteCatalog $invDiscovery '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher $invFetcher -BlobFetcher {
    param($family,$desc,$until)
    throw (New-AdaptiveBlobLengthException 'CONTENT_LENGTH_MISMATCH' 'METADATA: blob length mismatch.' $desc.Bytes ($desc.Bytes+1))
} -CompleteInventory
$badRow=$badInventory.Candidates|Where-Object Name -ceq 'qwen-fixture:q5'
Assert-Equal $badRow.InventoryStatus 'CONFIG_FETCH_INCOMPLETE' 'actual fetch failure remains unresolved'
Assert-Equal $badRow.MetadataBlobFailure.Code 'CONTENT_LENGTH_MISMATCH' 'bounded diagnostic code retained'
Assert-Equal $badRow.MetadataBlobFailure.ExpectedBytes $invCfg.Length 'expected bytes'
Assert-Equal $badRow.MetadataBlobFailure.ObservedBytes ($invCfg.Length+1) 'reported bytes'
Assert-Equal $badInventory.MetadataSweepComplete $false 'failed blob not accepted'
$noWeights=@{}+$invManifest;$noWeights.HasLocalWeightLayer=$false
$nonWeightInventory=Get-AdaptiveRemoteCatalog $invDiscovery '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher {$noWeights} -BlobFetcher $invBlob -CompleteInventory
$nonWeightRow=$nonWeightInventory.Candidates|Where-Object Name -ceq 'qwen-fixture:q5'
Assert-Equal $nonWeightRow.Status 'UNSUPPORTED_PROFILE' 'unsupported local runtime stays excluded'
Assert-Equal $nonWeightRow.InventoryStatus 'COLLECTED' 'no recognized weight is not a metadata acquisition error'
# Exact full-object range, never a prefix of a larger object.
Assert-Equal (Test-AdaptiveExactBlobRange ([Net.Http.Headers.ContentRangeHeaderValue]::Parse('bytes 0-538/539')) 539) $true 'exact 539 byte response'
Assert-Equal (Test-AdaptiveExactBlobRange ([Net.Http.Headers.ContentRangeHeaderValue]::Parse('bytes 0-538/540')) 539) $false 'larger upstream object rejected'
Assert-Equal (Test-AdaptiveExactBlobRange ([Net.Http.Headers.ContentRangeHeaderValue]::Parse('bytes 0-537/539')) 539) $false 'partial object rejected'
Assert-Equal (Test-AdaptiveExactBlobRange $null 539) $false 'missing range rejected'
$invRoot=Join-Path ([IO.Path]::GetTempPath()) ('inventory-read-'+[guid]::NewGuid())
try{
    $null=[IO.Directory]::CreateDirectory($invRoot)
    $invPath=Join-Path $invRoot 'inventory.json'
    $invBytes=Get-AdaptiveJsonBytes $inventory
    Write-AdaptiveAtomicBytes $invPath $invBytes
    Assert-Equal (Read-AdaptiveRemoteCatalog $invPath (Get-AdaptiveSha256 $invBytes) '0.40.21').SweepCollectedTags 1 'pinned inventory evidence reopened'
    $invRow.ConfigBase64=[Convert]::ToBase64String([byte[]](1,2,3))
    $tampered=Get-AdaptiveJsonBytes $inventory
    Write-AdaptiveAtomicBytes $invPath $tampered -Replace
    Assert-Throws {Read-AdaptiveRemoteCatalog $invPath (Get-AdaptiveSha256 $tampered) '0.40.21'} 'inner config integrity checked even with new outer hash'
}finally{if(Test-Path -LiteralPath $invRoot){Remove-Item -LiteralPath $invRoot -Recurse -Force}}
Write-Host 'Complete inventory and duplicate descriptor controls passed.'

# CAT-01 regression for the observed 539-byte descriptor / 542-byte
# Content-Length discrepancy. Synthetic JSON, NOT the actual Qwen blob.
$prefix='{"fixture":"';$suffix='"}'
[byte[]]$fixture539=[Text.Encoding]::UTF8.GetBytes($prefix+('x'*(539-$prefix.Length-$suffix.Length))+$suffix)
Assert-Equal $fixture539.Length 539 'fixture matches observed descriptor size'
$desc539=@{Digest=(Get-AdaptiveSha256 $fixture539);Bytes=539;MediaType='application/vnd.docker.container.image.v1+json'}
Assert-Equal (Get-AdaptiveMetadataReadLimit $desc539) 592 '10 percent floor on 539 bytes'
$rawExact=Get-AdaptiveVerifiedMetadataBytes $desc539 $fixture539
Assert-Equal ($rawExact -is [byte[]]) $true 'exact response remains byte array'
Assert-Equal (Get-AdaptiveSha256 $rawExact) $desc539.Digest 'exact response unchanged'
[byte[]]$bom542=([byte[]](0xef,0xbb,0xbf)+$fixture539)
Assert-Equal $bom542.Length 542 'three-byte BOM reproduces observed length'
$verified=Get-AdaptiveVerifiedMetadataBytes $desc539 $bom542
Assert-Equal ($verified -is [byte[]]) $true 'recovered response remains byte array'
Assert-Equal $verified.Length 539 'only BOM removed'
Assert-Equal (Get-AdaptiveSha256 $verified) $desc539.Digest 'original descriptor digest mandatory'
[byte[]]$wrongBom=$bom542.Clone();$wrongBom[10]=$wrongBom[10] -bxor 1
try{
    $null=Get-AdaptiveVerifiedMetadataBytes $desc539 $wrongBom
    throw 'fixture: changed payload accepted'
}catch{
    $e=Get-AdaptiveBlobFailureEvidence $_.Exception
    Assert-Equal $e.Code 'BODY_DIGEST_MISMATCH' 'BOM never hides modified payload'
    Assert-Equal $e.Utf8BomPresent $true 'BOM diagnostic'
    Assert-Equal $e.ObservedBytes 542 'actual length diagnostic'
    Assert-Equal $e.ReadLimitBytes 592 'bounded read diagnostic'
    Assert-Equal $e.ReceivedSha256 (Get-AdaptiveSha256 $wrongBom) 'raw hash diagnostic'
    Assert-Equal ($e.NormalizedSha256 -cne $desc539.Digest) $true 'normalized mismatch diagnostic'
}
Assert-Throws {Get-AdaptiveVerifiedMetadataBytes $desc539 ([byte[]]([byte[]](0,0,0)+$fixture539))} 'non-BOM prefix rejected'
Assert-Throws {Get-AdaptiveVerifiedMetadataBytes $desc539 ([byte[]]($fixture539+[byte[]](10,13,32)))} 'no arbitrary trailing trim'
Assert-Throws {Get-AdaptiveVerifiedMetadataBytes $desc539 ([byte[]]([byte[]](0xef,0xbb,0xbf)+$bom542))} 'multiple BOMs rejected'
Assert-Throws {Get-AdaptiveVerifiedMetadataBytes $desc539 ([byte[]]($fixture539+[byte[]]::new(54)))} 'outside 10 percent rejected'
Assert-Throws {Get-AdaptiveVerifiedMetadataBytes $desc539 ([byte[]]$fixture539[0..537])} 'short response rejected'
[byte[]]$sameLengthChanged=$fixture539.Clone();$sameLengthChanged[10]=$sameLengthChanged[10] -bxor 1
Assert-Throws {Get-AdaptiveVerifiedMetadataBytes $desc539 $sameLengthChanged} 'same length does not imply valid digest'
$license539=@{}+$desc539;$license539.MediaType='application/vnd.ollama.image.license'
Assert-Equal (Get-AdaptiveMetadataReadLimit $license539) 539 'licenses retain exact read bound'
Assert-Throws {Get-AdaptiveVerifiedMetadataBytes $license539 $bom542} 'license normalization prohibited'
$maxDesc=@{}+$desc539;$maxDesc.Bytes=256KB
Assert-Equal (Get-AdaptiveMetadataReadLimit $maxDesc) 256KB 'absolute metadata cap unchanged'
$maxDesc.Bytes=256KB+1
Assert-Throws {Get-AdaptiveMetadataReadLimit $maxDesc} 'oversized descriptor refused'
$weightDesc=@{}+$desc539;$weightDesc.MediaType='application/vnd.ollama.image.model'
Assert-Throws {Get-AdaptiveMetadataReadLimit $weightDesc} 'never read weight through metadata margin'
# Canonical byte identity still required at the cache and config boundaries.
$fixtureManifest=@{ConfigBytes=539;ConfigDigest=$desc539.Digest;Digest=('b'*64);SizeBytes=2GB;HasLocalWeightLayer=$true;LicenseDigests=@()}
Assert-Throws {ConvertFrom-AdaptiveRemoteConfig $c $fixtureManifest $bom542 '0.40.21'} 'unverified transport bytes rejected downstream'
Write-Host 'Bounded UTF-8 BOM recovery controls passed.'

# The real registry returned 542 bytes with the exact declared digest,
# no BOM. Synthetic contents reproduce the size contract, not the actual
# Qwen bytes. Never rewrite the manifest or weaken other blob types.
$actualText='{"model_format":"gguf","model_family":"qwen2","model_type":"3B","file_type":"Q4_K_M","capabilities":["completion"],"fixture":"'
[byte[]]$actual542=[Text.Encoding]::UTF8.GetBytes($actualText+('x'*(542-$actualText.Length-2))+'"}')
Assert-Equal $actual542.Length 542 'actual config length fixture'
$actualDigest=Get-AdaptiveSha256 $actual542
$sizeDesc=@{Digest=$actualDigest;Bytes=539;MediaType='application/vnd.docker.container.image.v1+json'}
$accepted=Get-AdaptiveVerifiedMetadataBytes $sizeDesc $actual542
Assert-Equal $accepted.Length 542 'digest-matching bytes kept unchanged'
Assert-Equal (Get-AdaptiveSha256 $accepted) $actualDigest 'exact digest preserved'
Assert-Equal (Test-AdaptiveMetadataIdentity $sizeDesc $actual542) $true 'shared identity predicate'
[byte[]]$altered542=$actual542.Clone();$altered542[10]=$altered542[10] -bxor 1
Assert-Equal (Test-AdaptiveMetadataIdentity $sizeDesc $altered542) $false 'wrong hash within margin rejected'
Assert-Throws {Get-AdaptiveVerifiedMetadataBytes $sizeDesc $altered542} 'wrong hash not accepted'
$outside=@{}+$sizeDesc;$outside.Bytes=490
Assert-Throws {Get-AdaptiveVerifiedMetadataBytes $outside $actual542} 'correct hash outside upper margin rejected'
$shortOutside=@{}+$sizeDesc;$shortOutside.Bytes=603
Assert-Throws {Get-AdaptiveVerifiedMetadataBytes $shortOutside $actual542} 'correct hash outside lower margin rejected'
$shortInside=@{}+$sizeDesc;$shortInside.Bytes=550
Assert-Equal (Test-AdaptiveMetadataIdentity $shortInside $actual542) $true 'small lower discrepancy with exact digest accepted'
$licenseSize=@{}+$sizeDesc;$licenseSize.MediaType='application/vnd.ollama.image.license'
Assert-Equal (Test-AdaptiveMetadataIdentity $licenseSize $actual542) $false 'license size still exact even with correct hash'
Assert-Throws {Get-AdaptiveVerifiedMetadataBytes $licenseSize $actual542} 'no license tolerance'
$sizeManifest=@{Digest=('8'*64);SizeBytes=3GB;HasLocalWeightLayer=$true;ConfigDigest=$actualDigest;ConfigBytes=539;LicenseDigests=@($ld)
    Descriptors=@($sizeDesc,$manifest.Descriptors[1])}
$sizeDiscovery=@{SchemaVersion=1;Method='official-html-links-v1';Coverage='OBSERVED_PAGES_ONLY';Candidates=@(
    @{Name='qwen-size:30b';Family='qwen-size';Tag='30b'},@{Name='qwen-size:latest';Family='qwen-size';Tag='latest'})}
$sizeFetcher={param($family,$tag,$until);$sizeManifest}
$sizeBlob={param($family,$desc,$until);if($desc.Digest -ceq $actualDigest){return ,$actual542};return ,$fixtureLicenseBytes}
$sizeRoot=Join-Path ([IO.Path]::GetTempPath()) ('config-size-'+[guid]::NewGuid())
try{
    $null=[IO.Directory]::CreateDirectory($sizeRoot)
    $sizeCache=Join-Path $sizeRoot 'cache'
    $first=Get-AdaptiveRemoteCatalog $sizeDiscovery '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher $sizeFetcher -BlobFetcher $sizeBlob -CompleteInventory -MetadataCacheDirectory $sizeCache
    $first=Merge-AdaptiveCatalogSweep $first $null ('c'*64) ''
    Assert-Equal $first.SweepCollectedTags 1 'first alias collected'
    $row=$first.Candidates|Where-Object InventoryStatus -ceq 'COLLECTED'
    Assert-Equal $row.ConfigBytes 539 'declared size preserved'
    Assert-Equal $row.ConfigVerifiedBytes 542 'actual verified length preserved'
    Assert-Equal $row.ConfigSizeMismatch $true 'size discrepancy visible'
    Assert-Equal $row.ConfigSizeWarning 'CONFIG_SIZE_MISMATCH_HASH_VERIFIED' 'explicit warning'
    Assert-Equal $row.Status 'REMOTE_REVIEW_REQUIRED' 'still requires eligibility review'
    $firstBytes=Get-AdaptiveJsonBytes $first
    $firstPath=Join-Path $sizeRoot 'first.json'
    Write-AdaptiveAtomicBytes $firstPath $firstBytes
    $first=Read-AdaptiveRemoteCatalog $firstPath (Get-AdaptiveSha256 $firstBytes) '0.40.21'
    $cacheExists=[IO.File]::Exists((Join-Path $sizeCache "$actualDigest.bin"))
    if($cacheExists){
        Assert-Equal ([IO.FileInfo]::new((Join-Path $sizeCache "$actualDigest.bin")).Length) 542 'actual cache length'
        $cache=New-AdaptiveMetadataCache $sizeCache
        Assert-Equal (Get-AdaptiveSha256 (Read-AdaptiveMetadataCacheBlob $cache $sizeDesc)) $actualDigest 'warm cache verified'
        Assert-Throws {Read-AdaptiveMetadataCacheBlob $cache $licenseSize} 'same digest does not relax license length'
    }
    $second=Get-AdaptiveRemoteCatalog $sizeDiscovery '0.40.21' ([datetime]::UtcNow.AddMinutes(1)) 1 -ManifestFetcher $sizeFetcher -BlobFetcher $sizeBlob -CompleteInventory -MetadataCacheDirectory $sizeCache -PriorAttemptedNames @(Get-AdaptiveResolvedSweepNames $first) -SkipPriorAttempted
    $second=Merge-AdaptiveCatalogSweep $second $first ('c'*64) (Get-AdaptiveSha256 $firstBytes)
    Assert-Equal $second.SweepCollectedTags 2 'both aliases collected after resume'
    Assert-Equal $second.MetadataSweepComplete $true 'size discrepancy no longer blocks inventory'
    Assert-Equal @($second.Candidates|Where-Object ConfigSizeMismatch -eq $true).Count 2 'warning retained for every alias'
    $secondBytes=Get-AdaptiveJsonBytes $second;$secondPath=Join-Path $sizeRoot 'second.json'
    Write-AdaptiveAtomicBytes $secondPath $secondBytes
    $verifiedSnapshot=Read-AdaptiveRemoteCatalog $secondPath (Get-AdaptiveSha256 $secondBytes) '0.40.21'
    Assert-Equal $verifiedSnapshot.SweepCollectedTags 2 'final snapshot verified'
    $verifiedSnapshot.Candidates[0].ConfigVerifiedBytes=539
    $badBytes=Get-AdaptiveJsonBytes $verifiedSnapshot
    Write-AdaptiveAtomicBytes $secondPath $badBytes -Replace
    Assert-Throws {Read-AdaptiveRemoteCatalog $secondPath (Get-AdaptiveSha256 $badBytes) '0.40.21'} 'tampered actual size receipt rejected even with new outer hash'
}finally{if(Test-Path -LiteralPath $sizeRoot){Remove-Item -LiteralPath $sizeRoot -Recurse -Force}}
Write-Host 'Digest-verified config size discrepancy controls passed.'

# Priority is an opt-in automatic discovery hint, not admission or exclusion.
$prior=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$qdefault=@{Name='qwen2.5:0.5b';Family='qwen2.5';Tag='0.5b'}
$qbase=@{Name='qwen2.5:0.5b-base-q2_K';Family='qwen2.5';Tag='0.5b-base-q2_K'}
Assert-Equal ((Get-AdaptiveDiscoveryPriority $qdefault $seed $prior -PreferDocumentedDefaults) -lt (Get-AdaptiveDiscoveryPriority $qbase $seed $prior -PreferDocumentedDefaults)) $true 'documented default ahead of base'
Assert-Equal ((Get-AdaptiveDiscoveryPriority $qdefault $seed $prior) -gt (Get-AdaptiveDiscoveryPriority $qbase $seed $prior)) $true 'ordinary collection order unchanged'
$null=$prior.Add($qdefault.Name)
Assert-Equal ((Get-AdaptiveDiscoveryPriority $qdefault $seed $prior -PreferDocumentedDefaults) -gt (Get-AdaptiveDiscoveryPriority $qbase $seed $prior -PreferDocumentedDefaults)) $true 'previous attempts not reprioritized'

$q2=@{Name='qwen2.5:0.5b-instruct-q2_K';Family='qwen2.5';Tag='0.5b-instruct-q2_K'}
$q3=@{Name='qwen3:0.6b-q2_K';Family='qwen3';Tag='0.6b-q2_K'}
$q4=@{Name='qwen4:35b-a3b-q2_K';Family='qwen4';Tag='35b-a3b-q2_K'}
$prior.Clear()
foreach($row in @($q2,$q3,$q4)){
    Assert-Equal ((Get-AdaptiveDiscoveryPriority $row $seed $prior -PreferDocumentedDefaults) -lt (Get-AdaptiveDiscoveryPriority $qdefault $seed $prior -PreferDocumentedDefaults)) $true 'initial weight precedes default alias'
    $null=$prior.Add($row.Name)
    Assert-Equal ((Get-AdaptiveDiscoveryPriority $row $seed $prior -PreferDocumentedDefaults) -gt (Get-AdaptiveDiscoveryPriority $qdefault $seed $prior -PreferDocumentedDefaults)) $true 'previous attempts remain deferred'
}
