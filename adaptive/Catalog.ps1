#requires -Version 7.2
# Discovery only: links are not evidence of free local availability or compatibility.
# No models are downloaded or marked eligible by this module.
function ConvertTo-OfficialLibraryPath {
    param([string]$Href)
    if ([string]::IsNullOrWhiteSpace($Href)) { return }
    $uri = $null
    if (![uri]::TryCreate([uri]'https://ollama.com/', $Href, [ref]$uri)) { return }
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
function Get-OfficialLibraryDiscovery {
    param(
        [datetime]$Deadline = [datetime]::UtcNow.AddMinutes(20),
        [scriptblock]$FetchLinks = {
            param([string]$Url,[int]$Timeout)
            # Reject redirects to other domains. No credentials or remote model API.
            $ProgressPreference='SilentlyContinue'
            $response = Invoke-WebRequest -Uri $Url -TimeoutSec $Timeout -MaximumRedirection 0 -ErrorAction Stop
            @($response.Links | ForEach-Object { $_.href })
        }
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
    $pageIndex=0
    foreach ($family in $families) {
        $pageIndex++
        if ($pageIndex -eq 1 -or $pageIndex % 10 -eq 0){Write-Host ("[{0:HH:mm:ss}] [DISCOVERY] Family {1}/{2}: {3}; tags collected: {4}" -f (Get-Date),$pageIndex,$families.Count,$family,$rows.Count)}
        $remaining = ($Deadline - [datetime]::UtcNow).TotalSeconds
        if ($remaining -lt 1) {
            $issues.Add([ordered]@{Source=$source;Reason='DISCOVERY_DEADLINE_REACHED'})
            break
        }
        $url = "$source/$family/tags"
        try {
            $tags = @(Get-OfficialLibraryTags $family @(& $FetchLinks $url ([int][math]::Min(30,[math]::Floor($remaining)))))
            if (!$tags.Count) { throw 'No model tag links found.' }
            foreach ($tag in $tags) {
                $rows.Add([ordered]@{
                    Name = "$($family):$tag"; Family = $family; Tag = $tag
                    Source = $url; Status = 'METADATA_REQUIRED'
                    Locality = 'UNVERIFIED'; Digest = $null
                    License = $null; ParametersB = $null; ActiveParametersB = $null
                    Architecture = $null; ModelKind = $null; Quantization = $null
                    Release = $null; Tuning = $null; BackendProfile = $null; SizeBytes = $null
                })
            }
            $visited++
        } catch {
            $issues.Add([ordered]@{Source=$url;Reason='TAG_PAGE_UNAVAILABLE_OR_UNPARSEABLE'})
        }
    }
    Write-Host ("[{0:HH:mm:ss}] [DISCOVERY] Finished: {1}/{2} pages, {3} tags, {4} issues" -f (Get-Date),$visited,$families.Count,$rows.Count,$issues.Count)
    [ordered]@{
        SchemaVersion = 1; Source = $source; Method = 'official-html-links-v1'
        StartedUtc = $started.ToString('o'); FinishedUtc = [datetime]::UtcNow.ToString('o')
        # Even if every observed page parsed, this is not an exhaustive registry API.
        Coverage = if ($issues.Count) {'PARTIAL'} else {'OBSERVED_PAGES_ONLY'}
        FamiliesDiscovered = $families.Count; FamilyPagesParsed = $visited
        TagsDiscovered = $rows.Count; Issues = $issues.ToArray(); Candidates = $rows.ToArray()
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
    $bytes = [IO.File]::ReadAllBytes([IO.Path]::GetFullPath($Path))
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    if ($hash -cne $ExpectedSha256) { throw 'Catalog snapshot SHA256 mismatch.' }
    $data = [Text.UTF8Encoding]::new($false,$true).GetString($bytes) | ConvertFrom-Json -AsHashtable
    if ($data.SchemaVersion -ne 1 -or $data.Source -cne 'https://ollama.com/library' -or $data.Method -cne 'official-html-links-v1') {
        throw 'Incompatible catalog snapshot.'
    }
    $data
}
