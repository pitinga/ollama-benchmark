#requires -Version 7.2
# Experimental digest-pinned staging service. No native pull of a mutable
# tag; never write to or delete from the user's Ollama store.
. (Join-Path $PSScriptRoot 'Retention.ps1')
# Provisional capability review permits only private staging, not inference.
function Test-AdaptiveReviewedStageCapability {
    param($Candidate,$Reviewed)
    if ($Candidate.TextGeneration -eq $true){return $true}
    return ($null -eq $Candidate.TextGeneration -and $Candidate.CapabilityEvidence -ceq 'LOCAL_SHOW_REQUIRED' -and
        $Candidate.MetadataIssue -ceq 'CONFIG_CAPABILITIES_MISSING' -and !@($Candidate.ConfigCapabilities).Count -and
        $Candidate.ConfigDigest -cmatch '^[a-f0-9]{64}$' -and $Candidate.Quantization -cin @('Q4_K_M','Q3_K_M','Q2_K') -and
        !$Candidate.DraftConfig -and $Reviewed.Method -ceq 'BOUNDED_AUTO_REVIEW_V1' -and
        $Reviewed.CapabilityPreflight -ceq 'LOCAL_SHOW_REQUIRED' -and $Reviewed.ConfigDigest -ceq $Candidate.ConfigDigest -and
        $Reviewed.ManifestDigest -ceq $Candidate.Digest -and $Reviewed.ModelBlobDigest -cmatch '^[a-f0-9]{64}$')
}
function New-AdaptiveStagingPlan {
    param([Parameter(Mandatory)]$Candidate,[Parameter(Mandatory)][byte[]]$RawManifest,
        [Parameter(Mandatory)]$Reviewed,[Parameter(Mandatory)]$Hardware,
        [Parameter(Mandatory)][long]$ContextBufferBytes,[long]$AdditionalDiskBytes=-1,$ConditionalQ5)
    $p=Get-AdaptivePolicy
    $result=[ordered]@{Status='REMOTE_REVIEW_REQUIRED';ManifestDigest=$null;ReservedBytes=$null;Descriptors=@()}
    if ($Candidate.Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$' -or $Candidate.Tag -cnotmatch '^[a-zA-Z0-9_][a-zA-Z0-9._-]*$' -or
        $Candidate.Name -cne "$($Candidate.Family):$($Candidate.Tag)" -or $Candidate.Installed -ne $false -or
        $Candidate.Status -cne 'REMOTE_REVIEW_REQUIRED' -or $Candidate.Locality -cne 'REMOTE_LOCAL_WEIGHTS_VERIFIED' -or
        !(Test-AdaptiveReviewedStageCapability $Candidate $Reviewed) -or $Candidate.ModelFormat -cne 'gguf' -or
        $Candidate.Quantization -notin $p.AllowedWeightQuantizations) {return $result}
    $digest=ConvertTo-AdaptiveDigest $Candidate.Digest
    if (!$digest) {return $result}
    $manifest=ConvertFrom-AdaptiveRegistryManifest $RawManifest $digest
    if (!$manifest.HasLocalWeightLayer -or $manifest.SizeBytes -ne $Candidate.SizeBytes) {throw 'DOWNLOAD: pinned manifest differs from catalog.'}
    $result.ManifestDigest=$manifest.Digest
    if ($Candidate.CapabilityEvidence -ceq 'LOCAL_SHOW_REQUIRED' -and ($manifest.ConfigDigest -cne $Candidate.ConfigDigest -or
        @($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.draft'}).Count -or
        @($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model' -and $_.Digest -ceq $Reviewed.ModelBlobDigest}).Count -ne 1)){return $result}
    # Restrict to plain GGUF manifests and known metadata/template layers.
    $types=@('application/vnd.docker.container.image.v1+json','application/vnd.ollama.image.model',
        'application/vnd.ollama.image.license','application/vnd.ollama.image.template',
        'application/vnd.ollama.image.params','application/vnd.ollama.image.system',
        'application/vnd.ollama.image.messages')
    $external=@($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.draft'})
    if ($external.Count){
        if ($external.Count -ne 1 -or !(Get-AdaptiveExternalDraftReviewEvidence $Candidate $manifest $Reviewed)){
            $result.Status='UNSUPPORTED_STAGING_MANIFEST';return $result
        }
        $types+=@('application/vnd.ollama.image.draft')
    }elseif ($Reviewed.Method -ceq 'BOUNDED_EXTERNAL_DRAFT_REVIEW_V1'){return $result}
    if (@($manifest.Descriptors|Where-Object {$_.MediaType -cnotin $types -or $_.Bytes -le 0}).Count -or
        @($manifest.Descriptors|Where-Object {$_.MediaType -ceq 'application/vnd.ollama.image.model'}).Count -ne 1) {
        $result.Status='UNSUPPORTED_STAGING_MANIFEST';return $result
    }
    # Explicit review is an engineering input, not an automatically generated
    # receipt or a cryptographic signature. Geometry must be independently
    # obtained and rechecked after installation, before loading.
    $licenses=@($manifest.LicenseDigests|Sort-Object -Unique)
    if (!(Test-AdaptiveLicenseReviewAdmission $digest $licenses $Reviewed) -or
        $Reviewed.GeometryVerified -ne $true -or $Reviewed.Context -ne $p.LegacyReviewContext -or
        $Reviewed.ContextBufferBytes -ne $ContextBufferBytes -or $ContextBufferBytes -le 0) {return $result}
    if ($Candidate.Quantization -ieq $p.ConditionalWeightQuantization) {
        # Generic review alone cannot authorize Q5. Recompute the exact
        # file-backed Q4 evidence and verify the durable per-pair receipt.
        if (!$ConditionalQ5 -or !(Assert-AdaptivePrivateQ5Authorization $ConditionalQ5 $Candidate $Reviewed)){
            $result.Status='WAITING_Q4_EVIDENCE';return $result
        }
    }
    $copy=[ordered]@{Locality='LOCAL_VERIFIED';TextGeneration=$true;SizeBytes=$manifest.SizeBytes;Digest=$digest;Installed=$false}
    $admission=Get-AdaptiveHardwareAdmission $copy $Hardware $ContextBufferBytes -AdditionalDiskBytes $AdditionalDiskBytes
    $result.Status=$admission.Status
    $result.AdditionalDiskBytes=$admission.AdditionalDiskBytes
    $result.RamAdmission=[ordered]@{AvailableBytes=[long]$Hardware.AvailableRamBytes;TotalBytes=[long]$Hardware.TotalRamBytes;ModelBytes=[long]$manifest.SizeBytes;ContextBufferBytes=$ContextBufferBytes;DedicatedCreditBytes=$admission.DedicatedCreditBytes;RequiredBytes=([long]$admission.RequiredRamBytes+$p.ReserveRamBytes);ReserveBytes=$p.ReserveRamBytes;EstimatedOnly=$true}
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
        } elseif (!$MayNotExist) {throw "DOWNLOAD: staging path does not exist: $full"}
        $parent=[IO.Path]::GetDirectoryName($cursor)
        if (!$parent -or $parent -eq $cursor) {break}
        $cursor=$parent
    }
    $full
}
function Assert-AdaptiveStagingGuard {
    param([string]$Directory,[datetime]$DeadlineUtc,[scriptblock]$FreeBytes,[long]$UpcomingBytes=0)
    $p=Get-AdaptivePolicy
    if ($DeadlineUtc -le [datetime]::UtcNow) {throw 'DOWNLOAD: session deadline reached.'}
    if ([long](& $FreeBytes) -lt $p.ReserveRamBytes) {throw 'DOWNLOAD: RAM reserve reached.'}
    if ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($Directory)).AvailableFreeSpace - $UpcomingBytes -lt [math]::Max($p.ModelDiskReserveBytes,$p.ReportDiskReserveBytes)) {throw 'DOWNLOAD: disk reserve reached.'}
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
    if (!$digest -or $Descriptor.Bytes -le 0 -or $Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$') {throw 'DOWNLOAD: invalid pinned descriptor.'}
    # KISS: reuse a blob already present in the Ollama model store when
    # available, instead of re-downloading from the registry.
    $storeBlob=if($env:OLLAMA_MODELS){Join-Path $env:OLLAMA_MODELS "blobs/sha256-$digest"}else{$null}
    if ($storeBlob -and [IO.File]::Exists($storeBlob) -and ([IO.FileInfo]::new($storeBlob).Length -eq $Descriptor.Bytes)) {
        if ((Get-FileHash -LiteralPath $storeBlob -Algorithm SHA256).Hash.ToLowerInvariant() -ceq $digest) {
            [IO.File]::Copy($storeBlob,$Destination,$true)
            Write-Host ("[{0:HH:mm:ss}] [DOWNLOAD] Reused verified local blob {1} ({2:N1} MiB) from Ollama store." -f (Get-Date),$digest,($Descriptor.Bytes/1MB))
            return
        }
    }
    $seconds=($DeadlineUtc-[datetime]::UtcNow).TotalSeconds
    if ($seconds -le 0) {throw 'DOWNLOAD: deadline reached.'}
    $cts=[Threading.CancellationTokenSource]::new([timespan]::FromSeconds($seconds))
    $handler=[Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect=$false;$handler.UseProxy=$false;$handler.UseCookies=$false
    $client=[Net.Http.HttpClient]::new($handler);$client.Timeout=[Threading.Timeout]::InfiniteTimeSpan
    $uri=[uri]"https://registry.ollama.ai/v2/library/$Family/blobs/sha256:$digest"
    $response=$null;$stream=$null;$file=$null;$total=0L
    $nextDownloadLog=[datetime]::UtcNow.AddSeconds(5)
    Write-Host ("[{0:HH:mm:ss}] [DOWNLOAD] {1} | {2:N1} MiB | {3}" -f (Get-Date),$Family,($Descriptor.Bytes/1MB),$Descriptor.MediaType)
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
            & $Guard $n
            $file.Write($buffer,0,$n);$hash.AppendData($buffer,0,$n);$total+=$n
            if ([datetime]::UtcNow -ge $nextDownloadLog){
                Write-Host ("[{0:HH:mm:ss}] [DOWNLOAD] {1:N1}/{2:N1} MiB ({3:N0}%)" -f (Get-Date),($total/1MB),($Descriptor.Bytes/1MB),(100.0*$total/$Descriptor.Bytes))
                $nextDownloadLog=[datetime]::UtcNow.AddSeconds(5)
            }
        }
        if ($total -ne $Descriptor.Bytes -or [Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant() -cne $digest) {throw 'DOWNLOAD: incomplete or corrupt blob.'}
        $file.Flush($true)
        Write-Host ("[{0:HH:mm:ss}] [DOWNLOAD] Verified SHA-256 | {1:N1} MiB" -f (Get-Date),($total/1MB))
    } finally {
        $cts.Cancel()
        if ($file) {$file.Dispose()}
        if ($stream) {$stream.Dispose()}
        if ($response) {$response.Dispose()}
        $hash.Dispose();$client.Dispose();$cts.Dispose()
    }
}
# Only under the staging lock, after reclamation and target admission.
# Reuse content, not another candidate's approval, result, or manifest.
# Never consult the user's model store or share writable hardlinks.
function Find-AdaptiveReusableBlobSources {
    param([string]$StageRoot,[string]$TargetDigest,[object[]]$Missing,[datetime]$DeadlineUtc,[scriptblock]$Guard,
        [string]$ProtectedModelsDirectory,[scriptblock]$AssertOffline)
    $sources=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    if (!$Missing.Count){return ,$sources}
    $benchmarkRoot=[IO.Path]::GetDirectoryName($StageRoot)
    if ($ProtectedModelsDirectory -and $AssertOffline){
        $null=Assert-AdaptiveSeparateStorePath $benchmarkRoot $ProtectedModelsDirectory
        if ((& $AssertOffline $null) -ne $true){throw 'DOWNLOAD: offline proof required for private blob reuse.'}
    }
    foreach($directory in @([IO.Directory]::EnumerateDirectories($StageRoot)|Sort-Object)){
        if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(2)){break}
        & $Guard
        $digest=[IO.Path]::GetFileName($directory)
        if ($digest -cnotmatch '^[a-f0-9]{64}$' -or $digest -ceq $TargetDigest){continue}
        $null=Assert-AdaptiveStagePath $directory
        $receiptPath=Assert-AdaptiveStagePath (Join-Path $directory 'staged.json') -MayNotExist
        if (![IO.File]::Exists($receiptPath)){continue}
        $receipt=Read-AdaptiveStageJson $receiptPath
        if ($receipt.Schema -ne 1 -or $receipt.ManifestDigest -cne $digest -or $receipt.Status -cnotin @('STAGED_NOT_INSTALLED','PROMOTED')){continue}
        $manifest=Get-AdaptiveStageOwnership $directory $digest
        if (!$manifest -or $receipt.Bytes -ne $manifest.SizeBytes){continue}
        # Avoid inspecting unrelated promoted stores when none of their
        # exact descriptors is needed by this candidate.
        $matched=@(foreach($desc in $Missing){if (!$sources.ContainsKey([string]$desc.Digest) -and
            @($manifest.Descriptors|Where-Object {$_.Digest -ceq $desc.Digest -and $_.Bytes -eq $desc.Bytes -and $_.MediaType -ceq $desc.MediaType}).Count){$desc}})
        if (!$matched.Count){continue}
        if ([IO.File]::Exists((Join-Path $directory 'private-eviction.json')) -or
            [IO.File]::Exists((Join-Path $directory 'eviction.json'))){continue}
        $decision=Get-AdaptiveStageRetentionDecision $StageRoot $digest
        if ($decision -and $decision.Decision.State -cin @('REJECTED','ABANDONED')){continue}
        $sourceDir=$directory;$private=$false
        $promotionPath=Join-Path $directory 'promotion.json'
        if ($receipt.Status -ceq 'PROMOTED'){
            if (!$ProtectedModelsDirectory -or !$AssertOffline){continue}
            $promotion=Read-AdaptiveStageJson $promotionPath
            if ($promotion.Schema -ne 1 -or $promotion.State -cne 'DONE' -or $promotion.ManifestDigest -cne $digest -or
                $promotion.ModelName -cne 'benchmark-model:latest' -or $promotion.TransactionId -cnotmatch '^[a-f0-9]{32}$'){continue}
            $layout=Get-AdaptivePrivateStoreLayout $benchmarkRoot $digest
            $null=Assert-AdaptiveSeparateStorePath $layout.Directory $ProtectedModelsDirectory
            if ((& $AssertOffline $layout.ModelsDirectory) -ne $true){throw 'DOWNLOAD: source private store is not verified offline.'}
            $owner=Read-AdaptiveStageJson $layout.Owner
            if ($owner.Schema -ne 1 -or $owner.Storage -cne 'PRIVATE_SINGLE_DIGEST' -or $owner.ManifestDigest -cne $digest -or
                $owner.TransactionId -cne $promotion.TransactionId -or $owner.ModelName -cne $layout.ModelName){throw 'DOWNLOAD: source private store identity mismatch.'}
            $null=Assert-AdaptiveStagePath $layout.Manifest
            if ((Get-FileHash -LiteralPath $layout.Manifest -Algorithm SHA256).Hash -ine $digest){throw 'DOWNLOAD: source private manifest mismatch.'}
            Assert-AdaptivePrivateStoreTree $layout $manifest
            $sourceDir=$layout.Blobs;$private=$true
        } elseif ([IO.File]::Exists($promotionPath)){continue}
        foreach($desc in $matched){
            $path=Assert-AdaptiveStagePath (Join-Path $sourceDir "sha256-$($desc.Digest)") -MayNotExist
            if (![IO.File]::Exists($path)){continue}
            if ([IO.FileInfo]::new($path).Length -ne $desc.Bytes){throw 'DOWNLOAD: reusable source blob size mismatch.'}
            $sources.Add([string]$desc.Digest,@{Path=$path;ManifestDigest=$digest;Private=$private;ModelsDirectory=if($private){$layout.ModelsDirectory}else{$null}})
        }
        if ($sources.Count -eq $Missing.Count){break}
    }
    return ,$sources
}
function Copy-AdaptiveReusableBlob {
    param($Source,$Descriptor,[string]$Destination,[datetime]$DeadlineUtc,[scriptblock]$Guard,[scriptblock]$AssertOffline)
    $from=$null;$to=$null;$total=0L
    try {
        if ($Source.Private -and (!$AssertOffline -or (& $AssertOffline $Source.ModelsDirectory) -ne $true)){throw 'DOWNLOAD: private reuse source not offline.'}
        $from=[IO.FileStream]::new((Assert-AdaptiveStagePath $Source.Path),[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        if ($from.Length -ne $Descriptor.Bytes){throw 'DOWNLOAD: reusable blob size changed.'}
        $to=[IO.FileStream]::new($Destination,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $buffer=[byte[]]::new(1MB)
        while (($n=$from.Read($buffer,0,$buffer.Length)) -gt 0){
            if ($DeadlineUtc -le [datetime]::UtcNow -or $total+$n -gt $Descriptor.Bytes){throw 'DOWNLOAD: reusable copy deadline or size violation.'}
            & $Guard $n
            $to.Write($buffer,0,$n);$total+=$n
        }
        if ($total -ne $Descriptor.Bytes){throw 'DOWNLOAD: incomplete reusable blob copy.'}
        $to.Flush($true)
        if ($Source.Private -and (& $AssertOffline $Source.ModelsDirectory) -ne $true){throw 'DOWNLOAD: private reuse offline proof changed.'}
    } finally {
        if ($to){$to.Dispose()}
        if ($from){$from.Dispose()}
    }
}
function Invoke-AdaptiveStagedDownload {
    param([Parameter(Mandatory)]$Candidate,[Parameter(Mandatory)][byte[]]$RawManifest,
        [Parameter(Mandatory)]$Reviewed,[Parameter(Mandatory)]$Hardware,
        [Parameter(Mandatory)][long]$ContextBufferBytes,[Parameter(Mandatory)][string]$BenchmarkRoot,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,
        [scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes},
        [scriptblock]$RamAdmissionDelay={Start-Sleep -Milliseconds 1000},
        [scriptblock]$Fetch={param($family,$descriptor,$destination,$until,$guard) Receive-AdaptivePinnedBlob $family $descriptor $destination $until $guard},
        [scriptblock]$ResourceGuard,$ConditionalQ5,[string]$ProtectedModelsDirectory,[scriptblock]$AssertOffline,
        [scriptblock]$DiskFreeBytes={param($directory) [IO.DriveInfo]::new([IO.Path]::GetPathRoot($directory)).AvailableFreeSpace})
    # Caller holds both campaign locks and supplies real disk/physical
    # inventory. Separate staging root, no direct Ollama storage modification.
    $p=Get-AdaptivePolicy
    $root=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'download-staging') -MayNotExist
    $null=[IO.Directory]::CreateDirectory($root)
    $null=Assert-AdaptiveStagePath $root
    $lockPath=Assert-AdaptiveStagePath (Join-Path $root 'staging.lock') -MayNotExist
    $lock=[IO.FileStream]::new($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        $guard=if($ResourceGuard){$ResourceGuard}else{{param([long]$upcoming=0) Assert-AdaptiveStagingGuard $root $DeadlineUtc $FreeBytes $upcoming}}
        # Hash verification is local I/O, not network transfer. Give it a
        # bounded extension beyond the campaign deadline so a large download
        # (e.g. 645 MiB) does not starve the integrity check of the next blob.
        $hashDeadline=$DeadlineUtc.AddMinutes(2)
        # Reclamation must be possible even below the disk floor; use a
        # separate guard without a disk-space assertion until admission.
        $retentionGuard=if($ResourceGuard){$ResourceGuard}else{{if ($DeadlineUtc -le [datetime]::UtcNow -or [long](& $FreeBytes) -lt $p.ReserveRamBytes) {throw 'RETENTION: resource/deadline guard.'}}}
        if ($DeadlineUtc -le [datetime]::UtcNow){return @{Status='TIME_DEFERRED'}}
        $inventory=[ordered]@{}
        foreach($k in $Hardware.Keys){$inventory[$k]=$Hardware[$k]}
        # Staging is on the benchmark/report volume, not necessarily the
        # existing user's model volume. Query the real target under lock.
        $inventory.SharedDiskVolume=$true
        # First validate identity, license, RAM, and current disk floors.
        # A temporarily denied candidate may be rechecked before any
        # retention mutation, ledger access, or transfer intent.
        $staging=Invoke-AdaptiveRamAdmissionRetry -AdmissionDeadline $DeadlineUtc -ReadAvailableRam $FreeBytes -AdmissionDelay $RamAdmissionDelay -AdmissionOperation {
            $inventory.AvailableRamBytes=[long](& $FreeBytes)
            $inventory.ModelDiskFreeBytes=[long](& $DiskFreeBytes $root)
            $inventory.ReportDiskFreeBytes=$inventory.ModelDiskFreeBytes
            New-AdaptiveStagingPlan $Candidate $RawManifest $Reviewed $inventory $ContextBufferBytes -AdditionalDiskBytes 0 -ConditionalQ5 $ConditionalQ5
        }
        if ($staging.Status -cnotin @('STAGING_ADMITTED','DISK_ADMISSION_DEFERRED')) {return $staging}
        & $retentionGuard
        $ledgerPath=Assert-AdaptiveStagePath (Join-Path $root 'ledger.json') -MayNotExist
        $ledger=if([IO.File]::Exists($ledgerPath)){
            $data=Get-Content -LiteralPath $ledgerPath -Raw|ConvertFrom-Json -AsHashtable
            # Schema 1 retained the historical validation-machine cap.
            # Migrate its counters as telemetry only, never as admission.
            $total=if($data.Schema -eq 1){$data.ChargedBytes}else{$data.AttemptedBytes}
            if ($data.Schema -notin @(1,2) -or $null -eq $total -or $total -lt 0 -or
                $data.Attempts -isnot [Collections.IList] -or
                @($data.Attempts|Where-Object {$_.Bytes -le 0 -or $_.ManifestDigest -cnotmatch '^[a-f0-9]{64}$'}).Count -gt 0 -or
                [decimal](($data.Attempts|ForEach-Object {$_.Bytes}|Measure-Object -Sum).Sum) -ne [decimal]$total) {throw 'DOWNLOAD: invalid persistent transfer ledger.'}
            [ordered]@{Schema=2;AttemptedBytes=[long]$total;Attempts=@($data.Attempts)}
        }else{[ordered]@{Schema=2;AttemptedBytes=0L;Attempts=@()}}
        # Validated candidate identity and RAM first. No current-target eviction.
        $targetDigest=ConvertTo-AdaptiveDigest $Candidate.Digest
        $promotionPath=Assert-AdaptiveStagePath (Join-Path $root "$targetDigest/promotion.json") -MayNotExist
        if ([IO.File]::Exists($promotionPath)) {
            $promotion=Read-AdaptiveStageJson $promotionPath
            $sourceDir=Join-Path $root $targetDigest
            if ($promotion.State -cne 'REARMED' -or [IO.File]::Exists((Join-Path $sourceDir 'private-eviction.json')) -or
                [IO.File]::Exists((Join-Path $root "retention-decisions/$targetDigest.json"))) {
                return @{Status='PRIVATE_STORE_LIFECYCLE_REQUIRED';ManifestDigest=$targetDigest}
            }
            # Rearm service must finish and archive the prior eviction before
            # any new transfer. Staging does not modify the private store.
            $null=Assert-AdaptivePrivateRearmEvidence $sourceDir $promotion
        }
        $decision=Get-AdaptiveStageRetentionDecision $root $targetDigest
        if ($decision -and $decision.Decision.State -ceq 'REJECTED') {
            $null=Invoke-AdaptiveStageReclamationLocked $root 0 '' $DeadlineUtc $DiskFreeBytes $retentionGuard
            return @{Status='REJECTED_STAGED_VARIANT';ManifestDigest=$targetDigest}
        }
        $null=Invoke-AdaptiveStageReclamationLocked $root 0 $targetDigest $DeadlineUtc $DiskFreeBytes $retentionGuard
        $inventory.ModelDiskFreeBytes=[long](& $DiskFreeBytes $root)
        $inventory.ReportDiskFreeBytes=$inventory.ModelDiskFreeBytes
        $inventory.AvailableRamBytes=[long](& $FreeBytes)
        $staging=New-AdaptiveStagingPlan $Candidate $RawManifest $Reviewed $inventory $ContextBufferBytes -AdditionalDiskBytes 0 -ConditionalQ5 $ConditionalQ5
        if ($staging.Status -cne 'STAGING_ADMITTED') {return $staging}
        $directory=Assert-AdaptiveStagePath (Join-Path $root $staging.ManifestDigest) -MayNotExist
        $null=[IO.Directory]::CreateDirectory($directory)
        $evictionPath=Assert-AdaptiveStagePath (Join-Path $directory 'eviction.json') -MayNotExist
        if ([IO.File]::Exists($evictionPath) -and (Read-AdaptiveStageJson $evictionPath).State -cne 'DONE') {throw 'RETENTION: interrupted eviction must be recovered first.'}
        $receiptPath=Assert-AdaptiveStagePath (Join-Path $directory 'staged.json') -MayNotExist
        $manifestPath=Assert-AdaptiveStagePath (Join-Path $directory 'manifest.json') -MayNotExist
        $missing=[Collections.Generic.List[object]]::new()
        foreach($descriptor in $staging.Descriptors) {
            $path=Assert-AdaptiveStagePath (Join-Path $directory "sha256-$($descriptor.Digest)") -MayNotExist
            if ([IO.File]::Exists($path)) {
                if ((Get-AdaptiveStagedBlobHash $path $descriptor.Bytes $hashDeadline $guard) -cne $descriptor.Digest) {throw 'DOWNLOAD: corrupt existing staged blob; preserve for review.'}
            } else {$missing.Add($descriptor)}
        }
        $charge=[long](($missing.ToArray()|ForEach-Object {$_.Bytes}|Measure-Object -Sum).Sum)
        # Existing verified blobs do not consume additional space on resume.
        # Include the raw manifest and a provisional metadata-write cushion.
        $inventory.ModelDiskFreeBytes=[long](& $DiskFreeBytes $root)
        $inventory.ReportDiskFreeBytes=$inventory.ModelDiskFreeBytes
        $needed=$charge+[long]$RawManifest.Length+1MB
        $inventory.AvailableRamBytes=[long](& $FreeBytes)
        $admission=New-AdaptiveStagingPlan $Candidate $RawManifest $Reviewed $inventory $ContextBufferBytes -AdditionalDiskBytes $needed -ConditionalQ5 $ConditionalQ5
        if ($admission.Status -ceq 'DISK_ADMISSION_DEFERRED') {
            $null=Invoke-AdaptiveStageReclamationLocked $root $needed $targetDigest $DeadlineUtc $DiskFreeBytes $retentionGuard
            $inventory.ModelDiskFreeBytes=[long](& $DiskFreeBytes $root)
            $inventory.ReportDiskFreeBytes=$inventory.ModelDiskFreeBytes
            $inventory.AvailableRamBytes=[long](& $FreeBytes)
            $admission=New-AdaptiveStagingPlan $Candidate $RawManifest $Reviewed $inventory $ContextBufferBytes -AdditionalDiskBytes $needed -ConditionalQ5 $ConditionalQ5
        }
        if ($admission.Status -cne 'STAGING_ADMITTED') {return $admission}
        Initialize-AdaptiveStageOwnership $directory $staging.ManifestDigest $RawManifest
        $reuse=Find-AdaptiveReusableBlobSources $root $targetDigest $missing.ToArray() $DeadlineUtc $guard $ProtectedModelsDirectory $AssertOffline
        $networkCharge=0L;$reusedBytes=0L
        # Reserve all missing disk bytes, but charge network telemetry only
        # after each descriptor passes its own resource admission.
        foreach($descriptor in $missing) {
            & $guard
            if ([long](& $DiskFreeBytes $root)-[long]$descriptor.Bytes -lt [math]::Max($p.ModelDiskReserveBytes,$p.ReportDiskReserveBytes)) {
                return @{Status='DISK_ADMISSION_DEFERRED';ReservedBytes=$descriptor.Bytes}
            }
            $path=Assert-AdaptiveStagePath (Join-Path $directory "sha256-$($descriptor.Digest)") -MayNotExist
            $temp="$path.$([guid]::NewGuid().ToString('N')).partial"
            Start-AdaptiveStageTransferIntent $directory $staging.ManifestDigest $descriptor $temp
            try {
                if ($reuse.ContainsKey([string]$descriptor.Digest)){
                    $source=$reuse[[string]$descriptor.Digest]
                    Copy-AdaptiveReusableBlob $source $descriptor $temp $DeadlineUtc $guard $AssertOffline
                } else {
                    $networkCharge+=[long]$descriptor.Bytes
                    $ledger.AttemptedBytes=[long]$ledger.AttemptedBytes+[long]$descriptor.Bytes
                    $ledger.Attempts=@($ledger.Attempts)+@([ordered]@{ManifestDigest=$staging.ManifestDigest;Bytes=[long]$descriptor.Bytes;Utc=[datetime]::UtcNow.ToString('o')})
                    Write-AdaptiveAtomicBytes $ledgerPath (Get-AdaptiveJsonBytes $ledger) -Replace
                    $null=& $Fetch $Candidate.Family $descriptor $temp $DeadlineUtc $guard
                }
                $null=Assert-AdaptiveStagePath $temp
                if ((Get-AdaptiveStagedBlobHash $temp $descriptor.Bytes $hashDeadline $guard) -cne $descriptor.Digest) {throw 'DOWNLOAD: staged blob digest mismatch.'}
                [IO.File]::Move($temp,$path,$false)
                if ($reuse.ContainsKey([string]$descriptor.Digest)){
                    $reusedBytes+=[long]$descriptor.Bytes
                    Write-Host "[DOWNLOAD] Reused verified local blob $($descriptor.Digest) ($($descriptor.Bytes) bytes)."
                }
            } finally {
                # The intent binds the exact random path, digest and maximum
                # length. Use the same cleanup (and byte accounting) as crash
                # recovery. If the guard denies cleanup the intent stays live.
                Clear-AdaptiveStageTransferIntent $directory $staging.ManifestDigest $DeadlineUtc $retentionGuard
            }
        }
        if (![IO.File]::Exists($manifestPath)) {Write-AdaptiveAtomicBytes $manifestPath $RawManifest}
        if ((Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash -ine $staging.ManifestDigest) {throw 'DOWNLOAD: staged manifest changed.'}
        $receipt=[ordered]@{Schema=1;Status='STAGED_NOT_INSTALLED';ManifestDigest=$staging.ManifestDigest;Bytes=$staging.ReservedBytes
            Descriptors=$staging.Descriptors;CumulativeAttemptedBytes=$ledger.AttemptedBytes;LocalReusedBytes=$reusedBytes;NetworkPlannedBytes=$networkCharge}
        Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
        $receipt
    } finally {$lock.Dispose()}
}
