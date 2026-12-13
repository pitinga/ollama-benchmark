#requires -Version 7.2
# Public registry metadata only. No weight GETs or pull/create/delete requests.
# Config and license bytes are content-addressed and limited by descriptors.
function Test-AdaptiveRegistryBlobUri {
    param([uri]$Uri,[string]$Digest)
    if (!$Uri -or $Uri.Scheme -cne 'https' -or !$Uri.IsDefaultPort -or $Uri.UserInfo -or $Uri.Fragment) {return $false}
    if ($Uri.Host -ceq 'registry.ollama.ai') {return ($Uri.AbsolutePath -cmatch ('^/v2/library/[a-z0-9][a-z0-9._-]*/blobs/sha256:'+ $Digest+'$') -and !$Uri.Query)}
    # Exact observed public Ollama object-storage host, not an arbitrary R2 tenant.
    if ($Uri.Host -ceq 'dd20bb891979d25aebc8bec07b2b3bbc.r2.cloudflarestorage.com') {
        return ($Uri.AbsolutePath -ceq "/ollama/docker/registry/v2/blobs/sha256/$($Digest.Substring(0,2))/$Digest/data")
    }
    $false
}
# Multiple byte-identical copies of the same config descriptor occur in
# real legacy Ollama manifests (top-level config also appears as a layer).
# Accept only the exact digest, declared length and expected media type.
# Keep original descriptors as evidence; do not silently drop conflicts.
function Get-AdaptiveExactConfigDescriptor {
    param($Manifest)
    $digest=ConvertTo-AdaptiveDigest $Manifest.ConfigDigest
    if(!$digest -or $Manifest.ConfigDigest -cne $digest -or $Manifest.ConfigBytes -le 0 -or
        $Manifest.ConfigBytes -gt 256KB){throw 'METADATA: invalid config descriptor identity.'}
    $configMatches=@($Manifest.Descriptors|Where-Object {$_.Digest -ceq $digest})
    if(!$configMatches.Count){throw 'METADATA: missing exact config descriptor.'}
    foreach($entry in $configMatches){
        if($entry.MediaType -cne 'application/vnd.docker.container.image.v1+json' -or
            $entry.Bytes -ne $Manifest.ConfigBytes){throw 'METADATA: conflicting config descriptor.'}
    }
    $configMatches[0]
}
# Structured transport evidence is deliberately limited to a fixed code
# and numeric lengths. Never export signed redirect URLs or raw errors.
function New-AdaptiveBlobLengthException {
    param([string]$Code,[string]$Message,[long]$ExpectedBytes,[long]$ObservedBytes)
    $exception=[IO.InvalidDataException]::new($Message)
    $exception.Data['MetadataBlobCode']=$Code
    $exception.Data['ExpectedBytes']=$ExpectedBytes
    $exception.Data['ObservedBytes']=$ObservedBytes
    $exception
}
function Get-AdaptiveBlobFailureEvidence {
    param($Exception)
    if($Exception.Data['MetadataBlobCode'] -cin @('CONTENT_LENGTH_MISMATCH','RESPONSE_LIMIT_EXCEEDED','BODY_LENGTH_MISMATCH','BODY_DIGEST_MISMATCH')){
        $evidence=[ordered]@{Code=$Exception.Data['MetadataBlobCode'];ExpectedBytes=[long]$Exception.Data['ExpectedBytes'];ObservedBytes=[long]$Exception.Data['ObservedBytes'];ExactRangeAttempted=($Exception.Data['ExactRangeAttempted'] -eq $true)}
        foreach($key in @('ReadLimitBytes','Utf8BomPresent','ReceivedSha256','NormalizedSha256')){
            if($Exception.Data.Contains($key)){$evidence[$key]=$Exception.Data[$key]}
        }
        return $evidence
    }
    if($Exception.Message -ceq 'METADATA: redirect outside exact blob allowlist.'){return [ordered]@{Code='REDIRECT_REJECTED'}}
    if($Exception.Message -ceq 'METADATA: blob unavailable.'){return [ordered]@{Code='HTTP_UNAVAILABLE'}}
}
# Owner-authorized transport headroom: config responses only, at most
# floor(expected * 1.10), never above the existing 256 KiB absolute cap.
# The owner accepts a bounded declared-size discrepancy ONLY when the
# exact content digest is verified. The manifest is never rewritten.
function Get-AdaptiveMetadataReadLimit {
    param($Descriptor)
    if($Descriptor.Bytes -le 0 -or $Descriptor.Bytes -gt 256KB -or
        $Descriptor.MediaType -cnotin @('application/vnd.docker.container.image.v1+json','application/vnd.ollama.image.license')){
        throw 'METADATA: unsupported or oversized blob descriptor.'
    }
    [long]$expected=$Descriptor.Bytes
    if($Descriptor.MediaType -ceq 'application/vnd.docker.container.image.v1+json'){
        [long]$headroom=[math]::Floor($expected/10.0)
        return [math]::Min([long]256KB,($expected+$headroom))
    }
    $expected
}
function Test-AdaptiveMetadataLength {
    param($Descriptor,[long]$ActualBytes)
    if($ActualBytes -le 0 -or $Descriptor.Bytes -le 0 -or $Descriptor.Bytes -gt 256KB -or
        $Descriptor.MediaType -cnotin @('application/vnd.docker.container.image.v1+json','application/vnd.ollama.image.license')){return $false}
    [long]$expected=$Descriptor.Bytes
    $minimum=$expected
    if($Descriptor.MediaType -ceq 'application/vnd.docker.container.image.v1+json'){
        $minimum=$expected-[long][math]::Floor($expected/10.0)
    }
    $ActualBytes -ge $minimum -and $ActualBytes -le (Get-AdaptiveMetadataReadLimit $Descriptor)
}
# Common non-transforming predicate for transport, cache, parallel windows,
# parsing and immutable snapshots. Only config sizes may differ.
function Test-AdaptiveMetadataIdentity {
    param($Descriptor,[byte[]]$Bytes)
    if($Descriptor.Digest -cnotmatch '^[a-f0-9]{64}$' -or
        !(Test-AdaptiveMetadataLength $Descriptor $Bytes.Length)){return $false}
    (Get-AdaptiveSha256 $Bytes) -ceq $Descriptor.Digest
}
# Prefer the actual digest-matching bytes, even if the declared config
# length is inaccurate. Retain the previous exact single-BOM recovery.
# Never trim arbitrary bytes, reserialize JSON or relax license/weight checks.
function Get-AdaptiveVerifiedMetadataBytes {
    param($Descriptor,[byte[]]$Bytes)
    $limit=Get-AdaptiveMetadataReadLimit $Descriptor
    $digest=ConvertTo-AdaptiveDigest $Descriptor.Digest
    if(!$digest -or $Descriptor.Digest -cne $digest){throw 'METADATA: invalid blob digest.'}
    [long]$expected=$Descriptor.Bytes
    if($Bytes.Length -gt $limit){
        $failure=New-AdaptiveBlobLengthException 'RESPONSE_LIMIT_EXCEEDED' 'METADATA: blob exceeds descriptor size.' $expected $Bytes.Length
        $failure.Data['ReadLimitBytes']=$limit
        throw $failure
    }
    $rawHash=if($Bytes.Length){Get-AdaptiveSha256 $Bytes}else{$null}
    if((Test-AdaptiveMetadataLength $Descriptor $Bytes.Length) -and $rawHash -ceq $digest){
        if($Bytes.Length -ne $expected){
            Write-Host "[METADATA] CONFIG_SIZE_MISMATCH_HASH_VERIFIED: sha256=$digest; declared=$expected; verified=$($Bytes.Length)"
        }
        return ,$Bytes
    }
    $hasBom=($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xef -and $Bytes[1] -eq 0xbb -and $Bytes[2] -eq 0xbf)
    $normalizedHash=$null
    if($Descriptor.MediaType -ceq 'application/vnd.docker.container.image.v1+json' -and
        $Bytes.Length -eq ($expected+3) -and $hasBom){
        $normalized=[byte[]]::new([int]$expected)
        [Array]::Copy($Bytes,3,$normalized,0,[int]$expected)
        $normalizedHash=Get-AdaptiveSha256 $normalized
        if($normalizedHash -ceq $digest){
            Write-Host "[METADATA] UTF8_BOM_RECOVERED: sha256=$digest; received=$($Bytes.Length); verified=$expected; receivedSha256=$rawHash"
            return ,$normalized
        }
    }
    $code=if((Test-AdaptiveMetadataLength $Descriptor $Bytes.Length) -or $normalizedHash){'BODY_DIGEST_MISMATCH'}else{'BODY_LENGTH_MISMATCH'}
    $failure=New-AdaptiveBlobLengthException $code 'METADATA: blob identity mismatch.' $expected $Bytes.Length
    $failure.Data['ReadLimitBytes']=$limit
    $failure.Data['Utf8BomPresent']=$hasBom
    if($rawHash){$failure.Data['ReceivedSha256']=$rawHash}
    if($normalizedHash){$failure.Data['NormalizedSha256']=$normalizedHash}
    throw $failure
}
function Test-AdaptiveExactBlobRange {
    param($Range,[long]$ExpectedBytes)
    $null -ne $Range -and $ExpectedBytes -gt 0 -and $Range.Unit -ceq 'bytes' -and
        $Range.HasRange -and $Range.HasLength -and $Range.From -eq 0 -and
        $Range.To -eq ($ExpectedBytes-1) -and $Range.Length -eq $ExpectedBytes
}
function Get-AdaptiveRegistryMetadataBlob {
    param([Parameter(Mandatory)][string]$Family,[Parameter(Mandatory)]$Descriptor,
        [Parameter(Mandatory)][datetime]$Deadline,$Telemetry)
    try{
        $bytes=Get-AdaptiveRegistryMetadataBlobCore $Family $Descriptor $Deadline -Telemetry $Telemetry
        return ,$bytes
    }catch{
        $first=$_.Exception
        if($first.Data['MetadataBlobCode'] -cnotin @('CONTENT_LENGTH_MISMATCH','RESPONSE_LIMIT_EXCEEDED','BODY_LENGTH_MISMATCH') -or
            $Deadline -le [datetime]::UtcNow.AddSeconds(1)){throw}
        # Retry once via the same allowlisted URL with an exact range, not
        # an oversized response or a different object. A partial response
        # must describe the entire object, and hash/length still must match.
        $first.Data['ExactRangeAttempted']=$true
        try{
            if($Telemetry){$Telemetry.Retries.Add(1)}
            $bytes=Get-AdaptiveRegistryMetadataBlobCore $Family $Descriptor $Deadline -ExactRange -Telemetry $Telemetry
            return ,$bytes
        }catch{throw $first}
    }
}
function Get-AdaptiveRegistryMetadataBlobCore {
    param([Parameter(Mandatory)][string]$Family,[Parameter(Mandatory)]$Descriptor,
        [Parameter(Mandatory)][datetime]$Deadline,[switch]$ExactRange,$Telemetry)
    $digest=ConvertTo-AdaptiveDigest $Descriptor.Digest
    if (!$digest -or $Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$' -or $Descriptor.MediaType -cnotin @('application/vnd.docker.container.image.v1+json','application/vnd.ollama.image.license') -or
        $Descriptor.Bytes -le 0 -or $Descriptor.Bytes -gt 256KB) {throw 'METADATA: unsupported or oversized blob descriptor.'}
    $readLimit=Get-AdaptiveMetadataReadLimit $Descriptor
    $seconds=[math]::Min(30,($Deadline-[datetime]::UtcNow).TotalSeconds)
    if ($seconds -le 0) {throw 'METADATA: deadline reached.'}
    $handler=[Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect=$false;$handler.UseProxy=$false;$handler.UseCookies=$false
    $client=[Net.Http.HttpClient]::new($handler)
    $client.DefaultRequestHeaders.AcceptEncoding.ParseAdd('identity')
    if($ExactRange){$client.DefaultRequestHeaders.Range=[Net.Http.Headers.RangeHeaderValue]::Parse("bytes=0-$($Descriptor.Bytes-1)")}
    $cts=[Threading.CancellationTokenSource]::new([timespan]::FromSeconds($seconds))
    $uri=[uri]"https://registry.ollama.ai/v2/library/$Family/blobs/sha256:$digest"
    $response=$null;$stream=$null;$memory=$null
    try {
        for ($hop=0;$hop -lt 2;$hop++) {
            if (!(Test-AdaptiveRegistryBlobUri $uri $digest)) {throw 'METADATA: redirect outside exact blob allowlist.'}
            if($Telemetry){$Telemetry.Requests.Add(1)}
            $response=$client.GetAsync($uri,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cts.Token).GetAwaiter().GetResult()
            if ([int]$response.StatusCode -in @(301,302,303,307,308)) {
                $location=$response.Headers.Location
                $response.Dispose();$response=$null
                if (!$location -or !$location.IsAbsoluteUri -or $hop -ne 0) {throw 'METADATA: unsupported redirect.'}
                $uri=$location
                continue
            }
            break
        }
        if (!$response -or ([int]$response.StatusCode -ne 200 -and (!$ExactRange -or [int]$response.StatusCode -ne 206))) {throw 'METADATA: blob unavailable.'}
        if([int]$response.StatusCode -eq 206){
            if(!(Test-AdaptiveExactBlobRange $response.Content.Headers.ContentRange $Descriptor.Bytes)){throw 'METADATA: exact range does not describe entire blob.'}
            # A 206 response must agree with its exact Content-Range.
            # Headroom is for complete (200) config responses only.
            $readLimit=[long]$Descriptor.Bytes
        }
        $reportedLength=$response.Content.Headers.ContentLength
        if ($null -ne $reportedLength -and (!(Test-AdaptiveMetadataLength $Descriptor $reportedLength) -or $reportedLength -gt $readLimit -or
            ([int]$response.StatusCode -eq 206 -and $reportedLength -ne $Descriptor.Bytes))) {
            $failure=New-AdaptiveBlobLengthException 'CONTENT_LENGTH_MISMATCH' 'METADATA: blob length mismatch.' $Descriptor.Bytes $reportedLength
            $failure.Data['ReadLimitBytes']=$readLimit
            throw $failure
        }
        $stream=$response.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult()
        $memory=[IO.MemoryStream]::new()
        $buffer=[byte[]]::new(8192)
        # Read at most the budget plus one byte to detect overrun; never
        # buffer an arbitrary extra chunk or accept truncated content.
        while($true){
            $readCount=[int][math]::Min([long]$buffer.Length,($readLimit-$memory.Length+1))
            $n=$stream.ReadAsync($buffer,0,$readCount,$cts.Token).GetAwaiter().GetResult()
            if($n -eq 0){break}
            if($Telemetry){$Telemetry.BodyBytes.Add([long]$n)}
            if($memory.Length+$n -gt $readLimit){
                $failure=New-AdaptiveBlobLengthException 'RESPONSE_LIMIT_EXCEEDED' 'METADATA: blob exceeds descriptor size.' $Descriptor.Bytes ($memory.Length+$n)
                $failure.Data['ReadLimitBytes']=$readLimit
                throw $failure
            }
            $memory.Write($buffer,0,$n)
        }
        $bytes=$memory.ToArray()
        if($null -ne $reportedLength -and $bytes.Length -ne $reportedLength){
            $failure=New-AdaptiveBlobLengthException 'BODY_LENGTH_MISMATCH' 'METADATA: blob identity mismatch.' $Descriptor.Bytes $bytes.Length
            $failure.Data['ReadLimitBytes']=$readLimit
            throw $failure
        }
        if([int]$response.StatusCode -eq 206 -and $bytes.Length -ne $Descriptor.Bytes){throw 'METADATA: exact range body length mismatch.'}
        $verified=Get-AdaptiveVerifiedMetadataBytes $Descriptor $bytes
        return ,$verified
    } finally {
        if ($memory) {$memory.Dispose()}
        if ($stream) {$stream.Dispose()}
        if ($response) {$response.Dispose()}
        $cts.Dispose();$client.Dispose()
    }
}
# Immutable public metadata cache. Never cache a mutable tag resolution.
# Caller supplies a benchmark-owned directory, not the user's model store.
function New-AdaptiveMetadataCache {
    param([string]$Directory)
    if (!$Directory){return $null}
    $path=Assert-AdaptiveStagePath $Directory -MayNotExist
    $null=[IO.Directory]::CreateDirectory($path)
    $bytes=0L;$count=0
    foreach($file in Get-ChildItem -LiteralPath $path -File -Force){
        if($file.Name -cnotmatch '^[a-f0-9]{64}\.bin$' -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)){continue}
        $bytes+=[long]$file.Length;$count++
        if($count -ge 100000 -or $bytes -ge 64MB){break}
    }
    @{Directory=$path;Bytes=$bytes;Count=$count;Hits=0;Writes=0;BudgetSkipped=0}
}
function Read-AdaptiveMetadataCacheBlob {
    param($Cache,$Descriptor)
    if (!$Cache){return}
    if ($Descriptor.Digest -cnotmatch '^[a-f0-9]{64}$' -or $Descriptor.Bytes -le 0 -or $Descriptor.Bytes -gt 256KB -or
        $Descriptor.MediaType -cnotin @('application/vnd.docker.container.image.v1+json','application/vnd.ollama.image.license')){throw 'METADATA_CACHE: invalid descriptor.'}
    $path=Assert-AdaptiveStagePath (Join-Path $Cache.Directory "$($Descriptor.Digest).bin") -MayNotExist
    if (![IO.File]::Exists($path)){return}
    if (!(Test-AdaptiveMetadataLength $Descriptor ([IO.FileInfo]::new($path).Length))){throw 'METADATA_CACHE: cached length mismatch.'}
    $bytes=[IO.File]::ReadAllBytes($path)
    if (!(Test-AdaptiveMetadataIdentity $Descriptor $bytes)){throw 'METADATA_CACHE: cached digest mismatch.'}
    $Cache.Hits++
    return ,$bytes
}
function Save-AdaptiveMetadataCacheBlob {
    param($Cache,$Descriptor,[byte[]]$Bytes)
    if (!$Cache){return}
    if($Descriptor.Digest -cnotmatch '^[a-f0-9]{64}$' -or $Descriptor.MediaType -cnotin @('application/vnd.docker.container.image.v1+json','application/vnd.ollama.image.license') -or
        !(Test-AdaptiveMetadataIdentity $Descriptor $Bytes)){throw 'METADATA_CACHE: refusing unverified bytes.'}
    $path=Assert-AdaptiveStagePath (Join-Path $Cache.Directory "$($Descriptor.Digest).bin") -MayNotExist
    if([IO.File]::Exists($path)){
        $null=Read-AdaptiveMetadataCacheBlob $Cache $Descriptor
        $Cache.Hits--
        return
    }
    if($Cache.Count -ge 100000 -or $Cache.Bytes+$Bytes.Length -gt 64MB -or
        [IO.DriveInfo]::new([IO.Path]::GetPathRoot($path)).AvailableFreeSpace-$Bytes.Length -lt (Get-AdaptivePolicy).ReportDiskReserveBytes){
        $Cache.BudgetSkipped++;return
    }
    try{Write-AdaptiveAtomicBytes $path $Bytes}
    catch{
        if(![IO.File]::Exists($path)){throw}
        $null=Read-AdaptiveMetadataCacheBlob $Cache $Descriptor
        $Cache.Hits--
        return
    }
    $Cache.Count++;$Cache.Writes++;$Cache.Bytes+=$Bytes.Length
}
# PowerShell enumerates byte arrays on the success stream unless the
# producer explicitly suppresses enumeration. Existing callback fixtures
# and callers can therefore return Object[] containing boxed System.Byte
# values, or a single Byte. Restore only that lossless representation;
# never coerce strings, integers, nested arrays or arbitrary objects.
function ConvertTo-AdaptiveMetadataByteArray {
    param($Value,$Descriptor)
    $limit=Get-AdaptiveMetadataReadLimit $Descriptor
    if($Value -is [byte[]]){
        if(!$Value.Length -or $Value.Length -gt $limit){throw 'METADATA_CACHE: refusing unverified bytes.'}
        return ,$Value
    }
    if($Value -is [byte]){return ,([byte[]]@($Value))}
    if($Value -isnot [object[]] -or !$Value.Length -or $Value.Length -gt $limit){throw 'METADATA_CACHE: refusing unverified bytes.'}
    foreach($item in $Value){if($item -isnot [byte]){throw 'METADATA_CACHE: refusing unverified bytes.'}}
    return ,([byte[]]$Value)
}
function Get-AdaptiveCachedMetadataBlob {
    param($Cache,[string]$Family,$Descriptor,[datetime]$Deadline,[scriptblock]$Fetcher)
    if($Deadline -le [datetime]::UtcNow){throw 'METADATA: deadline reached.'}
    $bytes=Read-AdaptiveMetadataCacheBlob $Cache $Descriptor
    if($null -eq $bytes){
        $responseBytes=& $Fetcher $Family $Descriptor $Deadline
        $bytes=ConvertTo-AdaptiveMetadataByteArray $responseBytes $Descriptor
        if(!(Test-AdaptiveMetadataIdentity $Descriptor $bytes)){throw 'METADATA_CACHE: refusing unverified bytes.'}
        if($Cache){Save-AdaptiveMetadataCacheBlob $Cache $Descriptor $bytes}
    }
    return ,$bytes
}
function Get-AdaptiveMetadataWindow {
    param($Requests,[datetime]$Deadline,[int]$ThrottleLimit,$Cache,$NetworkTelemetry)
    $resolved=@{};$network=[Collections.Generic.List[object]]::new()
    foreach($request in $Requests){
        if($Deadline -le [datetime]::UtcNow){break}
        try{
            $bytes=Read-AdaptiveMetadataCacheBlob $Cache $request.Descriptor
            if($null -ne $bytes){$resolved[$request.Descriptor.Digest]=$bytes;continue}
            $network.Add($request)
        }catch{
            # Row-level path revalidates corrupt cache entries and records
            # their actual failure, rather than retrying an untrusted blob.
            Write-Verbose ('METADATA_CACHE_READ_REJECTED: '+$_.Exception.GetType().Name)
        }
    }
    if(!$network.Count){return $resolved}
    $moduleRoot=$PSScriptRoot
    $results=@($network.ToArray()|ForEach-Object -Parallel {
        $ErrorActionPreference='Stop'
        $root=$using:moduleRoot;$until=$using:Deadline;$request=$_;$telemetry=$using:NetworkTelemetry
        try{
            foreach($module in @('Metadata','Checkpoint','RemoteCatalog')){. (Join-Path $root "$module.ps1")}
            $bytes=Get-AdaptiveRegistryMetadataBlob $request.Family $request.Descriptor $until -Telemetry $telemetry
            [ordered]@{Descriptor=$request.Descriptor;Bytes=$bytes}
        }catch{[ordered]@{Descriptor=$request.Descriptor;Bytes=$null}}
    } -ThrottleLimit $ThrottleLimit)
    foreach($result in $results){
        if($result.Bytes -isnot [byte[]] -or !(Test-AdaptiveMetadataIdentity $result.Descriptor $result.Bytes)){continue}
        try{
            Save-AdaptiveMetadataCacheBlob $Cache $result.Descriptor $result.Bytes
            $resolved[$result.Descriptor.Digest]=$result.Bytes
        }catch{
            # Do not authorize from an inconsistent cache.
            Write-Verbose ('METADATA_CACHE_WRITE_REJECTED: '+$_.Exception.GetType().Name)
        }
    }
    $resolved
}
function ConvertFrom-AdaptiveRemoteConfig {
    param([Parameter(Mandatory)]$Candidate,[Parameter(Mandatory)]$Manifest,[Parameter(Mandatory)][byte[]]$Config,
        [Parameter(Mandatory)][string]$OllamaVersion,$LegacyCompletionReview,[switch]$AllowCapabilityPreflight)
    $configDescriptor=@{Digest=$Manifest.ConfigDigest;Bytes=$Manifest.ConfigBytes;MediaType='application/vnd.docker.container.image.v1+json'}
    if (!(Test-AdaptiveMetadataIdentity $configDescriptor $Config)) {throw 'METADATA: configuration digest mismatch.'}
    $data=[Text.UTF8Encoding]::new($false,$true).GetString($Config)|ConvertFrom-Json -AsHashtable
    if ($data -isnot [Collections.IDictionary]) {throw 'METADATA: invalid configuration.'}
    $row=[ordered]@{}
    foreach ($key in $Candidate.Keys) {$row[$key]=$Candidate[$key]}
    $row.Digest=$Manifest.Digest;$row.SizeBytes=$Manifest.SizeBytes;$row.Installed=$false
    $row.MetadataSource='official-manifest-and-config-v1'
    $row.ConfigDigest=$Manifest.ConfigDigest;$row.LicenseDigests=@($Manifest.LicenseDigests)
    $row.ConfigBytes=[long]$Manifest.ConfigBytes
    $row.ConfigVerifiedBytes=[long]$Config.Length
    $row.ConfigSizeMismatch=($row.ConfigBytes -ne $row.ConfigVerifiedBytes)
    $row.ConfigSizeWarning=if($row.ConfigSizeMismatch){'CONFIG_SIZE_MISMATCH_HASH_VERIFIED'}else{$null}
    $row.Quantization=if($data.file_type -is [string]){$data.file_type.ToUpperInvariant()}else{$null}
    $row.ParametersB=Get-AdaptiveParameterBillions $data.model_type
    $row.ConfigModelFamily=$data.model_family
    if ($data.draft -is [Collections.IDictionary]){
        $row.DraftConfig=@{ModelFormat=$data.draft.model_format;Architecture=$data.draft.architecture;TensorPrefix=$data.draft.tensor_prefix;Config=$data.draft.config}
    }
    $row.ModelFormat=$data.model_format
    $row.ConfigContext=if($data.context_length -is [long] -or $data.context_length -is [int]){$data.context_length}else{$null}
    $row.Requires=$data.requires
    $row.ConfigCapabilities=@($data.capabilities|Where-Object {$_ -is [string]})
    $row.TextGeneration=$null
    $row.CapabilityEvidence='MISSING_OR_INVALID_CONFIG'
    if ($data.capabilities -is [array] -or $data.capabilities -is [Collections.IList]) {
        $row.TextGeneration=('completion' -cin $data.capabilities)
        $row.CapabilityEvidence='EXPLICIT_CONFIG'
    } elseif (!$data.Contains('capabilities') -and $LegacyCompletionReview) {
        # An independently reviewed, immutable legacy model may have no
        # capabilities field. Never infer completion from architecture or
        # a tag. The review is explicit, exact-name/config/manifest bound,
        # and still requires license/geometry/full-blob checks and /api/show
        # confirmation before any model is loaded.
        if ($LegacyCompletionReview.Name -ceq $row.Name -and
            $LegacyCompletionReview.ManifestDigest -ceq $Manifest.Digest -and
            $LegacyCompletionReview.ConfigDigest -ceq $Manifest.ConfigDigest -and
            $LegacyCompletionReview.Source -ceq "https://ollama.com/library/$($row.Name)" -and
            $LegacyCompletionReview.CompletionReviewed -eq $true) {
            $row.TextGeneration=$true
            $row.CapabilityEvidence='EXPLICIT_IMMUTABLE_LEGACY_REVIEW'
            $row.LegacyCompletionReview=$LegacyCompletionReview
        }
    }
    $row.Locality='UNVERIFIED'
    $row.LicenseStatus='REVIEW_REQUIRED'
    $row.Status='REMOTE_METADATA_REQUIRED'
    if ($data.remote_host -or $data.remote_model -or 'cloud' -cin $row.ConfigCapabilities) {
        $row.Status='EXCLUDED_REMOTE';return $row
    }
    if (!$Manifest.HasLocalWeightLayer) {$row.Status='UNSUPPORTED_PROFILE';$row.MetadataIssue='NO_RECOGNIZED_LOCAL_WEIGHT_LAYER';return $row}
    if ($row.Quantization -and $row.Quantization -notin (Get-AdaptivePolicy).AllowedWeightQuantizations) {$row.Status='EXCLUDED_WEIGHT_QUANTIZATION';return $row}
    if ($row.TextGeneration -eq $false) {$row.Status='UNSUPPORTED_PROFILE';return $row}
    if ($data.model_format -and $data.model_format -cne 'gguf') {$row.Status='UNSUPPORTED_PROFILE';return $row}
    if ($data.requires) {
        [version]$minimum=$null;[version]$current=$null
        if (![version]::TryParse(([string]$data.requires).TrimStart('v'),[ref]$minimum) -or
            ![version]::TryParse($OllamaVersion.TrimStart('v'),[ref]$current)) {return $row}
        if ($minimum -gt $current) {$row.Status='EXCLUDED_VERSION_REQUIREMENT';return $row}
    }
    # Config is not the GGUF header; do not infer attention dimensions,
    # release identity or active parameters. Do not assert licensing from
    # license presence or assume free use from a public manifest.
    if ($row.TextGeneration -eq $true -and $row.ModelFormat -ceq 'gguf' -and $row.Quantization -and $row.ParametersB -gt 0) {
        $row.Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED'
        $row.Status='REMOTE_REVIEW_REQUIRED'
    } elseif ($AllowCapabilityPreflight -and $null -eq $row.TextGeneration -and !$data.Contains('capabilities') -and
        $row.ModelFormat -ceq 'gguf' -and $row.Quantization -cin @('Q4_K_M','Q3_K_M','Q2_K') -and $row.ParametersB -gt 0 -and !$data.draft) {
        # Staging eligibility only. Local /api/show must confirm completion.
        $row.Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED'
        $row.Status='REMOTE_REVIEW_REQUIRED'
        $row.CapabilityEvidence='LOCAL_SHOW_REQUIRED'
        $row.MetadataIssue='CONFIG_CAPABILITIES_MISSING'
    } elseif ($null -eq $row.TextGeneration) {
        $row.MetadataIssue=if($data.Contains('capabilities')){'CONFIG_CAPABILITIES_INVALID'}else{'CONFIG_CAPABILITIES_MISSING'}
    } elseif ($row.ModelFormat -cne 'gguf') {$row.MetadataIssue='CONFIG_MODEL_FORMAT_MISSING_OR_INVALID'}
    elseif (!$row.Quantization) {$row.MetadataIssue='CONFIG_QUANTIZATION_MISSING_OR_INVALID'}
    elseif ($row.ParametersB -le 0 -or $null -eq $row.ParametersB) {$row.MetadataIssue='CONFIG_PARAMETER_COUNT_MISSING_OR_INVALID'}
    $row
}
# Exact previously reviewed legacy completion config, not a blanket exception.
function Get-AdaptiveKnownBootstrapReview {
    [ordered]@{Name='smollm2:135m-instruct-q2_K'
        ManifestDigest='888e2e49aff1c1ff0c073a0c46afa26f54f4fad02f31bb5ad911b0124830852b'
        ConfigDigest='e9b0cf58216b9dc298a403b296b0b7bdcf3606a3d2aaa1a64bc00fbc62e6348d'
        Source='https://ollama.com/library/smollm2:135m-instruct-q2_K';CompletionReviewed=$true}
}
function Get-AdaptiveDiscoveryPriority {
    param($Item,$BootstrapReview,[Collections.Generic.HashSet[string]]$PriorAttempts,[switch]$PreferDocumentedDefaults,[string]$PreferredWeight='Q2_K')
    $unattempted=(!$PriorAttempts -or !$PriorAttempts.Contains([string]$Item.Name))
    if ($BootstrapReview -and $Item.Name -ceq $BootstrapReview.Name -and $unattempted){return -1.0}
    # Extract a standalone size token. This is scheduling, not provenance.
    if($PreferDocumentedDefaults -and $unattempted -and $Item.Family -match '^qwen(?:[0-9.]+)?(?:-.*)?$'){
        $initialWeight=[regex]::Escape($PreferredWeight)
        $variant=[regex]::Match([string]$Item.Tag,"(?i)^(?<size>[0-9]+(?:\.[0-9]+)?[mb])(?:-a[0-9.]+b)?(?:-instruct)?-$initialWeight$")
        if($variant.Success){
            $hint=Get-AdaptiveParameterBillions $variant.Groups['size'].Value
            if($hint -gt 0){return (-1.1+[math]::Min(0.09,[double]$hint/2000.0))}
        }
    }
    # Scheduling hint only: prioritize observed size-only tags in the two
    # already reviewed publisher-documentation families. Their default
    # manifests can be bound to the publisher receipts, unlike base/Q2
    # aliases. All other families/tags remain eligible for collection.
    if($PreferDocumentedDefaults -and $unattempted -and $Item.Family -cin @('qwen2.5','qwen3') -and
        $Item.Name -ceq "$($Item.Family):$($Item.Tag)" -and $Item.Tag -cmatch '^[0-9]+(?:\.[0-9]+)?b$'){
        $hint=Get-AdaptiveParameterBillions $Item.Tag
        if($hint -gt 0){return (-0.9+[math]::Min(0.8,[double]$hint/1000.0))}
    }
    $rank=100002.0
    $sizeMatch=[regex]::Match([string]$Item.Tag,'(?i)(?:^|[-_])(?<number>[0-9]+(?:\.[0-9]+)?)(?<unit>[mb])(?:[-_]|$)')
    [double]$n=0.0
    # Tag size is a scheduling hint only, never a resource or trust decision.
    if ($sizeMatch.Success -and $Item.Tag -match '(?i)(?:^|[-_])(q4_k_m|q3_k_m|q2_k|q5_k_m)(?:[-_]|$)' -and
        [double]::TryParse($sizeMatch.Groups['number'].Value,[Globalization.NumberStyles]::Float,[cultureinfo]::InvariantCulture,[ref]$n)){
        $rank=[math]::Min(99999.0, $(if($sizeMatch.Groups['unit'].Value -ieq 'm'){$n/1000.0}else{$n}))
    } elseif ($Item.Tag -ceq 'latest'){$rank=100000.0}
    elseif($Item.Tag -match '(?i)(q4_k_m|q3_k_m|q2_k|q5_k_m)'){$rank=100001.0}
    if ($PriorAttempts -and $PriorAttempts.Contains([string]$Item.Name)){$rank+=1000000.0}
    $rank
}
function Get-AdaptiveAutomaticRemoteCatalog {
    param($Discovery,[datetime]$Deadline,[string[]]$PriorAttemptedNames,[string]$MetadataCacheDirectory,[string]$PreferredWeight='Q2_K')
    $seed=Get-AdaptiveKnownBootstrapReview
    $inputDiscovery=[ordered]@{}
    foreach($key in $Discovery.Keys){$inputDiscovery[$key]=$Discovery[$key]}
    if (!@($Discovery.Candidates|Where-Object {$_.Name -ceq $seed.Name}).Count){
        $inputDiscovery.Candidates=@($Discovery.Candidates)+@([ordered]@{Name=$seed.Name;Family='smollm2';Tag='135m-instruct-q2_K'
            Source=$seed.Source;Status='METADATA_REQUIRED';Locality='UNVERIFIED';BootstrapSeed=$true})
        $inputDiscovery.Coverage='OBSERVED_PAGES_PLUS_REVIEWED_BOOTSTRAP'
        Write-Host '[METADATA] Adding independently reviewed bootstrap tag absent from observed pages.'
    }
    # Reserve a bounded slice of the existing metadata budget for reviewed
    # source evidence. Unknowns stay visible but cannot enter GGUF review.
    $remaining=($Deadline-[datetime]::UtcNow).TotalSeconds
    $metadataDeadline=$Deadline.AddSeconds(-[math]::Min(120.0,[math]::Max(0.0,$remaining/2)))
    $catalog=Get-AdaptiveRemoteCatalog $inputDiscovery '0.40.21' $metadataDeadline 250 -LegacyCompletionReview $seed -PriorAttemptedNames $PriorAttemptedNames -AllowCapabilityPreflight -SkipPriorAttempted -MetadataCacheDirectory $MetadataCacheDirectory -PreferDocumentedDefaults -PreferredWeight $PreferredWeight
    Set-AdaptiveAutomaticReviewedSelection $catalog $Deadline -EnablePublisherDiscovery -EnableDocumentedRegistry -EnableHistoricalSources -PreferredWeight $PreferredWeight
}
function Get-AdaptiveRemoteCatalog {
    param([Parameter(Mandatory)]$Discovery,[Parameter(Mandatory)][string]$OllamaVersion,
        [Parameter(Mandatory)][datetime]$Deadline,[ValidateRange(1,100000)][int]$MaximumManifests=250,
        [scriptblock]$ManifestFetcher={param($family,$tag,$until) Get-AdaptiveRegistryManifest $family $tag $until -Telemetry $NetworkTelemetry},
        [scriptblock]$BlobFetcher={param($family,$descriptor,$until) Get-AdaptiveRegistryMetadataBlob $family $descriptor $until -Telemetry $NetworkTelemetry},$LegacyCompletionReview,[string[]]$PriorAttemptedNames,[switch]$AllowCapabilityPreflight,[switch]$SkipPriorAttempted,
        [ValidateRange(1,64)][int]$ThrottleLimit=16,[string]$MetadataCacheDirectory,[Collections.IDictionary]$PriorSweepAttempts,[switch]$CompleteInventory,$NetworkTelemetry,[switch]$PreferDocumentedDefaults,[string]$PreferredWeight='Q2_K')
    if ($Discovery.SchemaVersion -ne 1 -or $Discovery.Method -cne 'official-html-links-v1') {throw 'CATALOG: incompatible discovery.'}
    $rows=[Collections.Generic.List[object]]::new()
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    # Use explicit dictionary access and indexed rounds; avoid PowerShell
    # collection enumeration/adapter behavior for nested generic queues.
    $byFamily=@{}
    foreach($item in $Discovery.Candidates) {
        $family=[string]$item.Family
        if (!$byFamily.ContainsKey($family)) {$byFamily[$family]=[Collections.Generic.List[object]]::new()}
        $byFamily[$family].Add($item)
    }
    $priorAttemptSet=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($name in @($PriorAttemptedNames)){if($name){$null=$priorAttemptSet.Add($name)}}
    $families=@($byFamily.Keys|Sort-Object)
    $roundCount=0
    foreach($family in $families) {
        $byFamily[$family]=@($byFamily[$family].ToArray()|Sort-Object @{Expression={Get-AdaptiveDiscoveryPriority $_ $LegacyCompletionReview $priorAttemptSet -PreferDocumentedDefaults:$PreferDocumentedDefaults -PreferredWeight $PreferredWeight}},@{Expression={$_.Tag}})
        $roundCount=[math]::Max($roundCount,$byFamily[$family].Count)
    }
    $families=@($families|Sort-Object @{Expression={Get-AdaptiveDiscoveryPriority $byFamily[$_][0] $LegacyCompletionReview $priorAttemptSet -PreferDocumentedDefaults:$PreferDocumentedDefaults -PreferredWeight $PreferredWeight}},@{Expression={$_}})
    Write-Host ("[{0:HH:mm:ss}] [METADATA] {1} tags; manifest budget: {2}" -f (Get-Date),$Discovery.Candidates.Count,$MaximumManifests)
    # Preserve every discovered row, including metadata not attempted.
    $started=[datetime]::UtcNow
    $persistentCache=New-AdaptiveMetadataCache $MetadataCacheDirectory
    $manifestElapsed=0.0;$configElapsed=0.0;$licenseElapsed=0.0;$licensePrefetches=0
    $attempts=0;$licenseBytes=0L;$licenseCache=[ordered]@{};$descriptorSets=[ordered]@{}
    $configCache=@{};$configCacheBytes=0L;$configCacheHits=0
    $consumedConfigs=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $work=[Collections.Generic.List[object]]::new()
    for($round=0;$round -lt $roundCount;$round++) {
        foreach($family in $families) {
            if ($round -ge $byFamily[$family].Count) {continue}
            $original=$byFamily[$family][$round]
            if ($original.Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$' -or $original.Tag -cnotmatch '^[a-zA-Z0-9_][a-zA-Z0-9._-]*$' -or
                $original.Name -cne "$($original.Family):$($original.Tag)" -or !$seen.Add($original.Name)) {throw 'CATALOG: invalid or duplicate discovered tag.'}
            $row=[ordered]@{}
            foreach($key in $original.Keys){$row[$key]=$original[$key]}
            $row.Installed=$false;$row.Status='REMOTE_METADATA_REQUIRED';$row.MetadataAttempted=$false
            $row.RegistryManifestUrl="https://registry.ollama.ai/v2/library/$($row.Family)/manifests/$($row.Tag)"
            if($CompleteInventory){
                $row.InventoryStatus='NOT_COLLECTED';$row.ManifestObserved=$false;$row.ConfigVerified=$false;$row.LicensesVerified=$false
            }
            if ($row.Name -match '(?i)(:cloud$|-cloud(?::|$)|@cloud)') {
                $row.Status='EXCLUDED_REMOTE'
                if($CompleteInventory){$row.InventoryStatus='CLOUD_NAME_POLICY_SKIPPED'}
                $rows.Add($row);continue
            }
            if ($SkipPriorAttempted -and $priorAttemptSet.Contains([string]$row.Name)){$row.MetadataIssue='PRIOR_BATCH_ATTEMPTED';$rows.Add($row);continue}
            $work.Add($row)
        }
    }
    # A frozen independent sweep tries previously unseen rows before
    # retrying failures, then least-attempted rows first. Stable sort keeps
    # the original family-fair order among rows with equal attempt counts.
    if($PriorSweepAttempts){
        $prioritized=[Collections.Generic.List[object]]::new()
        foreach($item in @($work.ToArray()|Sort-Object -Stable @{Expression={[long]$PriorSweepAttempts[$_.Name]}})){$prioritized.Add($item)}
        $work=$prioritized
    }
    # Keep windows small even for full-catalog runs. Default network path
    # uses isolated runspaces; injected fixture fetchers remain serial.
    $parallel=($ThrottleLimit -gt 1 -and !$PSBoundParameters.ContainsKey('ManifestFetcher') -and !$PSBoundParameters.ContainsKey('BlobFetcher'))
    $moduleRoot=$PSScriptRoot
    $windowSize=if($parallel){$ThrottleLimit}else{1}
    for($offset=0;$offset -lt $work.Count;$offset+=$windowSize){
        $count=[math]::Min($windowSize,$work.Count-$offset)
        $window=@($work.GetRange($offset,$count).ToArray())
        $take=[math]::Min($count,$MaximumManifests-$attempts)
        if($Deadline -le [datetime]::UtcNow.AddSeconds(1)){$take=0}
        if($take -le 0){foreach($row in $window){$row.MetadataIssue='METADATA_BUDGET_DEFERRED';$rows.Add($row)};continue}
        $requests=@($window|Select-Object -First $take)
        $prefetched=@{}
        if($parallel){
            $phaseClock=[Diagnostics.Stopwatch]::StartNew()
            $results=@($requests|ForEach-Object -Parallel {
                $ErrorActionPreference='Stop'
                $root=$using:moduleRoot
                $until=$using:Deadline
                $item=$_;$telemetry=$using:NetworkTelemetry
                try{
                    . (Join-Path $root 'Metadata.ps1')
                    $manifest=Get-AdaptiveRegistryManifest $item.Family $item.Tag $until -Telemetry $telemetry
                    [ordered]@{Name=$item.Name;Manifest=$manifest;ErrorType=$null;ErrorHash=$null}
                }catch{
                    [ordered]@{Name=$item.Name;Manifest=$null;ErrorType=$_.Exception.GetType().FullName;ErrorHash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($_.Exception.Message))).ToLowerInvariant()}
                }
            } -ThrottleLimit $ThrottleLimit)
            $manifestElapsed+=$phaseClock.Elapsed.TotalSeconds
            foreach($result in $results){$prefetched[$result.Name]=$result}
            # Configs are immutable by digest; fetch at most one per window
            # and never trust a cache entry until ConvertFrom validates it.
            $blobRequests=@{}
            foreach($item in $requests){
                $m=$prefetched[$item.Name].Manifest
                if(!$m -or (!$CompleteInventory -and !$m.HasLocalWeightLayer)){continue}
                try{$d=Get-AdaptiveExactConfigDescriptor $m}catch{continue}
                if($configCache.ContainsKey($m.ConfigDigest) -or $blobRequests.ContainsKey($m.ConfigDigest)){continue}
                $blobRequests[$m.ConfigDigest]=[ordered]@{Family=$item.Family;Descriptor=$d}
            }
            $phaseClock.Restart()
            $windowConfigs=Get-AdaptiveMetadataWindow $blobRequests.Values $Deadline $ThrottleLimit $persistentCache $NetworkTelemetry
            $configElapsed+=$phaseClock.Elapsed.TotalSeconds
            foreach($digest in $windowConfigs.Keys){
                $bytes=$windowConfigs[$digest]
                if($configCacheBytes+$bytes.Length -le 8MB -and !$configCache.ContainsKey($digest)){
                    $configCache[$digest]=$bytes;$configCacheBytes+=$bytes.Length
                }
            }
            # Only prefetch licenses for successfully validated configs.
            # Each sequential stage shares the same concurrency limit.
            $licenseRequests=@{};$plannedLicenseBytes=$licenseBytes
            foreach($item in $requests){
                $m=$prefetched[$item.Name].Manifest
                if(!$m -or (!$CompleteInventory -and !$m.HasLocalWeightLayer)){continue}
                $bytes=if($configCache.ContainsKey($m.ConfigDigest)){$configCache[$m.ConfigDigest]}else{$windowConfigs[$m.ConfigDigest]}
                if(!$CompleteInventory){
                    if($bytes -isnot [byte[]]){continue}
                    try{$check=ConvertFrom-AdaptiveRemoteConfig $item $m $bytes $OllamaVersion $LegacyCompletionReview -AllowCapabilityPreflight:$AllowCapabilityPreflight}catch{continue}
                    if($check.Status -cne 'REMOTE_REVIEW_REQUIRED'){continue}
                }
                $licenseLimit=if($CompleteInventory){100000}else{4}
                foreach($d in @($m.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.license'}|Sort-Object {$_.Digest} -Unique|Select-Object -First $licenseLimit)){
                    if($d.Digest -cnotmatch '^[a-f0-9]{64}$' -or $licenseCache.Contains($d.Digest) -or $licenseRequests.ContainsKey($d.Digest) -or
                        $d.Bytes -le 0 -or $d.Bytes -gt 256KB -or $plannedLicenseBytes+$d.Bytes -gt 8MB){continue}
                    $licenseRequests[$d.Digest]=[ordered]@{Family=$item.Family;Descriptor=$d}
                    $plannedLicenseBytes+=$d.Bytes
                }
            }
            $phaseClock.Restart()
            $windowLicenses=Get-AdaptiveMetadataWindow $licenseRequests.Values $Deadline $ThrottleLimit $persistentCache $NetworkTelemetry
            $licenseElapsed+=$phaseClock.Elapsed.TotalSeconds
            $licensePrefetches+=$windowLicenses.Count
        }
        $requestNames=@($requests|ForEach-Object {$_.Name})
        foreach($row in $window){
            if($row.Name -cnotin $requestNames){$row.MetadataIssue='METADATA_BUDGET_DEFERRED';$rows.Add($row);continue}
            $attempts++;$row.MetadataAttempted=$true
            Write-Host ("[{0:HH:mm:ss}] [METADATA] {1}/{2}: {3}" -f (Get-Date),$attempts,$MaximumManifests,$row.Name)
            $metadataPhase='MANIFEST'
            try {
                if($parallel){
                    $result=$prefetched[$row.Name]
                    if(!$result -or !$result.Manifest){
                        $row.MetadataErrorType=$result.ErrorType;$row.MetadataErrorSha256=$result.ErrorHash
                        throw 'METADATA: parallel manifest request failed.'
                    }
                    $manifest=$result.Manifest
                }else{$manifest=& $ManifestFetcher $row.Family $row.Tag $Deadline}
                if (!(ConvertTo-AdaptiveDigest $manifest.Digest) -or $manifest.SizeBytes -le 0) {throw 'METADATA: invalid manifest evidence.'}
                $row.Digest=$manifest.Digest;$row.SizeBytes=$manifest.SizeBytes
                $row.ConfigDigest=$manifest.ConfigDigest;$row.LicenseDigests=@($manifest.LicenseDigests)
                $row.ModelWeightDescriptors=@($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'}|ForEach-Object {[ordered]@{Digest=$_.Digest;Bytes=$_.Bytes}})
                $row.ManifestDigestHeaderVerified=($manifest.DigestHeaderVerified -eq $true)
                if($CompleteInventory){
                    $row.ManifestObserved=$true;$row.ManifestObservedUtc=[datetime]::UtcNow.ToString('o');$row.ConfigBytes=$manifest.ConfigBytes
                    # Deduplicate full descriptor inventories by manifest
                    # digest. Large tensor-based manifests can contain
                    # thousands of layers; avoid repeating them per alias.
                    $descriptors=@($manifest.Descriptors)
                    $descriptorHash=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $descriptors)
                    if($descriptorSets.Contains($row.Digest)){
                        if($descriptorSets[$row.Digest].Sha256 -cne $descriptorHash){throw 'METADATA: conflicting manifest descriptor set.'}
                    }else{$descriptorSets[$row.Digest]=[ordered]@{Sha256=$descriptorHash;Descriptors=$descriptors}}
                    $row.ManifestDescriptorSha256=$descriptorHash;$row.ManifestDescriptorCount=$descriptors.Count
                    $row.HasLocalWeightLayer=$manifest.HasLocalWeightLayer
                }
                if (!$CompleteInventory -and !$manifest.HasLocalWeightLayer) {$row.Status='UNSUPPORTED_PROFILE';$row.MetadataIssue='NO_RECOGNIZED_LOCAL_WEIGHT_LAYER';$rows.Add($row);continue}
                $metadataPhase='CONFIG_DESCRIPTOR'
                $config=Get-AdaptiveExactConfigDescriptor $manifest
                $metadataPhase='CONFIG_FETCH'
                if($configCache.ContainsKey($manifest.ConfigDigest)){$bytes=$configCache[$manifest.ConfigDigest];if($consumedConfigs.Contains($manifest.ConfigDigest)){$configCacheHits++}}
                elseif($parallel -and $windowConfigs.ContainsKey($manifest.ConfigDigest)){$bytes=$windowConfigs[$manifest.ConfigDigest];if($consumedConfigs.Contains($manifest.ConfigDigest)){$configCacheHits++}}
                else{$bytes=Get-AdaptiveCachedMetadataBlob $persistentCache $row.Family $config $Deadline $BlobFetcher}
                $metadataPhase='CONFIG_VALIDATE'
                $row=ConvertFrom-AdaptiveRemoteConfig $row $manifest $bytes $OllamaVersion $LegacyCompletionReview -AllowCapabilityPreflight:$AllowCapabilityPreflight
                if($CompleteInventory){$row.ConfigVerified=$true;$row.ConfigBase64=[Convert]::ToBase64String($bytes)}
                $null=$consumedConfigs.Add($manifest.ConfigDigest)
                if(!$configCache.ContainsKey($manifest.ConfigDigest) -and $configCacheBytes+$bytes.Length -le 8MB){$configCache[$manifest.ConfigDigest]=$bytes;$configCacheBytes+=$bytes.Length}
                if ($CompleteInventory -or $row.Status -ceq 'REMOTE_REVIEW_REQUIRED') {
                    $metadataPhase='LICENSE_FETCH'
                    $licenses=[Collections.Generic.List[object]]::new()
                    $licenseLimit=if($CompleteInventory){100000}else{4}
                    foreach($licenseDescriptor in @($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.license'}|Sort-Object {$_.Digest} -Unique|Select-Object -First $licenseLimit)) {
                        if (!$licenseCache.Contains($licenseDescriptor.Digest)) {
                            if ($licenseDescriptor.Bytes -le 0 -or $licenseDescriptor.Bytes -gt 256KB -or $licenseBytes+$licenseDescriptor.Bytes -gt 8MB) {
                                $row.LicenseMetadataIssue='LICENSE_METADATA_BUDGET';continue
                            }
                            try{
                                if($parallel -and $windowLicenses.ContainsKey($licenseDescriptor.Digest)){$textBytes=$windowLicenses[$licenseDescriptor.Digest]}
                                else{$textBytes=Get-AdaptiveCachedMetadataBlob $persistentCache $row.Family $licenseDescriptor $Deadline $BlobFetcher}
                            }
                            catch{
                                if($_.Exception.Message -cin @('METADATA: blob identity mismatch.','METADATA: blob length mismatch.','METADATA: blob exceeds descriptor size.','METADATA: redirect outside exact blob allowlist.','METADATA_CACHE: cached length mismatch.','METADATA_CACHE: cached digest mismatch.','METADATA_CACHE: refusing unverified bytes.')){throw}
                                $row.LicenseMetadataIssue='REGISTRY_LICENSE_FETCH_UNAVAILABLE_OR_INVALID'
                                $row.LicenseBlobFailure=Get-AdaptiveBlobFailureEvidence $_.Exception
                                $row.LicenseMetadataErrorType=$_.Exception.GetType().FullName
                                $row.LicenseMetadataErrorSha256=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($_.Exception.Message))
                                continue
                            }
                            if ($textBytes.Length -ne $licenseDescriptor.Bytes -or (Get-AdaptiveSha256 $textBytes) -cne $licenseDescriptor.Digest) {throw 'METADATA: license digest mismatch.'}
                            $licenseCache[$licenseDescriptor.Digest]=[Text.UTF8Encoding]::new($false,$true).GetString($textBytes)
                            $licenseBytes+=$licenseDescriptor.Bytes
                        }
                        $licenses.Add([ordered]@{Digest=$licenseDescriptor.Digest;Bytes=$licenseDescriptor.Bytes})
                    }
                    $row.LicenseEvidence=$licenses.ToArray()
                    if($CompleteInventory){
                        $row.LicensesVerified=(!$row.LicenseMetadataIssue -and $licenses.Count -eq @($manifest.LicenseDigests).Count)
                        # Missing capability/geometry/version data is a review
                        # issue, not a failed retrieval. Do not change Status.
                        $row.InventoryStatus=if($row.ManifestObserved -and $row.ConfigVerified -and $row.LicensesVerified){'COLLECTED'}else{'LICENSE_INCOMPLETE'}
                    }
                }
            } catch {
                $row.Status='REMOTE_METADATA_REQUIRED';$row.MetadataIssue='REGISTRY_'+$metadataPhase+'_UNAVAILABLE_OR_INVALID'
                if($CompleteInventory){$row.InventoryStatus=$metadataPhase+'_INCOMPLETE'}
                $row.MetadataBlobFailure=Get-AdaptiveBlobFailureEvidence $_.Exception
                if(!$row.MetadataErrorType){$row.MetadataErrorType=$_.Exception.GetType().FullName;$row.MetadataErrorSha256=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($_.Exception.Message))}
            } finally {
                Write-Host ("[{0:HH:mm:ss}] [METADATA] {1}: {2} {3}" -f (Get-Date),$row.Name,$row.Status,$row.MetadataIssue)
            }
            $rows.Add($row)
        }
    }
    $digestGroups=@($rows|Where-Object {ConvertTo-AdaptiveDigest $_.Digest}|Group-Object -Property {$_.Digest})
    $aliases=@(foreach($group in $digestGroups){if($group.Count -gt 1){
        $names=@($group.Group|Sort-Object @{Expression={if($_.Tag -ceq 'latest'){1}else{0}}},@{Expression={$_.Name}}|ForEach-Object {$_.Name})
        [ordered]@{Digest=$group.Name;Names=$names;PreferredDisplayName=$names[0]}
    }})
    $statusCounts=[ordered]@{}
    foreach($group in @($rows|Group-Object -Property {$_.Status}|Sort-Object Name)){$statusCounts[$group.Name]=$group.Count}
    [ordered]@{SchemaVersion=1;Method='official-remote-metadata-v1';OllamaVersion=$OllamaVersion
        DiscoveryCoverage=$Discovery.Coverage;Coverage='OBSERVED_REMOTE_METADATA_ONLY';DiscoveredTags=$rows.Count
        InventoryContract=if($CompleteInventory){'COMPLETE_METADATA_V2'}else{'ADMISSION_METADATA_V1'}
        ManifestDescriptorSets=if($CompleteInventory){$descriptorSets}else{$null}
        FamilySourceHints=$Discovery.FamilySourceHints;SourceHintFamilyPagesParsed=$Discovery.SourceHintFamilyPagesParsed
        MetadataFinishedUtc=[datetime]::UtcNow.ToString('o')
        ManifestAttempts=$attempts;MaximumManifests=$MaximumManifests;LicenseBlobBytes=$licenseBytes;LicenseTexts=$licenseCache;Candidates=@($rows.ToArray()|Sort-Object {$_.Name})
        ThrottleLimit=if($parallel){$ThrottleLimit}else{1};ElapsedSeconds=([datetime]::UtcNow-$started).TotalSeconds;ConfigCacheBytes=$configCacheBytes;ConfigCacheHits=$configCacheHits
        DistinctManifestDigests=$digestGroups.Count;ManifestAliasGroups=@($aliases|Sort-Object {$_.Digest})
        MetadataCache=if($persistentCache){[ordered]@{Bytes=$persistentCache.Bytes;Files=$persistentCache.Count;Hits=$persistentCache.Hits;Writes=$persistentCache.Writes;BudgetSkipped=$persistentCache.BudgetSkipped;BudgetBytes=64MB}}else{$null}
        ParallelStages=[ordered]@{ManifestSeconds=$manifestElapsed;ConfigSeconds=$configElapsed;LicenseSeconds=$licenseElapsed;ResolvedLicensePrefetches=$licensePrefetches}
        StatusCounts=$statusCounts
        MetadataSweepComplete=if($CompleteInventory){(!@($rows|Where-Object {$_.InventoryStatus -cnotin @('COLLECTED','CLOUD_NAME_POLICY_SKIPPED')}).Count -and $rows.Count -gt 0)}else{($attempts -eq $work.Count -and !@($rows|Where-Object {$_.Status -ceq 'REMOTE_METADATA_REQUIRED'}).Count)}}
}
# The independent sweep retains all rows and recomputes aggregate metrics.
# Technical metadata coverage and reviewed-source admission are distinct.
function Update-AdaptiveCatalogInventory {
    param($Catalog)
    $status=[ordered]@{};$selection=[ordered]@{};$families=[Collections.Generic.List[object]]::new()
    foreach($group in @($Catalog.Candidates|Group-Object {$_.Status}|Sort-Object Name)){$status[$group.Name]=$group.Count}
    foreach($row in $Catalog.Candidates){
        $decision=Get-AdaptiveModelSelectionDecision $row
        $row.SelectionStatus=$decision.Status;$row.SelectionReason=$decision.Reason
        $selection[$decision.Status]=1+[int]$selection[$decision.Status]
    }
    foreach($group in @($Catalog.Candidates|Group-Object {$_.Family}|Sort-Object Name)){
        $counts=[ordered]@{};$quantizations=[ordered]@{}
        foreach($row in $group.Group){
            $counts[$row.SelectionStatus]=1+[int]$counts[$row.SelectionStatus]
            $q=if($row.Quantization){[string]$row.Quantization}else{'UNKNOWN'}
            $quantizations[$q]=1+[int]$quantizations[$q]
        }
        $families.Add([ordered]@{Family=$group.Name;Tags=$group.Count;SelectionCounts=$counts;QuantizationCounts=$quantizations
            SourceHints=if($Catalog.FamilySourceHints){$Catalog.FamilySourceHints[$group.Name]}else{$null}})
    }
    $digestGroups=@($Catalog.Candidates|Where-Object {ConvertTo-AdaptiveDigest $_.Digest}|Group-Object {$_.Digest})
    $Catalog.DistinctManifestDigests=$digestGroups.Count
    $Catalog.ManifestAliasGroups=@(foreach($group in @($digestGroups|Sort-Object Name)){if($group.Count -gt 1){
        $names=@($group.Group|Sort-Object @{Expression={if($_.Tag -ceq 'latest'){1}else{0}}},{$_.Name}|ForEach-Object {$_.Name})
        [ordered]@{Digest=$group.Name;Names=$names;PreferredDisplayName=$names[0]}
    }})
    $Catalog.DiscoveredTags=@($Catalog.Candidates).Count
    $Catalog.StatusCounts=$status;$Catalog.SelectionCounts=$selection;$Catalog.FamilySummary=$families.ToArray()
    $Catalog
}
function Get-AdaptiveResolvedSweepNames {
    param($Catalog)
    foreach($row in $Catalog.Candidates){
        if($Catalog.InventoryContract -ceq 'COMPLETE_METADATA_V2'){
            if($row.InventoryStatus -ceq 'CLOUD_NAME_POLICY_SKIPPED' -and !$row.MetadataAttempted -and $row.Status -ceq 'EXCLUDED_REMOTE' -and $row.Name -match '(?i)(:cloud$|-cloud(?::|$)|@cloud)'){$row.Name}
            elseif($row.InventoryStatus -ceq 'COLLECTED' -and $row.ManifestObserved -eq $true -and $row.ConfigVerified -eq $true -and $row.LicensesVerified -eq $true -and (ConvertTo-AdaptiveDigest $row.Digest) -and (ConvertTo-AdaptiveDigest $row.ConfigDigest) -and !$row.LicenseMetadataIssue){$row.Name}
            continue
        }
        if($row.Status -ceq 'EXCLUDED_REMOTE' -and !$row.MetadataAttempted -and $row.Name -match '(?i)(:cloud$|-cloud(?::|$)|@cloud)'){$row.Name;continue}
        if($row.MetadataAttempted -eq $true -and (ConvertTo-AdaptiveDigest $row.Digest) -and !$row.LicenseMetadataIssue -and
            $row.Status -cin @('REMOTE_REVIEW_REQUIRED','EXCLUDED_REMOTE','UNSUPPORTED_PROFILE','EXCLUDED_WEIGHT_QUANTIZATION','EXCLUDED_VERSION_REQUIREMENT')){$row.Name}
    }
}
function Merge-AdaptiveCatalogSweep {
    param($Current,$Previous,[string]$DiscoverySha256,[string]$PreviousSha256)
    if($DiscoverySha256 -cnotmatch '^[a-f0-9]{64}$'){throw 'CATALOG: invalid sweep discovery identity.'}
    $Current.DiscoverySnapshotSha256=$DiscoverySha256
    $Current.SweepManifestAttempts=[long]$Current.ManifestAttempts
    $Current.SweepBatches=1
    foreach($row in $Current.Candidates){$row.SweepAttempts=if($row.MetadataAttempted){1L}else{0L}}
    if($Previous){
        if($PreviousSha256 -cnotmatch '^[a-f0-9]{64}$' -or $Previous.DiscoverySnapshotSha256 -cne $DiscoverySha256 -or
            $Previous.OllamaVersion -cne $Current.OllamaVersion -or [string]$Previous.InventoryContract -cne [string]$Current.InventoryContract -or $Previous.SweepBatches -lt 1 -or $Previous.SweepManifestAttempts -lt 0 -or
            @($Previous.Candidates).Count -ne @($Current.Candidates).Count){throw 'CATALOG: incompatible resumed sweep.'}
        $resolved=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach($name in @(Get-AdaptiveResolvedSweepNames $Previous)){$null=$resolved.Add($name)}
        $old=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        foreach($row in $Previous.Candidates){$old.Add([string]$row.Name,$row)}
        $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $merged=[Collections.Generic.List[object]]::new()
        foreach($row in $Current.Candidates){
            if(!$seen.Add($row.Name) -or !$old.ContainsKey($row.Name) -or $old[$row.Name].Family -cne $row.Family -or $old[$row.Name].Tag -cne $row.Tag){throw 'CATALOG: sweep inventory changed.'}
            if($row.MetadataIssue -ceq 'PRIOR_BATCH_ATTEMPTED'){
                if(!$resolved.Contains($row.Name) -or $row.MetadataAttempted){throw 'CATALOG: unresolved row cannot be reused.'}
                $merged.Add($old[$row.Name])
            }elseif($resolved.Contains($row.Name) -and $row.Status -cne 'EXCLUDED_REMOTE'){
                throw 'CATALOG: resolved row unexpectedly re-requested.'
            }elseif(!$row.MetadataAttempted -and $row.Status -ceq 'REMOTE_METADATA_REQUIRED' -and [long]$old[$row.Name].SweepAttempts -gt 0){
                # Preserve the latest actual failure instead of replacing it
                # with a generic budget deferral for a non-requested row.
                $merged.Add($old[$row.Name])
            }else{
                $row.SweepAttempts+=[long]$old[$row.Name].SweepAttempts
                if($old[$row.Name].Digest -and $row.Digest -and $old[$row.Name].Digest -cne $row.Digest){
                    $row.PreviousManifestDigest=$old[$row.Name].Digest;$row.ManifestChangedOnResume=$true
                }
                $merged.Add($row)
            }
        }
        $Current.Candidates=$merged.ToArray()
        if($Current.InventoryContract -ceq 'COMPLETE_METADATA_V2'){
            $sets=[ordered]@{}
            foreach($map in @($Previous.ManifestDescriptorSets,$Current.ManifestDescriptorSets)){
                foreach($key in $map.Keys){
                    $entry=$map[$key]
                    if($key -cnotmatch '^[a-f0-9]{64}$' -or $entry.Descriptors -isnot [Collections.IList] -or
                        $entry.Sha256 -cnotmatch '^[a-f0-9]{64}$' -or (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @($entry.Descriptors))) -cne $entry.Sha256){throw 'CATALOG: invalid manifest descriptor inventory.'}
                    if($sets.Contains($key)){
                        if($sets[$key].Sha256 -cne $entry.Sha256){throw 'CATALOG: manifest descriptor inventory changed.'}
                    }else{$sets[$key]=$entry}
                }
            }
            $Current.ManifestDescriptorSets=$sets
        }
        # All license texts are immutable digest-addressed. Revalidate each
        # previous entry before union. The per-batch network cap is unchanged.
        $texts=[ordered]@{};$total=0L
        foreach($map in @($Previous.LicenseTexts,$Current.LicenseTexts)){
            foreach($key in $map.Keys){
                $value=$map[$key]
                if($key -cnotmatch '^[a-f0-9]{64}$' -or $value -isnot [string]){throw 'CATALOG: invalid license cache record.'}
                $bytes=[Text.Encoding]::UTF8.GetBytes($value)
                if($bytes.Length -gt 256KB -or (Get-AdaptiveSha256 $bytes) -cne $key){throw 'CATALOG: license cache identity mismatch.'}
                if($texts.Contains($key)){continue}
                $total+=$bytes.Length
                if($total -gt 32MB){throw 'CATALOG: cumulative license evidence exceeds budget.'}
                $texts[$key]=$value
            }
        }
        $Current.LicenseTexts=$texts;$Current.LicenseBlobBytes=$total
        $Current.SweepManifestAttempts+=[long]$Previous.SweepManifestAttempts
        $Current.SweepBatches=1+[long]$Previous.SweepBatches
        $Current.ParentCatalogSha256=$PreviousSha256
    }
    $Current.SweepResolvedTags=@(Get-AdaptiveResolvedSweepNames $Current).Count
    if($Current.InventoryContract -ceq 'COMPLETE_METADATA_V2'){
        $Current.InventoryCounts=[ordered]@{}
        foreach($group in @($Current.Candidates|Group-Object InventoryStatus|Sort-Object Name)){$Current.InventoryCounts[$group.Name]=$group.Count}
        $Current.SweepManifestObserved=@($Current.Candidates|Where-Object ManifestObserved -eq $true).Count
        $Current.SweepCloudNameSkipped=@($Current.Candidates|Where-Object InventoryStatus -ceq 'CLOUD_NAME_POLICY_SKIPPED').Count
        $Current.SweepConfigVerified=@($Current.Candidates|Where-Object ConfigVerified -eq $true).Count
        $Current.SweepLicenseVerified=@($Current.Candidates|Where-Object LicensesVerified -eq $true).Count
        $Current.SweepCollectedTags=@($Current.Candidates|Where-Object InventoryStatus -ceq 'COLLECTED').Count
        $sumAttempts=0L
        foreach($row in $Current.Candidates){$sumAttempts+=[long]$row.SweepAttempts}
        if($Current.SweepManifestObserved+$Current.SweepCloudNameSkipped -gt @($Current.Candidates).Count -or
            $Current.SweepCollectedTags+$Current.SweepCloudNameSkipped -ne $Current.SweepResolvedTags -or
            $sumAttempts -ne $Current.SweepManifestAttempts){throw 'CATALOG: inconsistent collection accounting.'}
    }
    $Current.MetadataSweepComplete=($Current.SweepResolvedTags -eq @($Current.Candidates).Count -and @($Current.Candidates).Count -gt 0)
    $Current.SweepCoverage=if($Current.MetadataSweepComplete){'COMPLETE_OBSERVED_TAGS'}else{'PARTIAL_OBSERVED_TAGS'}
    $Current
}
function Set-AdaptiveCatalogSelectionEvidence {
    param($Catalog,$EvidenceDocument,[string]$EvidenceSha256,[switch]$EnforceReviewedSelection)
    $Catalog.SelectionPolicy=if($EnforceReviewedSelection){'REVIEWED_SOURCE_V1'}else{'OBSERVE_REVIEWED_SOURCE_V1'}
    $Catalog.SelectionEvidenceDocumentSha256=$EvidenceSha256
    $index=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    if($EvidenceDocument){
        if($EvidenceSha256 -cnotmatch '^[a-f0-9]{64}$' -or $EvidenceDocument.Schema -ne 1 -or $EvidenceDocument.Reviews -isnot [Collections.IList]){throw 'CATALOG: invalid selection evidence document.'}
        foreach($entry in $EvidenceDocument.Reviews){
            if($entry -isnot [Collections.IDictionary] -or $entry.Name -cnotmatch '^[a-z0-9][a-z0-9._-]*:[a-zA-Z0-9_][a-zA-Z0-9._-]*$'){throw 'CATALOG: invalid selection evidence name.'}
            $index.Add([string]$entry.Name,$entry)
        }
    }
    foreach($row in $Catalog.Candidates){
        # Never inherit a receipt for a mutable tag without rechecking digest.
        $null=$row.Remove('SelectionEvidence');$null=$row.Remove('SelectionEvidenceSha256')
        if($index.ContainsKey($row.Name)){
            $e=$index[$row.Name]
            $row.SelectionEvidence=$e;$row.SelectionEvidenceSha256=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $e)
        }
    }
    Update-AdaptiveCatalogInventory $Catalog
}
function Read-AdaptiveRemoteCatalog {
    param([Parameter(Mandatory)][string]$Path,[Parameter(Mandatory)][string]$Sha256,[Parameter(Mandatory)][string]$OllamaVersion)
    if ($Sha256 -cnotmatch '^[a-f0-9]{64}$') {throw 'CATALOG: invalid remote snapshot digest.'}
    $file=Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($file -isnot [IO.FileInfo] -or $file.Length -gt 64MB -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {throw 'CATALOG: remote snapshot exceeds budget or is not a regular file.'}
    $bytes=[IO.File]::ReadAllBytes($file.FullName)
    if($bytes.Length -gt 64MB){throw 'CATALOG: remote snapshot exceeds budget.'}
    if ((Get-AdaptiveSha256 $bytes) -cne $Sha256) {throw 'CATALOG: remote snapshot digest mismatch.'}
    $data=ConvertFrom-AdaptiveJson ([Text.UTF8Encoding]::new($false,$true).GetString($bytes))
    if ($data.SchemaVersion -ne 1 -or $data.Method -cne 'official-remote-metadata-v1' -or $data.OllamaVersion -cne $OllamaVersion -or
        $data.Candidates -isnot [Collections.IList]) {throw 'CATALOG: incompatible remote snapshot.'}
    if($data.InventoryContract -ceq 'COMPLETE_METADATA_V2'){
        if($data.ManifestDescriptorSets -isnot [Collections.IDictionary] -or $data.LicenseTexts -isnot [Collections.IDictionary]){throw 'CATALOG: incomplete inventory evidence structure.'}
        $verifiedSets=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $verifiedLicenses=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach($row in $data.Candidates){
            if($row.InventoryStatus -cne 'COLLECTED'){continue}
            if($row.ManifestObserved -ne $true -or $row.ConfigVerified -ne $true -or $row.LicensesVerified -ne $true -or
                $row.Digest -cnotmatch '^[a-f0-9]{64}$' -or $row.ConfigDigest -cnotmatch '^[a-f0-9]{64}$' -or
                $row.ConfigBase64 -isnot [string] -or $row.ConfigBase64.Length -gt 350000){throw 'CATALOG: invalid collected row evidence.'}
            $entry=$data.ManifestDescriptorSets[$row.Digest]
            if(!$entry -or $entry.Sha256 -cne $row.ManifestDescriptorSha256 -or @($entry.Descriptors).Count -ne $row.ManifestDescriptorCount){throw 'CATALOG: missing descriptor inventory.'}
            if($verifiedSets.Add($row.Digest)){
                if((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @($entry.Descriptors))) -cne $entry.Sha256){throw 'CATALOG: changed descriptor inventory.'}
            }
            $config=Get-AdaptiveExactConfigDescriptor @{ConfigDigest=$row.ConfigDigest;ConfigBytes=$row.ConfigBytes;Descriptors=$entry.Descriptors}
            $configBytes=[Convert]::FromBase64String($row.ConfigBase64)
            if(!(Test-AdaptiveMetadataIdentity $config $configBytes)){throw 'CATALOG: changed collected config bytes.'}
            # Backward compatibility: older exact-size V2 snapshots omit
            # verified-size fields. A discrepancy always requires a complete
            # consistent receipt, independently recomputed from raw bytes.
            $mismatch=($configBytes.Length -ne $config.Bytes)
            if($mismatch -or $row.Contains('ConfigVerifiedBytes') -or $row.Contains('ConfigSizeMismatch') -or $row.Contains('ConfigSizeWarning')){
                if($row.ConfigVerifiedBytes -ne $configBytes.Length -or $row.ConfigSizeMismatch -ne $mismatch -or
                    [string]$row.ConfigSizeWarning -cne $(if($mismatch){'CONFIG_SIZE_MISMATCH_HASH_VERIFIED'}else{''})){
                    throw 'CATALOG: inconsistent verified config size receipt.'
                }
            }
            $licenses=@($entry.Descriptors|Where-Object MediaType -ceq 'application/vnd.ollama.image.license'|Sort-Object Digest -Unique)
            if(($licenses.Digest -join ';') -cne (@($row.LicenseDigests|Sort-Object) -join ';')){throw 'CATALOG: missing collected license descriptors.'}
            foreach($license in $licenses){
                $text=$data.LicenseTexts[$license.Digest]
                if($text -isnot [string] -or [Text.Encoding]::UTF8.GetByteCount($text) -ne $license.Bytes){throw 'CATALOG: missing collected license bytes.'}
                if($verifiedLicenses.Add($license.Digest)){
                    if((Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($text))) -cne $license.Digest){throw 'CATALOG: changed collected license bytes.'}
                }
            }
        }
    }
    if(@($data.Candidates|Where-Object {$_.SelectionEvidence.Method -ceq 'RULE_VERIFIED_FIRST_PARTY_SOURCE_V1'}).Count){
        Assert-AdaptiveRuleSourceCatalogEvidence $data
    }
    if(@($data.Candidates|Where-Object {$_.SelectionEvidence.Method -ceq 'PUBLISHER_DOCUMENTED_REGISTRY_V1'}).Count){Assert-AdaptiveDocumentedRegistryEvidence $data}
    foreach($row in @($data.Candidates|Where-Object {$_.SelectionEvidence.Method -ceq 'OWNER_APPROVED_NAME_REGEX_V38'})){
        if((Get-AdaptiveModelSelectionDecision $row).Reason -cne 'OWNER_APPROVED_NAME_REGEX_V38'){throw 'SELECTION: invalid temporary name receipt.'}
    }
    $data
}
function Merge-AdaptiveRemoteCatalog {
    param([Parameter(Mandatory)]$Installed,[Parameter(Mandatory)]$Remote,[Parameter(Mandatory)][string]$RemoteSha256)
    $names=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $all=[Collections.Generic.List[object]]::new()
    foreach($row in $Installed.Candidates){if(!$names.Add($row.Name)){throw 'CATALOG: duplicate local model.'};$all.Add($row)}
    $remoteSeen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($r in $Remote.Candidates) {
        if ($r.Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$' -or $r.Tag -cnotmatch '^[a-zA-Z0-9_][a-zA-Z0-9._-]*$' -or
            $r.Name -cne "$($r.Family):$($r.Tag)" -or !$remoteSeen.Add($r.Name)) {throw 'CATALOG: invalid snapshot tag.'}
        if (!$names.Add($r.Name)) {
            # Local API inventory is authoritative for existing installed tags;
            # never replace it with a possibly newer remote manifest.
            continue
        }
        $copy=[ordered]@{}
        foreach($key in $r.Keys){$copy[$key]=$r[$key]}
        # Remote snapshots cannot authorize an inference or download. Even
        # forged PENDING/Installed values are reset to explicit blocked state.
        $copy.Installed=$false
        if ($copy.Status -cnotin @('EXCLUDED_REMOTE','EXCLUDED_WEIGHT_QUANTIZATION','UNSUPPORTED_PROFILE','EXCLUDED_VERSION_REQUIREMENT','REMOTE_METADATA_REQUIRED','REMOTE_REVIEW_REQUIRED')) {$copy.Status='REMOTE_METADATA_REQUIRED'}
        if ($copy.Locality -cne 'REMOTE_LOCAL_WEIGHTS_VERIFIED') {$copy.Locality='UNVERIFIED'}
        $all.Add($copy)
    }
    [ordered]@{SchemaVersion=1;Method='installed-and-remote-observation-v1';Coverage='INSTALLED_PLUS_REMOTE_OBSERVATION_ONLY'
        RemoteSnapshotSha256=$RemoteSha256;RemoteDiscoveryCoverage=$Remote.DiscoveryCoverage;Candidates=@($all.ToArray()|Sort-Object {$_.Name})}
}

# CAT-07: a flat row for every observed tag, including failed, deferred
# and excluded rows. JSON remains the authoritative full evidence record.
function Export-AdaptiveCatalogCsv {
    param($Catalog,[string]$Path,[string]$CatalogSha256)
    if($CatalogSha256 -cnotmatch '^[a-f0-9]{64}$'){throw 'CATALOG: invalid CSV identity.'}
    $names=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $rows=@(foreach($row in @($Catalog.Candidates|Sort-Object {$_.Name})){
        if($row.Name -cnotmatch '^[a-z0-9][a-z0-9._-]*:[a-zA-Z0-9_][a-zA-Z0-9._-]*$' -or !$names.Add($row.Name)){throw 'CATALOG: invalid or duplicate CSV tag.'}
        $decision=Get-AdaptiveModelSelectionDecision $row
        [pscustomobject][ordered]@{CatalogSha256=$CatalogSha256;Name=$row.Name;Family=$row.Family;Tag=$row.Tag
            ManifestDigest=$row.Digest;ConfigDigest=$row.ConfigDigest;ModelWeightDigests=(@($row.ModelWeightDescriptors|ForEach-Object {$_.Digest}) -join ';')
            LicenseDigests=(@($row.LicenseDigests) -join ';');SizeBytes=$row.SizeBytes;ParametersB=$row.ParametersB;Quantization=$row.Quantization
            MetadataStatus=$row.Status;MetadataIssue=$row.MetadataIssue;LicenseMetadataIssue=$row.LicenseMetadataIssue;SweepAttempts=$row.SweepAttempts
            InventoryStatus=$row.InventoryStatus;ManifestObserved=$row.ManifestObserved;ConfigVerified=$row.ConfigVerified;LicensesVerified=$row.LicensesVerified
            RegistryManifestUrl=$row.RegistryManifestUrl;ConfigBytes=$row.ConfigBytes;ConfigVerifiedBytes=$row.ConfigVerifiedBytes;ConfigSizeMismatch=$row.ConfigSizeMismatch;ConfigSizeWarning=$row.ConfigSizeWarning;BlobFailureCode=$row.MetadataBlobFailure.Code;ObservedBlobBytes=$row.MetadataBlobFailure.ObservedBytes
            SelectionStatus=$decision.Status;SelectionReason=$decision.Reason;ActualDeveloper=$decision.ActualDeveloper
            BaseDeveloper=$decision.BaseDeveloper;Distributor=$decision.Distributor;SelectionConfidence=$decision.Confidence
            Specialties=($decision.Specialties -join ';');SourceRevision=$decision.SourceRevision;SourceRuleId=$row.SelectionEvidence.SourceRuleId
            SourceSha256=$row.SelectionEvidence.SourceSha256;SourceMetadataSha256=$row.SelectionEvidence.SourceMetadataSha256
            BaseSourceRevision=$row.SelectionEvidence.BaseSourceRevision;BaseSourceSha256=$row.SelectionEvidence.BaseSourceSha256;BaseSourceMetadataSha256=$row.SelectionEvidence.BaseSourceMetadataSha256
            SelectionMethod=$row.SelectionEvidence.Method;DocumentedRegistryTag=$row.SelectionEvidence.DocumentedTag;PublicationDocumentId=$row.SelectionEvidence.PublicationDocumentId}
    })
    if(!$rows.Count -or $rows.Count -ne $Catalog.DiscoveredTags){throw 'CATALOG: CSV count mismatch.'}
    # Defend against spreadsheet formula interpretation without modifying
    # exact identities in the authoritative JSON.
    foreach($row in $rows){
        foreach($property in $row.PSObject.Properties){
            if($property.Value -is [string] -and $property.Value -match '^[\s]*[=+\-@]'){$property.Value="'"+$property.Value}
        }
    }
    $lines=@($rows|ConvertTo-Csv)
    $parsed=@($lines|ConvertFrom-Csv)
    if($parsed.Count -ne $rows.Count -or @($parsed|Where-Object {$_.CatalogSha256 -cne $CatalogSha256}).Count -or
        (($parsed.Name -join ';') -cne ($rows.Name -join ';'))){throw 'CATALOG: CSV round-trip mismatch.'}
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes(($lines -join [Environment]::NewLine)+[Environment]::NewLine)
    if($bytes.Length -gt 32MB){throw 'CATALOG: CSV exceeds budget.'}
    $file=Assert-AdaptiveStagePath $Path -MayNotExist
    $sha=Get-AdaptiveSha256 $bytes
    if(![IO.File]::Exists($file)){
        if([IO.DriveInfo]::new([IO.Path]::GetPathRoot($file)).AvailableFreeSpace-$bytes.Length -lt (Get-AdaptivePolicy).ReportDiskReserveBytes){throw 'CATALOG: CSV disk reserve.'}
        Write-AdaptiveAtomicBytes $file $bytes
    }
    if((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ine $sha){throw 'CATALOG: immutable CSV changed.'}
    [ordered]@{Path=$file;Sha256=$sha;Rows=$rows.Count;CatalogSha256=$CatalogSha256}
}
