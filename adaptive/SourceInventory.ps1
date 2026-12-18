#requires -Version 7.2
# CAT-02 research-only acquisition. Public Hugging Face repository metadata
# and pinned README bytes are evidence for review, not verified authorship.
# Never fetch weights, run remote code or infer actual developer from hosting.
function Test-AdaptiveHuggingFaceRepositoryId {
    param([string]$Repository)
    $Repository -cmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,95}/[A-Za-z0-9][A-Za-z0-9_.-]{0,95}$' -and
        $Repository -cnotmatch '\.\.' -and ($Repository.Split('/')[0] -notmatch '^(collections|datasets|spaces|docs|models|organizations|api|blog|settings|login|join|explore|topics|marketplace|features)$')
}
# Validate next links before any HTTP request. Pagination cannot broaden
# the publisher/filter or reach arbitrary hosts.
function Get-AdaptivePublisherPageUrl {
    param([string]$Publisher,[string]$Cursor)
    if($Publisher -cnotin @((Get-AdaptivePublisherNamespaceMap).Keys)){throw 'SOURCE: invalid publisher.'}
    if(!$Cursor){return "https://huggingface.co/api/models?author=$Publisher&filter=gguf&limit=64&sort=downloads&direction=-1&expand%5B%5D=sha"}
    if($Cursor.Length -gt 4096){throw 'SOURCE: oversized pagination link.'}
    [uri]$uri=$null
    if(![uri]::TryCreate($Cursor,[UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -cne 'https' -or
        $uri.Host -cne 'huggingface.co' -or !$uri.IsDefaultPort -or $uri.UserInfo -or $uri.Fragment -or
        $uri.AbsolutePath -cne '/api/models'){throw 'SOURCE: invalid pagination link.'}
    $query=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    foreach($part in $uri.Query.TrimStart('?').Split('&')){
        $pair=$part.Split('=',2)
        if($pair.Count -ne 2){throw 'SOURCE: invalid pagination query.'}
        $key=[Net.WebUtility]::UrlDecode($pair[0]);$value=[Net.WebUtility]::UrlDecode($pair[1])
        if($key -cnotin @('author','filter','limit','sort','direction','expand[]','cursor') -or
            !$query.TryAdd($key,$value)){throw 'SOURCE: invalid pagination parameters.'}
    }
    if(!$query.ContainsKey('author') -or $query['author'] -cne $Publisher -or
        !$query.ContainsKey('filter') -or $query['filter'] -cne 'gguf' -or
        !$query.ContainsKey('cursor') -or !$query['cursor'] -or
        !$query.ContainsKey('limit') -or $query['limit'] -cne '64' -or
        !$query.ContainsKey('sort') -or $query['sort'] -cne 'downloads' -or
        !$query.ContainsKey('direction') -or $query['direction'] -cne '-1' -or
        !$query.ContainsKey('expand[]') -or $query['expand[]'] -cne 'sha'){throw 'SOURCE: pagination scope changed.'}
    $uri.AbsoluteUri
}
function Get-AdaptiveHuggingFaceSourceBytes {
    param([string]$Repository,[ValidateSet('metadata','card','listing','listing-page','history')][string]$Kind,[string]$Revision,[datetime]$Deadline)
    if($Kind -ceq 'listing-page'){
        $url=Get-AdaptivePublisherPageUrl $Repository $Revision
    }elseif($Kind -ceq 'listing'){
        if($Repository -cnotin @((Get-AdaptivePublisherNamespaceMap).Keys) -or $Revision){throw 'SOURCE: invalid publisher listing identity.'}
        $url="https://huggingface.co/api/models?author=$Repository&filter=gguf&limit=64&sort=downloads&direction=-1&expand%5B%5D=sha"
    }elseif(!(Test-AdaptiveHuggingFaceRepositoryId $Repository)){throw 'SOURCE: invalid repository identity.'}
    elseif($Kind -ceq 'history'){
        if($Repository -cnotmatch '^Qwen/' -or $Revision -cnotmatch '^[a-f0-9]{40}$'){throw 'SOURCE: invalid historical source identity.'}
        $url="https://huggingface.co/api/models/$Repository/commits/$Revision"
    }elseif($Kind -ceq 'metadata'){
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
        if($Kind -ceq 'listing-page'){
            $next=$null
            if($response.Headers.Contains('Link')){
                $links=($response.Headers.GetValues('Link') -join ',')
                $linkMatches=[regex]::Matches($links,'<([^<>]+)>\s*;\s*rel\s*=\s*"?next"?(?:\s*[,;]|\s*$)')
                if($linkMatches.Count -gt 1){throw 'SOURCE: ambiguous next-page link.'}
                if($linkMatches.Count -eq 1){$next=Get-AdaptivePublisherPageUrl $Repository $linkMatches[0].Groups[1].Value}
                elseif($links -match '(?i)\bnext\b'){throw 'SOURCE: unrecognized next-page link.'}
            }
            return [ordered]@{Bytes=$memory.ToArray();NextPage=$next}
        }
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
        $sourceMatches=$index[$key]
        [ordered]@{Name=$candidate.Name;ManifestDigest=$candidate.Digest;ModelBlobDigest=$weights[0].Digest;ModelBytes=$weights[0].Bytes
            Status='EXACT_MODEL_LAYER_MATCH_AUTHOR_REVIEW_REQUIRED';ActualDeveloper=$null;Specialties=@()
            MatchCount=$sourceMatches.Count;Matches=@($sourceMatches.ToArray()|Sort-Object {$_.Repository},{$_.Revision},{$_.Path}|Select-Object -First 16)
            MatchesTruncated=($sourceMatches.Count -gt 16)}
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

# Bounded dynamic publisher discovery: names and links prioritize source
# acquisition, never authorize a model. First page is not exhaustive.
function Get-AdaptivePublisherListing {
    param([string]$Publisher,[datetime]$Deadline,[scriptblock]$Fetcher={
        param($repo,$kind,$revision,$until) Get-AdaptiveHuggingFaceSourceBytes $repo $kind $revision $until
    },[switch]$EnablePagination,$PreviousPage)
    if($EnablePagination -and $PreviousPage -and $PreviousPage.PaginationComplete -eq $true){return $PreviousPage}
    $row=[ordered]@{Publisher=$Publisher;Status='PUBLISHER_LISTING_FAILED';Repositories=@();ListingSha256=$null
        Coverage='FIRST_PAGE_ONLY';InvalidRows=0;ObservedUtc=[datetime]::UtcNow.ToString('o')}
    try{
        $cursor=$null;$next=$null
        if($EnablePagination){
            $row.Coverage='PAGINATED_OBSERVED_PAGES'
            $row.PaginationComplete=$false;$row.PageReceipts=@();$row.NextPage=$null
            if($PreviousPage){
                $row.Repositories=@($PreviousPage.Repositories|Where-Object {$_})
                $row.PageReceipts=@($PreviousPage.PageReceipts|Where-Object {$_})
                $cursor=$PreviousPage.NextPage;$row.NextPage=$cursor
            }
            if($Publisher -cnotin @((Get-AdaptivePublisherNamespaceMap).Keys) -or $Deadline -le [datetime]::UtcNow){throw 'SOURCE: invalid or expired publisher listing.'}
            if($row.PageReceipts.Count -ge 256){throw 'SOURCE: publisher page budget exhausted.'}
            if($cursor){$null=Get-AdaptivePublisherPageUrl $Publisher $cursor}
            $page=& $Fetcher $Publisher 'listing-page' $cursor $Deadline
            if($page -isnot [Collections.IDictionary] -or $page.Bytes -isnot [byte[]]){throw 'SOURCE: invalid page response.'}
            [byte[]]$bytes=$page.Bytes
            if($page.NextPage){$next=Get-AdaptivePublisherPageUrl $Publisher $page.NextPage}
            if($next -and ($next -ceq $cursor -or $next -cin @($row.PageReceipts|ForEach-Object RequestPage))){throw 'SOURCE: pagination cycle.'}
        }else{
            if($Publisher -cnotin @((Get-AdaptivePublisherNamespaceMap).Keys) -or $Deadline -le [datetime]::UtcNow){throw 'SOURCE: invalid or expired publisher listing.'}
            [byte[]]$bytes=& $Fetcher $Publisher 'listing' '' $Deadline
        }
        if(!$bytes.Length -or $bytes.Length -gt 128KB){throw 'SOURCE: invalid listing bytes.'}
        $json=[Text.UTF8Encoding]::new($false,$true).GetString($bytes)
        if($json.TrimStart() -notmatch '^\['){throw 'SOURCE: expected listing array.'}
        $items=ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate -ErrorAction Stop
        if($items -isnot [Collections.IList] -or $items.Count -gt 64){throw 'SOURCE: invalid bounded publisher listing.'}
        $ids=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $orderedIds=[Collections.Generic.List[string]]::new()
        foreach($id in @($row.Repositories)){if((Test-AdaptiveHuggingFaceRepositoryId $id) -and $id.Split('/')[0] -ceq $Publisher -and $ids.Add($id)){$orderedIds.Add($id)}}
        foreach($item in $items){
            if($item -isnot [Collections.IDictionary] -or !(Test-AdaptiveHuggingFaceRepositoryId $item.id) -or
                $item.id.Split('/')[0] -cne $Publisher){$row.InvalidRows++;continue}
            if($ids.Add([string]$item.id)){$orderedIds.Add([string]$item.id)}
        }
        $row.Repositories=$orderedIds.ToArray();$row.ListingSha256=Get-AdaptiveSha256 $bytes
        $row.Status='PUBLISHER_FIRST_PAGE_OBSERVED'
        if($EnablePagination){
            $row.PageReceipts+=@([ordered]@{RequestPage=$cursor;Sha256=$row.ListingSha256;Rows=$items.Count;NextPage=$next})
            $row.NextPage=$next;$row.PaginationComplete=(!$next);$row.Status='PUBLISHER_PAGE_OBSERVED'
        }
    }catch{$row.ErrorType=$_.Exception.GetType().FullName;$row.ErrorSha256=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($_.Exception.Message))}
    $row
}
# A name can suggest where to look, never prove authorship or weight identity.
function Get-AdaptiveQwenSourceHints {
    param($Catalog)
    $seenHints=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($candidate in @($Catalog.Candidates|Where-Object {$_.Status -ceq 'REMOTE_REVIEW_REQUIRED' -and $_.Family -cin @('qwen2','qwen2.5','qwen2.5-coder')}|Sort-Object @{Expression={$_.SizeBytes}},Name)){
        if($candidate.Tag -cmatch '^(?<size>0\.5|1\.5|3|7|14|32|72)b-instruct-q[0-9][a-zA-Z0-9_]*$'){
            $size=$Matches.size
            $release=if($candidate.Family -ceq 'qwen2'){'2'}else{'2.5'}
            $coder=if($candidate.Family -ceq 'qwen2.5-coder'){'-Coder'}else{''}
            $repo=('Qwen/Qwen{0}{1}-{2}B-Instruct-GGUF' -f $release,$coder,$size)
            if($seenHints.Add($repo)){$repo}
        }
    }
}
function Get-AdaptivePublisherSourceBatch {
    param($Catalog,[datetime]$Deadline,[ValidateRange(1,64)][int]$MaximumRepositories=16,
        [ValidateRange(1,64)][int]$ThrottleLimit=16,
        [scriptblock]$Fetcher={param($repo,$kind,$revision,$until) Get-AdaptiveHuggingFaceSourceBytes $repo $kind $revision $until},
        [switch]$EnablePagination,$PreviousSelection)
    $publishers=@((Get-AdaptivePublisherNamespaceMap).Keys)
    $root=$PSScriptRoot;$parallel=($ThrottleLimit -gt 1 -and !$PSBoundParameters.ContainsKey('Fetcher'))
    $priorPages=@{};$completed=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $previousAttempts=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if($PreviousSelection){
        foreach($entry in @($PreviousSelection.SourcePublisherDiscovery.Publishers)){if($entry.Publisher -cin $publishers){$priorPages[$entry.Publisher]=$entry}}
        foreach($id in @($PreviousSelection.SourcePublisherDiscovery.AttemptedRepositoryNames)){if(Test-AdaptiveHuggingFaceRepositoryId $id){$null=$previousAttempts.Add($id)}}
        foreach($id in @($PreviousSelection.SourcePublisherDiscovery.CompletedRepositories)){if(Test-AdaptiveHuggingFaceRepositoryId $id){$null=$completed.Add($id)}}
        # Backwards-compatible seed from prior first-page snapshots.
        if(!$PreviousSelection.SourcePublisherDiscovery.Contains('CompletedRepositories')){
            foreach($source in @($PreviousSelection.SourceReviewObservations)){
                if($source.ReviewedClaimSha256 -or !(Test-AdaptiveHuggingFaceRepositoryId $source.Repository)){continue}
                $null=$previousAttempts.Add($source.Repository)
                if($source.Status -ceq 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED' -and !$source.GgufFileListTruncated){$null=$completed.Add($source.Repository)}
            }
        }
    }
    $pagination=[bool]$EnablePagination
    $listings=if($parallel){
        @($publishers|ForEach-Object -Parallel {
            $ErrorActionPreference='Stop';$until=$using:Deadline;$moduleRoot=$using:root
            . (Join-Path $moduleRoot 'Policy.ps1')
            . (Join-Path $moduleRoot 'Checkpoint.ps1')
            . (Join-Path $moduleRoot 'SourceInventory.ps1')
            $previous=$using:priorPages;$paged=$using:pagination
            Get-AdaptivePublisherListing $_ $until -EnablePagination:$paged -PreviousPage $previous[$_]
        } -ThrottleLimit $ThrottleLimit)
    }else{@(foreach($publisher in $publishers){Get-AdaptivePublisherListing $publisher $Deadline $Fetcher -EnablePagination:$EnablePagination -PreviousPage $priorPages[$publisher]})}
    $byPublisher=[ordered]@{};foreach($publisher in $publishers){$byPublisher[$publisher]=[Collections.Generic.List[string]]::new()}
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($repo in @(Get-AdaptiveQwenSourceHints $Catalog)){
        if($seen.Add($repo)){$byPublisher['Qwen'].Add($repo)}
    }
    foreach($family in @($Catalog.FamilySourceHints.Keys|Sort-Object -CaseSensitive)){
        foreach($link in @(Get-OfficialLibrarySourceLinks @($Catalog.FamilySourceHints[$family].Links))){
            if($link -cnotmatch '^https://huggingface\.co/(?<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)(?:/|$)'){continue}
            $repo=$Matches.repo
            if(!(Test-AdaptiveHuggingFaceRepositoryId $repo)){continue}
            $publisher=$repo.Split('/')[0]
            if($publisher -cin $publishers -and $seen.Add($repo)){$byPublisher[$publisher].Add($repo)}
        }
    }
    foreach($publisher in $publishers){
        foreach($listing in @($listings|Where-Object Publisher -ceq $publisher)){
            foreach($repo in $listing.Repositories){if($seen.Add($repo)){$byPublisher[$publisher].Add($repo)}}
        }
    }
    # Qwen first, followed by round-robin across publishers. No model
    # family is removed based on its name or publisher search coverage.
    $plan=[Collections.Generic.List[string]]::new()
    $offsets=@{};foreach($publisher in $publishers){$offsets[$publisher]=0}
    $qwenFirst=[math]::Min([int][math]::Min(16,[math]::Floor($MaximumRepositories/2)),$byPublisher['Qwen'].Count)
    for($i=0;$i -lt $qwenFirst;$i++){$plan.Add($byPublisher['Qwen'][$i]);$offsets['Qwen']++}
    while($true){
        $before=$plan.Count
        foreach($publisher in $publishers){
            $i=$offsets[$publisher]
            if($i -lt $byPublisher[$publisher].Count){$plan.Add($byPublisher[$publisher][$i]);$offsets[$publisher]++}
        }
        if($before -eq $plan.Count){break}
    }
    $pending=@($plan|Where-Object {!$completed.Contains($_)})
    $requested=@(@($pending|Where-Object {!$previousAttempts.Contains($_)})+@($pending|Where-Object {$previousAttempts.Contains($_)})|Select-Object -First $MaximumRepositories)
    $observed=if($parallel){
        @($requested|ForEach-Object -Parallel {
            $ErrorActionPreference='Stop';$until=$using:Deadline;$moduleRoot=$using:root
            if($until -le [datetime]::UtcNow){return}
            . (Join-Path $moduleRoot 'Checkpoint.ps1')
            . (Join-Path $moduleRoot 'SourceInventory.ps1')
            Get-AdaptiveUpstreamSourceObservation $_ $until
        } -ThrottleLimit $ThrottleLimit)
    }else{@(foreach($repo in $requested){if($Deadline -le [datetime]::UtcNow){break};Get-AdaptiveUpstreamSourceObservation $repo $Deadline $Fetcher})}
    $attempted=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($source in $observed){$null=$attempted.Add($source.Repository);$null=$previousAttempts.Add($source.Repository)}
    [ordered]@{Method=if($EnablePagination){'APPROVED_PUBLISHER_PAGINATED_V2'}else{'APPROVED_PUBLISHER_FIRST_PAGE_V1'};Coverage='BOUNDED_OBSERVED_SOURCES_ONLY';Publishers=@($listings|Sort-Object Publisher)
        RepositoryPlan=$plan.ToArray();RepositoryCount=$plan.Count;AttemptedRepositories=$attempted.Count
        RequestedRepositories=$requested;PreviousCompleted=@($completed|Sort-Object -CaseSensitive)
        AttemptedRepositoryNames=@($previousAttempts|Sort-Object -CaseSensitive)
        DeferredRepositories=@($plan|Where-Object {!$completed.Contains($_) -and !$attempted.Contains($_)})
        Observations=@($observed|Sort-Object Repository)}
}
# Recompute parsed observation from its hashed bytes before applying a
# rule. A changed source row must not substitute a different author,
# base, scope, or LFS identity for the raw evidence.
# A conversion-only card is not enough to determine the model's task.
# Follow only its explicit same-publisher original-model reference. No
# generic inheritance from a base model used for fine-tuning or merging.
function Get-AdaptiveConversionBaseRepository {
    param($Source)
    if($Source.Status -cne 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED' -or
        !(Test-AdaptiveHuggingFaceRepositoryId $Source.Repository) -or
        $Source.BaseModelRelation -cnotin @($null,'','quantized','quantization')){return}
    $publisher=$Source.Repository.Split('/')[0]
    if($publisher -cnotin @('ibm-granite','HuggingFaceTB') -or
        $Source.ReportedAuthor -cne $publisher -or $Source.RepositoryOwner -cne $publisher){return}
    $bases=@($Source.BaseModels)
    if($bases.Count -ne 1 -or !(Test-AdaptiveHuggingFaceRepositoryId $bases[0]) -or
        $bases[0].Split('/')[0] -cne $publisher -or $Source.Repository -cne "$($bases[0])-GGUF"){return}
    try{
        $raw=[Convert]::FromBase64String($Source.ModelCardBase64)
        if(!$raw.Length -or $raw.Length -gt 128KB -or (Get-AdaptiveSha256 $raw) -cne $Source.SourceSha256){return}
        $card=[Text.UTF8Encoding]::new($false,$true).GetString($raw)
        $link=[regex]::Escape("https://huggingface.co/$($bases[0])")
        if($card -cnotmatch ($link+'(?=[\s)\]>"''#]|$)')){return}
        if($publisher -ceq 'ibm-granite' -and
            $card -match 'converted to the GGUF format with various quantizations from an IBM Granite base model' -and
            $card -match 'reference the base model.s full model card'){return $bases[0]}
        if($publisher -ceq 'HuggingFaceTB' -and
            $card -match 'This model was converted to GGUF format from' -and
            $card -match 'using llama.cpp via the ggml.ai' -and
            $card -match 'Refer to the \[original model card\]'){return $bases[0]}
    }catch{return}
}
# Reparse pinned, hashed original publication. A converter's first-party
# statement establishes its declared conversion, not reproducibility of
# training or the precise historical base commit used for conversion.
function Get-AdaptiveConversionBaseRule {
    param($Source)
    $repo=Get-AdaptiveConversionBaseRepository $Source
    $base=$Source.BaseSourceObservation
    if(!$repo -or !$base -or $base.Repository -cne $repo -or
        $base.Status -cne 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED' -or $base.Revision -cnotmatch '^[a-f0-9]{40}$'){return}
    try{
        $metadata=[Convert]::FromBase64String($base.MetadataBase64);$raw=[Convert]::FromBase64String($base.ModelCardBase64)
        if(!$metadata.Length -or $metadata.Length -gt 128KB -or !$raw.Length -or $raw.Length -gt 128KB -or
            (Get-AdaptiveSha256 $metadata) -cne $base.MetadataSha256 -or (Get-AdaptiveSha256 $raw) -cne $base.SourceSha256){return}
        $verified=Get-AdaptiveUpstreamSourceObservation $repo ([datetime]::UtcNow.AddSeconds(5)) {
            param($repoId,$kind,$revision,$until)
            if($kind -ceq 'metadata'){return ,$metadata};return ,$raw
        } -PinnedRevision $base.Revision
        $publisher=$repo.Split('/')[0]
        if($verified.Status -cne 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED' -or
            $verified.ReportedAuthor -cne $publisher -or $verified.RepositoryOwner -cne $publisher -or
            $verified.SourceRevision -cne $base.SourceRevision -or $verified.PipelineTag -cne 'text-generation' -or
            @($verified.BaseModels|Where-Object {$_.Split('/')[0] -cne $publisher}).Count){return}
        $card=[Text.UTF8Encoding]::new($false,$true).GetString($raw)
        $intro=($card -split '(?im)^#{1,3}\s+(?:quick\s*start|usage|how to use|getting started|citation|evaluation(?: results)?)\b',2)[0]
        if($intro.Length -gt 24576){$intro=$intro.Substring(0,24576)}
        $intro=($intro -replace '(?ms)^\x60{3}.*?^\x60{3}[^\r\n]*','') -replace '\*\*',''
        $rule=$null;$labels=@()
        if($publisher -ceq 'ibm-granite' -and
            $intro -match '(?im)^\|\s*Developers\s*\|\s*Granite Team,\s*IBM\s*\|' -and
            $intro -match '(?im)^\|\s*Best For\s*\|[^\r\n|]*\bCode Generation\b' -and
            $intro -match '(?im)^\|\s*Best For\s*\|[^\r\n|]*\b(?:Multilingual Dialog|General Chat|General Conversation)\b' -and
            $intro -match '\bdeveloped by IBM\b'){
            $rule='IBM_CONVERSION_BASE_CARD_V1';$labels=@('CODING','GENERAL','REASONING')
        }elseif($publisher -ceq 'HuggingFaceTB' -and
            $intro -match 'We developed the instruct version through supervised fine-tuning' -and
            $intro -match 'capable of solving a wide range of tasks' -and
            $intro -match '\b(?:text rewriting|summarization)\b' -and
            $intro -cmatch 'https://github\.com/huggingface/smollm'){
            $rule='HF_CONVERSION_BASE_CARD_V1';$labels=@('GENERAL','REASONING')
        }
        if(!$rule){return}
        [ordered]@{RuleId=$rule;Specialties=$labels;BaseSourceRevision=$verified.SourceRevision
            BaseSourceSha256=$verified.SourceSha256;BaseSourceMetadataSha256=$verified.MetadataSha256}
    }catch{return}
}
function Get-AdaptiveFirstPartyCardRule {
    param($Source)
    $result=[ordered]@{Status='SOURCE_RULE_REVIEW_REQUIRED';Reason='SOURCE_NOT_VERIFIED';RuleId=$null
        ActualDeveloper=$null;BaseDeveloper=$null;Specialties=@()}
    try{
        if($Source.Status -cne 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED' -or
            !(Test-AdaptiveHuggingFaceRepositoryId $Source.Repository) -or
            $Source.Revision -cnotmatch '^[a-f0-9]{40}$' -or $Source.GgufFileListTruncated){return $result}
        $metadata=[Convert]::FromBase64String($Source.MetadataBase64);$raw=[Convert]::FromBase64String($Source.ModelCardBase64)
        if(!$metadata.Length -or $metadata.Length -gt 128KB -or !$raw.Length -or $raw.Length -gt 128KB -or
            (Get-AdaptiveSha256 $metadata) -cne $Source.MetadataSha256 -or (Get-AdaptiveSha256 $raw) -cne $Source.SourceSha256){return $result}
        $reparsed=Get-AdaptiveUpstreamSourceObservation $Source.Repository ([datetime]::UtcNow.AddSeconds(5)) {
            param($repo,$kind,$revision,$until)
            if($kind -ceq 'metadata'){return ,$metadata};return ,$raw
        } -PinnedRevision $Source.Revision
        if($reparsed.Status -cne 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED'){return $result}
        foreach($field in @('RepositoryOwner','ReportedAuthor','BaseModels','BaseModelRelation','PipelineTag','GgufFiles','GgufFileListTruncated','SourceRevision')){
            if((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @{Value=$Source[$field]})) -cne
                (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @{Value=$reparsed[$field]}))){return $result}
        }
        $publisher=$Source.Repository.Split('/')[0];$map=Get-AdaptivePublisherNamespaceMap
        $result.Reason='PUBLISHER_OR_AUTHOR_NOT_VERIFIED'
        if($publisher -cnotin @($map.Keys) -or $Source.RepositoryOwner -cne $publisher -or $Source.ReportedAuthor -cne $publisher){return $result}
        $result.Reason='BASE_OR_DERIVATION_REVIEW_REQUIRED'
        if($Source.BaseModelRelation -and $Source.BaseModelRelation -cnotin @('quantized','quantization')){return $result}
        $bases=@($Source.BaseModels)
        if($bases.Count -gt 1 -or @($bases|Where-Object {!(Test-AdaptiveHuggingFaceRepositoryId $_) -or $_.Split('/')[0] -cne $publisher}).Count){return $result}
        $developer=$map[$publisher]
        $card=[Text.UTF8Encoding]::new($false,$true).GetString($raw)
        # Ignore code examples, commands, citations and later instructions.
        $intro=($card -split '(?im)^#{1,3}\s+(?:quickstart|usage|how to use|getting started|citation|evaluation)\b',2)[0]
        if($intro.Length -gt 24576){$intro=$intro.Substring(0,24576)}
        $intro=($intro -replace '(?ms)^\x60{3}.*?^\x60{3}[^\r\n]*','') -replace '\*\*',''
        $result.Reason='EXPLICIT_AUTHOR_OR_SCOPE_MISSING'
        $labels=[Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
        $rule=$null
        $conversion=Get-AdaptiveConversionBaseRule $Source
        if($conversion){
            $rule=$conversion.RuleId
            foreach($label in $conversion.Specialties){$null=$labels.Add($label)}
            $result.BaseSourceRevision=$conversion.BaseSourceRevision
            $result.BaseSourceSha256=$conversion.BaseSourceSha256
            $result.BaseSourceMetadataSha256=$conversion.BaseSourceMetadataSha256
        }
        # Reviewed official Qwen card templates, not names or versions.
        if($conversion){
            # The original publisher's explicit task statement supplies
            # scope only for a declared conversion, not an arbitrary tune.
        }elseif($publisher -ceq 'Qwen' -and $bases.Count -eq 1 -and
            $intro -match 'proprietary model of the Qwen family, specifically designed for text embedding and ranking tasks' -and
            $intro -match '(?im)^\s*-\s*Model Type:\s*Text Embedding\s*$' -and
            $intro -cmatch 'https://github\.com/QwenLM/' -and $intro -cmatch 'https://qwenlm\.github\.io/' -and
            (!$Source.PipelineTag -or $Source.PipelineTag -cin @('feature-extraction','sentence-similarity'))){
            $rule='QWEN_EMBEDDING_CARD_V1';$null=$labels.Add('EMBEDDING')
        }elseif($publisher -ceq 'Qwen' -and $bases.Count -eq 1 -and
            $Source.Repository -ceq "$($bases[0])-GGUF" -and
            $intro -notmatch '\b(?:not|unsuitable|unsupported)\s+(?:for\s+)?(?:general[- ]purpose|coding|code generation)' -and
            $intro -cmatch 'https://github\.com/QwenLM/' -and $intro -cmatch 'https://qwenlm\.github\.io/' -and
            $intro -match '(?:built upon extensive training|we scale up the training tokens)' -and
            $Source.PipelineTag -cin @('text-generation','image-text-to-text')){
            $rule='QWEN_FIRST_PARTY_CARD_V1'
            if($intro -match '\bgeneral-purpose dialogue\b|\bgeneral competencies\b'){$null=$labels.Add('GENERAL')}
            if($intro -match '\bcode generation\b|\bcode-specific\b|\band coding\b'){$null=$labels.Add('CODING')}
            if($intro -match '\breasoning\b'){$null=$labels.Add('REASONING')}
            if($Source.PipelineTag -ceq 'image-text-to-text'){$null=$labels.Add('VISION')}
        }else{
            $author=[regex]::Match($intro,'(?im)^\s*(?:[-*]\s*)?Developed by\s*:\s*([^\r\n]+)\s*$')
            $use=[regex]::Match($intro,'(?im)^\s*(?:[-*]\s*)?Intended use\s*:\s*([^\r\n]+)\s*$')
            if(!$author.Success -or !$use.Success -or ($author.Groups[1].Value.Trim() -ine $developer -and
                $author.Groups[1].Value.Trim() -ine $publisher)){return $result}
            $scope=$use.Groups[1].Value.Trim()
            if($scope -match '\b(?:not|except|avoid|unsupported)\b'){return $result}
            $rule='EXPLICIT_DEVELOPER_INTENDED_USE_V1'
            if($Source.PipelineTag -cin @('text-generation','image-text-to-text')){
                if($scope -match '\bgeneral[- ]purpose\b|\bopen-domain conversation\b'){$null=$labels.Add('GENERAL')}
                if($scope -match '\bcoding\b|\bcode generation\b|\bprogramming\b'){$null=$labels.Add('CODING')}
                if($scope -match '\breasoning\b'){$null=$labels.Add('REASONING')}
                if($Source.PipelineTag -ceq 'image-text-to-text' -and $scope -match '\bvision\b|\bimage understanding\b'){$null=$labels.Add('VISION')}
            }elseif($Source.PipelineTag -cin @('feature-extraction','sentence-similarity') -and $scope -match '\bembeddings?\b'){$null=$labels.Add('EMBEDDING')}
            elseif($Source.PipelineTag -cin @('automatic-speech-recognition','text-to-speech') -and $scope -match '\bspeech\b|\baudio\b'){$null=$labels.Add('AUDIO')}
            elseif($Source.PipelineTag -ceq 'translation' -and $scope -match '\btranslation\b'){$null=$labels.Add('TRANSLATION')}
        }
        if(!$labels.Count -or ('GENERAL' -cnotin $labels -and 'CODING' -cnotin $labels -and
            !@($labels|Where-Object {$_ -cin @('EMBEDDING','AUDIO','TRANSLATION')}).Count)){return $result}
        $result.Status='FIRST_PARTY_CARD_RULE_VERIFIED';$result.Reason='EXPLICIT_CARD_RULE';$result.RuleId=$rule
        $result.ActualDeveloper=$developer;$result.BaseDeveloper=if($bases.Count){$developer}else{$null}
        $result.Specialties=@(foreach($label in $labels){$label})
    }catch{$result.Reason='SOURCE_RULE_INVALID'}
    $result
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
# Independent metadata-only historical search. Size proximity and family
# name ONLY prioritize requests; exact LFS SHA-256 AND size plus the same
# first-party card rule are still mandatory for any resulting receipt.
function Get-AdaptiveHistoricalQwenSources {
    param($Catalog,$SourceRows,[datetime]$Deadline,[scriptblock]$Fetcher)
    $weights=@(foreach($row in $Catalog.Candidates){
        if($row.Status -cne 'REMOTE_REVIEW_REQUIRED' -or $row.DraftConfig -or $row.Family -notmatch 'qwen'){continue}
        $w=@($row.ModelWeightDescriptors)
        if($w.Count -eq 1 -and $w[0].Digest -cmatch '^[a-f0-9]{64}$' -and $w[0].Bytes -gt 0){$w[0]}
    })
    $targeted=@(Get-AdaptiveQwenSourceHints $Catalog)
    $plan=@(foreach($source in $SourceRows){
        if($source.Repository -cnotmatch '^Qwen/' -or !@($source.GgufFiles).Count){continue}
        $isTargeted=($source.Repository -cin $targeted)
        $rule=Get-AdaptiveFirstPartyCardRule $source
        if(!$isTargeted -and ($rule.Status -cne 'FIRST_PARTY_CARD_RULE_VERIFIED' -or
            ('GENERAL' -cnotin $rule.Specialties -and 'CODING' -cnotin $rule.Specialties))){continue}
        $best=[long]::MaxValue;$exact=$false
        $sourceWeights=if($source.Repository -cin $targeted){
            @(foreach($candidate in $Catalog.Candidates){
                if($candidate.Status -cne 'REMOTE_REVIEW_REQUIRED' -or $candidate.DraftConfig){continue}
                $hints=@(Get-AdaptiveQwenSourceHints @{Candidates=@($candidate)})
                if($source.Repository -cin $hints){$candidate.ModelWeightDescriptors|Where-Object {$_.Digest -cmatch '^[a-f0-9]{64}$' -and $_.Bytes -gt 0}}
            })
        }else{$weights}
        if(!$sourceWeights.Count){continue}
        $matchedWeightKeys=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach($file in $source.GgufFiles){
            foreach($weight in $sourceWeights){
                if($file.Digest -ceq $weight.Digest -and $file.Bytes -eq $weight.Bytes){$null=$matchedWeightKeys.Add("$($weight.Digest)/$($weight.Bytes)");continue}
                $delta=[math]::Abs([long]$file.Bytes-[long]$weight.Bytes)
                if($delta -lt $best){$best=$delta}
            }
        }
        $exact=if($isTargeted){@($sourceWeights|Where-Object {!$matchedWeightKeys.Contains("$($_.Digest)/$($_.Bytes)")}).Count -eq 0}else{$matchedWeightKeys.Count -gt 0}
        # Exact targeted repositories can have been requantized upstream;
        # a current byte-size mismatch is not a reason to skip their history.
        # Historical observations still require exact digest AND size.
        if(!$exact -and ($isTargeted -or $best -le 1MB)){[ordered]@{Source=$source;Delta=$best;Repository=$source.Repository;Targeted=$isTargeted}}
    })
    $receipts=[Collections.Generic.List[object]]::new();$kept=[Collections.Generic.List[object]]::new()
    $requested=@($plan|Sort-Object @{Expression={$_.Targeted};Descending=$true},Delta,Repository|Select-Object -First 4)
    foreach($item in $requested){
        if($Deadline -le [datetime]::UtcNow.AddSeconds(2)){break}
        $source=$item.Source
        $entry=[ordered]@{Repository=$source.Repository;FromRevision=$source.Revision;SchedulingDeltaBytes=$item.Delta
            Status='HISTORY_QUERY_FAILED';HistorySha256=$null;Revisions=@()}
        $attempts=[Collections.Generic.List[object]]::new()
        try{
            [byte[]]$raw=& $Fetcher $source.Repository 'history' $source.Revision $Deadline
            if(!$raw.Length -or $raw.Length -gt 128KB){throw 'SOURCE: invalid history bytes.'}
            $json=[Text.UTF8Encoding]::new($false,$true).GetString($raw)
            if($json.TrimStart() -notmatch '^\['){throw 'SOURCE: history array expected.'}
            $items=ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate -ErrorAction Stop
            if($items -isnot [Collections.IList] -or !$items.Count -or $items[0].id -cne $source.Revision){throw 'SOURCE: history head mismatch.'}
            $entry.HistorySha256=Get-AdaptiveSha256 $raw;$entry.Status='HISTORY_FIRST_PAGE_OBSERVED'
            $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $null=$seen.Add($source.Revision)
            foreach($commit in $items){
                if($Deadline -le [datetime]::UtcNow.AddSeconds(2) -or $attempts.Count -ge 4){break}
                if($commit.id -cnotmatch '^[a-f0-9]{40}$' -or !$seen.Add([string]$commit.id)){continue}
                $old=Get-AdaptiveUpstreamSourceObservation $source.Repository $Deadline $Fetcher -PinnedRevision $commit.id
                $sourceMatches=@(Get-AdaptiveSourceWeightMatches $Catalog @($old))
                $attempts.Add([ordered]@{Revision=$commit.id;Status=$old.Status;MetadataSha256=$old.MetadataSha256
                    SourceSha256=$old.SourceSha256;ExactMatchedTags=$sourceMatches.Count})
                if($sourceMatches.Count){$kept.Add($old)}
            }
        }catch{$entry.ErrorType=$_.Exception.GetType().FullName;$entry.ErrorSha256=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($_.Exception.Message))}
        $entry.Revisions=$attempts.ToArray();$receipts.Add($entry)
    }
    [ordered]@{Coverage='FIRST_PAGE_MAX_4_REPOSITORIES_4_PRIOR_REVISIONS';EligibleRepositoryHints=$plan.Count
        Repositories=$receipts.ToArray();Observations=$kept.ToArray()}
}
# Git object identity supplements, never replaces, SHA-256 of the raw
# document. This is the published Git blob identifier, not a model digest.
function Get-AdaptiveGitBlobIdentity {
    param([byte[]]$Bytes)
    $prefix=[Text.Encoding]::ASCII.GetBytes("blob $($Bytes.Length)"+[char]0)
    [byte[]]$framed=$prefix+$Bytes
    [Convert]::ToHexString([Security.Cryptography.SHA1]::HashData($framed)).ToLowerInvariant()
}
function Get-AdaptiveDocumentedRegistryTags {
    param($Document,[byte[]]$Bytes)
    if(!$Bytes.Length -or $Bytes.Length -gt 128KB -or (Get-AdaptiveGitBlobIdentity $Bytes) -cne $Document.GitBlob){throw 'SOURCE: pinned publication document changed.'}
    $body=[Text.UTF8Encoding]::new($false,$true).GetString($Bytes)
    if($Document.Id -ceq 'QWEN3_OLLAMA_DOCUMENTATION'){
        if(!$body.Contains('We are making the weights of Qwen3 available to the public') -or
            !$body.Contains('general-purpose chat') -or !$body.Contains('https://huggingface.co/Qwen')){throw 'SOURCE: missing reviewed author/scope markers.'}
        $section=[regex]::Match($body,'(?ms)^### Ollama\r?\n(?<section>.*?)(?=^### |\z)')
        if(!$section.Success){throw 'SOURCE: missing Ollama section.'}
        $sourceMatches=[regex]::Matches($section.Groups['section'].Value,'(?m)^ollama run (?<tag>[a-z0-9][a-z0-9._-]*:[a-zA-Z0-9_][a-zA-Z0-9._-]*)[ \t]*\r?$')
    }elseif($Document.Id -ceq 'QWEN25_OLLAMA_DOCUMENTATION'){
        if(!$body.Contains('Qwen2.5 is officially on Ollama') -or !$body.Contains('Qwen2.5-Instruct models of different sizes') -or
            !$body.Contains('You are Qwen, created by Alibaba Cloud. You are a helpful assistant.')){throw 'SOURCE: missing reviewed author/scope markers.'}
        $section=[regex]::Match($body,'(?ms)^## Quickstart\r?\n(?<section>.*?)(?=^## |\z)')
        if(!$section.Success){throw 'SOURCE: missing Quickstart section.'}
        $sourceMatches=[regex]::Matches($section.Groups['section'].Value,'(?m)^-\s+\x60ollama run (?<tag>[a-z0-9][a-z0-9._-]*:[a-zA-Z0-9_][a-zA-Z0-9._-]*)\x60[ \t]*\r?$')
    }else{throw 'SOURCE: unknown reviewed publication document.'}
    @($sourceMatches|ForEach-Object {$_.Groups['tag'].Value}|Sort-Object -CaseSensitive -Unique)
}
function Get-AdaptiveRegistryPublicationDocumentBytes {
    param($Document,[datetime]$Deadline)
    $allowed=@(Get-AdaptiveRegistryPublicationDocuments|Where-Object Id -ceq $Document.Id)
    if($allowed.Count -ne 1 -or $Document.Repository -cne $allowed[0].Repository -or
        $Document.Revision -cne $allowed[0].Revision -or $Document.Path -cne $allowed[0].Path -or
        $Document.GitBlob -cne $allowed[0].GitBlob){throw 'SOURCE: document outside reviewed source set.'}
    $seconds=[math]::Min(15.0,($Deadline-[datetime]::UtcNow).TotalSeconds)
    if($seconds -le 0){throw 'SOURCE: deadline reached.'}
    $handler=[Net.Http.HttpClientHandler]::new();$handler.AllowAutoRedirect=$false;$handler.UseProxy=$false;$handler.UseCookies=$false
    $client=[Net.Http.HttpClient]::new($handler);$cts=[Threading.CancellationTokenSource]::new([timespan]::FromSeconds($seconds))
    $response=$null;$stream=$null;$memory=$null
    try{
        $url="https://raw.githubusercontent.com/$($Document.Repository)/$($Document.Revision)/$($Document.Path)"
        $response=$client.GetAsync($url,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cts.Token).GetAwaiter().GetResult()
        $null=$response.EnsureSuccessStatusCode()
        if($response.Content.Headers.ContentLength -gt 128KB){throw 'SOURCE: document exceeds budget.'}
        $stream=$response.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult()
        $memory=[IO.MemoryStream]::new();$buffer=[byte[]]::new(8192)
        while(($n=$stream.ReadAsync($buffer,0,$buffer.Length,$cts.Token).GetAwaiter().GetResult()) -gt 0){
            if($memory.Length+$n -gt 128KB){throw 'SOURCE: document exceeds budget.'}
            $memory.Write($buffer,0,$n)
        }
        return ,$memory.ToArray()
    }finally{
        if($memory){$memory.Dispose()};if($stream){$stream.Dispose()};if($response){$response.Dispose()};$cts.Dispose();$client.Dispose()
    }
}
# Only exact commands published by the developer and a freshly retrieved
# official registry manifest can bind a documented distribution. Alias
# inheritance is by identical full manifest, same family and config only.
# It does not attest to the upstream quantization build or tensor equality.
function Get-AdaptiveDocumentedRegistryEvidence {
    param($Catalog,[datetime]$Deadline,
        [scriptblock]$DocumentFetcher={param($doc,$until) Get-AdaptiveRegistryPublicationDocumentBytes $doc $until},
        [scriptblock]$ManifestFetcher={param($family,$tag,$until) Get-AdaptiveRegistryManifest $family $tag $until -IncludeRaw},
        $PreviousSelection,[string]$PreferredWeight='Q2_K')
    if($PreviousSelection){Assert-AdaptiveDocumentedRegistryEvidence $PreviousSelection}
    $previousProof=$PreviousSelection.RegistryPublicationEvidence
    $docs=[Collections.Generic.List[object]]::new();$bindings=[Collections.Generic.List[object]]::new();$receipts=[Collections.Generic.List[object]]::new()
    $issues=[Collections.Generic.List[object]]::new()
    foreach($doc in @(Get-AdaptiveRegistryPublicationDocuments|Sort-Object @{Expression={if($_.Id -ceq 'QWEN25_OLLAMA_DOCUMENTATION'){0}else{1}}})){
        $savedDocuments=@($previousProof.Documents|Where-Object Id -ceq $doc.Id)
        if($savedDocuments.Count -gt 1){throw 'SOURCE: duplicate stored publication document.'}
        if(!$savedDocuments.Count -and $Deadline -le [datetime]::UtcNow){continue}
        try{
            if($savedDocuments.Count){
                if($savedDocuments[0].BytesBase64.Length -gt 175000 -or $savedDocuments[0].GitBlob -cne $doc.GitBlob){throw 'SOURCE: stored publication identity changed.'}
                [byte[]]$raw=[Convert]::FromBase64String($savedDocuments[0].BytesBase64)
                if((Get-AdaptiveSha256 $raw) -cne $savedDocuments[0].Sha256){throw 'SOURCE: stored publication hash changed.'}
            }else{[byte[]]$raw=& $DocumentFetcher $doc $Deadline}
            $tags=@(Get-AdaptiveDocumentedRegistryTags $doc $raw)
            $sourceSha=Get-AdaptiveSha256 $raw
            $docs.Add([ordered]@{Id=$doc.Id;Sha256=$sourceSha;GitBlob=$doc.GitBlob;BytesBase64=[Convert]::ToBase64String($raw)})
            $targets=@(foreach($candidate in $Catalog.Candidates){
                if($candidate.Status -cne 'REMOTE_REVIEW_REQUIRED' -or $candidate.DraftConfig){continue}
                if($candidate.Name -cin $tags){[ordered]@{Candidate=$candidate;PublisherTag=$null};continue}
                $publisherTag=Get-AdaptiveDocumentedVariantParent $doc $candidate
                if($publisherTag -and $publisherTag -cin $tags){[ordered]@{Candidate=$candidate;PublisherTag=$publisherTag}}
            })
            foreach($entry in @($targets|Sort-Object @{Expression={if($_.PublisherTag -and $_.Candidate.Quantization -ceq $PreferredWeight){0}elseif(!$_.PublisherTag){1}else{2}}},@{Expression={$_.Candidate.SizeBytes}},@{Expression={$_.Candidate.Name}})){
                $target=$entry.Candidate;$name=$target.Name
                if(@($Catalog.Candidates|Where-Object Name -ceq $name).Count -ne 1){continue}
                $savedBindings=@($previousProof.Bindings|Where-Object {$_.DocumentId -ceq $doc.Id -and $_.DocumentedTag -ceq $name -and $_.ManifestDigest -ceq $target.Digest -and [string]$_.PublisherTag -ceq [string]$entry.PublisherTag})
                if($savedBindings.Count -gt 1){throw 'SOURCE: duplicate stored registry binding.'}
                if(!$savedBindings.Count -and $Deadline -le [datetime]::UtcNow){continue}
                try{
                    if($savedBindings.Count){
                        if($savedBindings[0].RawManifestBase64.Length -gt 88000){throw 'SOURCE: stored manifest exceeds byte bound.'}
                        $live=@{RawBytes=[Convert]::FromBase64String($savedBindings[0].RawManifestBase64)}
                    }else{$live=& $ManifestFetcher $target.Family $target.Tag $Deadline}
                    if($live.RawBytes -isnot [byte[]] -or $live.RawBytes.Length -gt 64KB){throw 'SOURCE: missing bounded raw registry manifest.'}
                    $manifest=ConvertFrom-AdaptiveRegistryManifest $live.RawBytes ''
                    if($manifest.Digest -cne $target.Digest -or $manifest.ConfigDigest -cne $target.ConfigDigest){throw 'SOURCE: documented tag changed since catalog observation.'}
                    $weights=@($manifest.Descriptors|Where-Object MediaType -ceq 'application/vnd.ollama.image.model')
                    if($weights.Count -ne 1){throw 'SOURCE: expected one model layer.'}
                    $binding=[ordered]@{DocumentId=$doc.Id;DocumentedTag=$name;ManifestDigest=$manifest.Digest;RawManifestBase64=[Convert]::ToBase64String($live.RawBytes)}
                    if($entry.PublisherTag){$binding.PublisherTag=$entry.PublisherTag}
                    $bindings.Add($binding)
                    $receiptRows=if($entry.PublisherTag){@($target)}else{@($Catalog.Candidates|Where-Object {$_.Family -ceq $target.Family -and $_.Digest -ceq $target.Digest -and $_.ConfigDigest -ceq $target.ConfigDigest})}
                    foreach($row in $receiptRows){
                        $e=[ordered]@{Method='PUBLISHER_DOCUMENTED_REGISTRY_V1';Name=$row.Name;ManifestDigest=$row.Digest
                            ActualDeveloper='Alibaba / Qwen';BaseDeveloper='Alibaba / Qwen';Distributor='Ollama';Specialties=@($doc.Specialties)
                            SourceRevision="https://github.com/$($doc.Repository)/blob/$($doc.Revision)/$($doc.Path)"
                            SourceSha256=$sourceSha;SourceReviewed=$true;PublicationDocumentId=$doc.Id;PublicationGitBlob=$doc.GitBlob
                            DocumentedTag=$name;RegistryConfigDigest=$manifest.ConfigDigest;ModelBlobDigest=$weights[0].Digest;ModelBytes=$weights[0].Bytes}
                        if($entry.PublisherTag){$e.PublisherTag=$entry.PublisherTag;$e.PublicationScope='OFFICIAL_LIBRARY_QUANTIZED_DISTRIBUTION_V1'}
                        if(Test-AdaptiveDocumentedRegistryReceipt $row $e){$receipts.Add($e)}
                    }
                }catch{$issues.Add([ordered]@{DocumentId=$doc.Id;Tag=$name;Status='REGISTRY_BINDING_UNVERIFIED';ErrorType=$_.Exception.GetType().FullName})}
            }
        }catch{$issues.Add([ordered]@{DocumentId=$doc.Id;Status='DOCUMENT_UNVERIFIED';ErrorType=$_.Exception.GetType().FullName})}
    }
    [ordered]@{Scope='PUBLISHER_DOCUMENTED_DISTRIBUTION_NOT_UPSTREAM_TENSOR_EQUIVALENCE';Documents=$docs.ToArray();Bindings=$bindings.ToArray();Issues=$issues.ToArray();Receipts=$receipts.ToArray()}
}
function Assert-AdaptiveDocumentedRegistryEvidence {
    param($Catalog)
    $rows=@($Catalog.Candidates|Where-Object {$_.SelectionEvidence.Method -ceq 'PUBLISHER_DOCUMENTED_REGISTRY_V1'})
    if(!$rows.Count){return}
    $proof=$Catalog.RegistryPublicationEvidence
    if(!$proof -or $proof.Scope -cne 'PUBLISHER_DOCUMENTED_DISTRIBUTION_NOT_UPSTREAM_TENSOR_EQUIVALENCE'){throw 'SELECTION: missing publication evidence.'}
    $docIndex=@{};$bindingIndex=@{}
    foreach($source in $proof.Documents){
        $doc=@(Get-AdaptiveRegistryPublicationDocuments|Where-Object Id -ceq $source.Id)
        if($doc.Count -ne 1 -or $docIndex.ContainsKey($source.Id) -or $source.BytesBase64.Length -gt 175000){throw 'SELECTION: invalid publication evidence.'}
        [byte[]]$raw=[Convert]::FromBase64String($source.BytesBase64)
        if((Get-AdaptiveSha256 $raw) -cne $source.Sha256 -or $source.GitBlob -cne $doc[0].GitBlob){throw 'SELECTION: publication evidence hash mismatch.'}
        $docIndex.Add($source.Id,@{Sha256=$source.Sha256;Tags=@(Get-AdaptiveDocumentedRegistryTags $doc[0] $raw)})
    }
    $tagIndex=@{};foreach($candidate in $Catalog.Candidates){$tagIndex[$candidate.Name]=$candidate}
    foreach($binding in $proof.Bindings){
        $key="$($binding.DocumentId)|$($binding.DocumentedTag)"
        if(!$docIndex.ContainsKey($binding.DocumentId) -or
            $bindingIndex.ContainsKey($key) -or $binding.RawManifestBase64.Length -gt 88000){throw 'SELECTION: invalid documented registry binding.'}
        if($binding.PublisherTag){
            $doc=@(Get-AdaptiveRegistryPublicationDocuments|Where-Object Id -ceq $binding.DocumentId)
            if($doc.Count -ne 1 -or $binding.PublisherTag -cnotin $docIndex[$binding.DocumentId].Tags -or
                (Get-AdaptiveDocumentedVariantParent $doc[0] $tagIndex[$binding.DocumentedTag]) -cne $binding.PublisherTag){throw 'SELECTION: invalid documented variant parent.'}
        }elseif($binding.DocumentedTag -cnotin $docIndex[$binding.DocumentId].Tags){throw 'SELECTION: undocumented registry tag.'}
        $manifest=ConvertFrom-AdaptiveRegistryManifest ([Convert]::FromBase64String($binding.RawManifestBase64)) ''
        $documented=$tagIndex[$binding.DocumentedTag]
        if($manifest.Digest -cne $binding.ManifestDigest -or !$documented -or
            $documented.Name -cne $binding.DocumentedTag -or $documented.Digest -cne $manifest.Digest -or
            $documented.ConfigDigest -cne $manifest.ConfigDigest){throw 'SELECTION: registry evidence or documented tag changed.'}
        $bindingIndex.Add($key,@{Manifest=$manifest;PublisherTag=$binding.PublisherTag})
    }
    foreach($row in $rows){
        $e=$row.SelectionEvidence;$key="$($e.PublicationDocumentId)|$($e.DocumentedTag)"
        if(!(Test-AdaptiveDocumentedRegistryReceipt $row $e) -or !$bindingIndex.ContainsKey($key) -or
            $docIndex[$e.PublicationDocumentId].Sha256 -cne $e.SourceSha256 -or $row.SelectionStatus -cne 'SELECTION_CANDIDATE'){throw 'SELECTION: invalid documented receipt.'}
        if($bindingIndex[$key].PublisherTag -cne $e.PublisherTag){throw 'SELECTION: publication scope mismatch.'}
        $manifest=$bindingIndex[$key].Manifest
        $weights=@($manifest.Descriptors|Where-Object MediaType -ceq 'application/vnd.ollama.image.model')
        if($manifest.Digest -cne $row.Digest -or $manifest.ConfigDigest -cne $row.ConfigDigest -or
            $weights.Count -ne 1 -or $weights[0].Digest -cne $e.ModelBlobDigest -or $weights[0].Bytes -ne $e.ModelBytes){
            throw 'SELECTION: publication manifest identity mismatch.'
        }
    }
}

# Preserve stronger receipts and conflicts. No source network requests.
function Add-AdaptiveV38NameSelection {
    param($Catalog)
    $conflicts=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($name in @($Catalog.SourceReviewConflicts)){if($name){$null=$conflicts.Add([string]$name)}}
    $changed=$false
    foreach($row in $Catalog.Candidates){
        if($row.SelectionEvidence -or $conflicts.Contains($row.Name)){continue}
        $receipt=Get-AdaptiveV38ModelNameReceipt $row
        if(!$receipt){continue}
        $row.SelectionEvidence=$receipt
        $row.SelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $receipt)
        $changed=$true
    }
    if($changed){
        $document=[ordered]@{Schema=1;Reviews=@($Catalog.Candidates|Where-Object SelectionEvidence|Sort-Object Name -CaseSensitive|ForEach-Object SelectionEvidence)}
        $Catalog.AutomaticSelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $document)
        return (Update-AdaptiveCatalogInventory $Catalog)
    }
    $Catalog
}
function Complete-AdaptiveV38PendingNameSelection {
    param($Catalog)
    if(!$Catalog.SourcePublisherDiscovery){throw 'SELECTION: prior source sweep required.'}
    $pending=@($Catalog.SourcePublisherDiscovery.DeferredRepositories|Where-Object {$_})
    $resolved=@(foreach($repo in $pending){Get-AdaptiveV38RepositoryNameDecision $repo})
    $Catalog.V38TemporaryNameResolution=[ordered]@{Method='OWNER_APPROVED_NAME_REGEX_V38';ReviewedRepositoryCount=$resolved.Count
        UnresolvedRepositoryCount=$pending.Count-$resolved.Count;Repositories=$resolved}
    Add-AdaptiveV38NameSelection $Catalog
}

function Set-AdaptiveAutomaticReviewedSelection {
    param($Catalog,[datetime]$Deadline,
        [scriptblock]$Fetcher={param($repo,$kind,$revision,$until) Get-AdaptiveHuggingFaceSourceBytes $repo $kind $revision $until},
        $Claims=(Get-AdaptiveReviewedSourceClaims),[switch]$EnablePublisherDiscovery,[switch]$EnableHistoricalSources,
        [switch]$EnablePagination,$PreviousSelection,[switch]$EnableDocumentedRegistry,
        [ValidateRange(1,64)][int]$MaximumDynamicRepositories=16,[ValidateRange(1,64)][int]$SourceThrottleLimit=16,[string]$PreferredWeight='Q2_K')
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
                $sourceMatches=@(Get-AdaptiveSourceWeightMatches @{Candidates=$eligible} @($source))
                $targetKeys=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                foreach($match in $sourceMatches){$null=$targetKeys.Add("$($match.Name)|$($match.ManifestDigest)")}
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
    $publication=$null
    if($EnableDocumentedRegistry){
        # Replay only matching immutable raw bindings; new or changed tags
        # receive their own bounded review instead of inheriting a prior receipt.
        $remaining=($Deadline-[datetime]::UtcNow).TotalSeconds
        $docDeadline=[datetime]::UtcNow.AddSeconds([math]::Max(0,[math]::Min(25,$remaining/2)))
        $publication=Get-AdaptiveDocumentedRegistryEvidence $Catalog $docDeadline -PreviousSelection $PreviousSelection -PreferredWeight $PreferredWeight
    }
    if($EnablePublisherDiscovery){
        $batch=if($PSBoundParameters.ContainsKey('Fetcher')){
            Get-AdaptivePublisherSourceBatch $Catalog $Deadline -MaximumRepositories $MaximumDynamicRepositories -ThrottleLimit $SourceThrottleLimit -Fetcher $Fetcher -EnablePagination:$EnablePagination -PreviousSelection $PreviousSelection
        }else{Get-AdaptivePublisherSourceBatch $Catalog $Deadline -MaximumRepositories $MaximumDynamicRepositories -ThrottleLimit $SourceThrottleLimit -EnablePagination:$EnablePagination -PreviousSelection $PreviousSelection}
        $ruleSources=[Collections.Generic.List[object]]::new()
        $ruleIndex=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        $evidenceBytes=0L;$deferredEvidence=0
        # Query original cards only when the observed GGUF has an exact
        # manifest-layer match. Deduplicate and bound these extra requests.
        $dynamicSources=@($batch.Observations)
        $history=$null
        if($EnableHistoricalSources){
            $history=Get-AdaptiveHistoricalQwenSources $Catalog $dynamicSources $Deadline $Fetcher
            foreach($old in @($history.Observations)){$old.HistoricalObservation=$true}
            $dynamicSources+=@($history.Observations)
        }
        $priorKeys=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        if($PreviousSelection){
            $priorSources=@($PreviousSelection.SourceReviewObservations|Where-Object {
                !$_.ReviewedClaimSha256 -and $_.Status -ceq 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED'
            })
            foreach($source in $priorSources){$null=$priorKeys.Add("$($source.Repository)|$($source.Revision)")}
            $dynamicSources=$priorSources+$dynamicSources
        }
        $sourceKeys=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $dynamicSources=@($dynamicSources|Where-Object {$sourceKeys.Add("$($_.Repository)|$($_.Revision)")})
        $allMatches=@(Get-AdaptiveSourceWeightMatches $Catalog $dynamicSources)
        $matchedRepos=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach($match in $allMatches){foreach($binding in $match.Matches){$null=$matchedRepos.Add($binding.Repository)}}
        $baseCache=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        $completed=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach($id in $batch.PreviousCompleted){$null=$completed.Add($id)}
        $sourceReceipts=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        if($PreviousSelection){foreach($entry in @($PreviousSelection.SourcePublisherDiscovery.SourceReceipts)){if($entry.Repository){$copy=@{}+$entry;$copy.RawEvidenceRetained=$false;$sourceReceipts[$entry.Repository]=$copy}}}
        $baseFetches=0
        # Retain previous exact evidence first, then newly matched sources.
        $dynamicSources=@($dynamicSources|Sort-Object @{Expression={
            if($matchedRepos.Contains($_.Repository) -and $priorKeys.Contains("$($_.Repository)|$($_.Revision)")){0}
            elseif($matchedRepos.Contains($_.Repository)){1}else{2}
        }},Repository,Revision)
        foreach($source in $dynamicSources){
            if($matchedRepos.Contains($source.Repository)){
                $baseRepo=Get-AdaptiveConversionBaseRepository $source
                if($baseRepo){
                    if(!$baseCache.ContainsKey($baseRepo) -and $source.BaseSourceObservation.Status -ceq 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED'){$baseCache.Add($baseRepo,$source.BaseSourceObservation)}
                    if(!$baseCache.ContainsKey($baseRepo) -and $baseCache.Count -lt 8 -and $Deadline -gt [datetime]::UtcNow){
                        $baseCache.Add($baseRepo,(Get-AdaptiveUpstreamSourceObservation $baseRepo $Deadline $Fetcher));$baseFetches++
                    }
                    if($baseCache.ContainsKey($baseRepo)){$source.BaseSourceObservation=$baseCache[$baseRepo]}
                }
            }
            $rule=Get-AdaptiveFirstPartyCardRule $source
            $source.RuleDecision=$rule
            [byte[]]$evidenceRaw=Get-AdaptiveJsonBytes $source
            $cost=$evidenceRaw.Length
            # Keep complete CAT-01 snapshots below their existing 64 MiB
            # cap; never create a rule receipt if its evidence was omitted.
            if($EnablePagination -and !$source.HistoricalObservation){
                $sourceReceipts[$source.Repository]=[ordered]@{Repository=$source.Repository;Revision=$source.Revision;Status=$source.Status
                    MetadataSha256=$source.MetadataSha256;SourceSha256=$source.SourceSha256;ExactMatch=$matchedRepos.Contains($source.Repository)
                    GgufFiles=@($source.GgufFiles|Where-Object {$_}).Count;GgufFileListSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @{Files=@($source.GgufFiles)});RawEvidenceRetained=$false}
            }
            if($evidenceBytes+$cost -gt 3MB){
                $deferredEvidence++
                # For the fixed catalog, a complete, nontruncated file list
                # with no exact match can be recorded compactly. Only matched
                # sources require raw evidence for an admission receipt.
                if($EnablePagination -and !$source.HistoricalObservation -and $source.Status -ceq 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED' -and
                    !$source.GgufFileListTruncated -and !$matchedRepos.Contains($source.Repository)){$null=$completed.Add($source.Repository)}
                if($matchedRepos.Contains($source.Repository) -and $priorKeys.Contains("$($source.Repository)|$($source.Revision)")){
                    throw 'SOURCE: cannot preserve prior exact-match evidence within budget.'
                }
                $observations.Add([ordered]@{Repository=$source.Repository;Status='SOURCE_EVIDENCE_BUDGET_DEFERRED';Confidence='UNVERIFIED'})
                continue
            }
            $evidenceBytes+=$cost;$observations.Add($source)
            if($EnablePagination -and !$source.HistoricalObservation){$sourceReceipts[$source.Repository].RawEvidenceRetained=$true}
            if(!$source.HistoricalObservation -and $source.Status -ceq 'MODEL_CARD_COLLECTED_REVIEW_REQUIRED' -and !$source.GgufFileListTruncated){$null=$completed.Add($source.Repository)}
            if($rule.Status -ceq 'FIRST_PARTY_CARD_RULE_VERIFIED'){$ruleSources.Add($source);$ruleIndex.Add("$($source.Repository)|$($source.Revision)",$source)}
        }
        # Keep classification independent of technical eligibility.
        $sourceMatches=@(Get-AdaptiveSourceWeightMatches $Catalog $ruleSources.ToArray())
        $targetIndex=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        foreach($target in $Catalog.Candidates){$targetIndex.Add([string]$target.Name,$target)}
        foreach($match in $sourceMatches){
            if($match.MatchesTruncated){$null=$conflicts.Add($match.Name);continue}
            $target=$targetIndex[$match.Name]
            foreach($binding in $match.Matches){
                $source=$ruleIndex["$($binding.Repository)|$($binding.Revision)"];$rule=$source.RuleDecision
                $receipt=[ordered]@{Method='RULE_VERIFIED_FIRST_PARTY_SOURCE_V1';Name=$target.Name;ManifestDigest=$target.Digest
                    ActualDeveloper=$rule.ActualDeveloper;BaseDeveloper=$rule.BaseDeveloper;Distributor='Ollama'
                    Specialties=@($rule.Specialties);SourceRevision=$source.SourceRevision;SourceSha256=$source.SourceSha256
                    SourceReviewed=$false;SourceRuleId=$rule.RuleId;SourcePublisher=$source.RepositoryOwner
                    SourceRepository=$source.Repository;SourceCommit=$source.Revision;SourceMetadataSha256=$source.MetadataSha256
                    ModelBlobDigest=$match.ModelBlobDigest;ModelBytes=$match.ModelBytes}
                if($rule.BaseSourceRevision){
                    $receipt.BaseSourceRevision=$rule.BaseSourceRevision
                    $receipt.BaseSourceSha256=$rule.BaseSourceSha256
                    $receipt.BaseSourceMetadataSha256=$rule.BaseSourceMetadataSha256
                }
                if(!(Test-AdaptiveRuleSourceReceipt $target $receipt)){continue}
                if($index.ContainsKey($target.Name)){
                    $prior=$index[$target.Name]
                    $priorInScope=('GENERAL' -cin $prior.Specialties -or 'CODING' -cin $prior.Specialties)
                    $newInScope=('GENERAL' -cin $receipt.Specialties -or 'CODING' -cin $receipt.Specialties)
                    if($prior.ActualDeveloper -cne $receipt.ActualDeveloper -or
                        ($prior.BaseDeveloper -and $receipt.BaseDeveloper -and $prior.BaseDeveloper -cne $receipt.BaseDeveloper) -or
                        $priorInScope -ne $newInScope -or
                        ($prior.Method -cne 'EXPLICIT_REVIEWED_MODEL_SOURCE_V1' -and
                            ($prior.Specialties -join ',') -cne ($receipt.Specialties -join ','))){$null=$conflicts.Add($target.Name)}
                }else{$index.Add($target.Name,$receipt)}
            }
        }
        $Catalog.SourcePublisherDiscovery=[ordered]@{Method=$batch.Method;Coverage=$batch.Coverage;Publishers=$batch.Publishers
            RepositoryCount=$batch.RepositoryCount;RepositoryPlan=$batch.RepositoryPlan;AttemptedRepositories=$batch.AttemptedRepositories
            RequestedRepositories=$batch.RequestedRepositories;CompletedRepositories=@($completed|Sort-Object -CaseSensitive)
            CompletedRepositoryCount=$completed.Count;AttemptedRepositoryNames=$batch.AttemptedRepositoryNames
            SourceReceipts=@($sourceReceipts.Values|Sort-Object Repository)
            DeferredRepositories=@($batch.RepositoryPlan|Where-Object {!$completed.Contains($_)});EvidenceBudgetDeferred=$deferredEvidence;RetainedEvidenceBytes=$evidenceBytes
            RuleVerifiedRepositories=$ruleSources.Count;ExactMatchedVariants=$sourceMatches.Count
            ExactMatchedVariantsBeforeRules=$allMatches.Count;OriginalCardsAttempted=$baseFetches
            HistoricalSearch=if($history){[ordered]@{Coverage=$history.Coverage;EligibleRepositoryHints=$history.EligibleRepositoryHints;Repositories=$history.Repositories;RetainedExactMatchObservations=$history.Observations.Count}}else{$null}}
    }
    if($publication){
        foreach($receipt in $publication.Receipts){
            # Preserve stronger exact evidence; conflict with a verified
            # different developer/specialty remains blocked.
            if($index.ContainsKey($receipt.Name)){
                $prior=$index[$receipt.Name]
                if($prior.ActualDeveloper -cne $receipt.ActualDeveloper -or
                    ('GENERAL' -cnotin $prior.Specialties -and 'CODING' -cnotin $prior.Specialties)){$null=$conflicts.Add($receipt.Name)}
            }else{$index.Add($receipt.Name,$receipt)}
        }
        $null=$publication.Remove('Receipts')
        $Catalog.RegistryPublicationEvidence=$publication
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
    Add-AdaptiveV38NameSelection $Catalog
}

# A saved automatic receipt must remain backed by the exact source
# observation, not just a self-consistent receipt hash. No network I/O.
function Assert-AdaptiveRuleSourceCatalogEvidence {
    param($Catalog)
    $rows=@($Catalog.Candidates|Where-Object {$_.SelectionEvidence.Method -ceq 'RULE_VERIFIED_FIRST_PARTY_SOURCE_V1'})
    if(!$rows.Count){return}
    $index=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach($source in @($Catalog.SourceReviewObservations)){
        if(!$source.RuleDecision -or $source.RuleDecision.Status -cne 'FIRST_PARTY_CARD_RULE_VERIFIED'){continue}
        $decision=Get-AdaptiveFirstPartyCardRule $source
        if($decision.Status -cne 'FIRST_PARTY_CARD_RULE_VERIFIED'){throw 'SELECTION: stored source rule no longer verified.'}
        $key="$($source.Repository)|$($source.Revision)|$($source.SourceSha256)|$($source.MetadataSha256)"
        $index.Add($key,@{Source=$source;Decision=$decision})
    }
    foreach($row in $rows){
        $e=$row.SelectionEvidence;$decision=Get-AdaptiveModelSelectionDecision $row
        $key="$($e.SourceRepository)|$($e.SourceCommit)|$($e.SourceSha256)|$($e.SourceMetadataSha256)"
        if(!$index.ContainsKey($key) -or !(Test-AdaptiveRuleSourceReceipt $row $e) -or
            $decision.Status -cnotin @('SELECTION_CANDIDATE','EXCLUDED_SPECIALTY') -or $row.SelectionStatus -cne $decision.Status){
            throw 'SELECTION: missing or changed automatic source evidence.'
        }
        $item=$index[$key];$verified=$item.Decision
        if($e.ActualDeveloper -cne $verified.ActualDeveloper -or $e.BaseDeveloper -cne $verified.BaseDeveloper -or
            $e.SourceRuleId -cne $verified.RuleId -or ($e.Specialties -join ',') -cne ($verified.Specialties -join ',') -or
            [string]$e.BaseSourceRevision -cne [string]$verified.BaseSourceRevision -or
            [string]$e.BaseSourceSha256 -cne [string]$verified.BaseSourceSha256 -or
            [string]$e.BaseSourceMetadataSha256 -cne [string]$verified.BaseSourceMetadataSha256 -or
            !@($item.Source.GgufFiles|Where-Object {$_.Digest -ceq $e.ModelBlobDigest -and $_.Bytes -eq $e.ModelBytes}).Count){
            throw 'SELECTION: automatic receipt does not match verified source.'
        }
        if($Catalog.InventoryContract -ceq 'COMPLETE_METADATA_V2'){
            $weights=@($Catalog.ManifestDescriptorSets[$row.Digest].Descriptors|Where-Object MediaType -ceq 'application/vnd.ollama.image.model')
            if($row.InventoryStatus -cne 'COLLECTED' -or $weights.Count -ne 1 -or
                $weights[0].Digest -cne $e.ModelBlobDigest -or $weights[0].Bytes -ne $e.ModelBytes){
                throw 'SELECTION: verified manifest weight descriptor mismatch.'
            }
        }
    }
}
