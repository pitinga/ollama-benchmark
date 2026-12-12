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
# Inventory evidence is intentionally separate from authorization to stage.
# A missing, pointer-only or unrecognized license is not an exclusion rule.
function Get-AdaptiveLicenseInventoryEvidence {
    param($Catalog,$Manifest)
    $refs=Get-AdaptiveLicenseReferences
    $digests=@($Manifest.LicenseDigests|Sort-Object -Unique)
    $records=@(foreach($digest in $digests){
        $status='UNKNOWN';$id=$null
        if($digest -cnotmatch '^[a-f0-9]{64}$'){$status='INVALID_DIGEST'}
        elseif(!$Catalog.LicenseTexts -or !$Catalog.LicenseTexts.Contains($digest)){$status='MISSING_TEXT'}
        else{
            $licenseText=$Catalog.LicenseTexts[$digest]
            if($licenseText -isnot [string] -or [Text.Encoding]::UTF8.GetByteCount($licenseText) -gt 256KB -or
                (Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($licenseText))) -cne $digest){$status='INVALID_TEXT_IDENTITY'}
            elseif(!$licenseText.Trim()){$status='EMPTY_TEXT'}
            elseif($licenseText.Trim() -cmatch '^(?:\.\.?/)+[A-Za-z0-9._/-]+$'){$status='POINTER_ONLY'}
            else{
                $id=Get-AdaptiveRecognizedLicenseText $licenseText $refs
                $status=if($id){'RECOGNIZED_REFERENCE'}else{'UNRECOGNIZED_TEXT'}
            }
        }
        [ordered]@{Digest=$digest;Status=$status;LicenseId=$id}
    })
    [ordered]@{Policy='PERSONAL_LOCAL_FREE_V1';Status=if(!$records.Count){'MISSING_LAYER'}elseif(@($records|Where-Object {$_.Status -cne 'RECOGNIZED_REFERENCE'}).Count){'REVIEW_REQUIRED'}else{'RECOGNIZED_REFERENCES'}
        ApprovedExclusionConditions=@('PAYMENT_REQUIRED','PROHIBITS_INTENDED_USE')
        Layers=$records;ExclusionDecision='NOT_EVALUATED';Authorization='NOT_ESTABLISHED'}
}
function Get-AdaptiveLicensePolicyDecision {
    param($Catalog,$Manifest,[Collections.IDictionary]$Rules=(Get-AdaptiveLicenseRestrictionRules))
    $inventory=Get-AdaptiveLicenseInventoryEvidence $Catalog $Manifest
    $digests=@($Manifest.LicenseDigests|Sort-Object -Unique)
    $excluded=@(Get-AdaptiveLicenseExclusions $digests $Rules)
    $integrityIssue=@($inventory.Layers|Where-Object {$_.Status -cin @('INVALID_DIGEST','INVALID_TEXT_IDENTITY')}).Count -gt 0
    $disposition=if($integrityIssue){'METADATA_INTEGRITY_REQUIRED'}elseif($excluded.Count){'EXCLUDED_LICENSE'}else{'CANDIDATE'}
    $authorization=if($inventory.Status -ceq 'RECOGNIZED_REFERENCES'){'RECOGNIZED_REFERENCE_ONLY'}else{'NOT_ESTABLISHED'}
    [ordered]@{Policy='PERSONAL_LOCAL_FREE_V1';ManifestDigest=$Manifest.Digest;LicenseDigests=$digests
        RulesSha256=(Get-AdaptiveLicenseRuleIdentity $Rules);Disposition=$disposition
        Exclusions=$excluded;Authorization=$authorization;Inventory=$inventory}
}
# Historical exact-reference recognizer retained for reporting/compatibility.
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
    if (!$digest -or $Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$' -or $Descriptor.MediaType -cnotin @('application/vnd.ollama.image.model','application/vnd.ollama.image.draft') -or $Descriptor.Bytes -lt 24){throw 'GGUF: invalid descriptor.'}
    $length=[int][math]::Min([long]32MB,[long]$Descriptor.Bytes)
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
    param([byte[]]$Prefix,$Candidate,[Collections.IDictionary]$Diagnostic)
    if($null -ne $Diagnostic){$Diagnostic.Reason='GGUF_PARSE_PENDING'}
    if (!('AdaptiveBenchmark.GgufPrefix' -as [type])){Add-Type -Path (Join-Path $PSScriptRoot 'GgufPrefix.cs')}
    $info=[AdaptiveBenchmark.GgufPrefix]::Parse($Prefix)
    $arch=$info['general.architecture']
    if ($arch -isnot [string] -or $arch -cnotmatch '^[a-z0-9_]+$'){
        if($null -ne $Diagnostic){$Diagnostic.Reason='ARCHITECTURE_MISSING_OR_INVALID'};return
    }
    if($null -ne $Diagnostic){$Diagnostic.Architecture=$arch}
    # llama.cpp GGUF file-type IDs (not tensor quantization IDs).
    $type=@{Q4_K_M=15;Q3_K_M=12;Q2_K=10;Q5_K_M=17}
    if (!$type.ContainsKey($Candidate.Quantization) -or $info['general.file_type'] -ne $type[$Candidate.Quantization]){
        if($null -ne $Diagnostic){$Diagnostic.Reason='FILE_TYPE_MISMATCH';$Diagnostic.FileType=$info['general.file_type']};return
    }
    $ctx=Get-AdaptiveGeometryInteger $info["$arch.context_length"] (Get-AdaptivePolicy).LegacyReviewContext 2147483647
    $blocks=Get-AdaptiveGeometryInteger $info["$arch.block_count"] 1 1024
    if (!$ctx -or !$blocks){
        if($null -ne $Diagnostic){$Diagnostic.Reason='CONTEXT_OR_BLOCK_COUNT_INVALID';$Diagnostic.MissingOrInvalid=@(if(!$ctx){"$arch.context_length"};if(!$blocks){"$arch.block_count"})};return
    }
    $row=[ordered]@{Architecture=$arch;SizeBytes=$Candidate.SizeBytes;Blocks=$blocks
        KvHeads=(Get-AdaptiveLayerDimension $info["$arch.attention.head_count_kv"] $blocks)
        KeyLength=(Get-AdaptiveLayerDimension $info["$arch.attention.key_length"] $blocks)
        ValueLength=(Get-AdaptiveLayerDimension $info["$arch.attention.value_length"] $blocks)}
    # Gemma v1 can use a head dimension distinct from embedding/head_count.
    # Require its explicit GGUF key/value dimensions; never guess them.
    $headDimension=if($arch -cne 'gemma'){Get-AdaptiveHeadDimensionFallback $info $arch $blocks}
    if ($headDimension){
        if (!$info.ContainsKey("$arch.attention.key_length")){$row.KeyLength=$headDimension}
        if (!$info.ContainsKey("$arch.attention.value_length")){$row.ValueLength=$headDimension}
    }
    $row.HybridGeometry=Get-AdaptiveHybridGeometry $info $arch
    $row.ExpertGeometry=Get-AdaptiveExpertGeometry $info $arch
    $estimate=Get-AdaptiveContextBufferEstimate $row (Get-AdaptivePolicy).LegacyReviewContext
    if (!$estimate){
        if($null -ne $Diagnostic){
            $Diagnostic.Reason='CONTEXT_BUFFER_ESTIMATE_UNSUPPORTED'
            $Diagnostic.MissingOrInvalid=@(foreach($field in @('KvHeads','KeyLength','ValueLength')){if(!$row[$field]){$field}})
        };return
    }
    if($null -ne $Diagnostic){$Diagnostic.Reason='VERIFIED'}
    $comparison=$null
    try{$comparison=[AdaptiveBenchmark.GgufPrefix]::Compare($Prefix)}catch{
        # Metadata can fit while the complete tensor directory does not.
        # No comparison or Q5 permission from a partial directory.
        Write-Verbose ('GGUF_TENSOR_DIRECTORY_UNVERIFIED: '+$_.Exception.GetType().Name)
    }
    [ordered]@{Architecture=$arch;ContextBufferBytes=$estimate.Bytes;PrefixSha256=(Get-AdaptiveSha256 $Prefix)
        PrefixBytes=$Prefix.Length;MetadataBytes=$info['_metadata_bytes'];EstimateMethod=$estimate.Method;Comparison=$comparison;MemoryGeometry=$row;MaximumContext=$ctx}
}
# The immutable legacy review contains GGUF memory geometry and a 2K
# metadata estimate, not a measured 2K inference. Recompute the same
# conservative estimate at the actual frontier context. Never scale the
# entire buffer or substitute a runtime-only estimate for reviewed geometry.
function Get-AdaptiveReviewedContextBufferEstimate {
    param($Review,[int]$Context)
    $fp=Get-AdaptiveFrontierPolicy
    if($Context -notin $fp.Contexts){return}
    if($Review.Method -cne 'BOUNDED_AUTO_REVIEW_V1' -or $Review.GeometryVerified -ne $true -or
        $Review.Context -ne (Get-AdaptivePolicy).LegacyReviewContext -or !$Review.Geometry.MemoryGeometry -or
        $Review.Geometry.MaximumContext -lt $Context -or
        $Review.Geometry.ContextBufferBytes -ne $Review.ContextBufferBytes){return}
    $baseline=Get-AdaptiveContextBufferEstimate $Review.Geometry.MemoryGeometry $Review.Context
    if(!$baseline -or $baseline.Bytes -ne $Review.ContextBufferBytes -or
        $baseline.Method -cne $Review.Geometry.EstimateMethod){return}
    Get-AdaptiveContextBufferEstimate $Review.Geometry.MemoryGeometry $Context
}
function Get-AdaptiveExternalDraftPreflight {
    param($Candidate,$Manifest,[byte[]]$TargetPrefix,[byte[]]$DraftPrefix,[long]$TotalRamBytes)
    $out=[ordered]@{Status='EXTERNAL_DRAFT_METADATA_REQUIRED';CanStage=$false;CanExecute=$false}
    $model=@($Manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'})
    $draft=@($Manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.draft'})
    $types=@('application/vnd.docker.container.image.v1+json','application/vnd.ollama.image.model',
        'application/vnd.ollama.image.draft','application/vnd.ollama.image.license','application/vnd.ollama.image.template',
        'application/vnd.ollama.image.params','application/vnd.ollama.image.system','application/vnd.ollama.image.messages')
    if ($model.Count -ne 1 -or $draft.Count -ne 1 -or $model[0].Digest -ceq $draft[0].Digest -or
        @($Manifest.Descriptors|Where-Object {$_.MediaType -cnotin $types -or $_.Bytes -le 0}).Count -or
        $Candidate.DraftConfig.ModelFormat -cne 'gguf' -or $Candidate.DraftConfig.TensorPrefix -or $Candidate.DraftConfig.Config -or
        $TargetPrefix.Length -ne [math]::Min([long]32MB,[long]$model[0].Bytes) -or $DraftPrefix.Length -ne [math]::Min([long]32MB,[long]$draft[0].Bytes)){return $out}
    if (!('AdaptiveBenchmark.GgufPrefix' -as [type])){Add-Type -Path (Join-Path $PSScriptRoot 'GgufPrefix.cs')}
    $ti=[AdaptiveBenchmark.GgufPrefix]::Parse($TargetPrefix)
    $di=[AdaptiveBenchmark.GgufPrefix]::Parse($DraftPrefix)
    $ta=$ti['general.architecture'];$da=$di['general.architecture']
    if ($da -cne $Candidate.DraftConfig.Architecture){return $out}
    $quant=switch($di['general.file_type']){10{'Q2_K'};12{'Q3_K_M'};15{'Q4_K_M'};default{$null}}
    if (!$quant){$out.Status='EXTERNAL_DRAFT_WEIGHT_QUANTIZATION_BLOCKED';return $out}
    $target=Get-AdaptiveRemoteGgufGeometry $TargetPrefix @{Quantization=$Candidate.Quantization;SizeBytes=$model[0].Bytes}
    if (!$target){return $out}
    $targetCtx=Get-AdaptiveGeometryInteger $ti["$ta.context_length"] (Get-AdaptivePolicy).LegacyReviewContext 2147483647
    $draftCtx=Get-AdaptiveGeometryInteger $di["$da.context_length"] (Get-AdaptivePolicy).LegacyReviewContext 2147483647
    if (!$targetCtx -or !$draftCtx){return $out}
    $kind='EXTERNAL_STANDARD'
    $draftEstimate=$null;$draftGeometry=$null;$featureWidth=0
    if ($da -ceq 'eagle3'){
        $kind='EXTERNAL_EAGLE3'
        $layers=$di["$da.target_layers"]
        $hidden=Get-AdaptiveGeometryInteger $di["$da.target_hidden_size"]
        $targetHidden=Get-AdaptiveGeometryInteger $ti["$ta.embedding_length"]
        $targetBlocks=Get-AdaptiveGeometryInteger $ti["$ta.block_count"] 1 1024
        if (!$hidden -or !$targetHidden -or $hidden -ne $targetHidden -or !$targetBlocks -or
            $layers -isnot [Collections.IList] -or $layers.Count -ne 3){return $out}
        $seen=[Collections.Generic.HashSet[int]]::new()
        foreach($layer in $layers){
            $n=Get-AdaptiveGeometryInteger $layer 0 ($targetBlocks-1)
            if ($null -eq $n -or !$seen.Add($n)){return $out}
        }
        # Eagle3 features/target-vocabulary mapping must be confirmed by
        # actual runner initialization. Do not pretend dimensions prove
        # that this auxiliary was trained for the target weights.
        $blocks=Get-AdaptiveGeometryInteger $di["$da.block_count"] 1 1024
        if (!$blocks){return $out}
        $row=@{Architecture='llama';SizeBytes=$draft[0].Bytes;Blocks=$blocks
            KvHeads=(Get-AdaptiveLayerDimension $di["$da.attention.head_count_kv"] $blocks)
            KeyLength=(Get-AdaptiveLayerDimension $di["$da.attention.key_length"] $blocks)
            ValueLength=(Get-AdaptiveLayerDimension $di["$da.attention.value_length"] $blocks)}
        $draftEstimate=Get-AdaptiveContextBufferEstimate $row (Get-AdaptivePolicy).LegacyReviewContext
        if ($draftEstimate){$draftGeometry=$row;$featureWidth=$hidden;$draftEstimate=[long]$draftEstimate.Bytes+256MB}
    }else{
        if ($ta -cne $da -or $ti['_tokenizer_sha256'] -cnotmatch '^[a-f0-9]{64}$' -or
            $ti['_tokenizer_sha256'] -cne $di['_tokenizer_sha256']){ $out.Status='EXTERNAL_DRAFT_TOKENIZER_UNVERIFIED';return $out }
        if ($di["$da.nextn_predict_layers"] -gt 0){$out.Status='EXTERNAL_MTP_REVIEW_REQUIRED';return $out}
        $g=Get-AdaptiveRemoteGgufGeometry $DraftPrefix @{Quantization=$quant;SizeBytes=$draft[0].Bytes}
        if ($g){$draftGeometry=$g.MemoryGeometry;$draftEstimate=[long]$g.ContextBufferBytes}
    }
    if (!$draftEstimate){return $out}
    $total=[long]$Manifest.SizeBytes+[long]$target.ContextBufferBytes+$draftEstimate+(Get-AdaptivePolicy).ReserveRamBytes
    $out.Kind=$kind;$out.ManifestDigest=$Manifest.Digest
    $out.TargetDigest=$model[0].Digest;$out.DraftDigest=$draft[0].Digest
    $out.TargetPrefixSha256=Get-AdaptiveSha256 $TargetPrefix;$out.DraftPrefixSha256=Get-AdaptiveSha256 $DraftPrefix
    $out.DraftQuantization=$quant;$out.DraftWeightBytes=[long]$draft[0].Bytes
    $out.TargetWeightBytes=[long]$model[0].Bytes;$out.TargetPrefixBytes=$TargetPrefix.Length;$out.DraftPrefixBytes=$DraftPrefix.Length
    $out.TargetGeometry=$target.MemoryGeometry;$out.DraftGeometry=$draftGeometry;$out.FeatureWidth=$featureWidth
    $out.ManifestBytes=[long]$Manifest.SizeBytes
    $out.TargetContextBufferBytes=$target.ContextBufferBytes;$out.DraftContextBufferBytes=$draftEstimate
    $out.MaximumContext=[math]::Min(65536,[math]::Min($targetCtx,$draftCtx))
    $out.EstimatedRequiredRamBytes=$total
    $out.Status='EXTERNAL_DRAFT_PREFLIGHT_READY_NOT_AUTHORIZED'
    $initial=Get-AdaptiveExternalDraftRungEstimate $out (Get-AdaptivePolicy).LegacyReviewContext
    if (!$initial){$out.Status='EXTERNAL_DRAFT_METADATA_REQUIRED';return $out}
    $out.TargetContextBufferBytes=$initial.TargetBufferBytes
    $out.DraftContextBufferBytes=$initial.DraftBufferBytes+$initial.FeatureBufferBytes
    $out.EstimatedRequiredRamBytes=$initial.RequiredRamBytes
    if ($initial.RequiredRamBytes -gt $TotalRamBytes){$out.Status='EXTERNAL_DRAFT_HARDWARE_INELIGIBLE'}
    $out
}
function Get-AdaptiveExternalDraftRungEstimate {
    param($Evidence,[int]$Context,[ValidateSet('UNVERIFIED','q8_0','q4_0')][string]$Cache='UNVERIFIED',[switch]$VerifiedFlashAttention)
    if ($Evidence.Status -cne 'EXTERNAL_DRAFT_PREFLIGHT_READY_NOT_AUTHORIZED' -or
        $Evidence.Kind -cnotin @('EXTERNAL_STANDARD','EXTERNAL_EAGLE3') -or
        $Context -cnotin (Get-AdaptivePolicy).ContextSteps -or $Context -gt $Evidence.MaximumContext -or
        $Evidence.TargetWeightBytes -le 0 -or $Evidence.DraftWeightBytes -le 0 -or
        $Evidence.ManifestBytes -lt ([double]$Evidence.TargetWeightBytes+$Evidence.DraftWeightBytes) -or
        $Evidence.TargetGeometry.SizeBytes -ne $Evidence.TargetWeightBytes -or
        $Evidence.DraftGeometry.SizeBytes -ne $Evidence.DraftWeightBytes){return}
    $target=Get-AdaptiveContextBufferEstimate $Evidence.TargetGeometry $Context -EffectiveKvCache $Cache -VerifiedFlashAttention:$VerifiedFlashAttention
    $draft=Get-AdaptiveContextBufferEstimate $Evidence.DraftGeometry $Context -EffectiveKvCache $Cache -VerifiedFlashAttention:$VerifiedFlashAttention
    if (!$target -or !$draft){return}
    $extra=0.0
    if ($Evidence.Kind -ceq 'EXTERNAL_EAGLE3'){
        $width=Get-AdaptiveGeometryInteger $Evidence.FeatureWidth
        if (!$width){return}
        # Conservative full-context feature copies, independent of cache
        # compression. Not a measured runner allocation or a credit.
        $extra=256MB+2.0*3*$width*$Context*4
    }elseif ($Evidence.FeatureWidth -ne 0){return}
    $buffer=[math]::Ceiling([double]$target.Bytes+$draft.Bytes+$extra)
    $required=$buffer+$Evidence.ManifestBytes+(Get-AdaptivePolicy).ReserveRamBytes
    if (![double]::IsFinite($required) -or $required -gt 10TB -or $buffer -le 0){return}
    [ordered]@{Context=$Context;Cache=$Cache;TargetBufferBytes=$target.Bytes;DraftBufferBytes=$draft.Bytes
        FeatureBufferBytes=[long]$extra;BufferBytes=[long]$buffer;RequiredRamBytes=[long]$required;EstimatedOnly=$true}
}
function Read-AdaptiveVerifiedExternalDraftPrefix {
    param($Descriptor,[string]$BlobPath,[string]$ExpectedPrefixSha256,[datetime]$Deadline,[scriptblock]$Guard)
    if ($Descriptor.Digest -cnotmatch '^[a-f0-9]{64}$' -or $ExpectedPrefixSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $Descriptor.Bytes -lt 24){throw 'EXTERNAL_DRAFT: invalid blob evidence.'}
    $path=Assert-AdaptiveStagePath $BlobPath
    # Keep the same handle for full digest and prefix reads. Deny writes
    # during the operation; callers also hold the private campaign locks.
    $stream=[IO.FileStream]::new($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    $hash=[Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
    try{
        if ($stream.Length -ne $Descriptor.Bytes){throw 'EXTERNAL_DRAFT: blob length changed.'}
        $prefix=[byte[]]::new([int][math]::Min([long]32MB,[long]$Descriptor.Bytes))
        $buf=[byte[]]::new(65536);$offset=0L
        while($offset -lt $stream.Length){
            if ($Deadline -le [datetime]::UtcNow){throw 'EXTERNAL_DRAFT: verification deadline.'}
            if ($Guard){& $Guard}
            $n=$stream.Read($buf,0,[int][math]::Min($buf.Length,$stream.Length-$offset))
            if (!$n){throw 'EXTERNAL_DRAFT: truncated blob.'}
            $hash.AppendData($buf,0,$n)
            if ($offset -lt $prefix.Length){
                [Array]::Copy($buf,0L,$prefix,$offset,[long][math]::Min($n,$prefix.Length-$offset))
            }
            $offset+=$n
        }
        if ([Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant() -cne $Descriptor.Digest -or
            (Get-AdaptiveSha256 $prefix) -cne $ExpectedPrefixSha256){throw 'EXTERNAL_DRAFT: full digest or prefix mismatch.'}
        return ,$prefix
    }finally{$hash.Dispose();$stream.Dispose()}
}
function Get-AdaptiveVerifiedExternalDraftPair {
    param($Candidate,$Manifest,$Evidence,[string]$BlobsDirectory,[long]$TotalRamBytes,[datetime]$Deadline,[scriptblock]$Guard)
    if ($Evidence.Status -cne 'EXTERNAL_DRAFT_PREFLIGHT_READY_NOT_AUTHORIZED' -or
        $Evidence.ManifestDigest -cne $Manifest.Digest -or (ConvertTo-AdaptiveDigest $Candidate.Digest) -cne $Manifest.Digest -or
        $Evidence.ManifestBytes -ne $Manifest.SizeBytes -or $Candidate.SizeBytes -ne $Manifest.SizeBytes){throw 'EXTERNAL_DRAFT: manifest identity mismatch.'}
    $models=@($Manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'})
    $drafts=@($Manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.draft'})
    if ($models.Count -ne 1 -or $drafts.Count -ne 1 -or $models[0].Digest -cne $Evidence.TargetDigest -or
        $drafts[0].Digest -cne $Evidence.DraftDigest -or $models[0].Bytes -ne $Evidence.TargetWeightBytes -or
        $drafts[0].Bytes -ne $Evidence.DraftWeightBytes){throw 'EXTERNAL_DRAFT: reviewed layers differ from manifest.'}
    $directory=Assert-AdaptiveStagePath $BlobsDirectory
    $targetPrefix=Read-AdaptiveVerifiedExternalDraftPrefix $models[0] (Join-Path $directory "sha256-$($models[0].Digest)") $Evidence.TargetPrefixSha256 $Deadline $Guard
    $draftPrefix=Read-AdaptiveVerifiedExternalDraftPrefix $drafts[0] (Join-Path $directory "sha256-$($drafts[0].Digest)") $Evidence.DraftPrefixSha256 $Deadline $Guard
    $actual=Get-AdaptiveExternalDraftPreflight $Candidate $Manifest $targetPrefix $draftPrefix $TotalRamBytes
    if ($actual.Status -cne 'EXTERNAL_DRAFT_PREFLIGHT_READY_NOT_AUTHORIZED' -or
        (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $actual)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $Evidence))){
        throw 'EXTERNAL_DRAFT: installed geometry or evidence changed.'
    }
    $estimate=Get-AdaptiveExternalDraftRungEstimate $actual (Get-AdaptivePolicy).LegacyReviewContext
    if (!$estimate -or $estimate.RequiredRamBytes -gt $TotalRamBytes){throw 'EXTERNAL_DRAFT: pair exceeds conservative 2K bound.'}
    [ordered]@{Method='EXTERNAL_DRAFT_DUAL_BLOB_VERIFIED_V1';ManifestDigest=$Manifest.Digest
        EvidenceSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $actual));Evidence=$actual;InitialEstimate=$estimate
        CanStage=$false;CanExecute=$false}
}
function Get-AdaptiveExternalDraftReviewEvidence {
    param($Candidate,$Manifest,$Review)
    $e=$Review.ExternalDraft
    if ($Review.Method -cne 'BOUNDED_EXTERNAL_DRAFT_REVIEW_V1' -or
        $Candidate.Quantization -cnotin @('Q4_K_M','Q3_K_M','Q2_K') -or
        $Review.ManifestDigest -cne $Manifest.Digest -or $e.ManifestDigest -cne $Manifest.Digest -or
        $Candidate.Digest -cne $Manifest.Digest -or $Candidate.SizeBytes -ne $Manifest.SizeBytes -or
        $e.ManifestBytes -ne $Manifest.SizeBytes -or
        $Review.ExternalDraftSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $e)) -cne $Review.ExternalDraftSha256 -or
        $e.Status -cne 'EXTERNAL_DRAFT_PREFLIGHT_READY_NOT_AUTHORIZED' -or
        $e.TargetPrefixSha256 -cnotmatch '^[a-f0-9]{64}$' -or $e.DraftPrefixSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $e.DraftQuantization -cnotin @('Q2_K','Q3_K_M','Q4_K_M')){return}
    $m=@($Manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'})
    $aux=@($Manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.draft'})
    if ($m.Count -ne 1 -or $aux.Count -ne 1 -or $m[0].Digest -ceq $aux[0].Digest -or
        $m[0].Digest -cne $e.TargetDigest -or $aux[0].Digest -cne $e.DraftDigest -or
        $m[0].Bytes -ne $e.TargetWeightBytes -or $aux[0].Bytes -ne $e.DraftWeightBytes -or
        $e.TargetPrefixBytes -ne [math]::Min([long]32MB,[long]$m[0].Bytes) -or $e.DraftPrefixBytes -ne [math]::Min([long]32MB,[long]$aux[0].Bytes)){return}
    $initial=Get-AdaptiveExternalDraftRungEstimate $e (Get-AdaptivePolicy).LegacyReviewContext
    if (!$initial -or $initial.BufferBytes -ne $Review.ContextBufferBytes -or $initial.RequiredRamBytes -ne $e.EstimatedRequiredRamBytes){return}
    $e
}
function Get-AdaptivePrivateExternalDraftPair {
    param([string]$Root,[string]$Digest,$Candidate,$Review,[long]$TotalRamBytes,[datetime]$Deadline)
    $stage=Assert-AdaptiveStagePath (Join-Path $Root "download-staging/$Digest")
    $manifest=Get-AdaptiveStageOwnership $stage $Digest
    $e=Get-AdaptiveExternalDraftReviewEvidence $Candidate $manifest $Review
    if (!$e){throw 'EXTERNAL_DRAFT: exact review required before runtime.'}
    $layout=Get-AdaptivePrivateStoreLayout $Root $Digest
    $guard={if([long](Get-AdaptivePhysicalFreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes){throw 'EXTERNAL_DRAFT: RAM reserve.'}}
    Get-AdaptiveVerifiedExternalDraftPair $Candidate $manifest $e $layout.Blobs $TotalRamBytes $Deadline $guard
}
function New-AdaptiveAutomaticReviews {
    param($Catalog,[string]$CatalogSha256,[datetime]$Deadline,[long]$TotalRamBytes,
        [ValidateRange(1,5000)][int]$MaximumCandidates=250,[long]$MaximumPrefixBytes=1GB,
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
    $reviewSeed=Get-AdaptiveKnownBootstrapReview
    $initialWeight=(Get-AdaptiveFrontierPolicy).InitialWeight
    $reviewOrder=@($ordered|Where-Object Status -ceq 'REMOTE_REVIEW_REQUIRED'|Sort-Object @{Expression={if($_.Quantization -ceq $initialWeight -and $_.SelectionEvidence.ActualDeveloper -ceq 'Alibaba / Qwen' -and $_.SelectionEvidence.Method -cin @('PUBLISHER_DOCUMENTED_REGISTRY_V1','RULE_VERIFIED_FIRST_PARTY_SOURCE_V1')){-1}elseif($_.Name -ceq $reviewSeed.Name -and $_.Digest -ceq $reviewSeed.ManifestDigest){0}else{1}}},@{Expression={if($_.SelectionEvidence.Method -cne 'OWNER_APPROVED_NAME_REGEX_V38'){0}elseif($_.Family -match '^(gemma3|codegemma)$'){1}else{2}}},@{Expression={$_.SizeBytes}},@{Expression={$_.Name}})
    foreach($item in $reviewOrder){
        Write-Host ("[{0:HH:mm:ss}] [REVIEW] {1} | {2:N1} MiB | {3}" -f (Get-Date),$item.Name,($item.SizeBytes/1MB),$item.Quantization)
        $row=[ordered]@{Name=$item.Name;Digest=$item.Digest;Status='REMOTE_REVIEW_REQUIRED';WeightQuantization=$item.Quantization
            ModelBytes=$item.SizeBytes;TotalRamBytes=$TotalRamBytes;ReserveBytes=(Get-AdaptivePolicy).ReserveRamBytes;Context=(Get-AdaptivePolicy).LegacyReviewContext}
        $rows.Add($row)
        if($Catalog.SelectionPolicy -ceq 'REVIEWED_SOURCE_V1'){
            $selection=Get-AdaptiveModelSelectionDecision $item
            $row.SelectionStatus=$selection.Status;$row.SelectionReason=$selection.Reason
            if($selection.Status -cne 'SELECTION_CANDIDATE'){$row.Status=$selection.Status;continue}
            # Owner's V3.8 residual-family priority: no new legacy Gemma
            # reviews under temporary provenance; retain catalog and receipts.
            if($item.SelectionEvidence.Method -ceq 'OWNER_APPROVED_NAME_REGEX_V38' -and $item.Family -match '^(gemma|gemma2)$'){
                $row.Status='DEFERRED_OWNER_PRIORITY_V38';continue
            }
        }
        if ($item.Quantization -cnotin @('Q4_K_M','Q3_K_M','Q2_K','Q5_K_M') -or !$seen.Add([string]$item.Digest)){ $row.Status='DUPLICATE_OR_CONDITIONAL';continue }
        if ($item.SizeBytes+$row.ReserveBytes -gt $TotalRamBytes){$row.Status='HARDWARE_INELIGIBLE';$row.RequiredRamBytes=$item.SizeBytes+$row.ReserveBytes;$row.DeficitBytes=$row.RequiredRamBytes-$TotalRamBytes;$row.EstimateMethod='WEIGHTS_PLUS_RESERVE_LOWER_BOUND';continue}
        if ($attempts -ge $MaximumCandidates -or $Deadline -le [datetime]::UtcNow.AddSeconds(1)){$row.Status='REVIEW_BUDGET_DEFERRED';continue}
        $attempts++
        $reviewPhase='MANIFEST'
        try {
            & $guard
            $manifest=& $ManifestFetcher $item.Family $item.Tag $Deadline
            if ($manifest.Digest -cne $item.Digest -or $manifest.SizeBytes -ne $item.SizeBytes -or
                (@($manifest.LicenseDigests|Sort-Object -Unique) -join ',') -cne (@($item.LicenseDigests|Sort-Object -Unique) -join ',')){$row.Status='REMOTE_MANIFEST_CHANGED';continue}
            $reviewPhase='LICENSE'
            $licenseDecision=Get-AdaptiveLicensePolicyDecision $Catalog $manifest
            $row.LicenseInventory=$licenseDecision.Inventory;$row.LicensePolicy=$licenseDecision
            if($licenseDecision.Disposition -cne 'CANDIDATE'){$row.Status=$licenseDecision.Disposition;continue}
            $licenseRecognized=($licenseDecision.Authorization -ceq 'RECOGNIZED_REFERENCE_ONLY')
            $license=if($licenseRecognized){(@($licenseDecision.Inventory.Layers|ForEach-Object {$_.LicenseId}|Sort-Object -Unique) -join ' + ')}else{'UNVERIFIED_PERSONAL_LOCAL_POLICY'}
            $licensePolicyHash=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $licenseDecision)
            $reviewPhase='MODEL_DESCRIPTOR'
            $model=@($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'})
            if ($model.Count -ne 1 -or $model[0].Bytes -lt 24){$row.Status='UNSUPPORTED_STAGING_MANIFEST';continue}
            $draft=@($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.draft'})
            $capabilityPending=($item.CapabilityEvidence -ceq 'LOCAL_SHOW_REQUIRED')
            if ($capabilityPending -and ($null -ne $item.TextGeneration -or $item.ConfigDigest -cnotmatch '^[a-f0-9]{64}$' -or
                $manifest.ConfigDigest -cne $item.ConfigDigest -or $item.Quantization -cnotin @('Q4_K_M','Q3_K_M','Q2_K') -or $draft.Count)){
                $row.Status='CAPABILITY_PREFLIGHT_UNSUPPORTED';continue
            }
            if ($draft.Count -gt 1){$row.Status='EXTERNAL_DRAFT_SHARDS_UNSUPPORTED';continue}
            $charge=[long][math]::Min([long]32MB,[long]$model[0].Bytes)
            if ($draft.Count -eq 1){
                $charge+=[long][math]::Min([long]32MB,[long]$draft[0].Bytes)
                if ($charge -gt $MaximumPrefixBytes-$charged){$row.Status='REVIEW_BUDGET_DEFERRED';continue}
                $charged+=$charge
                $targetPrefix=& $PrefixFetcher $item.Family $model[0] $Deadline $guard
                $draftPrefix=& $PrefixFetcher $item.Family $draft[0] $Deadline $guard
                $row.ExternalDraft=Get-AdaptiveExternalDraftPreflight $item $manifest $targetPrefix $draftPrefix $TotalRamBytes
                $row.Status=$row.ExternalDraft.Status
                $e=$row.ExternalDraft
                if ($e.Status -ceq 'EXTERNAL_DRAFT_PREFLIGHT_READY_NOT_AUTHORIZED'){
                    if ($item.Quantization -ceq 'Q5_K_M'){$row.Status='EXTERNAL_Q5_COMPARISON_REQUIRED';continue}
                    $initial=Get-AdaptiveExternalDraftRungEstimate $e (Get-AdaptivePolicy).LegacyReviewContext
                    if (!$initial -or $initial.RequiredRamBytes -gt $TotalRamBytes){$row.Status='HARDWARE_INELIGIBLE';continue}
                    $reviews.Add([ordered]@{ManifestDigest=$item.Digest;LocalUseApproved=$licenseRecognized;LicenseDigests=@($manifest.LicenseDigests|Sort-Object -Unique)
                        LicensePolicy=$licenseDecision;LicensePolicySha256=$licensePolicyHash
                        GeometryVerified=$true;Context=(Get-AdaptivePolicy).LegacyReviewContext;ContextBufferBytes=$initial.BufferBytes
                        Method='BOUNDED_EXTERNAL_DRAFT_REVIEW_V1';License=$license;ExternalDraft=$e
                        ExternalDraftSha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $e))})
                    $row.Status='EXTERNAL_DRAFT_STAGING_REVIEWED'
                }
                continue
            }
            if ($charge -gt $MaximumPrefixBytes-$charged){$row.Status='REVIEW_BUDGET_DEFERRED';continue}
            $charged+=$charge
            $reviewPhase='GGUF_PREFIX'
            $prefix=& $PrefixFetcher $item.Family $model[0] $Deadline $guard
            if ($prefix -isnot [byte[]] -or $prefix.Length -ne $charge){throw 'REVIEW: prefix length mismatch.'}
            $reviewPhase='GGUF_GEOMETRY'
            $row.GeometryDiagnostic=[ordered]@{}
            $geometry=Get-AdaptiveRemoteGgufGeometry $prefix $item $row.GeometryDiagnostic
            if (!$geometry){$row.Status='GEOMETRY_REVIEW_REQUIRED';$row.ReviewIssue='GGUF_GEOMETRY_UNVERIFIED';continue}
            $row.ContextBufferBytes=$geometry.ContextBufferBytes;$row.Architecture=$geometry.Architecture
            $row.RequiredRamBytes=$item.SizeBytes+$geometry.ContextBufferBytes+$row.ReserveBytes
            $row.DeficitBytes=[math]::Max(0L,([long]$row.RequiredRamBytes-[long]$TotalRamBytes));$row.EstimateMethod='VERIFIED_PREFIX_ESTIMATE_NO_VRAM_CREDIT'
            if ($row.RequiredRamBytes -gt $TotalRamBytes){$row.Status='HARDWARE_INELIGIBLE';continue}
            $pair=if(!$capabilityPending){Get-AdaptiveRemotePairEvidence $item $manifest $geometry}
            $approved=[ordered]@{ManifestDigest=$item.Digest;LocalUseApproved=$licenseRecognized;LicenseDigests=@($manifest.LicenseDigests|Sort-Object -Unique)
                        LicensePolicy=$licenseDecision;LicensePolicySha256=$licensePolicyHash
                GeometryVerified=$true;Context=(Get-AdaptivePolicy).LegacyReviewContext;ContextBufferBytes=$geometry.ContextBufferBytes
                Method='BOUNDED_AUTO_REVIEW_V1';License=$license;ModelBlobDigest=$model[0].Digest;Geometry=$geometry;PairEvidence=$pair}
            if ($capabilityPending){$approved.CapabilityPreflight='LOCAL_SHOW_REQUIRED';$approved.ConfigDigest=$item.ConfigDigest}
            $branch=Get-AdaptiveDocumentedComparableBranch $item $approved
            if($branch){$approved.BranchEvidence=$branch;$approved.BranchEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $branch)}
            $reviews.Add($approved)
            $row.Status=if($item.Quantization -ceq 'Q5_K_M'){'AUTO_REVIEWED_WAITING_Q4_EVIDENCE'}else{'AUTO_REVIEWED'}
        } catch {$row.Status='REMOTE_METADATA_REQUIRED';$row.ReviewIssue='REVIEW_'+$reviewPhase+'_FAILED';$row.ErrorType=$_.Exception.GetType().FullName;$row.ErrorSha256=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($_.Exception.Message))} finally {
            Write-Host ("[{0:HH:mm:ss}] [REVIEW] {1}: {2}" -f (Get-Date),$row.Name,$row.Status)
        }
    }
    [ordered]@{Schema=1;CatalogSha256=$CatalogSha256;Method='BOUNDED_AUTO_REVIEW_V1';Reviews=$reviews.ToArray()
        Outcomes=$rows.ToArray();ManifestAttempts=$attempts;PrefixBytesCharged=$charged}
}


function Assert-AdaptiveAutomaticReviewBlob {
    param($Review,[string]$ManifestDigest,[string]$BlobPath,[long]$DescriptorBytes,[datetime]$Deadline,[scriptblock]$Guard)
    if ($Review.Method -cne 'BOUNDED_AUTO_REVIEW_V1'){return}
    $g=$Review.Geometry
    if ($Review.ManifestDigest -cne $ManifestDigest -or $Review.ModelBlobDigest -cnotmatch '^[a-f0-9]{64}$' -or
        $g.PrefixSha256 -cnotmatch '^[a-f0-9]{64}$' -or $g.PrefixBytes -ne [math]::Min([long]32MB,[long]$DescriptorBytes) -or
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
