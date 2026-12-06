#requires -Version 7.2
# Bounded pre-download evidence. Prefix bytes are not a full blob hash;
# full content-addressed staging and runtime geometry checks remain mandatory.
function Get-AdaptiveLicenseReferences {
    $items=[ordered]@{}
    foreach($id in @('Apache-2.0','MIT','BSD-2-Clause','BSD-3-Clause','Unlicense','CC0-1.0')){
        $path=Join-Path $PSScriptRoot "licenses/$id.txt"
        $items[$id]=[IO.File]::ReadAllText($path,[Text.UTF8Encoding]::new($false,$true))
    }
    $items
}
function Get-AdaptiveLicenseReferenceIdentity {
    $references=Get-AdaptiveLicenseReferences
    $records=@(foreach($id in $references.Keys){
        [ordered]@{Id=$id;Sha256=(Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($references[$id])))}
    })
    Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $records)
}
function Get-AdaptiveRecognizedLicenseText {
    param([string]$Text,$References)
    $normalize={param([string]$s) [regex]::Replace($s.Trim(), '[ \t\r\n]+',' ')}
    $actual=& $normalize $Text
    foreach($id in $References.Keys){
        $ref=& $normalize $References[$id]
        if ($actual -ceq $ref){return $id}
        if ($id -cin @('MIT','BSD-2-Clause','BSD-3-Clause')){
            # Only a conventional single-line copyright notice may differ.
            $raw=$Text.Trim() -replace '\r\n',[string][char]10
            $lines=$raw.Split([char]10)
            $header=if($id -ceq 'MIT' -and $lines[0].Trim() -ceq 'MIT License'){1}else{0}
            while($header -lt $lines.Count -and !$lines[$header].Trim()){$header++}
            if ($header -ge $lines.Count -or $lines[$header].Trim() -cnotmatch '^Copyright \(c\) [0-9]{4}(?:-[0-9]{4})? [\p{L}\p{N} .,&()_@-]{1,180}$'){continue}
            $replacement=if($id -ceq 'MIT'){'Copyright (c) <year> <copyright holders>'}elseif($id -ceq 'BSD-3-Clause'){'Copyright (c) <year> <owner>.'}else{'Copyright (c) <year> <owner>'}
            $lines[$header]=$replacement
            $candidate=& $normalize ($lines -join [char]10)
            if ($id -ceq 'MIT' -and !$candidate.StartsWith('MIT License ',[StringComparison]::Ordinal)){$candidate="MIT License $candidate"}
            if ($candidate -ceq $ref){return $id}
        }
    }
}
function Get-AdaptiveApprovedLicense {
    param($Catalog,$Manifest)
    $references=Get-AdaptiveLicenseReferences
    $licenses=@($Manifest.LicenseDigests|Sort-Object -Unique)
    if (!$licenses.Count){return}
    $recognized=[Collections.Generic.List[string]]::new()
    foreach($digest in $licenses){
        if ($digest -cnotmatch '^[a-f0-9]{64}$' -or !$Catalog.LicenseTexts -or !$Catalog.LicenseTexts.Contains($digest)){return}
        $text=$Catalog.LicenseTexts[$digest]
        if ($text -isnot [string] -or $text.Length -gt 256KB -or
            (Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($text))) -cne $digest){return}
        $id=Get-AdaptiveRecognizedLicenseText $text $references
        if (!$id){return}
        $recognized.Add($id)
    }
    (@($recognized.ToArray()|Sort-Object -Unique) -join ' + ')
}
function Get-AdaptiveRegistryGgufPrefix {
    param([string]$Family,$Descriptor,[datetime]$Deadline,[scriptblock]$Guard)
    $digest=ConvertTo-AdaptiveDigest $Descriptor.Digest
    if (!$digest -or $Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$' -or $Descriptor.MediaType -cne 'application/vnd.ollama.image.model' -or $Descriptor.Bytes -lt 24){throw 'GGUF: invalid descriptor.'}
    $length=[int][math]::Min(32MB,[long]$Descriptor.Bytes)
    $seconds=[math]::Min(60,($Deadline-[datetime]::UtcNow).TotalSeconds)
    if ($seconds -le 0){throw 'GGUF: deadline.'}
    $handler=[Net.Http.HttpClientHandler]::new()
    $handler.UseProxy=$false;$handler.AllowAutoRedirect=$false;$handler.UseCookies=$false
    $client=[Net.Http.HttpClient]::new($handler)
    $cts=[Threading.CancellationTokenSource]::new([timespan]::FromSeconds($seconds))
    $uri=[uri]"https://registry.ollama.ai/v2/library/$Family/blobs/sha256:$digest"
    $response=$null;$stream=$null;$req=$null
    try{
        for($hop=0;$hop -lt 2;$hop++){
            if (!(Test-AdaptiveRegistryBlobUri $uri $digest)){throw 'GGUF: foreign redirect.'}
            $req=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,$uri)
            $req.Headers.Range=[Net.Http.Headers.RangeHeaderValue]::new(0L,[long]($length-1))
            $response=Wait-AdaptiveHttpTask ($client.SendAsync($req,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cts.Token)) $cts $Guard
            if ([int]$response.StatusCode -in @(301,302,303,307,308)){
                $next=$response.Headers.Location;$response.Dispose();$response=$null;$req.Dispose();$req=$null
                if (!$next -or !$next.IsAbsoluteUri -or $hop -ne 0){throw 'GGUF: invalid redirect.'}
                $uri=$next;continue
            }
            break
        }
        # Never fall back to a full-body 200 response.
        if (!$response -or [int]$response.StatusCode -ne 206){throw 'GGUF: exact byte range unavailable.'}
        $range=$response.Content.Headers.ContentRange
        if (!$range -or $range.Unit -cne 'bytes' -or $range.From -ne 0 -or $range.To -ne ($length-1) -or
            $range.Length -ne $Descriptor.Bytes -or $response.Content.Headers.ContentLength -ne $length -or
            $response.Content.Headers.ContentEncoding.Count){throw 'GGUF: inconsistent range response.'}
        $stream=Wait-AdaptiveHttpTask ($response.Content.ReadAsStreamAsync($cts.Token)) $cts $Guard
        $bytes=[byte[]]::new($length);$offset=0
        while($offset -lt $length){
            $n=Wait-AdaptiveHttpTask ($stream.ReadAsync($bytes,$offset,[math]::Min(65536,$length-$offset),$cts.Token)) $cts $Guard
            if (!$n){throw 'GGUF: truncated range.'}
            $offset+=$n
        }
        $extra=[byte[]]::new(1)
        if ((Wait-AdaptiveHttpTask ($stream.ReadAsync($extra,0,1,$cts.Token)) $cts $Guard) -ne 0){throw 'GGUF: oversized range.'}
        return ,$bytes
    } finally {
        if($stream){$stream.Dispose()};if($response){$response.Dispose()};if($req){$req.Dispose()}
        $cts.Dispose();$client.Dispose()
    }
}
function Get-AdaptiveRemoteGgufGeometry {
    param([byte[]]$Prefix,$Candidate)
    if (!('AdaptiveBenchmark.GgufPrefix' -as [type])){Add-Type -Path (Join-Path $PSScriptRoot 'GgufPrefix.cs')}
    $info=[AdaptiveBenchmark.GgufPrefix]::Parse($Prefix)
    $arch=$info['general.architecture']
    if ($arch -isnot [string] -or $arch -cnotmatch '^[a-z0-9_]+$'){return}
    # llama.cpp GGUF file-type IDs (not tensor quantization IDs).
    $type=@{Q4_K_M=15;Q3_K_M=12;Q2_K=10;Q5_K_M=17}
    if (!$type.ContainsKey($Candidate.Quantization) -or $info['general.file_type'] -ne $type[$Candidate.Quantization]){return}
    $ctx=Get-AdaptiveGeometryInteger $info["$arch.context_length"] 2048 2147483647
    $blocks=Get-AdaptiveGeometryInteger $info["$arch.block_count"] 1 1024
    if (!$ctx -or !$blocks){return}
    $row=[ordered]@{Architecture=$arch;SizeBytes=$Candidate.SizeBytes;Blocks=$blocks
        KvHeads=(Get-AdaptiveLayerDimension $info["$arch.attention.head_count_kv"] $blocks)
        KeyLength=(Get-AdaptiveLayerDimension $info["$arch.attention.key_length"] $blocks)
        ValueLength=(Get-AdaptiveLayerDimension $info["$arch.attention.value_length"] $blocks)}
    $heads=Get-AdaptiveGeometryInteger $info["$arch.attention.head_count"]
    $embedding=Get-AdaptiveGeometryInteger $info["$arch.embedding_length"]
    if ($heads -gt 0 -and $embedding -gt 0 -and $embedding%$heads -eq 0){
        if (!$info.ContainsKey("$arch.attention.key_length")){$row.KeyLength=[int]($embedding/$heads)}
        if (!$info.ContainsKey("$arch.attention.value_length")){$row.ValueLength=[int]($embedding/$heads)}
    }
    $row.HybridGeometry=Get-AdaptiveQwenHybridGeometry $info $arch
    $row.ExpertGeometry=Get-AdaptiveExpertGeometry $info $arch
    $estimate=Get-AdaptiveContextBufferEstimate $row 2048
    if (!$estimate){return}
    $comparison=$null
    try{$comparison=[AdaptiveBenchmark.GgufPrefix]::Compare($Prefix)}catch{
        # Metadata can fit while the complete tensor directory does not.
        # No comparison or Q5 permission from a partial directory.
    }
    [ordered]@{Architecture=$arch;ContextBufferBytes=$estimate.Bytes;PrefixSha256=(Get-AdaptiveSha256 $Prefix)
        PrefixBytes=$Prefix.Length;MetadataBytes=$info['_metadata_bytes'];EstimateMethod=$estimate.Method;Comparison=$comparison}
}
function New-AdaptiveAutomaticReviews {
    param($Catalog,[string]$CatalogSha256,[datetime]$Deadline,[long]$TotalRamBytes,
        [ValidateRange(1,5000)][int]$MaximumCandidates=250,[long]$MaximumPrefixBytes=512MB,
        [scriptblock]$ManifestFetcher={param($family,$tag,$until) Get-AdaptiveRegistryManifest $family $tag $until -IncludeRaw},
        [scriptblock]$PrefixFetcher={param($family,$desc,$until,$guard) Get-AdaptiveRegistryGgufPrefix $family $desc $until $guard},
        [scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes})
    $rows=[Collections.Generic.List[object]]::new();$reviews=[Collections.Generic.List[object]]::new()
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $attempts=0;$charged=0L
    $groups=@{};foreach($item in $Catalog.Candidates){if(!$groups.ContainsKey($item.Family)){$groups[$item.Family]=[Collections.Generic.List[object]]::new()};$groups[$item.Family].Add($item)}
    $families=@($groups.Keys|Sort-Object);$ordered=[Collections.Generic.List[object]]::new();$max=0
    foreach($family in $families){$groups[$family]=@($groups[$family].ToArray()|Sort-Object @{Expression={if($_.Tag -ceq 'latest'){1}else{0}}},{$_.Name});$max=[math]::Max($max,$groups[$family].Count)}
    for($i=0;$i -lt $max;$i++){foreach($family in $families){if($i -lt $groups[$family].Count){$ordered.Add($groups[$family][$i])}}}
    $guard={if ($Deadline -le [datetime]::UtcNow -or [long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes+64MB){throw 'REVIEW: resource or time budget.'}}
    foreach($item in $ordered){
        if($item.Status -cne 'REMOTE_REVIEW_REQUIRED'){continue}
        $row=[ordered]@{Name=$item.Name;Digest=$item.Digest;Status='REMOTE_REVIEW_REQUIRED'}
        $rows.Add($row)
        if ($item.Quantization -cnotin @('Q4_K_M','Q3_K_M','Q2_K','Q5_K_M') -or !$seen.Add([string]$item.Digest)){ $row.Status='DUPLICATE_OR_CONDITIONAL';continue }
        if ($item.SizeBytes+(Get-AdaptivePolicy).ReserveRamBytes -gt $TotalRamBytes){$row.Status='HARDWARE_INELIGIBLE';continue}
        if ($attempts -ge $MaximumCandidates -or $Deadline -le [datetime]::UtcNow.AddSeconds(1)){$row.Status='REVIEW_BUDGET_DEFERRED';continue}
        $attempts++
        try {
            & $guard
            $manifest=& $ManifestFetcher $item.Family $item.Tag $Deadline
            if ($manifest.Digest -cne $item.Digest -or $manifest.SizeBytes -ne $item.SizeBytes -or
                (@($manifest.LicenseDigests|Sort-Object -Unique) -join ',') -cne (@($item.LicenseDigests|Sort-Object -Unique) -join ',')){$row.Status='REMOTE_MANIFEST_CHANGED';continue}
            $license=Get-AdaptiveApprovedLicense $Catalog $manifest
            if (!$license){$row.Status='LICENSE_REVIEW_REQUIRED';continue}
            $model=@($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'})
            if ($model.Count -ne 1 -or $model[0].Bytes -lt 24){$row.Status='UNSUPPORTED_STAGING_MANIFEST';continue}
            $charge=[long][math]::Min(32MB,$model[0].Bytes)
            if ($charge -gt $MaximumPrefixBytes-$charged){$row.Status='REVIEW_BUDGET_DEFERRED';continue}
            $charged+=$charge
            $prefix=& $PrefixFetcher $item.Family $model[0] $Deadline $guard
            if ($prefix -isnot [byte[]] -or $prefix.Length -ne $charge){throw 'REVIEW: prefix length mismatch.'}
            $geometry=Get-AdaptiveRemoteGgufGeometry $prefix $item
            if (!$geometry){$row.Status='GEOMETRY_REVIEW_REQUIRED';continue}
            if ($item.SizeBytes+$geometry.ContextBufferBytes+(Get-AdaptivePolicy).ReserveRamBytes -gt $TotalRamBytes){$row.Status='HARDWARE_INELIGIBLE';continue}
            $pair=Get-AdaptiveRemotePairEvidence $item $manifest $geometry
            $reviews.Add([ordered]@{ManifestDigest=$item.Digest;LocalUseApproved=$true;LicenseDigests=@($manifest.LicenseDigests|Sort-Object -Unique)
                GeometryVerified=$true;Context=2048;ContextBufferBytes=$geometry.ContextBufferBytes
                Method='BOUNDED_AUTO_REVIEW_V1';License=$license;ModelBlobDigest=$model[0].Digest;Geometry=$geometry;PairEvidence=$pair})
            $row.Status=if($item.Quantization -ceq 'Q5_K_M'){'AUTO_REVIEWED_WAITING_Q4_EVIDENCE'}else{'AUTO_REVIEWED'}
        } catch {$row.Status='REMOTE_METADATA_REQUIRED'}
    }
    [ordered]@{Schema=1;CatalogSha256=$CatalogSha256;Method='BOUNDED_AUTO_REVIEW_V1';Reviews=$reviews.ToArray()
        Outcomes=$rows.ToArray();ManifestAttempts=$attempts;PrefixBytesCharged=$charged}
}


function Assert-AdaptiveAutomaticReviewBlob {
    param($Review,[string]$ManifestDigest,[string]$BlobPath,[long]$DescriptorBytes,[datetime]$Deadline,[scriptblock]$Guard)
    if ($Review.Method -cne 'BOUNDED_AUTO_REVIEW_V1'){return}
    $g=$Review.Geometry
    if ($Review.ManifestDigest -cne $ManifestDigest -or $Review.ModelBlobDigest -cnotmatch '^[a-f0-9]{64}$' -or
        $g.PrefixSha256 -cnotmatch '^[a-f0-9]{64}$' -or $g.PrefixBytes -ne [math]::Min(32MB,$DescriptorBytes) -or
        $g.PrefixBytes -lt 24 -or $g.MetadataBytes -lt 24 -or $g.MetadataBytes -gt $g.PrefixBytes -or
        $g.ContextBufferBytes -ne $Review.ContextBufferBytes){throw 'REVIEW: invalid automatic prefix evidence.'}
    $path=Assert-AdaptiveStagePath $BlobPath
    $stream=[IO.FileStream]::new($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    $hash=[Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
    try{
        if($stream.Length -ne $DescriptorBytes){throw 'REVIEW: installed blob size mismatch.'}
        $remaining=[long]$g.PrefixBytes;$buffer=[byte[]]::new(65536)
        while($remaining -gt 0){
            if($Deadline -le [datetime]::UtcNow){throw 'REVIEW: prefix verification deadline.'}
            if($Guard){& $Guard}
            $n=$stream.Read($buffer,0,[int][math]::Min($buffer.Length,$remaining))
            if(!$n){throw 'REVIEW: truncated installed prefix.'}
            $hash.AppendData($buffer,0,$n);$remaining-=$n
        }
        if([Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant() -cne $g.PrefixSha256){throw 'REVIEW: remote prefix differs from fully verified blob.'}
    }finally{$hash.Dispose();$stream.Dispose()}
}
function Assert-AdaptiveAutomaticReviewStore {
    param([string]$Root,[string]$Digest,$Review,[datetime]$Deadline)
    if ($Review.Method -cne 'BOUNDED_AUTO_REVIEW_V1'){return}
    $source=Assert-AdaptiveStagePath (Join-Path $Root "download-staging/$Digest")
    $manifest=Get-AdaptiveStageOwnership $source $Digest
    $model=@($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'})
    if ($model.Count -ne 1 -or $model[0].Digest -cne $Review.ModelBlobDigest){throw 'REVIEW: automatic review layer differs from pinned manifest.'}
    $layout=Get-AdaptivePrivateStoreLayout $Root $Digest
    $guard={if([long](Get-AdaptivePhysicalFreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes){throw 'REVIEW: RAM reserve.'}}
    Assert-AdaptiveAutomaticReviewBlob $Review $Digest (Join-Path $layout.Blobs "sha256-$($model[0].Digest)") $model[0].Bytes $Deadline $guard
}


function Get-AdaptiveRemotePairEvidence {
    param($Candidate,$Manifest,$Geometry)
    $c=$Geometry.Comparison
    if (!$c -or $c.SourceRevision -cnotmatch '^https://(?:huggingface\.co|github\.com)/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/tree/[a-f0-9]{40}$' -or
        $c.MetadataSha256 -cnotmatch '^[a-f0-9]{64}$' -or $c.TensorShapeSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $c.TensorCount -le 0 -or $c.GgufVersion -notin @(2,3) -or $Candidate.ParametersB -le 0){return}
    $suffix='-'+$Candidate.Quantization.ToLowerInvariant()
    if (!$Candidate.Tag.EndsWith($suffix,[StringComparison]::OrdinalIgnoreCase)){return}
    $stem=$Candidate.Tag.Substring(0,$Candidate.Tag.Length-$suffix.Length)
    if ($stem -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9._-]*$'){return}
    # Preserve order and exact digests of template, params, system,
    # messages and licensing. Config itself differs by quantization;
    # GGUF metadata and the separately verified config capabilities
    # capture the relevant supported model profile.
    $types=@('application/vnd.ollama.image.license','application/vnd.ollama.image.template','application/vnd.ollama.image.params',
        'application/vnd.ollama.image.system','application/vnd.ollama.image.messages')
    $allowed=@('application/vnd.docker.container.image.v1+json','application/vnd.ollama.image.model')+$types
    if (@($Manifest.Descriptors|Where-Object {$_.MediaType -cnotin $allowed}).Count){return}
    if (@($Manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'}).Count -ne 1){return}
    $aux=@(foreach($d in $Manifest.Descriptors){if($d.MediaType -cin $types){[ordered]@{Type=$d.MediaType;Digest=$d.Digest;Bytes=$d.Bytes}}})
    if ($Candidate.ConfigModelFamily -isnot [string] -or !$Candidate.ConfigModelFamily -or
        'completion' -cnotin @($Candidate.ConfigCapabilities) -or 'cloud' -cin @($Candidate.ConfigCapabilities)){return}
    $record=[ordered]@{Method='GGUF_DECLARED_SOURCE_AND_STRUCTURE_V1';Family=$Candidate.Family;TagStem=$stem
        Architecture=$Geometry.Architecture;ParametersB=$Candidate.ParametersB;SourceRevision=$c.SourceRevision;GgufVersion=$c.GgufVersion
        TensorCount=$c.TensorCount;MetadataSha256=$c.MetadataSha256;TensorShapeSha256=$c.TensorShapeSha256
        AuxiliaryLayersSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $aux))
        ConfigModelFamily=$Candidate.ConfigModelFamily;Capabilities=@($Candidate.ConfigCapabilities|Sort-Object -Unique)
        Requires=$Candidate.Requires;ConfigContext=$Candidate.ConfigContext}
    [ordered]@{Key=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $record));Identity=$record
        Confidence='STRUCTURE_AND_DECLARED_REVISION_MATCH_NOT_WEIGHT_PROOF'}
}
function Get-AdaptiveReviewedPairKey {
    param($Node)
    $r=$Node.Review;$p=$r.PairEvidence
    if ($r.Method -cne 'BOUNDED_AUTO_REVIEW_V1' -or !$p -or $p.Key -cnotmatch '^[a-f0-9]{64}$' -or
        $p.Confidence -cne 'STRUCTURE_AND_DECLARED_REVISION_MATCH_NOT_WEIGHT_PROOF' -or
        $r.ManifestDigest -cne $Node.Digest -or $p.Identity.Method -cne 'GGUF_DECLARED_SOURCE_AND_STRUCTURE_V1' -or
        $p.Identity.Family -cne $Node.Family -or (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $p.Identity)) -cne $p.Key){return}
    if ($Node.Quantization -cnotin (Get-AdaptivePolicy).AllowedWeightQuantizations -or
        $Node.Tag -isnot [string] -or $p.Identity.TagStem -isnot [string] -or
        $Node.Tag -ine "$($p.Identity.TagStem)-$($Node.Quantization)" -or
        $p.Identity.ParametersB -ne $Node.ParametersB -or
        $p.Identity.Architecture -cne $r.Geometry.Architecture){return}
    $p.Key
}
