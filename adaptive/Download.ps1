#requires -Version 7.2
# Experimental digest-pinned staging service. No native pull of a mutable
# tag; never write to or delete from the user's Ollama store.
function New-AdaptiveStagingPlan {
    param([Parameter(Mandatory)]$Candidate,[Parameter(Mandatory)][byte[]]$RawManifest,
        [Parameter(Mandatory)]$Reviewed,[Parameter(Mandatory)]$Hardware,
        [Parameter(Mandatory)][long]$ContextBufferBytes)
    $p=Get-AdaptivePolicy
    $result=[ordered]@{Status='REMOTE_REVIEW_REQUIRED';ManifestDigest=$null;ReservedBytes=$null;Descriptors=@()}
    if ($Candidate.Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$' -or $Candidate.Tag -cnotmatch '^[a-zA-Z0-9_][a-zA-Z0-9._-]*$' -or
        $Candidate.Name -cne "$($Candidate.Family):$($Candidate.Tag)" -or $Candidate.Installed -ne $false -or
        $Candidate.Status -cne 'REMOTE_REVIEW_REQUIRED' -or $Candidate.Locality -cne 'REMOTE_LOCAL_WEIGHTS_VERIFIED' -or
        $Candidate.TextGeneration -ne $true -or $Candidate.ModelFormat -cne 'gguf' -or
        $Candidate.Quantization -notin $p.AllowedWeightQuantizations) {return $result}
    $digest=ConvertTo-AdaptiveDigest $Candidate.Digest
    if (!$digest) {return $result}
    $manifest=ConvertFrom-AdaptiveRegistryManifest $RawManifest $digest
    if (!$manifest.HasLocalWeightLayer -or $manifest.SizeBytes -ne $Candidate.SizeBytes) {throw 'DOWNLOAD: pinned manifest differs from catalog.'}
    $result.ManifestDigest=$manifest.Digest
    # Restrict to plain GGUF manifests and known metadata/template layers.
    $types=@('application/vnd.docker.container.image.v1+json','application/vnd.ollama.image.model',
        'application/vnd.ollama.image.license','application/vnd.ollama.image.template',
        'application/vnd.ollama.image.params','application/vnd.ollama.image.system',
        'application/vnd.ollama.image.messages')
    if (@($manifest.Descriptors|Where-Object {$_.MediaType -cnotin $types -or $_.Bytes -le 0}).Count -or
        @($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'}).Count -ne 1) {
        $result.Status='UNSUPPORTED_STAGING_MANIFEST';return $result
    }
    # Explicit review is an engineering input, not an automatically generated
    # receipt or a cryptographic signature. Geometry must be independently
    # obtained and rechecked after installation, before loading.
    $licenses=@($manifest.LicenseDigests|Sort-Object -Unique)
    if (!$licenses.Count -or $Reviewed.ManifestDigest -cne $digest -or $Reviewed.LocalUseApproved -ne $true -or
        (@($Reviewed.LicenseDigests|Sort-Object -Unique) -join ',') -cne ($licenses -join ',') -or
        $Reviewed.GeometryVerified -ne $true -or $Reviewed.Context -ne 2048 -or
        $Reviewed.ContextBufferBytes -ne $ContextBufferBytes -or $ContextBufferBytes -le 0) {return $result}
    if ($Candidate.Quantization -ieq $p.ConditionalWeightQuantization) {
        # Q5 cannot stage on a generic review receipt. Requires separate
        # qualification of the matching Q4 variant in the eventual scheduler.
        $result.Status='WAITING_Q4_EVIDENCE';return $result
    }
    $copy=[ordered]@{Locality='LOCAL_VERIFIED';TextGeneration=$true;SizeBytes=$manifest.SizeBytes;Digest=$digest;Installed=$false}
    $admission=Get-AdaptiveHardwareAdmission $copy $Hardware $ContextBufferBytes
    $result.Status=$admission.Status
    if ($admission.Status -cne 'PENDING') {return $result}
    $result.Status='STAGING_ADMITTED'
    $result.ReservedBytes=[long]$manifest.SizeBytes
    $result.Descriptors=@($manifest.Descriptors|Group-Object {$_.Digest}|ForEach-Object {$_.Group[0]}|Sort-Object {$_.Digest})
    $result
}
function Assert-AdaptiveStagePath {
    param([Parameter(Mandatory)][string]$Path,[switch]$MayNotExist)
    $full=[IO.Path]::GetFullPath($Path)
    # Reject junctions/symlinks in every existing ancestor, not merely the
    # final file. Caller provides a benchmark-owned root, never the model store.
    $cursor=$full
    while ($cursor) {
        if ([IO.File]::Exists($cursor) -or [IO.Directory]::Exists($cursor)) {
            if ([IO.File]::GetAttributes($cursor) -band [IO.FileAttributes]::ReparsePoint) {throw 'DOWNLOAD: staging path contains a link.'}
        } elseif (!$MayNotExist) {throw 'DOWNLOAD: staging path does not exist.'}
        $parent=[IO.Path]::GetDirectoryName($cursor)
        if (!$parent -or $parent -eq $cursor) {break}
        $cursor=$parent
    }
    $full
}
function Assert-AdaptiveStagingGuard {
    param([string]$Directory,[datetime]$DeadlineUtc,[scriptblock]$FreeBytes)
    $p=Get-AdaptivePolicy
    if ($DeadlineUtc -le [datetime]::UtcNow) {throw 'DOWNLOAD: session deadline reached.'}
    if ([long](& $FreeBytes) -lt $p.ReserveRamBytes) {throw 'DOWNLOAD: RAM reserve reached.'}
    if ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($Directory)).AvailableFreeSpace -lt $p.ModelDiskReserveBytes) {throw 'DOWNLOAD: disk reserve reached.'}
}
function Get-AdaptiveStagedBlobHash {
    param([string]$Path,[long]$ExpectedBytes,[datetime]$DeadlineUtc,[scriptblock]$Guard)
    $stream=[IO.FileStream]::new($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    $hash=[Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
    try {
        if ($stream.Length -ne $ExpectedBytes) {throw 'DOWNLOAD: staged blob size mismatch.'}
        $buffer=[byte[]]::new(1MB)
        while (($n=$stream.Read($buffer,0,$buffer.Length)) -gt 0) {
            if ($DeadlineUtc -le [datetime]::UtcNow) {throw 'DOWNLOAD: hash deadline reached.'}
            & $Guard
            $hash.AppendData($buffer,0,$n)
        }
        [Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant()
    } finally {$hash.Dispose();$stream.Dispose()}
}
function Receive-AdaptivePinnedBlob {
    param([string]$Family,$Descriptor,[string]$Destination,[datetime]$DeadlineUtc,[scriptblock]$Guard)
    $digest=ConvertTo-AdaptiveDigest $Descriptor.Digest
    if (!$digest -or $Descriptor.Bytes -le 0 -or $Descriptor.Bytes -gt (Get-AdaptivePolicy).DownloadBudgetBytes -or $Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$') {throw 'DOWNLOAD: invalid pinned descriptor.'}
    $seconds=($DeadlineUtc-[datetime]::UtcNow).TotalSeconds
    if ($seconds -le 0) {throw 'DOWNLOAD: deadline reached.'}
    $cts=[Threading.CancellationTokenSource]::new([timespan]::FromSeconds($seconds))
    $handler=[Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect=$false;$handler.UseProxy=$false;$handler.UseCookies=$false
    $client=[Net.Http.HttpClient]::new($handler);$client.Timeout=[Threading.Timeout]::InfiniteTimeSpan
    $uri=[uri]"https://registry.ollama.ai/v2/library/$Family/blobs/sha256:$digest"
    $response=$null;$stream=$null;$file=$null;$total=0L
    $hash=[Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
    try {
        for($hop=0;$hop -lt 2;$hop++) {
            & $Guard
            if (!(Test-AdaptiveRegistryBlobUri $uri $digest)) {throw 'DOWNLOAD: redirect outside pinned blob allowlist.'}
            $response=Wait-AdaptiveHttpTask ($client.GetAsync($uri,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cts.Token)) $cts $Guard
            if ([int]$response.StatusCode -in @(301,302,303,307,308)) {
                $location=$response.Headers.Location;$response.Dispose();$response=$null
                if (!$location -or !$location.IsAbsoluteUri -or $hop -ne 0) {throw 'DOWNLOAD: invalid redirect.'}
                $uri=$location;continue
            }
            break
        }
        if (!$response -or [int]$response.StatusCode -ne 200 -or
            ($null -ne $response.Content.Headers.ContentLength -and $response.Content.Headers.ContentLength -ne $Descriptor.Bytes)) {throw 'DOWNLOAD: unexpected blob response.'}
        $stream=Wait-AdaptiveHttpTask ($response.Content.ReadAsStreamAsync($cts.Token)) $cts $Guard
        $file=[IO.FileStream]::new($Destination,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $buffer=[byte[]]::new(1MB)
        while ($true) {
            & $Guard
            $n=Wait-AdaptiveHttpTask ($stream.ReadAsync($buffer,0,$buffer.Length,$cts.Token)) $cts $Guard
            if (!$n) {break}
            if ($total+$n -gt $Descriptor.Bytes) {throw 'DOWNLOAD: response exceeds pinned descriptor.'}
            $file.Write($buffer,0,$n);$hash.AppendData($buffer,0,$n);$total+=$n
        }
        if ($total -ne $Descriptor.Bytes -or [Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant() -cne $digest) {throw 'DOWNLOAD: incomplete or corrupt blob.'}
        $file.Flush($true)
    } finally {
        $cts.Cancel()
        if ($file) {$file.Dispose()}
        if ($stream) {$stream.Dispose()}
        if ($response) {$response.Dispose()}
        $hash.Dispose();$client.Dispose();$cts.Dispose()
    }
}
function Invoke-AdaptiveStagedDownload {
    param([Parameter(Mandatory)]$Candidate,[Parameter(Mandatory)][byte[]]$RawManifest,
        [Parameter(Mandatory)]$Reviewed,[Parameter(Mandatory)]$Hardware,
        [Parameter(Mandatory)][long]$ContextBufferBytes,[Parameter(Mandatory)][string]$BenchmarkRoot,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,
        [scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes},
        [scriptblock]$Fetch={param($family,$descriptor,$destination,$until,$guard) Receive-AdaptivePinnedBlob $family $descriptor $destination $until $guard},
        [scriptblock]$ResourceGuard)
    # This service is intentionally not called by the production pilot yet.
    # The caller must hold both campaign locks and pass the real disk/physical
    # inventory. Separate staging root, no direct Ollama storage modification.
    $p=Get-AdaptivePolicy
    $root=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'download-staging') -MayNotExist
    $null=[IO.Directory]::CreateDirectory($root)
    $null=Assert-AdaptiveStagePath $root
    $lockPath=Assert-AdaptiveStagePath (Join-Path $root 'staging.lock') -MayNotExist
    $lock=[IO.FileStream]::new($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        $guard=if($ResourceGuard){$ResourceGuard}else{{Assert-AdaptiveStagingGuard $root $DeadlineUtc $FreeBytes}}
        & $guard
        $ledgerPath=Assert-AdaptiveStagePath (Join-Path $root 'ledger.json') -MayNotExist
        $ledger=if([IO.File]::Exists($ledgerPath)){
            $data=Get-Content -LiteralPath $ledgerPath -Raw|ConvertFrom-Json -AsHashtable
            if ($data.Schema -ne 1 -or $data.BudgetBytes -ne $p.DownloadBudgetBytes -or $null -eq $data.ChargedBytes -or
                $data.ChargedBytes -lt 0 -or $data.ChargedBytes -gt $data.BudgetBytes -or $data.Attempts -isnot [Collections.IList] -or
                ($data.Attempts|ForEach-Object {$_.Bytes}|Measure-Object -Sum).Sum -ne $data.ChargedBytes) {throw 'DOWNLOAD: invalid persistent ledger.'}
            $data
        }else{[ordered]@{Schema=1;BudgetBytes=$p.DownloadBudgetBytes;ChargedBytes=0L;Attempts=@()}}
        $inventory=[ordered]@{}
        foreach($k in $Hardware.Keys){$inventory[$k]=$Hardware[$k]}
        $inventory.DownloadRemainingBytes=[long][math]::Min([long]$Hardware.DownloadRemainingBytes,$p.DownloadBudgetBytes-$ledger.ChargedBytes)
        $staging=New-AdaptiveStagingPlan $Candidate $RawManifest $Reviewed $inventory $ContextBufferBytes
        if ($staging.Status -cne 'STAGING_ADMITTED') {return $staging}
        $directory=Assert-AdaptiveStagePath (Join-Path $root $staging.ManifestDigest) -MayNotExist
        $null=[IO.Directory]::CreateDirectory($directory)
        $receiptPath=Assert-AdaptiveStagePath (Join-Path $directory 'staged.json') -MayNotExist
        $manifestPath=Assert-AdaptiveStagePath (Join-Path $directory 'manifest.json') -MayNotExist
        $missing=[Collections.Generic.List[object]]::new()
        foreach($descriptor in $staging.Descriptors) {
            $path=Assert-AdaptiveStagePath (Join-Path $directory "sha256-$($descriptor.Digest)") -MayNotExist
            if ([IO.File]::Exists($path)) {
                if ((Get-AdaptiveStagedBlobHash $path $descriptor.Bytes $DeadlineUtc $guard) -cne $descriptor.Digest) {throw 'DOWNLOAD: corrupt existing staged blob; preserve for review.'}
            } else {$missing.Add($descriptor)}
        }
        $charge=[long](($missing.ToArray()|ForEach-Object {$_.Bytes}|Measure-Object -Sum).Sum)
        if ($charge -gt $inventory.DownloadRemainingBytes) {return @{Status='DOWNLOAD_BUDGET_DEFERRED';ReservedBytes=$charge}}
        # Charge full expected transfer before the first byte. An interrupted
        # attempt is never refunded; retries require remaining budget.
        if ($charge -gt 0) {
            $ledger.ChargedBytes=[long]$ledger.ChargedBytes+$charge
            $ledger.Attempts=@($ledger.Attempts)+@([ordered]@{ManifestDigest=$staging.ManifestDigest;Bytes=$charge;Utc=[datetime]::UtcNow.ToString('o')})
            Write-AdaptiveAtomicBytes $ledgerPath (Get-AdaptiveJsonBytes $ledger) -Replace
        }
        foreach($descriptor in $missing) {
            & $guard
            $path=Assert-AdaptiveStagePath (Join-Path $directory "sha256-$($descriptor.Digest)") -MayNotExist
            $temp="$path.$([guid]::NewGuid().ToString('N')).partial"
            try {
                $null=& $Fetch $Candidate.Family $descriptor $temp $DeadlineUtc $guard
                $null=Assert-AdaptiveStagePath $temp
                if ((Get-AdaptiveStagedBlobHash $temp $descriptor.Bytes $DeadlineUtc $guard) -cne $descriptor.Digest) {throw 'DOWNLOAD: staged blob digest mismatch.'}
                [IO.File]::Move($temp,$path,$false)
            } finally {
                # Only our exact random temporary file; no model/blob deletion
                # from an existing Ollama store or a foreign staging attempt.
                if ([IO.File]::Exists($temp)) {[IO.File]::Delete($temp)}
            }
        }
        if (![IO.File]::Exists($manifestPath)) {Write-AdaptiveAtomicBytes $manifestPath $RawManifest}
        if ((Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash -ine $staging.ManifestDigest) {throw 'DOWNLOAD: staged manifest changed.'}
        $receipt=[ordered]@{Schema=1;Status='STAGED_NOT_INSTALLED';ManifestDigest=$staging.ManifestDigest;Bytes=$staging.ReservedBytes
            Descriptors=$staging.Descriptors;CumulativeReservedBytes=$ledger.ChargedBytes}
        Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
        $receipt
    } finally {$lock.Dispose()}
}
