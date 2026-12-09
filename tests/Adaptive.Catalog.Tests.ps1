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
Write-Host "$script:Checks catalog assertions passed."
