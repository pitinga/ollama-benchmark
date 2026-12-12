#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Hardware','Checkpoint','Transport','RemoteCatalog','Download','AutoReview')){. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$license=[IO.File]::ReadAllText((Join-Path $PSScriptRoot '../adaptive/licenses/Apache-2.0.txt'))
$ld=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($license))
$manifest=@{Digest=('a'*64);SizeBytes=2GB;LicenseDigests=@($ld);Descriptors=@()}
$catalog=@{LicenseTexts=@{$ld=$license}}
Assert-Equal (Get-AdaptiveApprovedLicense $catalog $manifest) 'Apache-2.0' 'complete known license'
$catalog.LicenseTexts[$ld]+=' extra terms'
Assert-Equal ($null -eq (Get-AdaptiveApprovedLicense $catalog $manifest)) $true 'changed license refused'
$bad='Apache-2.0';$badHash=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($bad))
$catalog.LicenseTexts[$badHash]=$bad;$manifest.LicenseDigests=@($badHash)
Assert-Equal ($null -eq (Get-AdaptiveApprovedLicense $catalog $manifest)) $true 'identifier alone refused'
$catalog.LicenseTexts[$ld]=$license;$manifest.LicenseDigests=@($ld)
$references=Get-AdaptiveLicenseReferences
foreach($id in @('MIT','BSD-2-Clause','BSD-3-Clause','Unlicense','CC0-1.0')){
    $text=$references[$id].Replace('<year>','2026').Replace('<copyright holders>','Example Foundation').Replace('<owner>','Example Foundation')
    $digest=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($text))
    $catalog.LicenseTexts[$digest]=$text;$manifest.LicenseDigests=@($digest)
    Assert-Equal (Get-AdaptiveApprovedLicense $catalog $manifest) $id "known complete $id"
    $modified="$text Additional restriction applies."
    $badDigest=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($modified))
    $catalog.LicenseTexts[$badDigest]=$modified;$manifest.LicenseDigests=@($digest,$badDigest)
    Assert-Equal ($null -eq (Get-AdaptiveApprovedLicense $catalog $manifest)) $true 'any unknown layer blocks approval'
}
$manifest.LicenseDigests=@($ld)
$mem=[IO.MemoryStream]::new();$bw=[IO.BinaryWriter]::new($mem)
function Write-Str([string]$value){$data=[Text.Encoding]::UTF8.GetBytes($value);$bw.Write([uint64]$data.Length);$bw.Write($data)}
$bw.Write([uint32]0x46554747);$bw.Write([uint32]3);$bw.Write([uint64]1);$bw.Write([uint64]7)
Write-Str 'general.architecture';$bw.Write([uint32]8);Write-Str 'qwen2'
foreach($kv in @(@('general.file_type',15),@('qwen2.context_length',32768),@('qwen2.block_count',24),
    @('qwen2.attention.head_count_kv',4),@('qwen2.attention.head_count',16),@('qwen2.embedding_length',2048))){
    Write-Str $kv[0];$bw.Write([uint32]4);$bw.Write([uint32]$kv[1])
}
$bw.Flush();$prefix=$mem.ToArray();$bw.Dispose();$mem.Dispose()
$candidate=@{Name='one:4b';Family='one';Tag='4b';Digest=$manifest.Digest;SizeBytes=2GB;Quantization='Q4_K_M';Status='REMOTE_REVIEW_REQUIRED';LicenseDigests=@($ld)}
$geometry=Get-AdaptiveRemoteGgufGeometry $prefix $candidate
Assert-Equal $geometry.Architecture 'qwen2' 'GGUF geometry from actual metadata'

# Gemma v1 / CodeGemma: explicit key/value dimensions are required.
$gm=[IO.MemoryStream]::new();$gb=[IO.BinaryWriter]::new($gm)
function Write-GemmaString([string]$value){$data=[Text.Encoding]::UTF8.GetBytes($value);$gb.Write([uint64]$data.Length);$gb.Write($data)}
$gb.Write([uint32]0x46554747);$gb.Write([uint32]3);$gb.Write([uint64]1);$gb.Write([uint64]9)
Write-GemmaString 'general.architecture';$gb.Write([uint32]8);Write-GemmaString 'gemma'
foreach($kv in @(@('general.file_type',15),@('gemma.context_length',8192),@('gemma.block_count',28),
    @('gemma.attention.head_count_kv',16),@('gemma.attention.head_count',16),@('gemma.embedding_length',3072),
    @('gemma.attention.key_length',256),@('gemma.attention.value_length',256))){
    Write-GemmaString $kv[0];$gb.Write([uint32]4);$gb.Write([uint32]$kv[1])
}
$gb.Flush();$gp=$gm.ToArray();$gb.Dispose();$gm.Dispose()
$gd=[ordered]@{};$gg=Get-AdaptiveRemoteGgufGeometry $gp @{Quantization='Q4_K_M';SizeBytes=4GB} $gd
Assert-Equal $gg.Architecture 'gemma' 'CodeGemma conventional transformer'
Assert-Equal $gg.MemoryGeometry.KeyLength 256 'explicit head dimension not embedding ratio'
Assert-Equal $gd.Reason 'VERIFIED' 'geometry diagnostic'
$gd=[ordered]@{};$null=Get-AdaptiveRemoteGgufGeometry $gp @{Quantization='Q2_K';SizeBytes=4GB} $gd
Assert-Equal $gd.Reason 'FILE_TYPE_MISMATCH' 'geometry file type reason'

Assert-Equal ($geometry.ContextBufferBytes -gt 1GB) $true 'conservative estimate'
$badPrefix=[byte[]]$prefix.Clone();$badPrefix[0]=0
Assert-Throws {Get-AdaptiveRemoteGgufGeometry $badPrefix $candidate} 'bad magic'
Assert-Throws {Get-AdaptiveRemoteGgufGeometry ([byte[]]$prefix[0..($prefix.Length-2)]) $candidate} 'truncated header'
$candidate.Quantization='Q3_K_M'
Assert-Equal ($null -eq (Get-AdaptiveRemoteGgufGeometry $prefix $candidate)) $true 'file type mismatch'
$candidate.Quantization='Q4_K_M'
$manifest.Descriptors=@(@{Digest=('b'*64);Bytes=$prefix.Length;MediaType='application/vnd.ollama.image.model'})
$catalog.Candidates=@($candidate)
$review=New-AdaptiveAutomaticReviews $catalog ('c'*64) ([datetime]::UtcNow.AddMinutes(5)) 16GB -ManifestFetcher {param($f,$t,$until)$manifest} -PrefixFetcher {param($f,$d,$until,$guard)return ,$prefix} -FreeBytes {8GB}
Assert-Equal $review.Reviews.Count 1 'auto review produced'
Assert-Equal $review.Reviews[0].GeometryVerified $true 'bounded geometry accepted'
Assert-Equal $review.Reviews[0].ModelBlobDigest ('b'*64) 'pinned layer'
# Regression: the original receipt is a metadata baseline, not the 8K bound.
$review8k=Get-AdaptiveReviewedContextBufferEstimate $review.Reviews[0] 8192
Assert-Equal ($review8k.Bytes -gt $review.Reviews[0].ContextBufferBytes) $true '8K exceeds 2K metadata baseline'
Assert-Equal $review8k.Bytes (Get-AdaptiveContextBufferEstimate $geometry.MemoryGeometry 8192).Bytes '8K independently recomputed'
Assert-Equal ($null -eq (Get-AdaptiveReviewedContextBufferEstimate $review.Reviews[0] 65536)) $true '64K beyond reviewed native limit refused'
$changedReview=ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $review.Reviews[0] -Depth 32) -AsHashtable
$changedReview.Geometry.MemoryGeometry.Blocks++
Assert-Equal ($null -eq (Get-AdaptiveReviewedContextBufferEstimate $changedReview 8192)) $true 'geometry inconsistent with baseline refused'
$longReview=ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $review.Reviews[0] -Depth 32) -AsHashtable
$longReview.Geometry.MaximumContext=65536
Assert-Equal (Get-AdaptiveReviewedContextBufferEstimate $longReview 65536).Bytes (Get-AdaptiveContextBufferEstimate $geometry.MemoryGeometry 65536).Bytes '64K independently recomputed when supported'

$selectionCatalog=@{SelectionPolicy='REVIEWED_SOURCE_V1';Candidates=@($candidate);LicenseTexts=$catalog.LicenseTexts}
$selectionBlocked=New-AdaptiveAutomaticReviews $selectionCatalog ('c'*64) ([datetime]::UtcNow.AddMinutes(1)) 16GB -ManifestFetcher {throw 'unexpected manifest'} -PrefixFetcher {throw 'unexpected prefix'}
Assert-Equal $selectionBlocked.Outcomes[0].Status 'SELECTION_REVIEW_REQUIRED' 'unknown source before expensive review'
Assert-Equal $selectionBlocked.ManifestAttempts 0 'no manifest review request'
Assert-Equal $selectionBlocked.PrefixBytesCharged 0 'no prefix bytes charged'
$sourceReceipt=[ordered]@{Method='EXPLICIT_REVIEWED_MODEL_SOURCE_V1';Name=$candidate.Name;ManifestDigest=$candidate.Digest;ActualDeveloper='Alibaba / Qwen';BaseDeveloper=$null;Distributor='Hugging Face';Specialties=@('CODING','REASONING');SourceRevision=('https://huggingface.co/Qwen/example/blob/'+('1'*40)+'/README.md');SourceSha256=('2'*64);SourceReviewed=$true}
$candidate.SelectionEvidence=$sourceReceipt;$candidate.SelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $sourceReceipt)
$selectionAllowed=New-AdaptiveAutomaticReviews $selectionCatalog ('c'*64) ([datetime]::UtcNow.AddMinutes(1)) 16GB -ManifestFetcher {$manifest} -PrefixFetcher {return ,$prefix} -FreeBytes {8GB}
Assert-Equal $selectionAllowed.Reviews.Count 1 'reviewed coding source continues through normal geometry and license gates'
$sourceReceipt.ManifestDigest='0'*64
$selectionStale=New-AdaptiveAutomaticReviews $selectionCatalog ('c'*64) ([datetime]::UtcNow.AddMinutes(1)) 16GB -ManifestFetcher {throw 'unexpected manifest'} -PrefixFetcher {throw 'unexpected prefix'}
Assert-Equal $selectionStale.ManifestAttempts 0 'stale receipt refused before metadata request'

# Owner-approved residual priority: older temporary Gemma stays inventoried
# but spends no manifest/prefix budget. Gemma 3 and CodeGemma continue
# through the existing technical gates; a name cannot approve geometry.
$priorityCandidates=@(foreach($family in @('gemma','gemma2','gemma3','codegemma')){
    $tag=if($family -eq 'gemma3'){'4b'}else{'2b-instruct-q4_K_M'}
    $arch=switch($family){'gemma2'{'gemma2'};'gemma3'{'gemma3'};default{'gemma'}}
    $item=@{Name="${family}:$tag";Family=$family;Tag=$tag;Digest=('a'*64);ConfigDigest=('b'*64)
        MetadataSource='official-manifest-and-config-v1';ConfigModelFamily=$arch;ModelFormat='gguf';Status='REMOTE_REVIEW_REQUIRED'
        SizeBytes=2GB;Quantization='Q4_K_M';LicenseDigests=@($ld)}
    $item.SelectionEvidence=Get-AdaptiveV38ModelNameReceipt $item
    $item.SelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $item.SelectionEvidence)
    $item
})
$priorityCatalog=@{SelectionPolicy='REVIEWED_SOURCE_V1';Candidates=$priorityCandidates;LicenseTexts=$catalog.LicenseTexts}
$priorityReview=New-AdaptiveAutomaticReviews $priorityCatalog ('c'*64) ([datetime]::UtcNow.AddMinutes(1)) 16GB -MaximumPrefixBytes 1 -ManifestFetcher {$manifest} -PrefixFetcher {throw 'unexpected range'} -FreeBytes {8GB}
Assert-Equal @($priorityReview.Outcomes|Where-Object Status -ceq 'DEFERRED_OWNER_PRIORITY_V38').Count 2 'temporary legacy Gemma deferred before network'
Assert-Equal ($priorityReview.Outcomes[0].Name -match '^(codegemma|gemma3):') $true 'preferred family reviewed first'
Assert-Equal $priorityReview.ManifestAttempts 1 'legacy models consume no attempts; same digest deduplicated'
Assert-Equal $priorityReview.Reviews.Count 0 'name cannot bypass GGUF review'


$doc=@(Get-AdaptiveRegistryPublicationDocuments|Where-Object Id -ceq 'QWEN25_OLLAMA_DOCUMENTATION')[0]
$bc=@{Name='qwen2.5:7b';Family='qwen2.5';Tag='7b';Digest=('a'*64);ConfigDigest=('b'*64);ConfigModelFamily='qwen2';ModelFormat='gguf';ParametersB=7.6;Quantization='Q4_K_M';ModelWeightDescriptors=@(@{Digest=('c'*64);Bytes=4GB})}
$bc.SelectionEvidence=[ordered]@{Method='PUBLISHER_DOCUMENTED_REGISTRY_V1';Name=$bc.Name;ManifestDigest=$bc.Digest;ActualDeveloper='Alibaba / Qwen';BaseDeveloper='Alibaba / Qwen';Distributor='Ollama';Specialties=@('GENERAL');SourceRevision="https://github.com/$($doc.Repository)/blob/$($doc.Revision)/$($doc.Path)";SourceSha256=('d'*64);SourceReviewed=$true;PublicationDocumentId=$doc.Id;PublicationGitBlob=$doc.GitBlob;DocumentedTag=$bc.Name;RegistryConfigDigest=$bc.ConfigDigest;ModelBlobDigest=('c'*64);ModelBytes=4GB}
$bc.SelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $bc.SelectionEvidence)
$br=@{ManifestDigest=$bc.Digest;GeometryVerified=$true;Geometry=@{Architecture='qwen2';MemoryGeometry=@{}}}
$be=Get-AdaptiveDocumentedComparableBranch $bc $br
Assert-Equal $be.Release '2.5' 'publisher-documented comparable branch'
Assert-Equal $be.Tuning 'instruct' 'publisher explicitly documented tuning'
$bc.SelectionEvidenceSha256='0'*64
Assert-Equal ($null -eq (Get-AdaptiveDocumentedComparableBranch $bc $br)) $true 'unverified receipt cannot create branch'

$null=$candidate.Remove('SelectionEvidence');$null=$candidate.Remove('SelectionEvidenceSha256')
$unknownLicenseCatalog=@{Candidates=@($candidate);LicenseTexts=@{}}
$unknownReview=New-AdaptiveAutomaticReviews $unknownLicenseCatalog ('c'*64) ([datetime]::UtcNow.AddMinutes(5)) 16GB -ManifestFetcher {$manifest} -PrefixFetcher {return ,$prefix} -FreeBytes {8GB}
Assert-Equal $unknownReview.Reviews.Count 1 'missing license text does not exclude valid geometry'
Assert-Equal $unknownReview.Reviews[0].LocalUseApproved $false 'unknown remains legally unverified'
Assert-Equal (Test-AdaptiveLicenseReviewAdmission $manifest.Digest $manifest.LicenseDigests $unknownReview.Reviews[0]) $true 'shared policy gate accepts exact unknown receipt'
$candidate.CapabilityEvidence='LOCAL_SHOW_REQUIRED';$candidate.ConfigDigest='d'*64;$manifest.ConfigDigest=$candidate.ConfigDigest
$provisional=New-AdaptiveAutomaticReviews $catalog ('c'*64) ([datetime]::UtcNow.AddMinutes(5)) 16GB -ManifestFetcher { $manifest } -PrefixFetcher {return ,$prefix} -FreeBytes {8GB}
Assert-Equal $provisional.Reviews[0].CapabilityPreflight 'LOCAL_SHOW_REQUIRED' 'provisional review retains local gate'
Assert-Equal $provisional.Reviews[0].ConfigDigest $candidate.ConfigDigest 'exact config binding'
$candidate.Remove('CapabilityEvidence');$candidate.Remove('ConfigDigest');$manifest.Remove('ConfigDigest')
$root=Join-Path ([IO.Path]::GetTempPath()) ('auto-review-prefix-'+[guid]::NewGuid())
try{
    $null=[IO.Directory]::CreateDirectory($root)
    $blob=Join-Path $root 'fixture.gguf';[IO.File]::WriteAllBytes($blob,$prefix)
    Assert-AdaptiveAutomaticReviewBlob $review.Reviews[0] $manifest.Digest $blob $prefix.Length ([datetime]::UtcNow.AddMinutes(5)) {}
    $altered=[byte[]]$prefix.Clone();$altered[0]=0
    [IO.File]::WriteAllBytes($blob,$altered)
    Assert-Throws {Assert-AdaptiveAutomaticReviewBlob $review.Reviews[0] $manifest.Digest $blob $prefix.Length ([datetime]::UtcNow.AddMinutes(5)) {}} 'different full-blob prefix refused before launch'
}finally{if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
$review=New-AdaptiveAutomaticReviews $catalog ('c'*64) ([datetime]::UtcNow.AddMinutes(5)) 16GB -MaximumPrefixBytes 1 -ManifestFetcher {param($f,$t,$until)$manifest} -PrefixFetcher {throw 'unexpected range'} -FreeBytes {8GB}
Assert-Equal $review.Reviews.Count 0 'metadata budget respected'
Assert-Equal $review.Outcomes[0].Status 'REVIEW_BUDGET_DEFERRED' 'bounded deferral'
$largeManifest=@{}+$manifest;$largeManifest.SizeBytes=[long]4GB
$largeManifest.Descriptors=@(@{Digest=('b'*64);Bytes=[long]4GB;MediaType='application/vnd.ollama.image.model'})
$largeCandidate=@{}+$candidate;$largeCandidate.SizeBytes=[long]4GB
$largeCatalog=@{Candidates=@($largeCandidate);LicenseTexts=$catalog.LicenseTexts}
$largeReview=New-AdaptiveAutomaticReviews $largeCatalog ('c'*64) ([datetime]::UtcNow.AddMinutes(1)) 16GB -MaximumPrefixBytes 1 -ManifestFetcher {$largeManifest} -PrefixFetcher {throw 'unexpected range'} -FreeBytes {8GB}
Assert-Equal $largeReview.Outcomes[0].Status 'REVIEW_BUDGET_DEFERRED' 'Int64 model size does not overflow prefix charge'

# Full metadata and tensor directory evidence; quantization type and
# offsets differ while tokenizer, source and dimensions remain identical.
function New-PairPrefix([uint32]$Type,[string]$Revision,[uint64]$Dimension,[string]$Tokenizer){
    $stream=[IO.MemoryStream]::new();$writer=[IO.BinaryWriter]::new($stream)
    function Put([string]$value){$data=[Text.Encoding]::UTF8.GetBytes($value);$writer.Write([uint64]$data.Length);$writer.Write($data)}
    try{
        $writer.Write([uint32]0x46554747);$writer.Write([uint32]3);$writer.Write([uint64]1);$writer.Write([uint64]9)
        Put 'general.architecture';$writer.Write([uint32]8);Put 'qwen2'
        Put 'general.source.repo_url';$writer.Write([uint32]8);Put $Revision
        Put 'tokenizer.ggml.model';$writer.Write([uint32]8);Put $Tokenizer
        foreach($kv in @(@('general.file_type',$Type),@('qwen2.context_length',32768),@('qwen2.block_count',24),
            @('qwen2.attention.head_count_kv',4),@('qwen2.attention.head_count',16),@('qwen2.embedding_length',2048))){
            Put $kv[0];$writer.Write([uint32]4);$writer.Write([uint32]$kv[1])
        }
        Put 'blk.0.attn_q.weight';$writer.Write([uint32]2);$writer.Write($Dimension);$writer.Write([uint64]2048)
        $writer.Write($Type);$writer.Write([uint64]($Type*32));$writer.Flush()
        return ,$stream.ToArray()
    }finally{$writer.Dispose();$stream.Dispose()}
}
$rev='https://huggingface.co/example/model/tree/'+('1'*40)
$c4=[ordered]@{Family='one';Tag='4b-instruct-q4_K_M';Quantization='Q4_K_M';SizeBytes=2GB;ParametersB=4;ConfigModelFamily='qwen2';ConfigCapabilities=@('completion')}
$c5=[ordered]@{};foreach($key in $c4.Keys){$c5[$key]=$c4[$key]}
$c5.Tag='4b-instruct-q5_K_M';$c5.Quantization='Q5_K_M';$c5.SizeBytes=3GB
$m4=@{Descriptors=@(@{MediaType='application/vnd.ollama.image.model';Digest=('1'*64);Bytes=2GB},@{MediaType='application/vnd.ollama.image.template';Digest=('2'*64);Bytes=100})}
$m5=@{Descriptors=@(@{MediaType='application/vnd.ollama.image.model';Digest=('3'*64);Bytes=3GB},$m4.Descriptors[1])}
$g4=Get-AdaptiveRemoteGgufGeometry (New-PairPrefix 15 $rev 2048 'bpe') $c4
$g5=Get-AdaptiveRemoteGgufGeometry (New-PairPrefix 17 $rev 2048 'bpe') $c5
$p4=Get-AdaptiveRemotePairEvidence $c4 $m4 $g4;$p5=Get-AdaptiveRemotePairEvidence $c5 $m5 $g5
Assert-Equal ($p4.Key -cmatch '^[a-f0-9]{64}$') $true 'complete structural pair evidence'
Assert-Equal $p4.Key $p5.Key 'same declared revision and structure across quantization'
foreach($alter in @(@{Rev=($rev -replace '1{40}$',('2'*40));Dim=2048;Tokenizer='bpe'},@{Rev=$rev;Dim=4096;Tokenizer='bpe'},@{Rev=$rev;Dim=2048;Tokenizer='other'})){
    $g=Get-AdaptiveRemoteGgufGeometry (New-PairPrefix 17 $alter.Rev $alter.Dim $alter.Tokenizer) $c5
    Assert-Equal ((Get-AdaptiveRemotePairEvidence $c5 $m5 $g).Key -cne $p4.Key) $true 'different source, shapes or tokenizer not equivalent'
}
$g=Get-AdaptiveRemoteGgufGeometry (New-PairPrefix 17 'https://huggingface.co/example/model' 2048 'bpe') $c5
Assert-Equal ($null -eq (Get-AdaptiveRemotePairEvidence $c5 $m5 $g)) $true 'mutable source not enough'
$m5.Descriptors[1]=@{MediaType='application/vnd.ollama.image.template';Digest=('4'*64);Bytes=100}
Assert-Equal ((Get-AdaptiveRemotePairEvidence $c5 $m5 $g5).Key -cne $p4.Key) $true 'different template not equivalent'
$full=New-PairPrefix 17 $rev 2048 'bpe'
$partial=[byte[]]$full[0..($full.Length-5)]
$g=Get-AdaptiveRemoteGgufGeometry $partial $c5
Assert-Equal ($null -eq $g.Comparison) $true 'truncated tensor directory only permits geometry'
# An external draft must remain outside the ordinary admission list.
$external=@{Digest=$manifest.Digest;SizeBytes=($prefix.Length*2);LicenseDigests=@($ld);Descriptors=@(
    @{Digest=('b'*64);Bytes=$prefix.Length;MediaType='application/vnd.ollama.image.model'},
    @{Digest=('c'*64);Bytes=$prefix.Length;MediaType='application/vnd.ollama.image.draft'})}
$candidate.SizeBytes=$external.SizeBytes
$candidate.DraftConfig=@{ModelFormat='gguf';Architecture='qwen2'}
$pref=Get-AdaptiveExternalDraftPreflight $candidate $external $prefix $prefix 16GB
Assert-Equal $pref.Status 'EXTERNAL_DRAFT_TOKENIZER_UNVERIFIED' 'no tokenizer proof from architecture alone'
Assert-Equal $pref.CanStage $false 'external preflight cannot stage'
$review=New-AdaptiveAutomaticReviews $catalog ('c'*64) ([datetime]::UtcNow.AddMinutes(5)) 16GB -ManifestFetcher {param($f,$t,$until)$external} -PrefixFetcher {param($f,$d,$until,$guard)return ,$prefix} -FreeBytes {8GB}
Assert-Equal $review.Reviews.Count 0 'external manifest not authorized by ordinary review'
Assert-Equal $review.Outcomes[0].Status 'EXTERNAL_DRAFT_TOKENIZER_UNVERIFIED' 'diagnostic preserved'
Assert-Equal $review.PrefixBytesCharged ($prefix.Length*2) 'both prefixes charged'
function New-ExternalPrefix([string]$Arch,[uint32]$Type,[string]$Token,[int]$Hidden=2048,[int[]]$Layers=@(0,1,2)){
    $stream=[IO.MemoryStream]::new();$writer=[IO.BinaryWriter]::new($stream)
    function PutText([string]$value){$raw=[Text.Encoding]::UTF8.GetBytes($value);$writer.Write([uint64]$raw.Length);$writer.Write($raw)}
    try{
        $writer.Write([uint32]0x46554747);$writer.Write([uint32]3);$writer.Write([uint64]1)
        $count=if($Arch -ceq 'eagle3'){13}else{11}
        $writer.Write([uint64]$count)
        PutText 'general.architecture';$writer.Write([uint32]8);PutText $Arch
        PutText 'tokenizer.ggml.model';$writer.Write([uint32]8);PutText 'bpe'
        PutText 'tokenizer.ggml.tokens';$writer.Write([uint32]9);$writer.Write([uint32]8);$writer.Write([uint64]2);PutText 'a';PutText $Token
        foreach($entry in @(@('general.file_type',$Type),@("$Arch.context_length",16384),@("$Arch.block_count",4),
            @("$Arch.embedding_length",2048),@("$Arch.attention.head_count",16),@("$Arch.attention.head_count_kv",4),
            @("$Arch.attention.key_length",128),@("$Arch.attention.value_length",128))){
            PutText $entry[0];$writer.Write([uint32]4);$writer.Write([uint32]$entry[1])
        }
        if($Arch -ceq 'eagle3'){
            PutText 'eagle3.target_hidden_size';$writer.Write([uint32]4);$writer.Write([uint32]$Hidden)
            PutText 'eagle3.target_layers';$writer.Write([uint32]9);$writer.Write([uint32]4);$writer.Write([uint64]$Layers.Length)
            foreach($layer in $Layers){$writer.Write([uint32]$layer)}
        }
        $writer.Flush();return ,$stream.ToArray()
    }finally{$writer.Dispose();$stream.Dispose()}
}
$target=New-ExternalPrefix 'qwen2' 15 'b'
foreach($kind in @('qwen2','eagle3')){
    $draftPrefix=New-ExternalPrefix $kind 15 'b'
    $external.Descriptors[0].Bytes=$target.Length
    $external.Descriptors[1].Bytes=$draftPrefix.Length
    $external.SizeBytes=$target.Length+$draftPrefix.Length
    $candidate.SizeBytes=$external.SizeBytes;$candidate.DraftConfig.Architecture=$kind
    $pref=Get-AdaptiveExternalDraftPreflight $candidate $external $target $draftPrefix 16GB
    Assert-Equal $pref.Status 'EXTERNAL_DRAFT_PREFLIGHT_READY_NOT_AUTHORIZED' "$kind valid metadata"
    Assert-Equal $pref.MaximumContext 16384 "$kind bounded context"
    Assert-Equal $pref.EstimatedRequiredRamBytes ($external.SizeBytes+$pref.TargetContextBufferBytes+$pref.DraftContextBufferBytes+1GB) "$kind both buffers and weights charged"
    Assert-Equal $pref.CanExecute $false "$kind no execution permission"
    Assert-Equal (Get-AdaptiveExternalDraftPreflight $candidate $external $target $draftPrefix 1GB).Status 'EXTERNAL_DRAFT_HARDWARE_INELIGIBLE' "$kind RAM gate"
}
$changed=New-ExternalPrefix 'eagle3' 15 'b' -Layers @(0,1,4)
$external.Descriptors[1].Bytes=$changed.Length
Assert-Equal (Get-AdaptiveExternalDraftPreflight $candidate $external $target $changed 16GB).Status 'EXTERNAL_DRAFT_METADATA_REQUIRED' 'invalid target layer'
$changed=New-ExternalPrefix 'eagle3' 15 'b' -Hidden 4096
$external.Descriptors[1].Bytes=$changed.Length
Assert-Equal (Get-AdaptiveExternalDraftPreflight $candidate $external $target $changed 16GB).Status 'EXTERNAL_DRAFT_METADATA_REQUIRED' 'incompatible hidden width'
$changed=New-ExternalPrefix 'eagle3' 1 'b'
$external.Descriptors[1].Bytes=$changed.Length
Assert-Equal (Get-AdaptiveExternalDraftPreflight $candidate $external $target $changed 16GB).Status 'EXTERNAL_DRAFT_WEIGHT_QUANTIZATION_BLOCKED' 'FP16 draft refused'
$changed=New-ExternalPrefix 'qwen2' 15 'different'
$external.Descriptors[1].Bytes=$changed.Length
$candidate.DraftConfig.Architecture='qwen2'
Assert-Equal (Get-AdaptiveExternalDraftPreflight $candidate $external $target $changed 16GB).Status 'EXTERNAL_DRAFT_TOKENIZER_UNVERIFIED' 'different tokenizer refused'
# Real byte files with content-derived descriptors, not arbitrary digest labels.
$target=New-ExternalPrefix 'qwen2' 15 'b'
$draftPrefix=New-ExternalPrefix 'qwen2' 12 'b'
$targetDigest=Get-AdaptiveSha256 $target;$draftDigest=Get-AdaptiveSha256 $draftPrefix
$external.Descriptors=@(@{Digest=$targetDigest;Bytes=$target.Length;MediaType='application/vnd.ollama.image.model'},
    @{Digest=$draftDigest;Bytes=$draftPrefix.Length;MediaType='application/vnd.ollama.image.draft'})
$external.SizeBytes=$target.Length+$draftPrefix.Length
$candidate.SizeBytes=$external.SizeBytes;$candidate.DraftConfig.Architecture='qwen2'
$pref=Get-AdaptiveExternalDraftPreflight $candidate $external $target $draftPrefix 16GB
$e2=Get-AdaptiveExternalDraftRungEstimate $pref 2048
$e16=Get-AdaptiveExternalDraftRungEstimate $pref 16384
Assert-Equal ($e16.RequiredRamBytes -gt $e2.RequiredRamBytes) $true 'both caches scale by rung'
Assert-Equal ($null -eq (Get-AdaptiveExternalDraftRungEstimate $pref 32768)) $true 'draft context ceiling'
Assert-Equal ($null -eq (Get-AdaptiveExternalDraftRungEstimate $pref 2048 -Cache q4_0)) $true 'no unverified cache credit'
$e4=Get-AdaptiveExternalDraftRungEstimate $pref 2048 -Cache q4_0 -VerifiedFlashAttention
Assert-Equal ($e4.BufferBytes -lt $e2.BufferBytes) $true 'verified quantized dual cache'
$root=Join-Path ([IO.Path]::GetTempPath()) ('dual-blob-'+[guid]::NewGuid())
try{
    $null=[IO.Directory]::CreateDirectory($root)
    $targetPath=Join-Path $root "sha256-$targetDigest";$draftPath=Join-Path $root "sha256-$draftDigest"
    [IO.File]::WriteAllBytes($targetPath,$target);[IO.File]::WriteAllBytes($draftPath,$draftPrefix)
    $until=[datetime]::UtcNow.AddMinutes(1)
    $pair=Get-AdaptiveVerifiedExternalDraftPair $candidate $external $pref $root 16GB $until {}
    Assert-Equal $pair.Method 'EXTERNAL_DRAFT_DUAL_BLOB_VERIFIED_V1' 'dual full blob verification'
    Assert-Equal $pair.CanExecute $false 'blob evidence not runtime authorization'
    $pref.DraftGeometry.Blocks=2
    Assert-Throws {Get-AdaptiveVerifiedExternalDraftPair $candidate $external $pref $root 16GB $until {}} 'changed draft geometry'
    $pref=Get-AdaptiveExternalDraftPreflight $candidate $external $target $draftPrefix 16GB
    $changed=[byte[]]$draftPrefix.Clone();$changed[-1]=$changed[-1] -bxor 1
    [IO.File]::WriteAllBytes($draftPath,$changed)
    Assert-Throws {Get-AdaptiveVerifiedExternalDraftPair $candidate $external $pref $root 16GB $until {}} 'tampered auxiliary weight'
    [IO.File]::WriteAllBytes($draftPath,$draftPrefix)
    Assert-Throws {Get-AdaptiveVerifiedExternalDraftPair $candidate $external $pref $root 16GB $until {throw 'guard'}} 'RAM guard honored'
}finally{if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
Write-Host 'Automatic remote review controls passed.'


# Full manifest/review contract: ordinary reviews must not admit a draft.
$target=New-ExternalPrefix 'qwen2' 15 'b'
$draftPrefix=New-ExternalPrefix 'qwen2' 12 'b'
$targetDigest=Get-AdaptiveSha256 $target;$draftDigest=Get-AdaptiveSha256 $draftPrefix
$cfg=[Text.Encoding]::UTF8.GetBytes('{"model_format":"gguf","draft":{"model_format":"gguf","architecture":"qwen2"}}')
$licenseBytes=[Text.Encoding]::UTF8.GetBytes($license)
$rawManifest=Get-AdaptiveJsonBytes @{schemaVersion=2;mediaType='application/vnd.docker.distribution.manifest.v2+json'
    config=@{digest=('sha256:'+(Get-AdaptiveSha256 $cfg));size=$cfg.Length;mediaType='application/vnd.docker.container.image.v1+json'}
    layers=@(@{digest="sha256:$targetDigest";size=$target.Length;mediaType='application/vnd.ollama.image.model'},
        @{digest="sha256:$draftDigest";size=$draftPrefix.Length;mediaType='application/vnd.ollama.image.draft'},
        @{digest=('sha256:'+(Get-AdaptiveSha256 $licenseBytes));size=$licenseBytes.Length;mediaType='application/vnd.ollama.image.license'})}
$manifest=ConvertFrom-AdaptiveRegistryManifest $rawManifest
$remote=@{Name='one:4b';Family='one';Tag='4b';Digest=$manifest.Digest;SizeBytes=$manifest.SizeBytes;Quantization='Q4_K_M'
    Status='REMOTE_REVIEW_REQUIRED';LicenseDigests=$manifest.LicenseDigests;Installed=$false;Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED'
    TextGeneration=$true;ModelFormat='gguf';DraftConfig=@{ModelFormat='gguf';Architecture='qwen2'}}
$catalog.Candidates=@($remote)
$script:prefixes=@{$targetDigest=$target;$draftDigest=$draftPrefix}
$review=New-AdaptiveAutomaticReviews $catalog ('c'*64) ([datetime]::UtcNow.AddMinutes(5)) 16GB -ManifestFetcher {param($f,$tag,$until)$manifest} -PrefixFetcher {param($f,$desc,$until,$guard)return ,$script:prefixes[$desc.Digest]} -FreeBytes {8GB}
Assert-Equal $review.Reviews.Count 1 'external review is separately generated'
$receipt=$review.Reviews[0]
Assert-Equal $receipt.Method 'BOUNDED_EXTERNAL_DRAFT_REVIEW_V1' 'distinct authorization'
Assert-Equal $review.Outcomes[0].Status 'EXTERNAL_DRAFT_STAGING_REVIEWED' 'catalog outcome'
$hw=@{TotalRamBytes=16GB;AvailableRamBytes=12GB;ModelDiskFreeBytes=100GB;ReportDiskFreeBytes=100GB}
Assert-Equal (New-AdaptiveStagingPlan $remote $rawManifest $receipt $hw $receipt.ContextBufferBytes).Status 'STAGING_ADMITTED' 'both layers admitted by exact review'
$ordinary=@{};foreach($key in $receipt.Keys){$ordinary[$key]=$receipt[$key]};$ordinary.Method='BOUNDED_AUTO_REVIEW_V1'
Assert-Equal (New-AdaptiveStagingPlan $remote $rawManifest $ordinary $hw $receipt.ContextBufferBytes).Status 'UNSUPPORTED_STAGING_MANIFEST' 'ordinary review cannot admit draft'
$receipt.ExternalDraftSha256='f'*64
Assert-Equal (New-AdaptiveStagingPlan $remote $rawManifest $receipt $hw $receipt.ContextBufferBytes).Status 'UNSUPPORTED_STAGING_MANIFEST' 'changed external receipt rejected'
$receipt.ExternalDraftSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $receipt.ExternalDraft)
$hw.AvailableRamBytes=1GB
Assert-Equal (New-AdaptiveStagingPlan $remote $rawManifest $receipt $hw $receipt.ContextBufferBytes).Status 'RAM_ADMISSION_DEFERRED' 'live RAM admission still required'
$hw.AvailableRamBytes=12GB;$remote.Quantization='Q5_K_M'
Assert-Equal (New-AdaptiveStagingPlan $remote $rawManifest $receipt $hw $receipt.ContextBufferBytes).Status 'UNSUPPORTED_STAGING_MANIFEST' 'external Q5 not authorized by Q4 review'
Write-Host 'External staging review controls passed.'

# A lower-bound RAM rejection exposes operands without fetching weights.
$ramFixture=@{Candidates=@(@{Name='fixture:large-q4_K_M';Family='fixture';Tag='large-q4_K_M';Status='REMOTE_REVIEW_REQUIRED';Digest=('a'*64);Quantization='Q4_K_M';SizeBytes=8GB})}
$ramReview=New-AdaptiveAutomaticReviews $ramFixture ('b'*64) ([datetime]::UtcNow.AddSeconds(10)) 8GB -ManifestFetcher {throw 'unexpected network request'}
Assert-Equal $ramReview.Outcomes[0].Status 'HARDWARE_INELIGIBLE' 'lower bound rejected'
Assert-Equal $ramReview.Outcomes[0].RequiredRamBytes 9GB 'exact RAM operands'
Assert-Equal $ramReview.Outcomes[0].DeficitBytes 1GB 'exact RAM deficit'
Assert-Equal $ramReview.ManifestAttempts 0 'ineligible model no network'

# Inventory can explain unknown license evidence without authorizing staging
# or assigning a restrictive exclusion by keyword.
$pointer='../../../Qwen/Qwen2-7B/LICENSE'
$pointerDigest=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($pointer))
$licenseFixture=@{LicenseTexts=@{$pointerDigest=$pointer}}
$licenseManifest=@{LicenseDigests=@($pointerDigest)}
$licenseEvidence=Get-AdaptiveLicenseInventoryEvidence $licenseFixture $licenseManifest
Assert-Equal $licenseEvidence.Layers[0].Status 'POINTER_ONLY' 'relative license reference'
Assert-Equal $licenseEvidence.ExclusionDecision 'NOT_EVALUATED' 'unknown not restrictive exclusion'
Assert-Equal $licenseEvidence.Authorization 'NOT_ESTABLISHED' 'inventory is not authorization'
Assert-Equal (Get-AdaptiveLicenseInventoryEvidence @{} @{LicenseDigests=@()}).Status 'MISSING_LAYER' 'missing layer retained'
$licenseFixture.LicenseTexts[$pointerDigest]='changed'
Assert-Equal (Get-AdaptiveLicenseInventoryEvidence $licenseFixture $licenseManifest).Layers[0].Status 'INVALID_TEXT_IDENTITY' 'tampered license evidence'

# Policy review, not legal approval: unknown and absent license layers stay
# candidates. Only owner-reviewed exact digest rules may exclude by license.
$licenseManifest.Digest='a'*64
$licenseFixture.LicenseTexts[$pointerDigest]=$pointer
$policyReceipt=Get-AdaptiveLicensePolicyDecision $licenseFixture $licenseManifest
Assert-Equal $policyReceipt.Disposition 'CANDIDATE' 'pointer-only remains candidate'
Assert-Equal $policyReceipt.Authorization 'NOT_ESTABLISHED' 'no legal permission inferred'
foreach($reason in @('PAYMENT_REQUIRED','PROHIBITS_INTENDED_USE')){
    $rules=@{$pointerDigest=$reason}
    $excluded=Get-AdaptiveLicensePolicyDecision $licenseFixture $licenseManifest -Rules $rules
    Assert-Equal $excluded.Disposition 'EXCLUDED_LICENSE' 'exact approved restriction'
    Assert-Equal $excluded.Exclusions[0].Reason $reason 'explicit reason'
}
Assert-Throws {Get-AdaptiveLicensePolicyDecision $licenseFixture $licenseManifest -Rules @{$pointerDigest='NONCOMMERCIAL_ONLY'}} 'noncommercial alone not an exclusion'
$licenseFixture.LicenseTexts[$pointerDigest]='changed'
Assert-Equal (Get-AdaptiveLicensePolicyDecision $licenseFixture $licenseManifest).Disposition 'METADATA_INTEGRITY_REQUIRED' 'corruption distinct from license exclusion'
$missingManifest=@{Digest=('e'*64);LicenseDigests=@()}
$missingPolicy=Get-AdaptiveLicensePolicyDecision @{} $missingManifest
Assert-Equal $missingPolicy.Disposition 'CANDIDATE' 'no license layer stays candidate'
$missingReview=@{ManifestDigest=$missingManifest.Digest;LicenseDigests=@();LocalUseApproved=$false;LicensePolicy=$missingPolicy
    LicensePolicySha256=(Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $missingPolicy))}
Assert-Equal (Test-AdaptiveLicenseReviewAdmission $missingManifest.Digest @() $missingReview) $true 'new policy admits unknown without legal approval'
$missingReview.LicensePolicySha256='f'*64
Assert-Equal (Test-AdaptiveLicenseReviewAdmission $missingManifest.Digest @() $missingReview) $false 'tampered policy receipt rejected'

# Actual no-license manifest: retain exact descriptors and exercise all
# automatic review/staging admission gates without network or weight loads.
$fixtureConfig=[Text.Encoding]::UTF8.GetBytes('{"model_format":"gguf"}')
$fixtureConfigDigest=Get-AdaptiveSha256 $fixtureConfig
$fixtureModelDigest=Get-AdaptiveSha256 $prefix
$noLicenseRaw=Get-AdaptiveJsonBytes @{schemaVersion=2;mediaType='application/vnd.docker.distribution.manifest.v2+json'
    config=@{digest="sha256:$fixtureConfigDigest";size=$fixtureConfig.Length;mediaType='application/vnd.docker.container.image.v1+json'}
    layers=@(@{digest="sha256:$fixtureModelDigest";size=$prefix.Length;mediaType='application/vnd.ollama.image.model'})}
$noLicenseManifest=ConvertFrom-AdaptiveRegistryManifest $noLicenseRaw
$noLicenseCandidate=@{Name='fixture:1b-q4_K_M';Family='fixture';Tag='1b-q4_K_M';Digest=$noLicenseManifest.Digest;SizeBytes=$noLicenseManifest.SizeBytes
    Quantization='Q4_K_M';ParametersB=1;Status='REMOTE_REVIEW_REQUIRED';LicenseDigests=@();Installed=$false
    Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED';TextGeneration=$true;ModelFormat='gguf'}
$noLicenseCatalog=@{Candidates=@($noLicenseCandidate);LicenseTexts=@{}}
$noLicenseReviews=New-AdaptiveAutomaticReviews $noLicenseCatalog ('c'*64) ([datetime]::UtcNow.AddMinutes(2)) 16GB -ManifestFetcher {$noLicenseManifest} -PrefixFetcher {return ,$prefix} -FreeBytes {8GB}
Assert-Equal $noLicenseReviews.Reviews.Count 1 'no license does not exclude valid candidate'
$noLicenseReview=$noLicenseReviews.Reviews[0]
Assert-Equal $noLicenseReview.LocalUseApproved $false 'legal authorization unknown'
$noLicenseReview=ConvertFrom-AdaptiveJson ([Text.Encoding]::UTF8.GetString((Get-AdaptiveJsonBytes $noLicenseReview)))
$fixtureHardware=@{TotalRamBytes=16GB;AvailableRamBytes=12GB;ModelDiskFreeBytes=100GB;ReportDiskFreeBytes=100GB}
Assert-Equal (New-AdaptiveStagingPlan $noLicenseCandidate $noLicenseRaw $noLicenseReview $fixtureHardware $noLicenseReview.ContextBufferBytes).Status 'STAGING_ADMITTED' 'no-license policy round trip and staging'
$noLicenseReview.LicensePolicy.ManifestDigest='0'*64
Assert-Equal (New-AdaptiveStagingPlan $noLicenseCandidate $noLicenseRaw $noLicenseReview $fixtureHardware $noLicenseReview.ContextBufferBytes).Status 'REMOTE_REVIEW_REQUIRED' 'changed receipt refused'

# CAT-03: multiple independent terms are retained; an exact reviewed
# restriction is sufficient, but ambiguity cannot become legal approval.
$multi=@{Digest=('a'*64);LicenseDigests=@($ld,$pointerDigest)}
$multiCatalog=@{LicenseTexts=@{$ld=$license;$pointerDigest=$pointer}}
$multiPolicy=Get-AdaptiveLicensePolicyDecision $multiCatalog $multi
Assert-Equal $multiPolicy.Inventory.Layers.Count 2 'all license layers retained'
Assert-Equal $multiPolicy.Disposition 'CANDIDATE' 'unknown alongside recognized remains candidate'
Assert-Equal $multiPolicy.Authorization 'NOT_ESTABLISHED' 'mixed terms not legal approval'
$multiBlocked=Get-AdaptiveLicensePolicyDecision $multiCatalog $multi -Rules @{$pointerDigest='PAYMENT_REQUIRED'}
Assert-Equal $multiBlocked.Disposition 'EXCLUDED_LICENSE' 'one exact reviewed restrictive layer blocks'

# CAT-05: exact variant size, not family/parameter count; no credit
# for shared iGPU memory or unverified offload.
$hw=@{TotalRamBytes=16GB;AvailableRamBytes=16GB;ModelDiskFreeBytes=100GB;ReportDiskFreeBytes=100GB;DedicatedFreeBytes=8GB;DedicatedVerified=$true;DedicatedShared=$true}
$hc=@{Name='fixture:32b-q4_K_M';Digest=('a'*64);SizeBytes=18GB;Locality='LOCAL_VERIFIED';TextGeneration=$true;Installed=$false;DedicatedOffloadVerified=$true}
$hd=Get-AdaptiveHardwareAdmission $hc $hw 1GB
Assert-Equal $hd.Status 'HARDWARE_INELIGIBLE' 'shared iGPU cannot rescue oversized weight'
Assert-Equal $hd.DedicatedCreditBytes 0 'no double count shared memory'
$hc.Name='fixture:32b-q2_K';$hc.Digest='b'*64;$hc.SizeBytes=11GB
Assert-Equal (Get-AdaptiveHardwareAdmission $hc $hw 1GB).Status 'PENDING' 'Q2 independently fits without Q4'
$hw.AvailableRamBytes=10GB
Assert-Equal (Get-AdaptiveHardwareAdmission $hc $hw 1GB).Status 'RAM_ADMISSION_DEFERRED' 'temporarily low RAM distinct from incompatible hardware'
$hw.AvailableRamBytes=16GB;$hw.DedicatedShared=$false;$hc.SizeBytes=18GB;$hc.DedicatedOffloadVerified=$false
Assert-Equal (Get-AdaptiveHardwareAdmission $hc $hw 1GB).DedicatedCreditBytes 0 'no unverified offload credit'
$hc.DedicatedOffloadVerified=$true
Assert-Equal (Get-AdaptiveHardwareAdmission $hc $hw 1GB).DedicatedCreditBytes 8GB 'only verified dedicated memory credited'
