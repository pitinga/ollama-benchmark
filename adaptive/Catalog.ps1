#requires -Version 7.2
# Discovery only: links are not evidence of free local availability or compatibility.
# No models are downloaded or marked eligible by this module.
function ConvertTo-OfficialLibraryPath {
    param([string]$Href)
    if ([string]::IsNullOrWhiteSpace($Href)) { return }
    [uri]$uri = $null
    if (![uri]::TryCreate([uri]'https://ollama.com/', [string]$Href, [ref]$uri)) { return }
    if ($uri.Scheme -cne 'https' -or $uri.Host -cne 'ollama.com' -or !$uri.IsDefaultPort -or $uri.UserInfo) { return }
    if ($uri.Query -or $uri.Fragment) { return }
    $uri.AbsolutePath
}
function Get-OfficialLibraryFamilies {
    param([string[]]$Hrefs)
    $names = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($href in $Hrefs) {
        $path = ConvertTo-OfficialLibraryPath $href
        if ($path -cmatch '^/library/(?<family>[a-z0-9][a-z0-9._-]*)/?$') {
            $null = $names.Add($Matches.family)
        }
    }
    foreach ($name in $names) { $name }
}
function Get-OfficialLibraryTags {
    param([Parameter(Mandatory)][string]$Family,[string[]]$Hrefs)
    if ($Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$') { throw 'Invalid official library family.' }
    $pattern = '^/library/' + [regex]::Escape($Family) + ':(?<tag>[a-zA-Z0-9_][a-zA-Z0-9._-]*)/?$'
    $names = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($href in $Hrefs) {
        $path = ConvertTo-OfficialLibraryPath $href
        if ($path -cmatch $pattern) { $null = $names.Add($Matches.tag) }
    }
    foreach ($tag in $names) { $tag }
}
# Only direct upstream repository links are collected. Organization pages,
# collections, datasets, spaces and arbitrary URL hosts are not model-card
# evidence. Links remain hints, never approval or actual author identity.
function Get-OfficialLibrarySourceLinks {
    param([string[]]$Hrefs)
    $links=[Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach($href in $Hrefs){
        # Null/relative links are normal in HTML. Explicit argument and
        # out types prevent PS7 choosing the (Uri, Uri, out Uri) overload.
        if([string]::IsNullOrWhiteSpace($href) -or $href.Length -gt 512 -or $href -cnotmatch '^https://' -or
            $href -match '/\.\.?(?:/|$)' -or $href -match '[%\\\s]'){continue}
        [uri]$uri=$null
        if(![uri]::TryCreate([string]$href,[System.UriKind]::Absolute,[ref]$uri) -or $uri.Scheme -cne 'https' -or
            !$uri.IsDefaultPort -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsoluteUri.Length -gt 512){continue}
        if($uri.Host -cnotin @('huggingface.co','github.com')){continue}
        if($uri.AbsolutePath -cnotmatch '^/(?<owner>[A-Za-z0-9_.-]+)/(?<repo>[A-Za-z0-9_.-]+)(?:/(?:tree|blob)/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_./-]+)?)?/?$'){continue}
        if($Matches.owner -iin @('collections','datasets','spaces','docs','models','organizations','api','blog','settings','login','join','explore','topics','marketplace','features') -or
            $uri.AbsolutePath -match '/\.\.?/'){continue}
        $null=$links.Add($uri.AbsoluteUri.TrimEnd('/'))
        if($links.Count -ge 32){break}
    }
    foreach($link in $links){$link}
}
function Get-OfficialLibraryDiscovery {
    param(
        [datetime]$Deadline = [datetime]::UtcNow.AddMinutes(20),
        [scriptblock]$FetchLinks = {
            param([string]$Url,[int]$Timeout)
            # Reject redirects to other domains. No credentials or remote model API.
            $ProgressPreference='SilentlyContinue'
            $response = Invoke-WebRequest -Uri $Url -TimeoutSec $Timeout -MaximumRedirection 0 -ErrorAction Stop
            @($response.Links | ForEach-Object { $_.href })
        },
        [ValidateRange(1,64)][int]$ThrottleLimit=16,[switch]$CollectSourceHints
    )
    $started = [datetime]::UtcNow
    Write-Host ("[{0:HH:mm:ss}] [DISCOVERY] Reading official Ollama library" -f (Get-Date))
    $source = 'https://ollama.com/library'
    $families = @()
    $rows = [System.Collections.Generic.List[object]]::new()
    $issues = [System.Collections.Generic.List[object]]::new()
    $visited = 0
    try {
        $remaining = ($Deadline - [datetime]::UtcNow).TotalSeconds
        if ($remaining -lt 1) { throw 'Discovery deadline reached.' }
        $families = @(Get-OfficialLibraryFamilies @(& $FetchLinks $source ([int][math]::Min(30,[math]::Floor($remaining)))))
        if (!$families.Count) { throw 'No official family links found; catalog layout may have changed.' }
    } catch {
        $issues.Add([ordered]@{Source=$source;Reason='LIBRARY_UNAVAILABLE_OR_UNPARSEABLE'})
    }
    Write-Host ("[{0:HH:mm:ss}] [DISCOVERY] {1} model families found" -f (Get-Date),$families.Count)
    # Injected callbacks stay in caller scope; real HTTP pages use bounded
    # runspaces. Workers return data only and do not share mutable results.
    $pageResults=@()
    if ($PSBoundParameters.ContainsKey('FetchLinks') -or $ThrottleLimit -eq 1) {
        $pageResults=@(foreach($family in $families){
            $url="$source/$family/tags"
            $remaining=($Deadline-[datetime]::UtcNow).TotalSeconds
            if ($remaining -lt 1){[ordered]@{Family=$family;Reason='DISCOVERY_DEADLINE_REACHED';Links=@()};continue}
            try {
                [ordered]@{Family=$family;Reason=$null;Links=@(& $FetchLinks $url ([int][math]::Min(30,[math]::Floor($remaining))))}
            } catch {[ordered]@{Family=$family;Reason='TAG_PAGE_UNAVAILABLE_OR_UNPARSEABLE';Links=@()}}
        })
    } else {
        $pageResults=@($families | ForEach-Object -Parallel {
            $ErrorActionPreference='Stop'
            $ProgressPreference='SilentlyContinue'
            $family=$_
            $until=$using:Deadline
            $reason='TAG_PAGE_UNAVAILABLE_OR_UNPARSEABLE'
            $links=@()
            for($attempt=0;$attempt -lt 3;$attempt++){
                $remaining=($until-[datetime]::UtcNow).TotalSeconds
                if($remaining -lt 1){$reason='DISCOVERY_DEADLINE_REACHED';break}
                try {
                    $response=Invoke-WebRequest -Uri "https://ollama.com/library/$family/tags" -TimeoutSec ([int][math]::Min(30,[math]::Floor($remaining))) -MaximumRedirection 0 -ErrorAction Stop
                    $links=@($response.Links|ForEach-Object {$_.href})
                    $reason=$null
                    break
                } catch {
                    $status=if($_.Exception.Response){[int]$_.Exception.Response.StatusCode}else{0}
                    if($status -notin @(429,502,503,504) -or $attempt -eq 2){break}
                    $wait=2*($attempt+1)
                    $retry=$_.Exception.Response.Headers.RetryAfter
                    if($retry -and $retry.Delta){$wait=[math]::Max($wait,[math]::Ceiling($retry.Delta.TotalSeconds))}
                    elseif($retry -and $retry.Date){$wait=[math]::Max($wait,[math]::Ceiling(($retry.Date.UtcDateTime-[datetime]::UtcNow).TotalSeconds))}
                    if($wait -gt 30 -or [datetime]::UtcNow.AddSeconds($wait+1) -ge $until){break}
                    Start-Sleep -Seconds $wait
                }
            }
            [ordered]@{Family=$family;Reason=$reason;Links=$links}
        } -ThrottleLimit $ThrottleLimit)
    }
    $byPage=@{}
    foreach($page in $pageResults){$byPage[$page.Family]=$page}
    foreach($family in $families){
        $url="$source/$family/tags"
        $page=$byPage[$family]
        if(!$page -or $page.Reason){
            $issues.Add([ordered]@{Source=$url;Reason=if($page){$page.Reason}else{'TAG_PAGE_WORKER_RESULT_MISSING'}})
            continue
        }
        $tags=@(Get-OfficialLibraryTags $family $page.Links)
        if(!$tags.Count){$issues.Add([ordered]@{Source=$url;Reason='TAG_PAGE_UNAVAILABLE_OR_UNPARSEABLE'});continue}
        foreach($tag in $tags){
            $rows.Add([ordered]@{
                Name="$($family):$tag";Family=$family;Tag=$tag;Source=$url;Status='METADATA_REQUIRED'
                Locality='UNVERIFIED';Digest=$null;License=$null;ParametersB=$null;ActiveParametersB=$null
                Architecture=$null;ModelKind=$null;Quantization=$null;Release=$null;Tuning=$null;BackendProfile=$null;SizeBytes=$null
            })
        }
        $visited++
    }
    # Keep provenance I/O distinct from tag coverage. Only the standalone
    # sweep opts into the extra family-page requests in this transition.
    $sourceHints=[ordered]@{};$sourcePageResults=@{}
    if($CollectSourceHints){
        if($PSBoundParameters.ContainsKey('FetchLinks') -or $ThrottleLimit -eq 1){
            foreach($family in $families){
                $remaining=($Deadline-[datetime]::UtcNow).TotalSeconds
                if($remaining -lt 1){break}
                try{$sourcePageResults[$family]=@(& $FetchLinks "$source/$family" ([int][math]::Min(30,[math]::Floor($remaining))))}catch{Write-Verbose ('SOURCE_HINT_FETCH_FAILED: '+$_.Exception.GetType().Name)}
            }
        }else{
            $sourcePages=@($families|ForEach-Object -Parallel {
                $ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue';$family=$_;$until=$using:Deadline
                $remaining=($until-[datetime]::UtcNow).TotalSeconds
                if($remaining -lt 1){return}
                try{
                    $response=Invoke-WebRequest -Uri "https://ollama.com/library/$family" -TimeoutSec ([int][math]::Min(30,[math]::Floor($remaining))) -MaximumRedirection 0 -ErrorAction Stop
                    [ordered]@{Family=$family;Links=@($response.Links|ForEach-Object {$_.href})}
                }catch{Write-Verbose ('SOURCE_HINT_FETCH_FAILED: '+$_.Exception.GetType().Name)}
            } -ThrottleLimit $ThrottleLimit)
            foreach($page in $sourcePages){$sourcePageResults[$page.Family]=$page.Links}
        }
    }
    foreach($family in $families){
        $links=@(Get-OfficialLibrarySourceLinks (@($byPage[$family].Links)+@($sourcePageResults[$family])))
        $sourceHints[$family]=[ordered]@{Status=if($links.Count){'LINK_HINTS_ONLY'}else{'SOURCE_UNKNOWN'};Links=$links
            FamilyPageFetched=$sourcePageResults.ContainsKey($family)}
    }
    Write-Host ("[{0:HH:mm:ss}] [DISCOVERY] Finished: {1}/{2} pages, {3} tags, {4} issues" -f (Get-Date),$visited,$families.Count,$rows.Count,$issues.Count)
    [ordered]@{
        SchemaVersion = 1; Source = $source; Method = 'official-html-links-v1'
        StartedUtc = $started.ToString('o'); FinishedUtc = [datetime]::UtcNow.ToString('o')
        # Even if every observed page parsed, this is not an exhaustive registry API.
        Coverage = if ($issues.Count) {'PARTIAL'} else {'OBSERVED_PAGES_ONLY'}
        FamiliesDiscovered = $families.Count; FamilyPagesParsed = $visited
        TagsDiscovered = $rows.Count; Issues = $issues.ToArray(); Candidates = $rows.ToArray()
        FamilySourceHints=$sourceHints;SourceHintFamilyPagesParsed=$sourcePageResults.Count
        ThrottleLimit=if($PSBoundParameters.ContainsKey('FetchLinks')){1}else{$ThrottleLimit}
        ElapsedSeconds=([datetime]::UtcNow-$started).TotalSeconds
    }
}
function Save-OfficialCatalogSnapshot {
    param([Parameter(Mandatory)]$Discovery,[Parameter(Mandatory)][string]$Path)
    # Freeze exact serialized bytes; refuse replacement, including a previous partial snapshot.
    $fullPath = [IO.Path]::GetFullPath($Path)
    $json = ConvertTo-Json -InputObject $Discovery -Depth 20
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json)
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    $temp = "$fullPath.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllBytes($temp,$bytes)
        [IO.File]::Move($temp,$fullPath,$false)
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
    $hash
}
function Read-OfficialCatalogSnapshot {
    param([Parameter(Mandatory)][string]$Path,[Parameter(Mandatory)][string]$ExpectedSha256)
    if ($ExpectedSha256 -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid snapshot SHA256.' }
    $file=Get-Item -LiteralPath ([IO.Path]::GetFullPath($Path)) -ErrorAction Stop
    if($file -isnot [IO.FileInfo] -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $file.Length -gt 64MB){throw 'Catalog snapshot exceeds budget or is not a regular file.'}
    $bytes = [IO.File]::ReadAllBytes($file.FullName)
    if($bytes.Length -gt 64MB){throw 'Catalog snapshot exceeds budget.'}
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    if ($hash -cne $ExpectedSha256) { throw 'Catalog snapshot SHA256 mismatch.' }
    $json=[Text.UTF8Encoding]::new($false,$true).GetString($bytes)
    $data=if($PSVersionTable.PSVersion -ge [version]'7.5.0'){
        ConvertFrom-Json -InputObject $json -AsHashtable -DateKind String -ErrorAction Stop
    }else{ConvertFrom-Json -InputObject $json -AsHashtable -ErrorAction Stop}
    if ($data.SchemaVersion -ne 1 -or $data.Source -cne 'https://ollama.com/library' -or $data.Method -cne 'official-html-links-v1') {
        throw 'Incompatible catalog snapshot.'
    }
    $data
}
