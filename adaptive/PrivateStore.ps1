#requires -Version 7.2
# Experimental offline promotion. One digest per private Ollama model store.
# No server is started here; caller must hold the campaign locks and supply
# a trusted offline guard for the entire transaction. Never point the user's
# desktop at this store. No native pull or copies of the weight blobs.
function Assert-AdaptiveSeparateStorePath {
    param([string]$PrivatePath,[string]$ProtectedModelsDirectory)
    $private=Assert-AdaptiveStagePath $PrivatePath -MayNotExist
    $protected=Assert-AdaptiveStagePath $ProtectedModelsDirectory -MayNotExist
    $rel1=[IO.Path]::GetRelativePath($protected,$private)
    $rel2=[IO.Path]::GetRelativePath($private,$protected)
    foreach($rel in @($rel1,$rel2)) {
        if ($rel -eq '.' -or (![IO.Path]::IsPathRooted($rel) -and $rel -ne '..' -and !$rel.StartsWith('..'+[IO.Path]::DirectorySeparatorChar))) {
            throw 'STORE: private and protected model directories overlap.'
        }
    }
    $private
}
function Get-AdaptivePrivateStoreLayout {
    param([string]$Root,[string]$Digest)
    if ($Digest -cnotmatch '^[a-f0-9]{64}$') {throw 'STORE: invalid digest.'}
    $directory=Join-Path $Root "owned-model-stores/$Digest"
    $models=Join-Path $directory 'models'
    [ordered]@{Directory=$directory;ModelsDirectory=$models;Blobs=(Join-Path $models 'blobs')
        Manifest=(Join-Path $models 'manifests/registry.ollama.ai/library/benchmark-model/latest')
        ModelName='benchmark-model:latest';Owner=(Join-Path $directory 'owner.json')}
}
# Ollama 0.40.21 writes derived GGUF metadata under models/metadata.
# Only the exact digest-addressed model/draft cache names are permitted.
# They are never treated as model blobs, manifests, or trusted review evidence.
function Get-AdaptivePrivateMetadataCachePaths {
    param($Layout,$Manifest)
    foreach($desc in $Manifest.Descriptors){
        if ($desc.MediaType -cin @('application/vnd.ollama.image.model','application/vnd.ollama.image.draft')){
            if ($desc.Digest -cnotmatch '^[a-f0-9]{64}$'){throw 'STORE: invalid metadata cache digest.'}
            Join-Path $Layout.ModelsDirectory "metadata/sha256-$($desc.Digest).json"
        }
    }
}
function Assert-AdaptivePrivateStoreTree {
    param($Layout,$Manifest)
    $allowed=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $dirs=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $null=$allowed.Add($Layout.Owner);$null=$allowed.Add($Layout.Manifest)
    foreach($desc in $Manifest.Descriptors){$null=$allowed.Add((Join-Path $Layout.Blobs "sha256-$($desc.Digest)"))}
    $null=$dirs.Add($Layout.Directory);$null=$dirs.Add($Layout.Blobs)
    foreach($file in $allowed) {
        $cursor=[IO.Path]::GetDirectoryName($file)
        while($cursor -and $cursor -ne $Layout.Directory) {$null=$dirs.Add($cursor);$cursor=[IO.Path]::GetDirectoryName($cursor)}
    }
    # The v2 directory may be created empty by Ollama. Any named v2
    # manifest, extra blob, alias, unexpected file or reparse point blocks.
    $null=$dirs.Add((Join-Path $Layout.ModelsDirectory 'manifests-v2'))
    $null=$dirs.Add((Join-Path $Layout.ModelsDirectory 'metadata'))
    foreach($cachePath in @(Get-AdaptivePrivateMetadataCachePaths $Layout $Manifest)){$null=$allowed.Add($cachePath)}
    $pending=[Collections.Generic.Stack[string]]::new()
    $pending.Push($Layout.Directory)
    while($pending.Count) {
        $directory=$pending.Pop()
        $null=Assert-AdaptiveStagePath $directory
        foreach($item in [IO.Directory]::EnumerateFileSystemEntries($directory)) {
            $null=Assert-AdaptiveStagePath $item
            if ([IO.Directory]::Exists($item)) {
                if (!$dirs.Contains($item)) {throw "STORE: unexpected directory in isolated store: $([IO.Path]::GetRelativePath($Layout.Directory,$item))"}
                $pending.Push($item)
            } elseif (!$allowed.Contains($item)) {throw "STORE: unexpected file or alias in isolated store: $([IO.Path]::GetRelativePath($Layout.Directory,$item))"}
        }
    }
}
# Caller has verified the store's ownership and holds its offline lease.
# The guard enforces the caller's resource and ownership boundary. Clear
# only known, reproducible cache files, never arbitrary files/directories.
function Clear-AdaptivePrivateMetadataCache {
    param($Layout,$Manifest,[Parameter(Mandatory)][scriptblock]$Guard)
    & $Guard
    Assert-AdaptivePrivateStoreTree $Layout $Manifest
    foreach($cachePath in @(Get-AdaptivePrivateMetadataCachePaths $Layout $Manifest|Sort-Object -Unique)){
        $path=Assert-AdaptiveStagePath $cachePath -MayNotExist
        if (![IO.File]::Exists($path)){continue}
        & $Guard
        $null=Assert-AdaptiveStagePath $path
        [IO.File]::Delete($path)
        if ([IO.File]::Exists($path)){throw 'STORE: derived metadata cache removal not confirmed.'}
        Write-Host "[STORE] Cleared reproducible GGUF metadata cache $([IO.Path]::GetFileName($path)); weights untouched."
    }
}
function Invoke-AdaptivePrivateStorePromotion {
    param([Parameter(Mandatory)][string]$BenchmarkRoot,[Parameter(Mandatory)][string]$ManifestDigest,
        [Parameter(Mandatory)][string]$ProtectedModelsDirectory,[Parameter(Mandatory)][datetime]$DeadlineUtc,
        [Parameter(Mandatory)][scriptblock]$AssertOffline,
        [scriptblock]$DiskFreeBytes={param($directory) [IO.DriveInfo]::new([IO.Path]::GetPathRoot($directory)).AvailableFreeSpace},
        [scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes},
        [scriptblock]$MoveBlob={param($from,$to) [IO.File]::Move($from,$to,$false)})
    $digest=ConvertTo-AdaptiveDigest $ManifestDigest
    if (!$digest) {throw 'STORE: invalid manifest digest.'}
    $root=Assert-AdaptiveSeparateStorePath $BenchmarkRoot $ProtectedModelsDirectory
    $stage=Assert-AdaptiveStagePath (Join-Path $root 'download-staging')
    $source=Assert-AdaptiveStagePath (Join-Path $stage $digest)
    $layout=Get-AdaptivePrivateStoreLayout $root $digest
    $null=Assert-AdaptiveSeparateStorePath $layout.Directory $ProtectedModelsDirectory
    $lockPath=Assert-AdaptiveStagePath (Join-Path $stage 'staging.lock') -MayNotExist
    $lock=[IO.FileStream]::new($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        $p=Get-AdaptivePolicy
        $guard={
            if ($DeadlineUtc -le [datetime]::UtcNow -or [long](& $FreeBytes) -lt $p.ReserveRamBytes) {throw 'STORE: deadline or RAM reserve reached.'}
            $offlineEvidence=& $AssertOffline $layout.ModelsDirectory
            if ($offlineEvidence -isnot [bool] -or !$offlineEvidence) {throw 'STORE: offline state not confirmed.'}
        }
        & $guard
        $manifest=Get-AdaptiveStageOwnership $source $digest
        if (!$manifest) {throw 'STORE: staging ownership not verified.'}
        Clear-AdaptiveStageTransferIntent $source $digest $DeadlineUtc $guard
        $receiptPath=Assert-AdaptiveStagePath (Join-Path $source 'staged.json')
        $receipt=Read-AdaptiveStageJson $receiptPath
        if ($receipt.Schema -ne 1 -or $receipt.ManifestDigest -cne $digest -or $receipt.Bytes -ne $manifest.SizeBytes -or
            $receipt.Status -cnotin @('STAGED_NOT_INSTALLED','PROMOTION_PENDING','PROMOTED')) {throw 'STORE: invalid stage receipt.'}
        $journalPath=Assert-AdaptiveStagePath (Join-Path $source 'promotion.json') -MayNotExist
        $privateEvictionPath=Assert-AdaptiveStagePath (Join-Path $source 'private-eviction.json') -MayNotExist
        if ([IO.File]::Exists($privateEvictionPath)) {throw 'STORE: private eviction lifecycle must be resolved before promotion.'}
        $evictionPath=Assert-AdaptiveStagePath (Join-Path $source 'eviction.json') -MayNotExist
        if ([IO.File]::Exists($evictionPath) -and (Read-AdaptiveStageJson $evictionPath).State -cne 'DONE') {throw 'STORE: unresolved eviction.'}
        $decision=Get-AdaptiveStageRetentionDecision $stage $digest
        if ($decision -and $decision.Decision.State -cin @('ABANDONED','REJECTED')) {throw 'STORE: rejected or abandoned variant.'}
        $descriptors=@($manifest.Descriptors|Group-Object {$_.Digest}|ForEach-Object {$_.Group[0]}|Sort-Object {$_.Digest})
        $raw=[IO.File]::ReadAllBytes((Join-Path $source 'manifest.json'))
        # Stage and destination are below one verified non-reparse root;
        # moving within that volume needs only metadata headroom, not another
        # full model. Do not allow a cross-volume destination.
        if ([IO.Path]::GetPathRoot($source) -ine [IO.Path]::GetPathRoot($layout.Directory)) {throw 'STORE: cross-volume promotion unsupported.'}
        if ([long](& $DiskFreeBytes $root) -lt [math]::Max($p.ModelDiskReserveBytes,$p.ReportDiskReserveBytes)+$raw.Length+1MB) {
            return @{Status='DISK_ADMISSION_DEFERRED';ManifestDigest=$digest}
        }
        $journal=$null
        if ([IO.File]::Exists($journalPath)) {
            $journal=Read-AdaptiveStageJson $journalPath
            if ($journal.Schema -ne 1 -or $journal.ManifestDigest -cne $digest -or $journal.ModelName -cne $layout.ModelName -or
                $journal.TransactionId -cnotmatch '^[a-f0-9]{32}$' -or $journal.State -cnotin @('INTENT','DONE','REARMED')) {throw 'STORE: invalid promotion journal.'}
        } else {
            if ($receipt.Status -cne 'STAGED_NOT_INSTALLED') {throw 'STORE: invalid stage receipt.'}
            if (-not ([IO.Directory]::Exists($layout.Directory) -or [IO.File]::Exists($layout.Directory))) {
                foreach($desc in $descriptors) {
                    $from=Assert-AdaptiveStagePath (Join-Path $source "sha256-$($desc.Digest)")
                    if ((Get-AdaptiveStagedBlobHash $from $desc.Bytes $DeadlineUtc $guard) -cne $desc.Digest) {throw 'STORE: source digest mismatch.'}
                }
                $journal=[ordered]@{Schema=1;ManifestDigest=$digest;ModelName=$layout.ModelName
                    TransactionId=[guid]::NewGuid().ToString('N');State='INTENT';StartedUtc=[datetime]::UtcNow.ToString('o')}
                Write-AdaptiveAtomicBytes $journalPath (Get-AdaptiveJsonBytes $journal)
            }
            # Se o destino já existe, reusa o TransactionId do owner existente
            # (promoção prévia do mesmo modelo para o mesmo private store).
            if ([IO.File]::Exists($layout.Owner)) {
                $existingOwner=Read-AdaptiveStageJson $layout.Owner
                if ($existingOwner.Schema -eq 1 -and $existingOwner.Storage -ceq 'PRIVATE_SINGLE_DIGEST' -and
                    $existingOwner.ManifestDigest -ceq $digest) {
                    $journal=[ordered]@{Schema=1;ManifestDigest=$digest;ModelName=$layout.ModelName;
                        TransactionId=$existingOwner.TransactionId;State='DONE';StartedUtc=$existingOwner.StartedUtc}
                    Write-AdaptiveAtomicBytes $journalPath (Get-AdaptiveJsonBytes $journal)
                }
            }
        }
        $null=Assert-AdaptiveStagePath $layout.Directory -MayNotExist
        $null=[IO.Directory]::CreateDirectory($layout.Directory)
        $null=Assert-AdaptiveStagePath $layout.Owner -MayNotExist
        if (![IO.File]::Exists($layout.Owner)) {
            if (@([IO.Directory]::EnumerateFileSystemEntries($layout.Directory)).Count -or $journal.State -ceq 'DONE') {throw 'STORE: destination has no matching owner.'}
            Write-AdaptiveAtomicBytes $layout.Owner (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;Storage='PRIVATE_SINGLE_DIGEST';ManifestDigest=$digest;TransactionId=$journal.TransactionId;ModelName=$layout.ModelName}))
        }
        $owner=Read-AdaptiveStageJson $layout.Owner
        if ($owner.Schema -ne 1 -or $owner.Storage -cne 'PRIVATE_SINGLE_DIGEST' -or $owner.ManifestDigest -cne $digest -or
            $owner.TransactionId -cne $journal.TransactionId -or $owner.ModelName -cne $layout.ModelName) {throw 'STORE: owner identity mismatch.'}
        Assert-AdaptivePrivateStoreTree $layout $manifest
        if ($journal.State -ceq 'REARMED') {
            if ($receipt.Status -cne 'STAGED_NOT_INSTALLED' -or [IO.File]::Exists($layout.Manifest) -or
                @([IO.Directory]::EnumerateFiles($layout.Blobs)).Count) {throw 'STORE: rearmed destination not empty or download incomplete.'}
            $null=Assert-AdaptivePrivateRearmEvidence $source $journal
            foreach($desc in $descriptors) {
                $from=Assert-AdaptiveStagePath (Join-Path $source "sha256-$($desc.Digest)")
                if ((Get-AdaptiveStagedBlobHash $from $desc.Bytes $DeadlineUtc $guard) -cne $desc.Digest) {throw 'STORE: rearmed blob mismatch.'}
            }
            $journal.State='INTENT';$journal.StartedUtc=[datetime]::UtcNow.ToString('o')
            Write-AdaptiveAtomicBytes $journalPath (Get-AdaptiveJsonBytes $journal) -Replace
        }
        if ($journal.State -ceq 'INTENT') {
            $receipt.Status='PROMOTION_PENDING'
            Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
        }
        $null=Assert-AdaptiveStagePath $layout.Blobs -MayNotExist
        $null=[IO.Directory]::CreateDirectory($layout.Blobs)
        if ($journal.State -ceq 'INTENT') {
            foreach($desc in $descriptors) {
                & $guard
                $from=Assert-AdaptiveStagePath (Join-Path $source "sha256-$($desc.Digest)") -MayNotExist
                $to=Assert-AdaptiveStagePath (Join-Path $layout.Blobs "sha256-$($desc.Digest)") -MayNotExist
                $hasSource=[IO.File]::Exists($from);$hasDestination=[IO.File]::Exists($to)
                if ($hasSource -eq $hasDestination -or ($journal.State -ceq 'DONE' -and $hasSource)) {throw 'STORE: missing or ambiguous blob location.'}
                if ($hasSource) {
                    if ((Get-AdaptiveStagedBlobHash $from $desc.Bytes $DeadlineUtc $guard) -cne $desc.Digest) {throw 'STORE: source digest mismatch.'}
                    & $guard
                    & $MoveBlob $from $to
                }
                if ([IO.File]::Exists($from) -or ![IO.File]::Exists($to) -or
                    (Get-AdaptiveStagedBlobHash $to $desc.Bytes $DeadlineUtc $guard) -cne $desc.Digest) {throw 'STORE: destination verification failed.'}
            }
        }
        & $guard
        $null=Assert-AdaptiveStagePath $layout.Manifest -MayNotExist
        if (![IO.File]::Exists($layout.Manifest)) {
            if ($journal.State -ceq 'DONE') {throw 'STORE: completed manifest missing.'}
            $null=[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($layout.Manifest))
            # The legacy regular-file manifest path remains supported by
            # Ollama 0.40.21. No v2 symlink or unverified manifest rewrite.
            Write-AdaptiveAtomicBytes $layout.Manifest $raw
        }
        if ((Get-FileHash -LiteralPath $layout.Manifest -Algorithm SHA256).Hash -ine $digest) {throw 'STORE: named manifest differs from pinned digest.'}
        Assert-AdaptivePrivateStoreTree $layout $manifest
        $receipt.Status='PROMOTED';Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
        if ($journal.State -ne 'DONE') {
            $journal.State='DONE';$journal.FinishedUtc=[datetime]::UtcNow.ToString('o')
            Write-AdaptiveAtomicBytes $journalPath (Get-AdaptiveJsonBytes $journal) -Replace
        }
        [ordered]@{Status='PRIVATE_STORE_PREPARED_NOT_RUNTIME_VERIFIED';ManifestDigest=$digest;ModelName=$layout.ModelName
            ModelsDirectory=$layout.ModelsDirectory;TransactionId=$journal.TransactionId;WeightCopyBytes=0L}
    } finally {$lock.Dispose()}
}


function Invoke-AdaptivePrivateStoreEviction {
    param([Parameter(Mandatory)][string]$BenchmarkRoot,[Parameter(Mandatory)][string]$ManifestDigest,
        [Parameter(Mandatory)][string]$ProtectedModelsDirectory,[Parameter(Mandatory)][datetime]$DeadlineUtc,
        [Parameter(Mandatory)][scriptblock]$AssertOffline,[long]$AdditionalBytes=0,
        [scriptblock]$DiskFreeBytes={param($directory) [IO.DriveInfo]::new([IO.Path]::GetPathRoot($directory)).AvailableFreeSpace},
        [scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes},
        [scriptblock]$RemoveFile={param($path) [IO.File]::Delete($path)})
    # The caller must hold the campaign locks and keep the owned server
    # stopped throughout. This is not wired to the live pilot yet.
    $digest=ConvertTo-AdaptiveDigest $ManifestDigest
    if (!$digest -or $AdditionalBytes -lt 0) {throw 'STORE: invalid eviction identity or required bytes.'}
    $root=Assert-AdaptiveSeparateStorePath $BenchmarkRoot $ProtectedModelsDirectory
    $stage=Assert-AdaptiveStagePath (Join-Path $root 'download-staging')
    $source=Assert-AdaptiveStagePath (Join-Path $stage $digest)
    $layout=Get-AdaptivePrivateStoreLayout $root $digest
    $null=Assert-AdaptiveSeparateStorePath $layout.Directory $ProtectedModelsDirectory
    $lockPath=Assert-AdaptiveStagePath (Join-Path $stage 'staging.lock') -MayNotExist
    $lock=[IO.FileStream]::new($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        $p=Get-AdaptivePolicy
        $guard={
            if ($DeadlineUtc -le [datetime]::UtcNow -or [long](& $FreeBytes) -lt $p.ReserveRamBytes) {throw 'STORE: deadline or RAM reserve reached.'}
            $offlineEvidence=& $AssertOffline $layout.ModelsDirectory
            if ($offlineEvidence -isnot [bool] -or !$offlineEvidence) {throw 'STORE: offline state not confirmed.'}
        }
        & $guard
        $manifest=Get-AdaptiveStageOwnership $source $digest
        if (!$manifest) {throw 'STORE: staging ownership missing.'}
        $promotion=Read-AdaptiveStageJson (Join-Path $source 'promotion.json')
        $owner=Read-AdaptiveStageJson $layout.Owner
        if ($promotion.Schema -ne 1 -or $promotion.ManifestDigest -cne $digest -or $promotion.State -cne 'DONE' -or
            $promotion.ModelName -cne $layout.ModelName -or $promotion.TransactionId -cnotmatch '^[a-f0-9]{32}$' -or
            $owner.Schema -ne 1 -or $owner.Storage -cne 'PRIVATE_SINGLE_DIGEST' -or $owner.ManifestDigest -cne $digest -or
            $owner.TransactionId -cne $promotion.TransactionId -or $owner.ModelName -cne $layout.ModelName) {throw 'STORE: ownership mismatch.'}
        Assert-AdaptivePrivateStoreTree $layout $manifest
        $receiptPath=Assert-AdaptiveStagePath (Join-Path $source 'staged.json')
        $receipt=Read-AdaptiveStageJson $receiptPath
        if ($receipt.ManifestDigest -cne $digest -or $receipt.Bytes -ne $manifest.SizeBytes -or
            $receipt.Status -cnotin @('PROMOTED','PRIVATE_EVICTION_PENDING','EVICTED_PRIVATE_STORE')) {throw 'STORE: invalid private-store receipt.'}
        $journalPath=Assert-AdaptiveStagePath (Join-Path $source 'private-eviction.json') -MayNotExist
        $journal=$null
        if ([IO.File]::Exists($journalPath)) {
            $journal=Read-AdaptiveStageJson $journalPath
            if ($journal.Schema -ne 1 -or $journal.ManifestDigest -cne $digest -or
                $journal.TransactionId -cne $promotion.TransactionId -or $journal.State -cnotin @('INTENT','DONE')) {throw 'STORE: invalid private eviction journal.'}
            if ($journal.State -ceq 'DONE') {
                if ($receipt.Status -cne 'EVICTED_PRIVATE_STORE' -or [IO.File]::Exists($layout.Manifest) -or
                    @([IO.Directory]::EnumerateFiles($layout.Blobs)).Count) {throw 'STORE: evicted store unexpectedly contains model files.'}
                return $journal
            }
        }
        $decision=Get-AdaptiveStageRetentionDecision $stage $digest
        if (!$decision) {
            if ($journal) {throw 'STORE: interrupted eviction lacks a safe current decision.'}
            return @{Status='PRIVATE_STORE_PROTECTED';ManifestDigest=$digest}
        }
        if ($journal -and $journal.DecisionHash -cne $decision.DecisionHash) {throw 'STORE: interrupted eviction decision changed.'}
        $before=[long](& $DiskFreeBytes $root)
        $floor=[math]::Max($p.ModelDiskReserveBytes,$p.ReportDiskReserveBytes)
        if (!$journal -and $decision.Priority -ge 2 -and $before -ge $floor -and $AdditionalBytes -le $before-$floor) {
            return @{Status='PRIVATE_STORE_RETAINED';ManifestDigest=$digest}
        }
        # Verify all exact files before the first unlink. No alias, shared
        # reference or extra file is permitted in a single-digest store.
        $descriptors=@($manifest.Descriptors|Group-Object {$_.Digest}|ForEach-Object {$_.Group[0]}|Sort-Object {$_.Digest})
        $paths=[Collections.Generic.List[object]]::new()
        $manifestPath=Assert-AdaptiveStagePath $layout.Manifest -MayNotExist
        if ([IO.File]::Exists($manifestPath)) {
            if ((Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash -ine $digest) {throw 'STORE: named manifest identity changed.'}
            $paths.Add([ordered]@{Path=$manifestPath;Digest=$digest;Bytes=[IO.FileInfo]::new($manifestPath).Length})
        } elseif (!$journal) {throw 'STORE: missing named manifest before eviction.'}
        foreach($desc in $descriptors) {
            & $guard
            $path=Assert-AdaptiveStagePath (Join-Path $layout.Blobs "sha256-$($desc.Digest)") -MayNotExist
            if ([IO.File]::Exists($path)) {
                if ((Get-AdaptiveStagedBlobHash $path $desc.Bytes $DeadlineUtc $guard) -cne $desc.Digest) {throw 'STORE: blob digest changed.'}
                $paths.Add([ordered]@{Path=$path;Digest=$desc.Digest;Bytes=[long]$desc.Bytes})
            } elseif (!$journal) {throw 'STORE: missing blob before eviction.'}
        }
        if (!$journal) {
            $journal=[ordered]@{Schema=1;ManifestDigest=$digest;TransactionId=$promotion.TransactionId;State='INTENT'
                DecisionHash=$decision.DecisionHash;CheckpointSha256=$decision.Decision.CheckpointSha256;Reason=$decision.Decision.State
                PendingWork=$decision.Decision.PendingWork;BeforeFreeBytes=$before
                PlannedBytes=[long](($paths.ToArray()|ForEach-Object {$_.Bytes}|Measure-Object -Sum).Sum);StartedUtc=[datetime]::UtcNow.ToString('o')}
            Write-AdaptiveAtomicBytes $journalPath (Get-AdaptiveJsonBytes $journal)
        }
        $receipt.Status='PRIVATE_EVICTION_PENDING'
        Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
        Clear-AdaptivePrivateMetadataCache $layout $manifest $guard
        # Named manifest goes first, so a crash cannot leave an advertised
        # model pointing to removed weights. Resume only the exact digest.
        foreach($file in $paths) {
            & $guard
            $path=Assert-AdaptiveStagePath $file.Path
            & $RemoveFile $path
            if ([IO.File]::Exists($path)) {throw 'STORE: removal not confirmed.'}
        }
        Assert-AdaptivePrivateStoreTree $layout $manifest
        $receipt.Status='EVICTED_PRIVATE_STORE'
        Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
        $journal.State='DONE';$journal.Status='PRIVATE_STORE_EVICTED';$journal.FinishedUtc=[datetime]::UtcNow.ToString('o')
        $journal.AfterFreeBytes=[long](& $DiskFreeBytes $root);$journal.ObservedFreeDeltaBytes=$journal.AfterFreeBytes-$journal.BeforeFreeBytes
        Write-AdaptiveAtomicBytes $journalPath (Get-AdaptiveJsonBytes $journal) -Replace
        $journal
    } finally {$lock.Dispose()}
}


function Assert-AdaptivePrivateRearmEvidence {
    param([string]$Source,$Promotion)
    if ($Promotion.RearmEvictionSha256 -cnotmatch '^[a-f0-9]{64}$' -or $Promotion.RearmDecisionSha256 -cnotmatch '^[a-f0-9]{64}$') {throw 'STORE: missing rearm history.'}
    $ep=Assert-AdaptiveStagePath (Join-Path $Source "private-eviction-$($Promotion.RearmEvictionSha256).json")
    $dp=Assert-AdaptiveStagePath (Join-Path $Source "retention-decision-$($Promotion.RearmDecisionSha256).json")
    if ((Get-FileHash -LiteralPath $ep -Algorithm SHA256).Hash -ine $Promotion.RearmEvictionSha256 -or
        (Get-FileHash -LiteralPath $dp -Algorithm SHA256).Hash -ine $Promotion.RearmDecisionSha256) {throw 'STORE: rearm history changed.'}
    $eviction=Read-AdaptiveStageJson $ep;$decision=Read-AdaptiveStageJson $dp
    if ($eviction.State -cne 'DONE' -or $eviction.Status -cne 'PRIVATE_STORE_EVICTED' -or
        $eviction.ManifestDigest -cne $Promotion.ManifestDigest -or $eviction.TransactionId -cne $Promotion.TransactionId -or
        $eviction.DecisionHash -cne $Promotion.RearmDecisionSha256 -or $decision.ManifestDigest -cne $Promotion.ManifestDigest -or
        $decision.State -cnotin @('COMPLETED','RETRYABLE') -or $decision.Protected -ne $false) {throw 'STORE: invalid rearm history.'}
    # Archived decision still has to point to surviving evidence outside staging.
    $relative=[string]$decision.CheckpointPath
    if ($relative -cnotmatch '^[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+$' -or
        @($relative.Split('/')|Where-Object {$_ -in @('.','..')}).Count -or $relative.Split('/')[0] -ieq 'download-staging' -or
        $decision.CheckpointSha256 -cnotmatch '^[a-f0-9]{64}$'){throw 'STORE: invalid archived checkpoint identity.'}
    $base=[IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($Source))
    $evidence=Assert-AdaptiveStagePath (Join-Path $base $relative)
    if ((Get-FileHash -LiteralPath $evidence -Algorithm SHA256).Hash -ine $decision.CheckpointSha256){throw 'STORE: archived checkpoint changed.'}
    $eviction
}
function Invoke-AdaptivePrivateStoreRearm {
    param([string]$BenchmarkRoot,[string]$ManifestDigest,[string]$ProtectedModelsDirectory,[datetime]$DeadlineUtc,
        [scriptblock]$AssertOffline,[scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes})
    # Explicit future work only. A rejected digest is never rearmed.
    $digest=ConvertTo-AdaptiveDigest $ManifestDigest
    if (!$digest){throw 'STORE: invalid rearm digest.'}
    $root=Assert-AdaptiveSeparateStorePath $BenchmarkRoot $ProtectedModelsDirectory
    $stage=Assert-AdaptiveStagePath (Join-Path $root 'download-staging')
    $source=Assert-AdaptiveStagePath (Join-Path $stage $digest)
    $layout=Get-AdaptivePrivateStoreLayout $root $digest
    $null=Assert-AdaptiveSeparateStorePath $layout.Directory $ProtectedModelsDirectory
    $lockPath=Assert-AdaptiveStagePath (Join-Path $stage 'staging.lock') -MayNotExist
    $lock=[IO.FileStream]::new($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        $guard={
            $offline=& $AssertOffline $layout.ModelsDirectory
            if ($offline -isnot [bool] -or !$offline -or $DeadlineUtc -le [datetime]::UtcNow -or
                [long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes) {throw 'STORE: rearm safety gate.'}
        }
        & $guard
        $manifest=Get-AdaptiveStageOwnership $source $digest
        if (!$manifest){throw 'STORE: rearm missing stage ownership.'}
        $pp=Assert-AdaptiveStagePath (Join-Path $source 'promotion.json')
        $promotion=Read-AdaptiveStageJson $pp
        $owner=Read-AdaptiveStageJson $layout.Owner
        if ($promotion.Schema -ne 1 -or $promotion.ManifestDigest -cne $digest -or $promotion.ModelName -cne $layout.ModelName -or
            $promotion.TransactionId -cnotmatch '^[a-f0-9]{32}$' -or $promotion.State -cnotin @('DONE','REARMED') -or
            $owner.Schema -ne 1 -or $owner.Storage -cne 'PRIVATE_SINGLE_DIGEST' -or $owner.ManifestDigest -cne $digest -or
            $owner.ModelName -cne $layout.ModelName -or $owner.TransactionId -cne $promotion.TransactionId){throw 'STORE: rearm identity mismatch.'}
        Assert-AdaptivePrivateStoreTree $layout $manifest
        if ([IO.File]::Exists($layout.Manifest) -or @([IO.Directory]::EnumerateFiles($layout.Blobs)).Count){throw 'STORE: rearm requires empty private model store.'}
        $ep=Assert-AdaptiveStagePath (Join-Path $source 'private-eviction.json') -MayNotExist
        $dp=Assert-AdaptiveStagePath (Join-Path $stage "retention-decisions/$digest.json") -MayNotExist
        if ($promotion.State -ceq 'DONE') {
            $eviction=Read-AdaptiveStageJson $ep
            $decision=Get-AdaptiveStageRetentionDecision $stage $digest
            $receipt=Read-AdaptiveStageJson (Join-Path $source 'staged.json')
            if (!$decision -or $decision.Decision.State -cnotin @('COMPLETED','RETRYABLE') -or
                $eviction.Schema -ne 1 -or $eviction.State -cne 'DONE' -or $eviction.Status -cne 'PRIVATE_STORE_EVICTED' -or
                $eviction.ManifestDigest -cne $digest -or $eviction.TransactionId -cne $promotion.TransactionId -or
                $eviction.DecisionHash -cne $decision.DecisionHash -or $receipt.Status -cne 'EVICTED_PRIVATE_STORE' -or
                $receipt.ManifestDigest -cne $digest) {throw 'STORE: rearm requires completed non-rejected eviction.'}
            $promotion.RearmEvictionSha256=(Get-FileHash -LiteralPath $ep -Algorithm SHA256).Hash.ToLowerInvariant()
            $promotion.RearmDecisionSha256=$decision.DecisionHash
            foreach($item in @(@{Path=$ep;Name="private-eviction-$($promotion.RearmEvictionSha256).json";Hash=$promotion.RearmEvictionSha256},
                @{Path=$dp;Name="retention-decision-$($promotion.RearmDecisionSha256).json";Hash=$promotion.RearmDecisionSha256})){
                $archive=Assert-AdaptiveStagePath (Join-Path $source $item.Name) -MayNotExist
                if (![IO.File]::Exists($archive)){Write-AdaptiveAtomicBytes $archive ([IO.File]::ReadAllBytes($item.Path))}
                if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ine $item.Hash){throw 'STORE: rearm archive collision.'}
            }
            # Durable marker precedes removing either current metadata file.
            # Crash replay finishes the exact recorded metadata transition.
            $promotion.State='REARMED';$promotion.RearmedUtc=[datetime]::UtcNow.ToString('o')
            Write-AdaptiveAtomicBytes $pp (Get-AdaptiveJsonBytes $promotion) -Replace
        }
        $null=Assert-AdaptivePrivateRearmEvidence $source $promotion
        foreach($item in @(@{Path=$ep;Hash=$promotion.RearmEvictionSha256},@{Path=$dp;Hash=$promotion.RearmDecisionSha256})){
            & $guard
            if ([IO.File]::Exists($item.Path)) {
                if ((Get-FileHash -LiteralPath $item.Path -Algorithm SHA256).Hash -ine $item.Hash){throw 'STORE: rearm metadata changed.'}
                [IO.File]::Delete($item.Path)
            }
        }
        [ordered]@{Status='PRIVATE_STORE_REARMED';ManifestDigest=$digest;TransactionId=$promotion.TransactionId}
    } finally {$lock.Dispose()}
}
