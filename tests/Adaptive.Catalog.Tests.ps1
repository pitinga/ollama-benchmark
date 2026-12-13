#requires -Version 7.2
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../adaptive/Catalog.ps1')
$script:Checks=0
function Assert-Equal($Actual,$Expected,[string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label : expected $Expected, got $Actual" }
    $script:Checks++
}
function Assert-Throws([scriptblock]$Action,[string]$Label) {
    $threw=$false
    try { & $Action | Out-Null } catch { $threw=$true }
    Assert-Equal $threw $true $Label
}
$families = @(Get-OfficialLibraryFamilies @('/library/b','/library/a','/library/b','/library/b/tags','/library/b:latest','https://evil.invalid/library/x','http://ollama.com/library/y','/user/model','/library/z?q=1','https://ollama.com/library/c'))
Assert-Equal ($families -join ',') 'a,b,c' 'official family links only'
$tags = @(Get-OfficialLibraryTags 'a' @('/library/a:latest','/library/a:2b-q4_K_M','/library/a:latest','/library/b:latest','/library/a','/library/a:bad/path','https://evil.invalid/library/a:other'))
Assert-Equal ($tags -join ',') '2b-q4_K_M,latest' 'tags and alias retained pending digest'
$fetch = {
    param($Url,$Timeout)
    switch ($Url) {
        'https://ollama.com/library' { '/library/b'; '/library/a' }
        'https://ollama.com/library/a/tags' { '/library/a:2b'; '/library/a:latest' }
        'https://ollama.com/library/b/tags' { '/library/b:cloud' }
        default { throw 'unexpected URL' }
    }
}
$s = Get-OfficialLibraryDiscovery -FetchLinks $fetch
Assert-Equal $s.Coverage 'OBSERVED_PAGES_ONLY' 'no claim of exhaustive registry'
Assert-Equal $s.FamiliesDiscovered 2 'family count'
Assert-Equal $s.FamilyPagesParsed 2 'parsed pages'
Assert-Equal $s.TagsDiscovered 3 'tag count'
Assert-Equal $s.ThrottleLimit 1 'injected callbacks remain serial'
Assert-Equal ($s.ElapsedSeconds -ge 0) $true 'discovery elapsed telemetry'
Assert-Equal ($s.Candidates.Name -join ',') 'a:2b,a:latest,b:cloud' 'deterministic order'
Assert-Equal ($s.Candidates.Status | Select-Object -Unique) 'METADATA_REQUIRED' 'never auto-admit'
Assert-Equal ($s.Candidates.Locality | Select-Object -Unique) 'UNVERIFIED' 'locality unknown'
$partial = Get-OfficialLibraryDiscovery -FetchLinks {
    param($Url,$Timeout)
    if ($Url -eq 'https://ollama.com/library') { '/library/a'; '/library/b' }
    elseif ($Url -like '*/a/tags') { '/library/a:2b' }
    else { throw 'network failure' }
}
Assert-Equal $partial.Coverage 'PARTIAL' 'partial network failure'
Assert-Equal $partial.TagsDiscovered 1 'successful page retained'
Assert-Equal $partial.Issues[0].Reason 'TAG_PAGE_UNAVAILABLE_OR_UNPARSEABLE' 'failure reason'
$empty = Get-OfficialLibraryDiscovery -FetchLinks { '/about' }
Assert-Equal $empty.Coverage 'PARTIAL' 'unparseable library'
Assert-Equal $empty.TagsDiscovered 0 'not silently success'
$late = Get-OfficialLibraryDiscovery -Deadline ([datetime]::UtcNow.AddSeconds(-1)) -FetchLinks { throw 'must not call' }
Assert-Equal $late.Coverage 'PARTIAL' 'expired deadline'
$dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $dir
try {
    $path = Join-Path $dir 'catalog.json'
    $hash = Save-OfficialCatalogSnapshot $s $path
    $loaded = Read-OfficialCatalogSnapshot $path $hash
    Assert-Equal $loaded.TagsDiscovered 3 'snapshot reload'
    Assert-Throws { Save-OfficialCatalogSnapshot $partial $path } 'immutable snapshot'
    Add-Content -LiteralPath $path -Value 'tamper'
    Assert-Throws { Read-OfficialCatalogSnapshot $path $hash } 'tamper detected'
} finally {
    Remove-Item -LiteralPath $dir -Recurse -Force
}


# A hosting link does not establish the actual author; reject collection
# paths such as /collections/google even when the owner sounds familiar.
$sourceLinks=@(Get-OfficialLibrarySourceLinks @('https://huggingface.co/Qwen/new-model','https://huggingface.co/collections/google','https://huggingface.co/datasets/IBM/example','https://github.com/ibm-granite/new-model','https://evil.invalid/IBM/model','https://huggingface.co/Qwen/new-model?token=fixture','https://huggingface.co/Qwen/new-model'))
Assert-Equal $sourceLinks.Count 2 'direct upstream links only'
$sourceDiscovery=Get-OfficialLibraryDiscovery -CollectSourceHints -FetchLinks {
    param($Url,$Timeout)
    switch($Url){
        'https://ollama.com/library' {'/library/new-family'}
        'https://ollama.com/library/new-family/tags' {'/library/new-family:2b'}
        'https://ollama.com/library/new-family' {'https://huggingface.co/Qwen/new-model';'https://huggingface.co/collections/google'}
        default {throw 'unexpected source page'}
    }
}
Assert-Equal $sourceDiscovery.FamilySourceHints['new-family'].Status 'LINK_HINTS_ONLY' 'new family dynamically records link'
Assert-Equal $sourceDiscovery.SourceHintFamilyPagesParsed 1 'separate source page coverage'
Assert-Equal $sourceDiscovery.FamilySourceHints['new-family'].Links.Count 1 'collection not a model link'
Assert-Equal $sourceDiscovery.Candidates[0].Status 'METADATA_REQUIRED' 'link does not authorize metadata or model'

# Reproduce the exact CI overload failure with normal HTML null/relative
# href values and a partial family page. No network or relaxed URL policy.
$mixedLinks=@(Get-OfficialLibrarySourceLinks @($null,'',' ','/library/a:latest','//huggingface.co/Qwen/new-model','http://huggingface.co/Qwen/new-model','https://huggingface.co/Qwen/../new-model','https://huggingface.co/Qwen/%6eew-model','https://user@huggingface.co/Qwen/new-model','https://huggingface.co:444/Qwen/new-model','https://huggingface.co/Qwen/new-model#fragment','https://huggingface.co/Qwen/new-model'))
Assert-Equal $mixedLinks.Count 1 'null, relative, malformed and unsafe source links do not throw or pass'
Assert-Equal $mixedLinks[0] 'https://huggingface.co/Qwen/new-model' 'valid source retained'
Assert-Equal $partial.FamilySourceHints.b.Status 'SOURCE_UNKNOWN' 'failed page remains unknown'
Assert-Equal $partial.FamilySourceHints.b.FamilyPageFetched $false 'failed page not counted'
. (Join-Path $PSScriptRoot '../adaptive/Checkpoint.ps1')
. (Join-Path $PSScriptRoot '../adaptive/SourceInventory.ps1')
$fixtureRevision='a'*40
[byte[]]$metadataFixture=Get-AdaptiveJsonBytes @{id='Example/new-model';sha=$fixtureRevision;author='Example';pipeline_tag='text-generation';cardData=@{base_model=@('Meta/base');base_model_relation='finetune'};tags=@('text-generation','gguf','code');private=$false;siblings=@(@{rfilename='model-Q2_K.gguf';size=1234;lfs=@{sha256=('b'*64);size=1234}},@{rfilename='bad.gguf';size=1;lfs=@{sha256=('e'*64);size=2}})}
$cardFixture=[Text.Encoding]::UTF8.GetBytes('# Model card fixture: published repository is not proof of training authorship.')
$script:sourceRequests=[Collections.Generic.List[string]]::new()
$sourceFetcher={
    param($repo,$kind,$revision,$until)
    $script:sourceRequests.Add("$repo/$kind")
    if($repo -cne 'Example/new-model'){throw 'unexpected repository'}
    if($kind -ceq 'metadata'){return ,$metadataFixture}
    if($revision -cne $fixtureRevision){throw 'unpinned README'}
    return ,$cardFixture
}
$inventoryCatalog=@{Candidates=@(
    @{Name='family-a:2b';Digest=('d'*64);ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1234})},
    @{Name='family-a:wrong-size';Digest=('e'*64);ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1235})},
    @{Name='family-a:multi';Digest=('f'*64);ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1234},@{Digest=('c'*64);Bytes=10})});FamilySourceHints=[ordered]@{
    'family-a'=@{Links=@('https://huggingface.co/Example/new-model','https://github.com/example/model')}
    'family-b'=@{Links=@('https://huggingface.co/Example/new-model/blob/main/README.md','https://huggingface.co/Other/model')}
}}
$sourceInventory=Get-AdaptiveUpstreamSourceInventory $inventoryCatalog ('c'*64) ([datetime]::UtcNow.AddMinutes(1)) -MaximumRepositories 1 -Fetcher $sourceFetcher
Assert-Equal $sourceInventory.Repositories.Count 2 'unattempted source repository retained'
Assert-Equal $sourceInventory.UnsupportedGitHubLinks 1 'unimplemented provider visible'
Assert-Equal $sourceInventory.Repositories[0].Status 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED' 'card collected at exact revision'
Assert-Equal $sourceInventory.Repositories[0].Families.Count 2 'links deduplicated across families'
Assert-Equal $sourceInventory.Repositories[0].RepositoryOwner 'Example' 'repository namespace recorded'
Assert-Equal $sourceInventory.Repositories[0].ReportedAuthor 'Example' 'API reported author separate'
Assert-Equal ($null -eq $sourceInventory.Repositories[0].ActualDeveloper) $true 'repository owner never becomes actual developer'
Assert-Equal $sourceInventory.Repositories[0].BaseModels[0] 'Meta/base' 'base model recorded separately'
Assert-Equal $sourceInventory.Repositories[0].Specialties.Count 0 'task tags never authorize classification'
Assert-Equal ($sourceInventory.Repositories[0].DeclaredTaskHints -join ',') 'CODING_DECLARED,TEXT_GENERATION' 'declared task hints distinct from approved specialties'
Assert-Equal $sourceInventory.Repositories[0].GgufFiles.Count 1 'invalid LFS size rejected'
Assert-Equal $sourceInventory.VariantModelLayerMatches.Count 1 'only exact single layer hash and size match'
Assert-Equal $sourceInventory.VariantModelLayerMatches[0].Name 'family-a:2b' 'variant identity retained'
Assert-Equal $sourceInventory.VariantModelLayerMatches[0].MatchCount 1 'single file match'
Assert-Equal ($null -eq $sourceInventory.VariantModelLayerMatches[0].ActualDeveloper) $true 'matching weights are not authorship'
Assert-Equal $sourceInventory.VariantModelLayerMatches[0].Specialties.Count 0 'matching file cannot approve scope'
Assert-Equal $sourceInventory.Repositories[0].SourceSha256 (Get-AdaptiveSha256 $cardFixture) 'exact model-card bytes hash'
Assert-Equal $sourceInventory.Repositories[0].MetadataSha256 (Get-AdaptiveSha256 $metadataFixture) 'exact API bytes hash'
Assert-Equal ($script:sourceRequests -join ',') 'Example/new-model/metadata,Example/new-model/card' 'two bounded requests'
Assert-Equal $sourceInventory.Repositories[1].Status 'SOURCE_BUDGET_DEFERRED' 'budget deferred visible'
Assert-Equal $sourceInventory.ThrottleLimit 1 'fixture uses serial callbacks'
Assert-Equal $sourceInventory.NextRepositoryOffset 1 'next offset only advances for attempted repositories'
Assert-Equal (Get-AdaptiveSha256 ([Convert]::FromBase64String($sourceInventory.Repositories[0].ModelCardBase64))) $sourceInventory.Repositories[0].SourceSha256 'raw card preserved'
$expiredSource=Get-AdaptiveUpstreamSourceInventory $inventoryCatalog ('c'*64) ([datetime]::UtcNow.AddSeconds(-1)) -RepositoryOffset 1 -Fetcher {throw 'must not call'}
Assert-Equal $expiredSource.AttemptedRepositories 0 'expired budget does not query source'
Assert-Equal $expiredSource.NextRepositoryOffset 1 'expired budget does not skip unvisited source'
Assert-Throws {Get-AdaptiveUpstreamSourceInventory $inventoryCatalog ('c'*64) ([datetime]::UtcNow.AddMinutes(1)) -RepositoryOffset 3 -Fetcher {throw 'must not call'}} 'invalid offset refused'
$emptySources=Get-AdaptiveUpstreamSourceInventory @{FamilySourceHints=@{}} ('d'*64) ([datetime]::UtcNow.AddMinutes(1)) -Fetcher {throw 'must not call'}
Assert-Equal $emptySources.RepositoryCount 0 'empty hint inventory is valid'
Assert-Equal $emptySources.NextRepositoryOffset 0 'empty hint inventory has no next work'
$failedCard=Get-AdaptiveUpstreamSourceObservation 'Example/new-model' ([datetime]::UtcNow.AddMinutes(1)) {
    param($repo,$kind,$revision,$until)
    if($kind -ceq 'metadata'){return ,$metadataFixture};throw 'fixture card unavailable'
}
Assert-Equal $failedCard.Status 'MODEL_METADATA_ONLY_REVIEW_REQUIRED' 'metadata retained on card failure'
Assert-Equal ($null -eq $failedCard.SourceSha256) $true 'no fabricated card hash'
$wrongIdentity=Get-AdaptiveUpstreamSourceObservation 'Other/model' ([datetime]::UtcNow.AddMinutes(1)) {return ,$metadataFixture}
Assert-Equal $wrongIdentity.Status 'SOURCE_METADATA_FAILED' 'wrong returned repository refused'
$oversized=Get-AdaptiveUpstreamSourceObservation 'Example/new-model' ([datetime]::UtcNow.AddMinutes(1)) {return ,([byte[]]::new(128KB+1))}
Assert-Equal $oversized.Status 'SOURCE_METADATA_FAILED' 'oversized fixture rejected'
Assert-Throws {Get-AdaptiveHuggingFaceSourceBytes '../invalid' metadata '' ([datetime]::UtcNow.AddMinutes(1))} 'invalid repository rejected before HTTP'
Assert-Throws {Get-AdaptiveHuggingFaceSourceBytes 'Example/new-model' card 'main' ([datetime]::UtcNow.AddMinutes(1))} 'mutable card revision rejected before HTTP'
Write-Host "$script:Checks catalog and source assertions passed."

# A pinned first-party source claim is reusable for a previously unseen
# tag only when exact LFS hash/length match; no approval by family name.
. (Join-Path $PSScriptRoot '../adaptive/Policy.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Metadata.ps1')
. (Join-Path $PSScriptRoot '../adaptive/RemoteCatalog.ps1')
$claims=@([ordered]@{Repository='Example/new-model';Revision=$fixtureRevision;ActualDeveloper='IBM';BaseDeveloper='IBM';Specialties=@('GENERAL')
    Binding='EXACT_FIRST_PARTY_GGUF_V1';CardMarker='published repository is not proof of training authorship';ReviewBasis='synthetic fixture only'})
$reviewedCatalog=@{Candidates=@(
    @{Name='new-family:2b';Family='new-family';Tag='2b';Digest=('d'*64);Status='REMOTE_REVIEW_REQUIRED';ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1234})},
    @{Name='new-family:other';Family='new-family';Tag='other';Digest=('e'*64);Status='REMOTE_REVIEW_REQUIRED';ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1235})})}
$classified=Set-AdaptiveAutomaticReviewedSelection $reviewedCatalog ([datetime]::UtcNow.AddMinutes(1)) -Fetcher $sourceFetcher -Claims $claims
Assert-Equal $classified.SelectionPolicy 'REVIEWED_SOURCE_V1' 'automatic selection strict'
Assert-Equal $classified.Candidates[0].SelectionStatus 'SELECTION_CANDIDATE' 'exact file match to reviewed source'
Assert-Equal $classified.Candidates[1].SelectionStatus 'SELECTION_REVIEW_REQUIRED' 'mismatch not admitted'
Assert-Equal $classified.Candidates[0].SelectionEvidence.ActualDeveloper 'IBM' 'reviewed developer not repository owner'
Assert-Equal $classified.SourceReviewObservations[0].MatchedVariants 1 'one exact source match'
Assert-Equal $classified.SourceReviewObservations[0].ClaimApplication 'PINNED_CARD_MARKER_VERIFIED' 'source application visible'
$badClaims=@(@{}+$claims[0]);$badClaims[0].Revision='0'*40
$bad=Set-AdaptiveAutomaticReviewedSelection $reviewedCatalog ([datetime]::UtcNow.AddMinutes(1)) -Fetcher $sourceFetcher -Claims $badClaims
Assert-Equal $bad.Candidates[0].SelectionStatus 'SELECTION_REVIEW_REQUIRED' 'wrong source revision fails closed'
$seed=Get-AdaptiveKnownBootstrapReview
$seedClaims=@(Get-AdaptiveReviewedSourceClaims|Where-Object Binding -ceq 'REVIEWED_REGISTRY_BOOTSTRAP_V1')
$seedCatalog=@{Candidates=@(@{Name=$seed.Name;Family='smollm2';Tag='135m-instruct-q2_K';Digest=$seed.ManifestDigest;ConfigDigest=$seed.ConfigDigest;Status='REMOTE_REVIEW_REQUIRED'})}
$seedFetch={param($repo,$kind,$revision,$until);if($kind -cne 'card'){throw 'unexpected metadata'};return ,([Text.Encoding]::UTF8.GetBytes($seedClaims[0].CardMarker))}
$seedClass=Set-AdaptiveAutomaticReviewedSelection $seedCatalog ([datetime]::UtcNow.AddMinutes(1)) -Claims $seedClaims -Fetcher $seedFetch
Assert-Equal $seedClass.Candidates[0].SelectionStatus 'SELECTION_CANDIDATE' 'pinned bootstrap review applied'
$seedFailure=Set-AdaptiveAutomaticReviewedSelection $seedCatalog ([datetime]::UtcNow.AddMinutes(1)) -Claims $seedClaims -Fetcher {throw 'fixture offline'}
Assert-Equal $seedFailure.Candidates[0].SelectionStatus 'SELECTION_REVIEW_REQUIRED' 'source failure never falls back to legacy'
$seedCatalog.Candidates[0].ConfigDigest='0'*64
$changedSeed=Set-AdaptiveAutomaticReviewedSelection $seedCatalog ([datetime]::UtcNow.AddMinutes(1)) -Claims $seedClaims -Fetcher {throw 'must not fetch'}
Assert-Equal $changedSeed.Candidates[0].SelectionStatus 'SELECTION_REVIEW_REQUIRED' 'changed config invalidates bootstrap'
Write-Host 'Reviewed source binding controls passed.'


# Dynamic discovery regression: a new family with no naming hint is
# eligible only by an exact verified first-party file and card.
[byte[]]$qwenMeta=Get-AdaptiveJsonBytes @{id='Qwen/Unseen-GGUF';sha=$fixtureRevision;author='Qwen';pipeline_tag='text-generation'
    cardData=@{base_model='Qwen/Unseen';base_model_relation='quantized'};private=$false
    siblings=@(@{rfilename='unseen-Q4_K_M.gguf';size=1234;lfs=@{sha256=('b'*64);size=1234}})}
[byte[]]$qwenCard=[Text.Encoding]::UTF8.GetBytes((@('# Unseen','Built upon extensive training, this model supports general-purpose dialogue, code generation and reasoning.','https://github.com/QwenLM/Unseen','https://qwenlm.github.io/blog/unseen/') -join [char]10))
$dynamicFetcher={
    param($repo,$kind,$revision,$until)
    if($kind -ceq 'listing'){
        $list=if($repo -ceq 'Qwen'){'[{"id":"Qwen/Unseen-GGUF"},{"id":"Fake/Unseen-GGUF"},{"id":"Qwen/Unseen-GGUF"}]'}else{'[]'}
        return ,([Text.Encoding]::UTF8.GetBytes($list))
    }
    if($repo -cne 'Qwen/Unseen-GGUF'){throw 'unexpected fixture repository'}
    if($kind -ceq 'metadata'){return ,$qwenMeta}
    if($revision -cne $fixtureRevision){throw 'unpinned card'}
    return ,$qwenCard
}
$dynamicCatalog=@{Candidates=@(
    @{Name='unknown-family:4b';Family='unknown-family';Tag='4b';Digest=('d'*64);Status='REMOTE_REVIEW_REQUIRED';ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1234})},
    @{Name='unknown-family:latest';Family='unknown-family';Tag='latest';Digest=('d'*64);Status='REMOTE_REVIEW_REQUIRED';ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1234})},
    @{Name='qwen-looking:4b';Family='qwen-looking';Tag='4b';Digest=('e'*64);Status='REMOTE_REVIEW_REQUIRED';ModelWeightDescriptors=@(@{Digest=('c'*64);Bytes=1234})},
    @{Name='unknown-family:wrong-size';Family='unknown-family';Tag='wrong-size';Digest=('f'*64);Status='REMOTE_REVIEW_REQUIRED';ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1235})},
    @{Name='unknown-family:other-quant';Family='unknown-family';Tag='other-quant';Digest=('9'*64);Status='EXCLUDED_WEIGHT_QUANTIZATION';ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1234})}
);FamilySourceHints=@{}}
$selected=Set-AdaptiveAutomaticReviewedSelection $dynamicCatalog ([datetime]::UtcNow.AddMinutes(1)) -Claims @() -Fetcher $dynamicFetcher -EnablePublisherDiscovery
Assert-Equal $selected.SourcePublisherDiscovery.Publishers.Count 15 'all approved namespaces queried'
Assert-Equal $selected.SourcePublisherDiscovery.RepositoryCount 1 'foreign and duplicate listing entries not admitted'
Assert-Equal $selected.SourcePublisherDiscovery.RuleVerifiedRepositories 1 'explicit Qwen rule verified'
Assert-Equal $selected.SourcePublisherDiscovery.ExactMatchedVariants 3 'exact hash and size bind every alias'
Assert-Equal $selected.Candidates.Count 5 'all discovered variants retained'
Assert-Equal $selected.Candidates[0].SelectionStatus 'SELECTION_CANDIDATE' 'unseen family exact first-party match'
Assert-Equal $selected.Candidates[1].SelectionStatus 'SELECTION_CANDIDATE' 'alias independently bound'
Assert-Equal $selected.Candidates[2].SelectionStatus 'SELECTION_REVIEW_REQUIRED' 'name alone cannot admit'
Assert-Equal $selected.Candidates[3].SelectionStatus 'SELECTION_REVIEW_REQUIRED' 'weight size mismatch cannot admit'
Assert-Equal $selected.Candidates[4].Status 'EXCLUDED_WEIGHT_QUANTIZATION' 'technical status unchanged'
Assert-Equal $selected.Candidates[0].SelectionEvidence.SourceReviewed $false 'automated rule not human review'
Assert-Equal ($selected.Candidates[0].SelectionEvidence.Specialties -join ',') 'CODING,GENERAL,REASONING' 'multi-label scope'
Assert-Equal (Get-AdaptiveModelSelectionDecision $selected.Candidates[0]).Confidence 'FIRST_PARTY_CARD_RULE_AND_EXACT_WEIGHT' 'rule provenance distinct'
$wrongReceipt=@{}+$selected.Candidates[0].SelectionEvidence;$wrongReceipt.ModelBytes=1235
$wrongCandidate=@{}+$selected.Candidates[0];$wrongCandidate.SelectionEvidence=$wrongReceipt
$wrongCandidate.SelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $wrongReceipt)
Assert-Equal (Get-AdaptiveModelSelectionDecision $wrongCandidate).Status 'SELECTION_REVIEW_REQUIRED' 'tampered exact binding rejected'
Assert-AdaptiveRuleSourceCatalogEvidence $selected
$savedEvidence=$selected.SourceReviewObservations
$selected.SourceReviewObservations=@()
Assert-Throws {Assert-AdaptiveRuleSourceCatalogEvidence $selected} 'rule receipt cannot survive missing raw evidence'
$selected.SourceReviewObservations=$savedEvidence
$observation=$selected.SourceReviewObservations[0]
$crossBase=@{}+$observation;$crossBase.BaseModels=@('Other/model')
Assert-Equal (Get-AdaptiveFirstPartyCardRule $crossBase).Status 'SOURCE_RULE_REVIEW_REQUIRED' 'external base not automatically inherited'
$derivative=@{}+$observation;$derivative.BaseModelRelation='finetune'
Assert-Equal (Get-AdaptiveFirstPartyCardRule $derivative).Status 'SOURCE_RULE_REVIEW_REQUIRED' 'unreviewed fine-tune deferred'
$fakeOwner=@{}+$observation;$fakeOwner.ReportedAuthor='Other'
Assert-Equal (Get-AdaptiveFirstPartyCardRule $fakeOwner).Status 'SOURCE_RULE_REVIEW_REQUIRED' 'publisher alone insufficient'
$noScope=@{}+$observation;[byte[]]$unknownCard=[Text.Encoding]::UTF8.GetBytes('# text-generation only')
$noScope.ModelCardBase64=[Convert]::ToBase64String($unknownCard);$noScope.SourceSha256=Get-AdaptiveSha256 $unknownCard
Assert-Equal (Get-AdaptiveFirstPartyCardRule $noScope).Status 'SOURCE_RULE_REVIEW_REQUIRED' 'generic pipeline is not scope proof'
$badHash=@{}+$observation;$badHash.SourceSha256='0'*64
Assert-Equal (Get-AdaptiveFirstPartyCardRule $badHash).Status 'SOURCE_RULE_REVIEW_REQUIRED' 'changed card rejected'
# Independent synthetic explicit-authorship fixtures for specialist and
# multimodal intended uses; reparse raw metadata/card at their revision.
foreach($case in @(
    @{Pipeline='feature-extraction';Use='embeddings';Expected='EMBEDDING'},
    @{Pipeline='image-text-to-text';Use='general-purpose coding and image understanding';Expected='CODING,GENERAL,VISION'}
)){
    [byte[]]$genericMeta=Get-AdaptiveJsonBytes @{id='ibm-granite/New-GGUF';sha=$fixtureRevision;author='ibm-granite';pipeline_tag=$case.Pipeline;private=$false
        siblings=@(@{rfilename='model.gguf';size=1234;lfs=@{sha256=('b'*64);size=1234}})}
    [byte[]]$genericCard=[Text.Encoding]::UTF8.GetBytes((@('Developed by: IBM',('Intended use: '+$case.Use)) -join [char]10))
    $generic=Get-AdaptiveUpstreamSourceObservation 'ibm-granite/New-GGUF' ([datetime]::UtcNow.AddMinutes(1)) {
        param($repo,$kind,$revision,$until)
        if($kind -ceq 'metadata'){return ,$genericMeta};return ,$genericCard
    }
    Assert-Equal ((Get-AdaptiveFirstPartyCardRule $generic).Specialties -join ',') $case.Expected 'explicit specialist or multi-label rule'
}
Write-Host 'Dynamic publisher discovery and exact first-party source rule controls passed.'


# CAT-02 conversion chain regression (synthetic cards based on observed
# publisher templates). Neither name nor conversion metadata alone admits.
$originalRepo='ibm-granite/unseen'
$convertedRepo="$originalRepo-GGUF"
[byte[]]$convertedMeta=Get-AdaptiveJsonBytes @{id=$convertedRepo;sha=$fixtureRevision;author='ibm-granite';private=$false
    cardData=@{base_model=@($originalRepo)};siblings=@(@{rfilename='model.gguf';size=1234;lfs=@{sha256=('b'*64);size=1234}})}
[byte[]]$convertedCard=[Text.Encoding]::UTF8.GetBytes((@('Converted publication','This repository contains models that have been converted to the GGUF format with various quantizations from an IBM Granite base model.','Please reference the base model''s full model card here:',"https://huggingface.co/$originalRepo") -join [char]10))
[byte[]]$originalMeta=Get-AdaptiveJsonBytes @{id=$originalRepo;sha=('c'*40);author='ibm-granite';private=$false;pipeline_tag='text-generation'}
[byte[]]$originalCard=[Text.Encoding]::UTF8.GetBytes((@('| Developers | Granite Team, IBM |','| Best For | Reasoning, Code Generation, Tool Calling, Multilingual Dialog |','The models are developed by IBM.') -join [char]10))
$chainFetcher={
    param($repo,$kind,$revision,$until)
    if($kind -ceq 'listing'){
        if($repo -ceq 'ibm-granite'){return ,([Text.Encoding]::UTF8.GetBytes('[{"id":"ibm-granite/unseen-GGUF"}]'))}
        return ,([Text.Encoding]::UTF8.GetBytes('[]'))
    }
    if($repo -ceq $convertedRepo){if($kind -ceq 'metadata'){return ,$convertedMeta};return ,$convertedCard}
    if($repo -ceq $originalRepo){if($kind -ceq 'metadata'){return ,$originalMeta};return ,$originalCard}
    throw 'unexpected source'
}
$chainCatalog=@{Candidates=@(
    @{Name='new-model:4b';Family='new-model';Tag='4b';Digest=('d'*64);Status='REMOTE_REVIEW_REQUIRED';ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1234})},
    @{Name='new-model:other';Family='new-model';Tag='other';Digest=('e'*64);Status='REMOTE_REVIEW_REQUIRED';ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1235})}
);FamilySourceHints=@{}}
$chain=Set-AdaptiveAutomaticReviewedSelection $chainCatalog ([datetime]::UtcNow.AddMinutes(1)) -Claims @() -Fetcher $chainFetcher -EnablePublisherDiscovery
Assert-Equal $chain.SourcePublisherDiscovery.OriginalCardsAttempted 1 'one original card requested for exact conversion'
Assert-Equal $chain.Candidates[0].SelectionStatus 'SELECTION_CANDIDATE' 'exact conversion plus original explicit scope'
Assert-Equal $chain.Candidates[0].SelectionEvidence.SourceRuleId 'IBM_CONVERSION_BASE_CARD_V1' 'distinct conversion rule'
Assert-Equal $chain.Candidates[0].SelectionEvidence.BaseSourceSha256 (Get-AdaptiveSha256 $originalCard) 'original source hash retained'
Assert-Equal $chain.Candidates[1].SelectionStatus 'SELECTION_REVIEW_REQUIRED' 'conversion cannot waive weight size'
Assert-AdaptiveRuleSourceCatalogEvidence $chain
$chainSource=$chain.SourceReviewObservations[0];$originalSaved=$chainSource.BaseSourceObservation
$chainSource.BaseSourceObservation=$null
Assert-Equal (Get-AdaptiveFirstPartyCardRule $chainSource).Status 'SOURCE_RULE_REVIEW_REQUIRED' 'missing original card fails closed'
Assert-Throws {Assert-AdaptiveRuleSourceCatalogEvidence $chain} 'missing original evidence invalidates saved receipt'
$chainSource.BaseSourceObservation=$originalSaved
$originalSaved.SourceSha256='0'*64
Assert-Throws {Assert-AdaptiveRuleSourceCatalogEvidence $chain} 'changed original card invalidates receipt'
Write-Host 'First-party conversion chain controls passed.'

# Direct Qwen embedding model: explicit narrow task must not inherit
# the general/coding specialty of its foundational model.
[byte[]]$embeddingMeta=Get-AdaptiveJsonBytes @{id='Qwen/New-Embedding-GGUF';sha=$fixtureRevision;author='Qwen';private=$false;cardData=@{base_model='Qwen/New-Base'}
    siblings=@(@{rfilename='model.gguf';size=1234;lfs=@{sha256=('b'*64);size=1234}})}
[byte[]]$embeddingCard=[Text.Encoding]::UTF8.GetBytes((@('A proprietary model of the Qwen family, specifically designed for text embedding and ranking tasks.','- Model Type: Text Embedding','https://github.com/QwenLM/New','https://qwenlm.github.io/blog/new') -join [char]10))
$embedding=Get-AdaptiveUpstreamSourceObservation 'Qwen/New-Embedding-GGUF' ([datetime]::UtcNow.AddMinutes(1)) {
    param($repo,$kind,$revision,$until)
    if($kind -ceq 'metadata'){return ,$embeddingMeta};return ,$embeddingCard
}
Assert-Equal ((Get-AdaptiveFirstPartyCardRule $embedding).Specialties -join ',') 'EMBEDDING' 'Qwen embedding specialist not general or coding'
Write-Host 'Qwen specialist scope controls passed.'


# Historical source lookup is metadata only; previous revision must be
# pinned, and exact matching bytes and same card rule remain necessary.
[byte[]]$currentMeta=Get-AdaptiveJsonBytes @{id='Qwen/Unseen-GGUF';sha=$fixtureRevision;author='Qwen';pipeline_tag='text-generation'
    cardData=@{base_model='Qwen/Unseen';base_model_relation='quantized'};private=$false
    siblings=@(@{rfilename='model.gguf';size=1235;lfs=@{sha256=('c'*64);size=1235}})}
$olderRevision='e'*40
[byte[]]$olderMeta=Get-AdaptiveJsonBytes @{id='Qwen/Unseen-GGUF';sha=$olderRevision;author='Qwen';pipeline_tag='text-generation'
    cardData=@{base_model='Qwen/Unseen';base_model_relation='quantized'};private=$false
    siblings=@(@{rfilename='model.gguf';size=1234;lfs=@{sha256=('b'*64);size=1234}})}
$historicalFetcher={
    param($repo,$kind,$revision,$until)
    if($kind -ceq 'listing'){
        if($repo -ceq 'Qwen'){return ,([Text.Encoding]::UTF8.GetBytes('[{"id":"Qwen/Unseen-GGUF"}]'))}
        return ,([Text.Encoding]::UTF8.GetBytes('[]'))
    }
    if($repo -cne 'Qwen/Unseen-GGUF'){throw 'unexpected repo'}
    if($kind -ceq 'history'){
        if($revision -cne $fixtureRevision){throw 'history not anchored'}
        [byte[]]$historyFixture=Get-AdaptiveJsonBytes @(@{id=$fixtureRevision},@{id=$olderRevision})
        return ,$historyFixture
    }
    if($kind -ceq 'metadata'){
        if($revision -ceq $olderRevision){return ,$olderMeta}
        if(!$revision){return ,$currentMeta}
        throw 'unexpected metadata revision'
    }
    return ,$qwenCard
}
$historyCatalog=@{Candidates=@(
    @{Name='qwen-unseen:4b';Family='qwen-unseen';Tag='4b';Digest=('d'*64);Status='REMOTE_REVIEW_REQUIRED';ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1234})}
);FamilySourceHints=@{}}
$historySelection=Set-AdaptiveAutomaticReviewedSelection $historyCatalog ([datetime]::UtcNow.AddMinutes(1)) -Claims @() -Fetcher $historicalFetcher -EnablePublisherDiscovery -EnableHistoricalSources
Assert-Equal $historySelection.SourcePublisherDiscovery.HistoricalSearch.RetainedExactMatchObservations 1 'exact historical source retained'
Assert-Equal $historySelection.Candidates[0].SelectionStatus 'SELECTION_CANDIDATE' 'exact older publication eligible'
Assert-Equal $historySelection.Candidates[0].SelectionEvidence.SourceCommit $olderRevision 'receipt pins older publication not current'
Assert-AdaptiveRuleSourceCatalogEvidence $historySelection
Write-Host 'Bounded historical Qwen source controls passed.'


# CAT-02 scoped pagination and cumulative retry.
$pageOne=Get-AdaptivePublisherPageUrl 'Qwen' ''
$pageTwo=$pageOne+'&cursor=fixture-next'
Assert-Equal ([uri](Get-AdaptivePublisherPageUrl 'Qwen' $pageTwo)).Host 'huggingface.co' 'same scoped cursor accepted'
Assert-Throws {Get-AdaptivePublisherPageUrl 'Qwen' ($pageTwo -replace 'huggingface.co','example.invalid')} 'external cursor rejected'
Assert-Throws {Get-AdaptivePublisherPageUrl 'Qwen' ($pageTwo -replace 'author=Qwen','author=Other')} 'cross-publisher cursor rejected'
Assert-Throws {Get-AdaptivePublisherPageUrl 'Qwen' ($pageTwo+'&author=Qwen')} 'duplicate query rejected'
$script:pageCalls=0
$pagedFetcher={
    param($repo,$kind,$revision,$until)
    if($kind -ceq 'listing-page'){
        if($repo -cne 'Qwen'){return @{Bytes=[Text.Encoding]::UTF8.GetBytes('[]');NextPage=$null}}
        $script:pageCalls++
        if(!$revision){return @{Bytes=[Text.Encoding]::UTF8.GetBytes('[{"id":"Qwen/Unseen-GGUF"}]');NextPage=$pageTwo}}
        if($revision -cne (Get-AdaptivePublisherPageUrl 'Qwen' $pageTwo)){throw 'unexpected next cursor'}
        return @{Bytes=[Text.Encoding]::UTF8.GetBytes('[{"id":"Qwen/Unseen-GGUF"},{"id":"Qwen/Other-GGUF"}]');NextPage=$null}
    }
    if($repo -ceq 'Qwen/Other-GGUF'){throw 'fixture metadata unavailable'}
    [byte[]]$fixture=& $dynamicFetcher $repo $kind $revision $until
    return ,$fixture
}
$firstPaged=Set-AdaptiveAutomaticReviewedSelection $dynamicCatalog ([datetime]::UtcNow.AddMinutes(1)) -Claims @() -Fetcher $pagedFetcher -EnablePublisherDiscovery -EnablePagination -MaximumDynamicRepositories 1
$priorPaged=ConvertFrom-AdaptiveJson ([Text.Encoding]::UTF8.GetString([byte[]](Get-AdaptiveJsonBytes $firstPaged)))
Assert-Equal $priorPaged.SourcePublisherDiscovery.CompletedRepositoryCount 1 'first card completed'
Assert-Equal ($priorPaged.SourcePublisherDiscovery.Publishers|Where-Object Publisher -ceq 'Qwen').PaginationComplete $false 'first cursor retained'
$nextPaged=Set-AdaptiveAutomaticReviewedSelection $dynamicCatalog ([datetime]::UtcNow.AddMinutes(1)) -Claims @() -Fetcher $pagedFetcher -EnablePublisherDiscovery -EnablePagination -PreviousSelection $priorPaged -MaximumDynamicRepositories 1
Assert-Equal $script:pageCalls 2 'next page requested exactly once'
Assert-Equal ($nextPaged.SourcePublisherDiscovery.RequestedRepositories -join ',') 'Qwen/Other-GGUF' 'completed repository not requested again'
Assert-Equal ($nextPaged.SourcePublisherDiscovery.DeferredRepositories -join ',') 'Qwen/Other-GGUF' 'failed repository remains pending'
Assert-Equal ($nextPaged.SourcePublisherDiscovery.Publishers|Where-Object Publisher -ceq 'Qwen').PaginationComplete $true 'last page recognized'
Assert-Equal ($nextPaged.SourcePublisherDiscovery.Publishers|Where-Object Publisher -ceq 'Qwen').PageReceipts.Count 2 'both page receipts retained'
Assert-Equal $nextPaged.Candidates[0].SelectionStatus 'SELECTION_CANDIDATE' 'prior exact selection preserved'
Assert-AdaptiveRuleSourceCatalogEvidence $nextPaged
Write-Host 'Cumulative publisher pagination controls passed.'

# Document parsing does not accept a mere name mention, custom create
# command or mutable URL. Test fixture hash is explicitly computed, not
# substituted for the pinned production document. The live CI exercises
# the actual immutable Git blobs and registry manifest readback.
$docFixture=@{}+(Get-AdaptiveRegistryPublicationDocuments|Where-Object Id -ceq 'QWEN3_OLLAMA_DOCUMENTATION')
$fixtureText=@('# Qwen3','We are making the weights of Qwen3 available to the public','general-purpose chat','https://huggingface.co/Qwen','### Ollama','ollama run future:1b','ollama create future:2b','mention future:3b','### Other','ollama run future:4b') -join [char]10
[byte[]]$docBytes=[Text.Encoding]::UTF8.GetBytes($fixtureText)
$docFixture.GitBlob=Get-AdaptiveGitBlobIdentity $docBytes
Assert-Equal ((Get-AdaptiveDocumentedRegistryTags $docFixture $docBytes) -join ',') 'future:1b' 'only exact documented command'
Assert-Throws {Get-AdaptiveDocumentedRegistryTags $docFixture ([Text.Encoding]::UTF8.GetBytes($fixtureText+'x'))} 'changed document refused'
Assert-Equal (Get-AdaptiveGitBlobIdentity ([byte[]]@())) 'e69de29bb2d1d6434b8b29ae775ad8c2e48c5391' 'git blob framing'
$docCandidate=@{Name='future:1b';Family='future';Digest=('d'*64);ConfigDigest=('c'*64);ConfigModelFamily='qwen3';ModelFormat='gguf';ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1234})}
$knownDoc=Get-AdaptiveRegistryPublicationDocuments|Where-Object Id -ceq 'QWEN3_OLLAMA_DOCUMENTATION'
$docReceipt=@{Method='PUBLISHER_DOCUMENTED_REGISTRY_V1';Name=$docCandidate.Name;ManifestDigest=$docCandidate.Digest;ActualDeveloper='Alibaba / Qwen';BaseDeveloper='Alibaba / Qwen';Distributor='Ollama'
    Specialties=@($knownDoc.Specialties);SourceRevision="https://github.com/$($knownDoc.Repository)/blob/$($knownDoc.Revision)/$($knownDoc.Path)";SourceSha256=('a'*64);SourceReviewed=$true
    PublicationDocumentId=$knownDoc.Id;PublicationGitBlob=$knownDoc.GitBlob;DocumentedTag='future:1b';RegistryConfigDigest=$docCandidate.ConfigDigest;ModelBlobDigest=('b'*64);ModelBytes=1234}
Assert-Equal (Test-AdaptiveDocumentedRegistryReceipt $docCandidate $docReceipt) $true 'structural receipt'
$docCandidate.SelectionEvidence=$docReceipt;$docCandidate.SelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $docReceipt)
$docCandidate.SelectionStatus='SELECTION_CANDIDATE'
Assert-Equal (Get-AdaptiveModelSelectionDecision $docCandidate).Confidence 'PUBLISHER_DOCUMENTED_OLLAMA_DISTRIBUTION' 'separate confidence'
Assert-Throws {Assert-AdaptiveDocumentedRegistryEvidence @{Candidates=@($docCandidate)}} 'structural receipt not sufficient without raw publication and manifest evidence'
$docReceipt.ModelBlobDigest='0'*64
Assert-Equal (Test-AdaptiveDocumentedRegistryReceipt $docCandidate $docReceipt) $false 'wrong weight digest rejected'
$docReceipt.ModelBlobDigest='b'*64;$docReceipt.RegistryConfigDigest='0'*64
Assert-Equal (Test-AdaptiveDocumentedRegistryReceipt $docCandidate $docReceipt) $false 'wrong config digest rejected'
# Explicitly documented model size + exact observed official registry
# variant, never a third-party name or upstream tensor equivalence.
$variantDoc=Get-AdaptiveRegistryPublicationDocuments|Where-Object Id -ceq 'QWEN25_OLLAMA_DOCUMENTATION'
$variantCandidate=@{Name='qwen2.5:0.5b-instruct-q2_K';Family='qwen2.5';Tag='0.5b-instruct-q2_K';Quantization='Q2_K';ParametersB=0.5;Digest=('d'*64);ConfigDigest=('c'*64);ConfigModelFamily='qwen2';ModelFormat='gguf';MetadataSource='official-manifest-and-config-v1';RegistryManifestUrl='https://registry.ollama.ai/v2/library/qwen2.5/manifests/0.5b-instruct-q2_K';Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED';Status='REMOTE_REVIEW_REQUIRED';ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=1234})}
Assert-Equal (Get-AdaptiveDocumentedVariantParent $variantDoc $variantCandidate) 'qwen2.5:0.5b' 'official instruct variant parent'
$variantReceipt=@{Method='PUBLISHER_DOCUMENTED_REGISTRY_V1';Name=$variantCandidate.Name;ManifestDigest=$variantCandidate.Digest;ActualDeveloper='Alibaba / Qwen';BaseDeveloper='Alibaba / Qwen';Distributor='Ollama'
    Specialties=@($variantDoc.Specialties);SourceRevision="https://github.com/$($variantDoc.Repository)/blob/$($variantDoc.Revision)/$($variantDoc.Path)";SourceSha256=('a'*64);SourceReviewed=$true
    PublicationDocumentId=$variantDoc.Id;PublicationGitBlob=$variantDoc.GitBlob;DocumentedTag=$variantCandidate.Name;PublisherTag='qwen2.5:0.5b';PublicationScope='OFFICIAL_LIBRARY_QUANTIZED_DISTRIBUTION_V1';RegistryConfigDigest=$variantCandidate.ConfigDigest;ModelBlobDigest=('b'*64);ModelBytes=1234}
Assert-Equal (Test-AdaptiveDocumentedRegistryReceipt $variantCandidate $variantReceipt) $true 'exact distribution structural binding'
foreach($field in @('PublisherTag','ModelBlobDigest','RegistryConfigDigest','PublicationScope')){
    $bad=@{}+$variantReceipt;$bad[$field]='invalid'
    Assert-Equal (Test-AdaptiveDocumentedRegistryReceipt $variantCandidate $bad) $false "reject changed $field"
}
foreach($field in @('RegistryManifestUrl','ConfigModelFamily','Quantization','MetadataSource','Locality','Name')){
    $bad=@{}+$variantCandidate;$bad[$field]='invalid'
    Assert-Equal (Test-AdaptiveDocumentedRegistryReceipt $bad $variantReceipt) $false "reject changed $field"
}
$variantCandidate.SelectionEvidence=$variantReceipt;$variantCandidate.SelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $variantReceipt);$variantCandidate.SelectionStatus='SELECTION_CANDIDATE'
Assert-Throws {Assert-AdaptiveDocumentedRegistryEvidence @{Candidates=@($variantCandidate)}} 'raw registry and document evidence mandatory for variant'
$variantReview=@{ManifestDigest=$variantCandidate.Digest;GeometryVerified=$true;Geometry=@{Architecture='qwen2';MemoryGeometry=@{}}}
$variantBranch=Get-AdaptiveDocumentedComparableBranch $variantCandidate $variantReview
Assert-Equal $variantBranch.Release '2.5' 'documented quantized parent supplies release'
Assert-Equal $variantBranch.ModelKind 'dense' 'independently reviewed dense geometry'
$invalidVariantReview=@{}+$variantReview
$invalidVariantReview.Geometry=@{Architecture='qwen2';MemoryGeometry=@{ExpertGeometry=@{Experts=8}}}
Assert-Equal ($null -eq (Get-AdaptiveDocumentedComparableBranch $variantCandidate $invalidVariantReview)) $true 'expert geometry cannot inherit dense branch'
foreach($field in @('ManifestDigest','Name','SourceSha256','Method')){
    $bad=@{}+$variantReceipt;$bad[$field]='invalid'
    Assert-Equal (Test-AdaptiveDocumentedRegistryReceipt $variantCandidate $bad) $false "reject altered receipt identity $field"
}
Write-Host 'Publisher-document evidence controls passed.'

# Owner-approved temporary rules: all residual repositories, case-insensitive.
$repoFixtures=@('google/codegemma-2b-GGUF','google/codegemma-7b-GGUF','google/codegemma-7b-it-GGUF','google/codegemma-1.1-2b-GGUF','google/codegemma-1.1-7b-it-GGUF',
    'google/gemma-2b','google/gemma-2b-it','google/gemma-2b-GGUF','google/gemma-2b-it-GGUF','google/gemma-7b','google/gemma-7b-it','google/gemma-7b-GGUF','google/gemma-7b-it-GGUF',
    'google/gemma-1.1-2b-it-GGUF','google/gemma-1.1-7b-it-GGUF','google/gemma-2-2b-GGUF','google/gemma-2-2b-it-GGUF',
    'google/gemma-3-1b-it-qat-q4_0-gguf','google/gemma-3-4b-it-qat-q4_0-gguf','google/gemma-3-12b-it-qat-q4_0-gguf','google/gemma-3-27b-it-qat-q4_0-gguf',
    'google/gemma-3-1b-pt-qat-q4_0-gguf','google/gemma-3-4b-pt-qat-q4_0-gguf','google/gemma-3-12b-pt-qat-q4_0-gguf','google/gemma-3-27b-pt-qat-q4_0-gguf',
    'google/medgemma-2-26B-A4B-it','google/medgemma-2-E4B-it','ibm-granite/granite-docling-258M-GGUF','ibm-granite/granite-vision-3.3-2b-chart2csv-preview-GGUF',
    'Qwen/Qwen2.5-72B-Instruct-GGUF','meta-llama/Llama-Guard-3-8B','mistralai/mathstral-7B-v0.1','nvidia/Llama-3.1-Nemotron-70B-Reward','databricks/dbrx-instruct','allenai/olmOCR-7B-0225-preview-GGUF')
$decisions=@(foreach($repo in $repoFixtures){Get-AdaptiveV38RepositoryNameDecision ($repo.ToUpperInvariant())})
Assert-Equal $decisions.Count 35 'all residual repos resolve regardless of case'
Assert-Equal @($decisions|Where-Object Status -ceq 'EXCLUDED_SPECIALTY').Count 8 'specialists still excluded'
Assert-Equal ($null -eq (Get-AdaptiveV38RepositoryNameDecision 'thirdparty/google-gemma-2b')) $true 'publisher spoof rejected'
Assert-Equal ($null -eq (Get-AdaptiveV38RepositoryNameDecision 'google/embeddinggemma-2b')) $true 'unrelated family not included'
$temporary=@{Name='gemma:2b-instruct-q4_K_M';Family='gemma';Tag='2b-instruct-q4_K_M';Digest=('a'*64);ConfigDigest=('b'*64);MetadataSource='official-manifest-and-config-v1';ConfigModelFamily='gemma';ModelFormat='gguf';Status='REMOTE_REVIEW_REQUIRED'}
$temporary.SelectionEvidence=Get-AdaptiveV38ModelNameReceipt $temporary
$temporary.SelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $temporary.SelectionEvidence)
Assert-Equal (Get-AdaptiveModelSelectionDecision $temporary).Status 'SELECTION_CANDIDATE' 'temporary rule admits only to technical review'
Assert-Equal (Get-AdaptiveModelSelectionDecision $temporary).Confidence 'TEMPORARY_NAME_ONLY_NOT_WEIGHT_PROOF' 'distinct confidence'
$temporary.ConfigDigest='c'*64
Assert-Equal (Get-AdaptiveModelSelectionDecision $temporary).Status 'SELECTION_REVIEW_REQUIRED' 'changed config rejected'
$temporary.ConfigDigest='b'*64;$temporary.SelectionEvidence.ActualDeveloper='Meta'
$temporary.SelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $temporary.SelectionEvidence)
Assert-Equal (Get-AdaptiveModelSelectionDecision $temporary).Status 'SELECTION_REVIEW_REQUIRED' 'forged developer rejected even with recomputed hash'
Write-Host 'V3.8 temporary name controls passed.'

# Regression for the real automatic publisher batch (not the separate
# source inventory): a discovered Q2 tag schedules its official repository
# first even if publisher listings omit it. Missing metadata is not trust.
$hintCatalog=@{Candidates=@(
    @{Name='qwen2.5:0.5b-instruct-q2_K';Family='qwen2.5';Tag='0.5b-instruct-q2_K';Status='REMOTE_REVIEW_REQUIRED';SizeBytes=340MB;Digest=('a'*64);ModelWeightDescriptors=@(@{Digest=('b'*64);Bytes=340MB})},
    @{Name='qwen2.5-coder:0.5b-instruct-q2_K';Family='qwen2.5-coder';Tag='0.5b-instruct-q2_K';Status='REMOTE_REVIEW_REQUIRED';SizeBytes=341MB;Digest=('c'*64);ModelWeightDescriptors=@(@{Digest=('d'*64);Bytes=341MB})}
);FamilySourceHints=@{}}
$hintFetcher={param($repo,$kind,$revision,$until)
    if($kind -ceq 'listing'){return ,([Text.Encoding]::UTF8.GetBytes('[]'))}
    throw 'no source bytes for fixture'
}
$hintBatch=Get-AdaptivePublisherSourceBatch $hintCatalog ([datetime]::UtcNow.AddMinutes(1)) -MaximumRepositories 4 -Fetcher $hintFetcher
Assert-Equal ($hintBatch.RequestedRepositories -join ',') 'Qwen/Qwen2.5-0.5B-Instruct-GGUF,Qwen/Qwen2.5-Coder-0.5B-Instruct-GGUF' 'actual publisher batch queries targeted repos'
$hintSelection=Set-AdaptiveAutomaticReviewedSelection $hintCatalog ([datetime]::UtcNow.AddMinutes(1)) -Claims @() -Fetcher $hintFetcher -EnablePublisherDiscovery
Assert-Equal @($hintSelection.Candidates|Where-Object SelectionStatus -ceq 'SELECTION_CANDIDATE').Count 0 'targeted names alone cannot authorize'
Write-Host 'Targeted publisher batch and strict provenance regression passed.'

# A targeted repository can have been requantized by its publisher.
# Current weights differ by far more than the old size heuristic; only
# a matching historical LFS digest and size may authorize the candidate.
$targetRepo='Qwen/Qwen2.5-0.5B-Instruct-GGUF'
$targetBase='Qwen/Qwen2.5-0.5B-Instruct'
[byte[]]$targetCurrentMeta=Get-AdaptiveJsonBytes @{id=$targetRepo;sha=$fixtureRevision;author='Qwen';pipeline_tag='text-generation';private=$false
    cardData=@{base_model=$targetBase;base_model_relation='quantized'}
    siblings=@(@{rfilename='model-Q2_K.gguf';size=415MB;lfs=@{sha256=('e'*64);size=415MB}})}
[byte[]]$targetOldMeta=Get-AdaptiveJsonBytes @{id=$targetRepo;sha=$olderRevision;author='Qwen';pipeline_tag='text-generation';private=$false
    cardData=@{base_model=$targetBase;base_model_relation='quantized'}
    siblings=@(@{rfilename='model-Q2_K.gguf';size=340MB;lfs=@{sha256=('b'*64);size=340MB}})}
$targetHistoryFetcher={param($repo,$kind,$revision,$until)
    if($kind -ceq 'listing'){return ,([Text.Encoding]::UTF8.GetBytes('[]'))}
    if($repo -cne $targetRepo){throw 'fixture only serves exact targeted repository'}
    if($kind -ceq 'history'){return ,(Get-AdaptiveJsonBytes @(@{id=$fixtureRevision},@{id=$olderRevision}))}
    if($kind -ceq 'metadata'){if($revision -ceq $olderRevision){return ,$targetOldMeta};return ,$targetCurrentMeta}
    return ,$qwenCard
}
$targetOnly=@{Candidates=@($hintCatalog.Candidates[0]);FamilySourceHints=@{}}
$targetSelected=Set-AdaptiveAutomaticReviewedSelection $targetOnly ([datetime]::UtcNow.AddMinutes(1)) -Claims @() -Fetcher $targetHistoryFetcher -EnablePublisherDiscovery -EnableHistoricalSources
Assert-Equal $targetSelected.Candidates[0].SelectionStatus 'SELECTION_CANDIDATE' 'exact historical target survives large size difference'
Assert-Equal $targetSelected.Candidates[0].SelectionEvidence.SourceCommit $olderRevision 'target historical revision pinned'
Assert-AdaptiveRuleSourceCatalogEvidence $targetSelected
Write-Host 'Targeted historical requantization controls passed.'

# Offline synthetic publication proof. Replace only the pinned document
# descriptor in this test scope and restore it even on assertion failure.
$originalPublicationDocuments=(Get-Command Get-AdaptiveRegistryPublicationDocuments).ScriptBlock
try{
    $script:publicationFixtureBytes=[Text.Encoding]::UTF8.GetBytes((@(
        'Qwen2.5 is officially on Ollama','Qwen2.5-Instruct models of different sizes',
        'You are Qwen, created by Alibaba Cloud. You are a helpful assistant.',
        '## Quickstart','- `ollama run qwen2.5:0.5b`','- `ollama run qwen2.5:1.5b`','## Other'
    ) -join [char]10))
    $script:publicationFixtureDoc=@{}+(Get-AdaptiveRegistryPublicationDocuments|Where-Object Id -ceq 'QWEN25_OLLAMA_DOCUMENTATION')
    $script:publicationFixtureDoc.GitBlob=Get-AdaptiveGitBlobIdentity $script:publicationFixtureBytes
    function Get-AdaptiveRegistryPublicationDocuments { $script:publicationFixtureDoc }
    $script:publicationFixtureManifests=@{}
    $publicationRows=@(foreach($size in @('0.5','1.5')){
        $tag="$size"+'b-instruct-q2_K'
        $configBytes=Get-AdaptiveJsonBytes @{model_format='gguf';model_family='qwen2';model_type="$size"+'B';file_type='Q2_K'}
        $configDigest=Get-AdaptiveSha256 $configBytes
        $weightDigest=if($size -eq '0.5'){'b'*64}else{'c'*64}
        [byte[]]$manifestBytes=Get-AdaptiveJsonBytes @{schemaVersion=2;mediaType='application/vnd.docker.distribution.manifest.v2+json'
            config=@{digest="sha256:$configDigest";size=$configBytes.Length;mediaType='application/vnd.docker.container.image.v1+json'}
            layers=@(@{digest="sha256:$weightDigest";size=2GB;mediaType='application/vnd.ollama.image.model'})}
        $parsedManifest=ConvertFrom-AdaptiveRegistryManifest $manifestBytes ''
        $script:publicationFixtureManifests[$tag]=@{RawBytes=$manifestBytes}
        @{Name="qwen2.5:$tag";Family='qwen2.5';Tag=$tag;Quantization='Q2_K';ParametersB=[double]$size;Digest=$parsedManifest.Digest;ConfigDigest=$configDigest
            SizeBytes=$parsedManifest.SizeBytes;ConfigModelFamily='qwen2';ModelFormat='gguf';MetadataSource='official-manifest-and-config-v1'
            RegistryManifestUrl="https://registry.ollama.ai/v2/library/qwen2.5/manifests/$tag";Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED';Status='REMOTE_REVIEW_REQUIRED'
            ModelWeightDescriptors=@(@{Digest=$weightDigest;Bytes=2GB})}
    })
    $script:publicationFixtureFetchCount=0
    $manifestFixtureFetcher={param($family,$tag,$until);$script:publicationFixtureFetchCount++;$script:publicationFixtureManifests[$tag]}
    $priorCatalog=@{Candidates=@($publicationRows[0])}
    $proof=Get-AdaptiveDocumentedRegistryEvidence $priorCatalog ([datetime]::UtcNow.AddMinutes(1)) -DocumentFetcher {,$script:publicationFixtureBytes} -ManifestFetcher $manifestFixtureFetcher
    Assert-Equal $proof.Receipts.Count 1 'raw publisher and registry evidence collected'
    $priorCatalog.Candidates[0].SelectionEvidence=$proof.Receipts[0]
    $priorCatalog.Candidates[0].SelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $proof.Receipts[0])
    $priorCatalog.Candidates[0].SelectionStatus='SELECTION_CANDIDATE'
    $priorCatalog.RegistryPublicationEvidence=$proof
    Assert-AdaptiveDocumentedRegistryEvidence $priorCatalog
    $resumed=Get-AdaptiveDocumentedRegistryEvidence @{Candidates=$publicationRows} ([datetime]::UtcNow.AddMinutes(1)) -PreviousSelection $priorCatalog -DocumentFetcher {throw 'unexpected repeated document fetch'} -ManifestFetcher $manifestFixtureFetcher
    Assert-Equal $resumed.Receipts.Count 2 'resume reuses verified first binding and reviews new size'
    Assert-Equal $script:publicationFixtureFetchCount 2 'only the new manifest is fetched on resume'
    $expired=Get-AdaptiveDocumentedRegistryEvidence @{Candidates=$publicationRows} ([datetime]::UtcNow.AddSeconds(-1)) -PreviousSelection $priorCatalog -DocumentFetcher {throw 'unexpected fetch'} -ManifestFetcher {throw 'unexpected fetch'}
    Assert-Equal $expired.Receipts.Count 1 'expired budget retains only exact prior binding'
    # The fetch contract must preserve byte[]; never coerce malformed evidence.
    $invalidType=Get-AdaptiveDocumentedRegistryEvidence @{Candidates=@($publicationRows[0])} ([datetime]::UtcNow.AddMinutes(1)) -DocumentFetcher {,$script:publicationFixtureBytes} -ManifestFetcher {@{RawBytes=[object[]]$script:publicationFixtureManifests[$publicationRows[0].Tag].RawBytes}}
    Assert-Equal $invalidType.Receipts.Count 0 'non-byte-array registry evidence rejected'
    $changedManifest=Get-AdaptiveDocumentedRegistryEvidence @{Candidates=@($publicationRows[0])} ([datetime]::UtcNow.AddMinutes(1)) -DocumentFetcher {,$script:publicationFixtureBytes} -ManifestFetcher {@{RawBytes=$script:publicationFixtureManifests[$publicationRows[1].Tag].RawBytes}}
    Assert-Equal $changedManifest.Receipts.Count 0 'different valid manifest cannot authorize documented tag'
}finally{
    Set-Item Function:\Get-AdaptiveRegistryPublicationDocuments -Value $originalPublicationDocuments
}
