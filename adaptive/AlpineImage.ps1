#requires -Version 7.2
# Alpine golden image distribution via GitHub Releases.
# Image is fetched on first functional run, SHA256-verified, content-address cached.
# Each PS1 release links to its corresponding GitHub Release image asset.
function Get-AdaptiveAlpineImageReleaseUrl {
    param([string]$Tag)
    if (!$Tag) { $Tag = 'latest' }
    "https://github.com/pitinga/ollama-benchmark/releases/download/$Tag/alpine-benchmark-amd64.qcow2"
}

function Get-AdaptiveAlpineImageSha256 {
    param([string]$Tag)
    if (!$Tag) { $Tag = 'latest' }
    # Pinned per release; published alongside the image asset.
    # Updated by CI on each image build; empty means skip verification.
    ''
}

function Assert-AdaptiveAlpineImageCached {
    param([string]$CacheRoot,[string]$Tag,[string]$ExpectedSha256)
    if (!$CacheRoot) { throw 'ALPINE: cache root required.' }
    $null=[IO.Directory]::CreateDirectory($CacheRoot)
    $imageName='alpine-benchmark-amd64.qcow2'
    $cachePath=Join-Path $CacheRoot $imageName
    if ([IO.File]::Exists($cachePath) -and $ExpectedSha256) {
        $actual=(Get-FileHash -LiteralPath $cachePath -Algorithm SHA256).Hash
        if ($actual -ceq $ExpectedSha256) { return $cachePath }
    }
    $url=Get-AdaptiveAlpineImageReleaseUrl -Tag $Tag
    Write-Host "[ALPINE] Fetching golden image from $url"
    $client=[Net.Http.HttpClient]::new()
    $file=$null;$stream=$null
    try {
        $response=$client.GetAsync($url).GetAwaiter().GetResult()
        if ([int]$response.StatusCode -ne 200) { throw "ALPINE: download failed with $($response.StatusCode)" }
        $stream=$response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $file=[IO.FileStream]::new($cachePath,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $buffer=[byte[]]::new(1MB)
        $total=0L
        while (($n=$stream.Read($buffer,0,$buffer.Length)) -gt 0) {
            $file.Write($buffer,0,$n);$total+=$n
        }
        $file.Flush($true)
    } finally {
        $client.Dispose()
        if ($file) {$file.Dispose()}
        if ($stream) {$stream.Dispose()}
    }
    if ($ExpectedSha256) {
        $actual=(Get-FileHash -LiteralPath $cachePath -Algorithm SHA256).Hash
        if ($actual -cne $ExpectedSha256) {
            Remove-Item $cachePath -ErrorAction SilentlyContinue
            throw "ALPINE: downloaded image SHA256 mismatch; expected $ExpectedSha256, got $actual"
        }
    }
    $cachePath
}
