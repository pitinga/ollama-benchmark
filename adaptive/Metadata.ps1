#requires -Version 7.2
# Registry manifests and installed API metadata are separate evidence sources.
# No weight blobs, credentials, pulls, or persistent Ollama changes.
function ConvertTo-AdaptiveDigest {
    param([string]$Digest)
    if ($Digest -cmatch '^(?:sha256:)?(?<hex>[a-f0-9]{64})$') { return $Matches.hex }
}
function Get-AdaptiveParameterBillions {
    param([string]$Text)
    if ($Text -match '^\s*(?<n>\d+(?:\.\d+)?)\s*(?<unit>[MBT])\s*$') {
        $n=[double]::Parse($Matches.n,[cultureinfo]::InvariantCulture)
        switch ($Matches.unit.ToUpperInvariant()) {'M' {$n/1000}; 'B' {$n}; 'T' {$n*1000}}
    }
}
function ConvertFrom-AdaptiveRegistryManifest {
    param([Parameter(Mandatory)][byte[]]$Bytes,[string]$ReportedDigest)
    if (!$Bytes.Count -or $Bytes.Count -gt 2MB) { throw 'Manifest size outside metadata budget.' }
    $hash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
    if ($ReportedDigest -and (ConvertTo-AdaptiveDigest $ReportedDigest) -cne $hash) { throw 'Registry manifest digest mismatch.' }
    $m=[Text.UTF8Encoding]::new($false,$true).GetString($Bytes)|ConvertFrom-Json -AsHashtable
    if ($m.schemaVersion -ne 2 -or $m.mediaType -cne 'application/vnd.docker.distribution.manifest.v2+json' -or !$m.config -or !$m.layers.Count) {
        throw 'Unsupported manifest layout.'
    }
    $unique=@{};$modelLayers=0;$licenses=@();$descriptors=[Collections.Generic.List[object]]::new()
    foreach ($item in @($m.config)+@($m.layers)) {
        $d=ConvertTo-AdaptiveDigest $item.digest
        if (!$d -or $null -eq $item.size -or $item.size -is [string] -or $item.size -lt 0 -or $item.size -gt 10TB -or [math]::Floor([double]$item.size) -ne $item.size) { throw 'Invalid manifest descriptor.' }
        if ($unique.ContainsKey($d) -and $unique[$d] -ne [long]$item.size) { throw 'Inconsistent descriptor size.' }
        $unique[$d]=[long]$item.size
        $descriptors.Add([ordered]@{Digest=$d;Bytes=[long]$item.size;MediaType=[string]$item.mediaType})
        if ($item.mediaType -ceq 'application/vnd.ollama.image.model' -and $item.size -gt 0) {$modelLayers++}
        if ($item.mediaType -ceq 'application/vnd.ollama.image.license') {$licenses+=$d}
    }
    $size=[long](($unique.Values|Measure-Object -Sum).Sum)
    [ordered]@{Digest=$hash;SizeBytes=$size;HasLocalWeightLayer=($modelLayers -gt 0);ConfigDigest=(ConvertTo-AdaptiveDigest $m.config.digest);ConfigBytes=[long]$m.config.size;LicenseDigests=@($licenses|Sort-Object -Unique);Descriptors=$descriptors.ToArray();Source='registry-manifest-v2';TextGeneration=$null;Locality='UNVERIFIED'}
}
function Get-AdaptiveRegistryManifest {
    param([Parameter(Mandatory)][string]$Family,[Parameter(Mandatory)][string]$Tag,[datetime]$Deadline=([datetime]::UtcNow.AddSeconds(30)),[switch]$IncludeRaw,$Telemetry)
    if ($Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$' -or $Tag -cnotmatch '^[a-zA-Z0-9_][a-zA-Z0-9._-]*$') {throw 'Invalid official library identity.'}
    $seconds=[math]::Min(30,($Deadline-[datetime]::UtcNow).TotalSeconds)
    if ($seconds -le 0) {throw 'Metadata deadline reached.'}
    $handler=[Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect=$false
    $handler.UseProxy=$false
    $client=[Net.Http.HttpClient]::new($handler)
    $cts=[Threading.CancellationTokenSource]::new([timespan]::FromSeconds($seconds))
    $response=$null;$stream=$null;$memory=$null
    try {
        $client.DefaultRequestHeaders.Accept.ParseAdd('application/vnd.docker.distribution.manifest.v2+json')
        $url="https://registry.ollama.ai/v2/library/$Family/manifests/$Tag"
        if($Telemetry){$Telemetry.Requests.Add(1)}
        $response=$client.GetAsync($url,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cts.Token).GetAwaiter().GetResult()
        $null=$response.EnsureSuccessStatusCode()
        if ($response.Content.Headers.ContentLength -gt 2MB) {throw 'Manifest exceeds metadata budget.'}
        $stream=$response.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult()
        $memory=[IO.MemoryStream]::new()
        $buffer=[byte[]]::new(8192)
        while (($n=$stream.ReadAsync($buffer,0,$buffer.Length,$cts.Token).GetAwaiter().GetResult()) -gt 0) {
            if($Telemetry){$Telemetry.BodyBytes.Add([long]$n)}
            if ($memory.Length+$n -gt 2MB) {throw 'Manifest exceeds metadata budget.'}
            $memory.Write($buffer,0,$n)
        }
        $header=if ($response.Headers.Contains('Docker-Content-Digest')) {@($response.Headers.GetValues('Docker-Content-Digest'))[0]} else {''}
        $raw=$memory.ToArray()
        $manifest=ConvertFrom-AdaptiveRegistryManifest $raw $header
        $manifest.DigestHeaderVerified=[bool]$header
        if ($IncludeRaw) {$manifest.RawBytes=$raw}
        $manifest
    } finally {
        if ($memory) {$memory.Dispose()}
        if ($stream) {$stream.Dispose()}
        if ($response) {$response.Dispose()}
        $cts.Dispose();$client.Dispose()
    }
}
function Merge-AdaptiveInstalledMetadata {
    param([Parameter(Mandatory)]$Candidate,[Parameter(Mandatory)]$Installed,[Parameter(Mandatory)]$Show)
    if ($Candidate.Name -cne $Installed.name) {throw 'Installed tag identity mismatch.'}
    $digest=ConvertTo-AdaptiveDigest $Installed.digest
    if (!$digest -or $Installed.size -le 0 -or ($Candidate.Digest -and (ConvertTo-AdaptiveDigest $Candidate.Digest) -cne $digest)) {throw 'Installed digest or size mismatch.'}
    $row=[ordered]@{}
    foreach ($key in $Candidate.Keys) {$row[$key]=$Candidate[$key]}
    $row.Digest=$digest
    $row.SizeBytes=[long]$Installed.size
    $row.Installed=$true
    $row.Locality='LOCAL_VERIFIED'
    $row.MetadataSource='local-tags-and-show'
    $row.TextGeneration=$null
    if ($Show.capabilities -is [array] -or $Show.capabilities -is [System.Collections.IList]) {
        $row.TextGeneration=('completion' -cin $Show.capabilities)
        if (!$row.TextGeneration -and 'embedding' -cin $Show.capabilities) {$row.Status='UNSUPPORTED_PROFILE'}
    }
    $row.Architecture=$Show.model_info.'general.architecture'
    $row.Quantization=$Installed.details.quantization_level
    $row.ParametersB=Get-AdaptiveParameterBillions $Installed.details.parameter_size
    if ($Show.model_info.'general.parameter_count' -gt 0) {$row.ParametersB=[double]$Show.model_info.'general.parameter_count'/1e9}
    # ModelKind/release/tuning/backend are not inferred from display names.
    # Without trusted explicit values the policy treats these as singleton branches.
    $row
}
function Get-AdaptiveDigestAliases {
    param([object[]]$Candidates=@())
    # Only compare verified exact manifest identities. Prefer installed tags,
    # then explicit tags over latest. Alias rows retain their own provenance.
    $verified=@($Candidates|Where-Object { (ConvertTo-AdaptiveDigest $_.Digest) -and $_.Locality -eq 'LOCAL_VERIFIED' })
    foreach ($group in @($verified|Group-Object {ConvertTo-AdaptiveDigest $_.Digest})) {
        $ordered=@($group.Group|Sort-Object @{Expression={if($_.Installed -eq $true){0}else{1}}},@{Expression={if($_.Tag -ceq 'latest'){1}else{0}}},Name)
        for($i=1;$i -lt $ordered.Count;$i++) {
            [pscustomobject]@{Name=$ordered[$i].Name;Status='DUPLICATE_DIGEST';CanonicalName=$ordered[0].Name;Digest=$group.Name}
        }
    }
}
