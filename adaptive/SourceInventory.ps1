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
        $url="https://huggingface.co/api/models/$Repository"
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
    })
    $row=[ordered]@{Repository=$Repository;Status='SOURCE_METADATA_FAILED';Confidence='UNVERIFIED';ActualDeveloper=$null;Specialties=@()
        RepositoryOwner=$null;ReportedAuthor=$null;BaseModels=@();BaseModelRelation=$null;PipelineTag=$null;Tags=@()
        Revision=$null;MetadataSha256=$null;MetadataBase64=$null;SourceRevision=$null;SourceSha256=$null;ModelCardBase64=$null
        ErrorStage=$null;ErrorType=$null;ErrorSha256=$null;ObservedUtc=[datetime]::UtcNow.ToString('o')}
    $stage='METADATA'
    try{
        if(!(Test-AdaptiveHuggingFaceRepositoryId $Repository)){throw 'SOURCE: invalid repository identity.'}
        if($Deadline -le [datetime]::UtcNow){throw 'SOURCE: deadline reached.'}
        $bytes=& $Fetcher $Repository 'metadata' '' $Deadline
        if($bytes -isnot [byte[]] -or !$bytes.Length -or $bytes.Length -gt 128KB){throw 'SOURCE: invalid metadata bytes.'}
        $data=ConvertFrom-AdaptiveJson ([Text.UTF8Encoding]::new($false,$true).GetString($bytes))
        if($data -isnot [Collections.IDictionary] -or
            (($data.id -isnot [string] -or $data.id -cne $Repository) -and ($data.modelId -isnot [string] -or $data.modelId -cne $Repository)) -or
            ($null -ne $data.id -and ($data.id -isnot [string] -or $data.id -cne $Repository)) -or
            ($null -ne $data.modelId -and ($data.modelId -isnot [string] -or $data.modelId -cne $Repository)) -or
            $data.sha -isnot [string] -or $data.sha -cnotmatch '^[a-f0-9]{40}$' -or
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
        ActualDeveloperVerifiedCount=0;Scope='PUBLIC_REPOSITORY_HINTS_ONLY_NOT_MANIFEST_PROOF'}
}
