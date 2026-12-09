#requires -Version 7.2
# CAT-02 research-only acquisition. Public Hugging Face repository metadata
# and pinned README bytes are evidence for review, not verified authorship.
# Never fetch weights, run remote code or infer actual developer from hosting.
function Test-AdaptiveHuggingFaceRepositoryId {
    param([string]$Repository)
    $Repository -cmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,95}/[A-Za-z0-9][A-Za-z0-9_.-]{0,95}$' -and
        $Repository -cnotmatch '\.\.' -and ($Repository.Split('/')[0] -notmatch '^(collections|datasets|spaces|docs|models|organizations|api|blog|settings|login|join|explore|topics|marketplace|features)$')
}
function Get-AdaptiveHuggingFaceSourceBytes {
    param([string]$Repository,[ValidateSet('metadata','card')][string]$Kind,[string]$Revision,[datetime]$Deadline)
    if(!(Test-AdaptiveHuggingFaceRepositoryId $Repository)){throw 'SOURCE: invalid repository identity.'}
    if($Kind -ceq 'metadata'){
        if($Revision){
            if($Revision -cnotmatch '^[a-f0-9]{40}$'){throw 'SOURCE: invalid metadata revision.'}
            $url="https://huggingface.co/api/models/$Repository/revision/${Revision}?blobs=true"
        }else{$url="https://huggingface.co/api/models/${Repository}?blobs=true"}
    }else{
        if($Revision -cnotmatch '^[a-f0-9]{40}$'){throw 'SOURCE: immutable card revision required.'}
        $url="https://huggingface.co/$Repository/raw/$Revision/README.md"
    }
    $seconds=[math]::Min(20.0,($Deadline-[datetime]::UtcNow).TotalSeconds)
    if($seconds -le 0){throw 'SOURCE: deadline reached.'}
    $handler=[Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect=$false;$handler.UseProxy=$false;$handler.UseCookies=$false
    $client=[Net.Http.HttpClient]::new($handler)
    $cts=[Threading.CancellationTokenSource]::new([timespan]::FromSeconds($seconds))
    $response=$null;$stream=$null;$memory=$null
    try{
        $response=$client.GetAsync($url,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cts.Token).GetAwaiter().GetResult()
        $null=$response.EnsureSuccessStatusCode()
        if($response.Content.Headers.ContentLength -gt 128KB){throw 'SOURCE: response exceeds 128 KiB.'}
        $stream=$response.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult()
        $memory=[IO.MemoryStream]::new();$buffer=[byte[]]::new(8192)
        while(($n=$stream.ReadAsync($buffer,0,$buffer.Length,$cts.Token).GetAwaiter().GetResult()) -gt 0){
            if($memory.Length+$n -gt 128KB){throw 'SOURCE: response exceeds 128 KiB.'}
            $memory.Write($buffer,0,$n)
        }
        if(!$memory.Length){throw 'SOURCE: empty response.'}
        return ,$memory.ToArray()
    }finally{
        if($memory){$memory.Dispose()};if($stream){$stream.Dispose()};if($response){$response.Dispose()}
        $cts.Dispose();$client.Dispose()
    }
}
function Get-AdaptiveUpstreamSourceObservation {
    param([string]$Repository,[datetime]$Deadline,[scriptblock]$Fetcher={
        param($repo,$kind,$revision,$until) Get-AdaptiveHuggingFaceSourceBytes $repo $kind $revision $until
    },[string]$PinnedRevision)
    $row=[ordered]@{Repository=$Repository;Status='SOURCE_METADATA_FAILED';Confidence='UNVERIFIED';ActualDeveloper=$null;Specialties=@()
        RepositoryOwner=$null;ReportedAuthor=$null;BaseModels=@();BaseModelRelation=$null;PipelineTag=$null;Tags=@()
        Revision=$null;MetadataSha256=$null;MetadataBase64=$null;SourceRevision=$null;SourceSha256=$null;ModelCardBase64=$null
        GgufFiles=@();GgufFileListTruncated=$false;DeclaredTaskHints=@()
        ErrorStage=$null;ErrorType=$null;ErrorSha256=$null;ObservedUtc=[datetime]::UtcNow.ToString('o')}
    $stage='METADATA'
    try{
        if(!(Test-AdaptiveHuggingFaceRepositoryId $Repository)){throw 'SOURCE: invalid repository identity.'}
        if($Deadline -le [datetime]::UtcNow){throw 'SOURCE: deadline reached.'}
        $bytes=& $Fetcher $Repository 'metadata' $PinnedRevision $Deadline
        if($bytes -isnot [byte[]] -or !$bytes.Length -or $bytes.Length -gt 128KB){throw 'SOURCE: invalid metadata bytes.'}
        $data=ConvertFrom-AdaptiveJson ([Text.UTF8Encoding]::new($false,$true).GetString($bytes))
        if($data -isnot [Collections.IDictionary] -or
            (($data.id -isnot [string] -or $data.id -cne $Repository) -and ($data.modelId -isnot [string] -or $data.modelId -cne $Repository)) -or
            ($null -ne $data.id -and ($data.id -isnot [string] -or $data.id -cne $Repository)) -or
            ($null -ne $data.modelId -and ($data.modelId -isnot [string] -or $data.modelId -cne $Repository)) -or
            $data.sha -isnot [string] -or $data.sha -cnotmatch '^[a-f0-9]{40}$' -or ($PinnedRevision -and $data.sha -cne $PinnedRevision) -or
            ($null -ne $data.private -and ($data.private -isnot [bool] -or $data.private))){throw 'SOURCE: invalid public repository or revision.'}
        $row.MetadataSha256=Get-AdaptiveSha256 $bytes;$row.MetadataBase64=[Convert]::ToBase64String($bytes)
        $row.RepositoryOwner=$Repository.Split('/')[0]
        if($data.author -is [string] -and $data.author -cmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,95}$'){$row.ReportedAuthor=$data.author}
        if($data.pipeline_tag -is [string] -and $data.pipeline_tag -cmatch '^[a-z0-9_-]{1,96}$'){$row.PipelineTag=$data.pipeline_tag}
        if($data.cardData -is [Collections.IDictionary]){
            $row.BaseModels=@($data.cardData.base_model|Where-Object {$_ -is [string] -and (Test-AdaptiveHuggingFaceRepositoryId $_)}|Sort-Object -CaseSensitive -Unique|Select-Object -First 32)
            if($data.cardData.base_model_relation -is [string] -and $data.cardData.base_model_relation -cmatch '^[a-z0-9_-]{1,64}$'){$row.BaseModelRelation=$data.cardData.base_model_relation}
        }
        $row.Tags=@($data.tags|Where-Object {$_ -is [string] -and $_ -cmatch '^[A-Za-z0-9_.:/-]{1,160}$'}|Sort-Object -CaseSensitive -Unique|Select-Object -First 128)
        # File identity is the Git LFS hash and size, not filename similarity.
        $files=@(foreach($file in @($data.siblings)){
            if($file -isnot [Collections.IDictionary] -or $file.rfilename -isnot [string] -or
                $file.rfilename -cnotmatch '^[A-Za-z0-9_. /+-]{1,240}\.gguf$' -or $file.rfilename -match '(?:^|/)\.\.?(/|$)' -or
                $file.lfs -isnot [Collections.IDictionary] -or $file.lfs.sha256 -isnot [string] -or
                $file.lfs.sha256 -cnotmatch '^[a-f0-9]{64}$' -or $file.lfs.size -isnot [ValueType] -or $file.lfs.size -is [bool] -or
                $file.lfs.size -le 0 -or $file.lfs.size -gt 10TB -or [math]::Floor([double]$file.lfs.size) -ne $file.lfs.size){continue}
            if($null -ne $file.size -and ($file.size -isnot [ValueType] -or $file.size -is [bool] -or $file.size -ne $file.lfs.size)){continue}
            [ordered]@{Path=$file.rfilename;Digest=$file.lfs.sha256;Bytes=[long]$file.lfs.size}
        })
        $row.GgufFileListTruncated=($files.Count -gt 128)
        $row.GgufFiles=@($files|Sort-Object {$_.Path},{$_.Digest}|Select-Object -First 128)
        $row.DeclaredTaskHints=@(Get-AdaptiveDeclaredTaskHints $row.PipelineTag $row.Tags)
        $row.Revision=$data.sha
        $row.SourceRevision="https://huggingface.co/$Repository/blob/$($row.Revision)/README.md"
        $row.Confidence='UPSTREAM_METADATA_REVIEW_REQUIRED';$row.Status='MODEL_METADATA_ONLY_REVIEW_REQUIRED'
        $stage='MODEL_CARD'
        if($Deadline -le [datetime]::UtcNow){throw 'SOURCE: deadline reached.'}
        $card=& $Fetcher $Repository 'card' $row.Revision $Deadline
        if($card -isnot [byte[]] -or !$card.Length -or $card.Length -gt 128KB){throw 'SOURCE: invalid card bytes.'}
        $text=[Text.UTF8Encoding]::new($false,$true).GetString($card)
        if([string]::IsNullOrWhiteSpace($text) -or $text.Contains([char]0) -or $text -match '^\s*(?:version https://git-lfs.github.com/spec/v1|<!doctype html|<html\b)'){throw 'SOURCE: response is not a usable model card.'}
        $row.SourceSha256=Get-AdaptiveSha256 $card;$row.ModelCardBase64=[Convert]::ToBase64String($card)
        $row.Status='MODEL_CARD_COLLECTED_REVIEW_REQUIRED';$row.Confidence='PINNED_CARD_REVIEW_REQUIRED'
    }catch{
        $row.ErrorStage=$stage;$row.ErrorType=$_.Exception.GetType().FullName
        $row.ErrorSha256=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($_.Exception.Message))
    }
    $row
}
# Publisher metadata is declared scope, not independent proof. In
# particular text-generation does not prove general-purpose capability.
function Get-AdaptiveDeclaredTaskHints {
    param([string]$PipelineTag,[string[]]$Tags)
    $map=@{'text-generation'='TEXT_GENERATION';'conversational'='CONVERSATIONAL';'code'='CODING_DECLARED'
        'code-generation'='CODING_DECLARED';'reasoning'='REASONING_DECLARED';'image-text-to-text'='VISION_TEXT_DECLARED'
        'feature-extraction'='FEATURE_EXTRACTION_DECLARED';'sentence-similarity'='EMBEDDING_DECLARED'
        'text-classification'='CLASSIFICATION_DECLARED';'translation'='TRANSLATION_DECLARED'
        'automatic-speech-recognition'='AUDIO_DECLARED';'text-to-speech'='AUDIO_DECLARED';'text-to-image'='IMAGE_DECLARED'}
    $labels=[Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach($tag in @($PipelineTag)+@($Tags)){
        if($tag -and $map.ContainsKey($tag)){$null=$labels.Add($map[$tag])}
    }
    foreach($label in $labels){$label}
}
function Get-AdaptiveSourceWeightMatches {
    param($Catalog,$SourceRows)
    $index=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach($source in $SourceRows){
        if($source.Status -cne 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED' -or $source.SourceSha256 -cnotmatch '^[a-f0-9]{64}$' -or
            $source.MetadataSha256 -cnotmatch '^[a-f0-9]{64}$'){continue}
        foreach($file in @($source.GgufFiles)){
            if($file.Digest -cnotmatch '^[a-f0-9]{64}$' -or $file.Bytes -le 0){continue}
            $key="$($file.Digest):$($file.Bytes)"
            if(!$index.ContainsKey($key)){$index[$key]=[Collections.Generic.List[object]]::new()}
            $index[$key].Add([ordered]@{Repository=$source.Repository;Revision=$source.Revision;Path=$file.Path
                MetadataSha256=$source.MetadataSha256;SourceSha256=$source.SourceSha256;SourceRevision=$source.SourceRevision
                RepositoryOwner=$source.RepositoryOwner;ReportedAuthor=$source.ReportedAuthor;BaseModels=@($source.BaseModels)
                BaseModelRelation=$source.BaseModelRelation;DeclaredTaskHints=@($source.DeclaredTaskHints)})
        }
    }
    foreach($candidate in @($Catalog.Candidates)){
        if($candidate.Digest -cnotmatch '^[a-f0-9]{64}$'){continue}
        $weights=@($candidate.ModelWeightDescriptors)
        if($weights.Count -ne 1 -or $weights[0].Digest -cnotmatch '^[a-f0-9]{64}$' -or $weights[0].Bytes -le 0){continue}
        $key="$($weights[0].Digest):$($weights[0].Bytes)"
        if(!$index.ContainsKey($key)){continue}
        $matches=$index[$key]
        [ordered]@{Name=$candidate.Name;ManifestDigest=$candidate.Digest;ModelBlobDigest=$weights[0].Digest;ModelBytes=$weights[0].Bytes
            Status='EXACT_MODEL_LAYER_MATCH_AUTHOR_REVIEW_REQUIRED';ActualDeveloper=$null;Specialties=@()
            MatchCount=$matches.Count;Matches=@($matches.ToArray()|Sort-Object {$_.Repository},{$_.Path}|Select-Object -First 16)
            MatchesTruncated=($matches.Count -gt 16)}
    }
}
function Get-AdaptiveUpstreamSourceInventory {
    param($Catalog,[string]$CatalogSha256,[datetime]$Deadline,
        [ValidateRange(1,64)][int]$MaximumRepositories=32,[ValidateRange(0,100000)][int]$RepositoryOffset=0,
        [ValidateRange(1,64)][int]$ThrottleLimit=16,
        [scriptblock]$Fetcher={param($repo,$kind,$revision,$until) Get-AdaptiveHuggingFaceSourceBytes $repo $kind $revision $until})
    if($CatalogSha256 -cnotmatch '^[a-f0-9]{64}$'){throw 'SOURCE: invalid catalog identity.'}
    $index=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $gitHub=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($family in @($Catalog.FamilySourceHints.Keys|Sort-Object -CaseSensitive)){
        if($family -cnotmatch '^[a-z0-9][a-z0-9._-]*$'){throw 'SOURCE: invalid catalog family.'}
        foreach($link in @(Get-OfficialLibrarySourceLinks @($Catalog.FamilySourceHints[$family].Links))){
            if($link -cmatch '^https://github\.com/'){$null=$gitHub.Add($link);continue}
            if($link -cnotmatch '^https://huggingface\.co/(?<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)(?:/|$)'){continue}
            $repo=$Matches.repo
            if(!(Test-AdaptiveHuggingFaceRepositoryId $repo)){continue}
            if(!$index.ContainsKey($repo)){$index[$repo]=[Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)}
            $null=$index[$repo].Add($family)
        }
    }
    $orderedNames=[Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach($repo in $index.Keys){$null=$orderedNames.Add($repo)}
    $names=@(foreach($repo in $orderedNames){$repo})
    if($RepositoryOffset -gt $names.Count){throw 'SOURCE: repository offset exceeds observed inventory.'}
    $requested=@($names|Select-Object -Skip $RepositoryOffset -First $MaximumRepositories)
    $resolved=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $parallel=($ThrottleLimit -gt 1 -and !$PSBoundParameters.ContainsKey('Fetcher'))
    $root=$PSScriptRoot
    if($parallel){
        $results=@($requested|ForEach-Object -Parallel {
            $ErrorActionPreference='Stop'
            $until=$using:Deadline;$moduleRoot=$using:root
            if($until -le [datetime]::UtcNow){return}
            . (Join-Path $moduleRoot 'Checkpoint.ps1')
            . (Join-Path $moduleRoot 'SourceInventory.ps1')
            Get-AdaptiveUpstreamSourceObservation $_ $until
        } -ThrottleLimit $ThrottleLimit)
    }else{
        $results=@(foreach($repo in $requested){
            if($Deadline -le [datetime]::UtcNow){break}
            Get-AdaptiveUpstreamSourceObservation $repo $Deadline $Fetcher
        })
    }
    foreach($item in $results){$resolved.Add([string]$item.Repository,$item)}
    # Never skip a repository whose worker did not get time to start.
    # A failed observation is still an attempt, with its own error receipt.
    $nextOffset=$RepositoryOffset
    foreach($repo in $requested){if(!$resolved.ContainsKey($repo)){break};$nextOffset++}
    $rows=@(foreach($repo in $names){
        $row=if($resolved.ContainsKey($repo)){$resolved[$repo]}else{
            [ordered]@{Repository=$repo;Status='SOURCE_BUDGET_DEFERRED';Confidence='UNVERIFIED';ActualDeveloper=$null;Specialties=@()}
        }
        $row.Families=@(foreach($family in $index[$repo]){$family})
        $row
    })
    [ordered]@{Schema=1;Method='PUBLIC_HF_SOURCE_OBSERVATION_V1';CatalogSha256=$CatalogSha256
        Repositories=$rows;RepositoryOffset=$RepositoryOffset;NextRepositoryOffset=$nextOffset
        MaximumRepositories=$MaximumRepositories;RepositoryCount=$names.Length;AttemptedRepositories=$resolved.Count
        UnsupportedGitHubLinks=$gitHub.Count;ThrottleLimit=if($parallel){$ThrottleLimit}else{1}
        StatusCounts=@($rows|Group-Object Status|Sort-Object Name|ForEach-Object {[ordered]@{Status=$_.Name;Count=$_.Count}})
        VariantModelLayerMatches=@(Get-AdaptiveSourceWeightMatches $Catalog $rows)
        ActualDeveloperVerifiedCount=0;Scope='PUBLIC_SOURCE_OBSERVATION_AND_EXACT_MODEL_LAYER_MATCHES_NOT_AUTHORSHIP_PROOF'}
}

# Reviewed sources, not a family/name allowlist. Expand by reviewing exact
# official revisions. A repository name or author field alone never grants
# admission. Exact first-party LFS bytes can bind previously reviewed
# publication to any discovered variant; registry bootstrap is separately
# pinned to the already-reviewed exact manifest and config.
function Get-AdaptiveReviewedSourceClaims {
    @(
        [ordered]@{Repository='HuggingFaceTB/SmolLM2-135M-Instruct';Revision='8065371cb317383b7a3ea72b72ab5affe24bd30f'
            ActualDeveloper='Hugging Face';BaseDeveloper='Hugging Face';Specialties=@('GENERAL','REASONING')
            Binding='REVIEWED_REGISTRY_BOOTSTRAP_V1';CardMarker='We developed the instruct version through supervised fine-tuning'
            ReviewBasis='Official model card training and multi-task usage; official Ollama variant references the HF SmolLM2 collection and its exact pinned manifest/config.'},
        [ordered]@{Repository='Qwen/Qwen2.5-Coder-0.5B-Instruct-GGUF';Revision='ebb2015119c907b064c512bf053e945850b5875f'
            ActualDeveloper='Alibaba / Qwen';BaseDeveloper='Alibaba / Qwen';Specialties=@('CODING','REASONING')
            Binding='EXACT_FIRST_PARTY_GGUF_V1';CardMarker='instruction-tuned 0.5B Qwen2.5-Coder model in the GGUF Format'
            ReviewBasis='Official Qwen GGUF publication, explicit coding model and base model; admit only exact LFS hash and size at this revision.'}
    )
}
function Set-AdaptiveAutomaticReviewedSelection {
    param($Catalog,[datetime]$Deadline,
        [scriptblock]$Fetcher={param($repo,$kind,$revision,$until) Get-AdaptiveHuggingFaceSourceBytes $repo $kind $revision $until},
        $Claims=(Get-AdaptiveReviewedSourceClaims))
    $reviewed=[Collections.Generic.List[object]]::new()
    $observations=[Collections.Generic.List[object]]::new()
    $conflicts=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $index=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $seed=Get-AdaptiveKnownBootstrapReview
    $eligible=@($Catalog.Candidates|Where-Object {$_.Status -ceq 'REMOTE_REVIEW_REQUIRED' -and !$_.DraftConfig})
    foreach($claim in $Claims){
        if($Deadline -le [datetime]::UtcNow){break}
        if($claim.ActualDeveloper -cnotin (Get-AdaptiveApprovedDevelopers) -or $claim.Revision -cnotmatch '^[a-f0-9]{40}$' -or
            !(Test-AdaptiveHuggingFaceRepositoryId $claim.Repository) -or !$claim.CardMarker){continue}
        $targets=@()
        if($claim.Binding -ceq 'REVIEWED_REGISTRY_BOOTSTRAP_V1'){
            $targets=@($eligible|Where-Object {$_.Name -ceq $seed.Name -and $_.Digest -ceq $seed.ManifestDigest -and $_.ConfigDigest -ceq $seed.ConfigDigest})
            if(!$targets.Count){continue}
            $source=[ordered]@{Repository=$claim.Repository;Revision=$claim.Revision;Status='SOURCE_REVIEW_FAILED';SourceSha256=$null;ModelCardBase64=$null}
            try{
                $bytes=& $Fetcher $claim.Repository 'card' $claim.Revision $Deadline
                if($bytes -isnot [byte[]] -or !$bytes.Length -or $bytes.Length -gt 128KB){throw 'SOURCE: invalid reviewed card bytes.'}
                $source.ModelCardBase64=[Convert]::ToBase64String($bytes);$source.SourceSha256=Get-AdaptiveSha256 $bytes
                $source.Status='MODEL_CARD_COLLECTED_REVIEW_REQUIRED'
            }catch{$source.ErrorType=$_.Exception.GetType().FullName}
        }elseif($claim.Binding -ceq 'EXACT_FIRST_PARTY_GGUF_V1'){
            if(!@($eligible|Where-Object {@($_.ModelWeightDescriptors).Count -eq 1}).Count){continue}
            $source=Get-AdaptiveUpstreamSourceObservation $claim.Repository $Deadline $Fetcher -PinnedRevision $claim.Revision
            if($source.Status -ceq 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED'){
                $matches=@(Get-AdaptiveSourceWeightMatches @{Candidates=$eligible} @($source))
                $targetKeys=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                foreach($match in $matches){$null=$targetKeys.Add("$($match.Name)|$($match.ManifestDigest)")}
                $targets=@($eligible|Where-Object {$targetKeys.Contains("$($_.Name)|$($_.Digest)")})
            }
        }else{continue}
        $source.ReviewedClaimSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $claim)
        $source.ClaimApplication='NOT_VERIFIED';$source.MatchedVariants=0
        $observations.Add($source)
        if($source.Status -cne 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED' -or $source.Revision -cne $claim.Revision -or !$source.ModelCardBase64){continue}
        try{
            $raw=[Convert]::FromBase64String($source.ModelCardBase64)
            if((Get-AdaptiveSha256 $raw) -cne $source.SourceSha256){continue}
            $card=[Text.UTF8Encoding]::new($false,$true).GetString($raw)
            if(!$card.Contains([string]$claim.CardMarker,[StringComparison]::Ordinal)){continue}
        }catch{continue}
        $source.ClaimApplication='PINNED_CARD_MARKER_VERIFIED';$source.MatchedVariants=$targets.Count
        foreach($target in $targets){
            $receipt=[ordered]@{Method='EXPLICIT_REVIEWED_MODEL_SOURCE_V1';Name=$target.Name;ManifestDigest=$target.Digest
                ActualDeveloper=$claim.ActualDeveloper;BaseDeveloper=$claim.BaseDeveloper;Distributor='Ollama'
                Specialties=@($claim.Specialties);SourceRevision="https://huggingface.co/$($claim.Repository)/blob/$($claim.Revision)/README.md"
                SourceSha256=$source.SourceSha256;SourceReviewed=$true;BindingMethod=$claim.Binding
                SourceMetadataSha256=$source.MetadataSha256;ReviewedClaimSha256=$source.ReviewedClaimSha256;ReviewBasis=$claim.ReviewBasis}
            if($index.ContainsKey($target.Name)){
                if($index[$target.Name].ActualDeveloper -cne $receipt.ActualDeveloper -or
                    ($index[$target.Name].Specialties -join ',') -cne ($receipt.Specialties -join ',')){$null=$conflicts.Add($target.Name)}
            }else{$index.Add($target.Name,$receipt)}
        }
    }
    foreach($key in @($index.Keys|Sort-Object -CaseSensitive)){if(!$conflicts.Contains($key)){$reviewed.Add($index[$key])}}
    $document=[ordered]@{Schema=1;Reviews=$reviewed.ToArray()}
    $sha=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $document)
    $Catalog=Set-AdaptiveCatalogSelectionEvidence $Catalog $document $sha -EnforceReviewedSelection
    $Catalog.AutomaticSelectionEvidenceSha256=$sha
    $Catalog.SelectionEvidenceDocumentSha256=''
    $Catalog.SourceReviewObservations=$observations.ToArray()
    $Catalog.SourceReviewConflicts=@($conflicts|Sort-Object -CaseSensitive)
    $Catalog.ReviewedSourceClaimCount=@($Claims).Count
    $Catalog
}
