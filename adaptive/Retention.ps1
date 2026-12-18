#requires -Version 7.2
# Staging-only ownership and reclamation. Never enumerate or modify Ollama's
# model store. Call the locked worker only while holding staging.lock.
function Read-AdaptiveStageJson {
    param([string]$Path)
    $null=Assert-AdaptiveStagePath $Path
    if ([IO.FileInfo]::new($Path).Length -gt 4MB) {throw 'RETENTION: oversized local record.'}
    ConvertFrom-AdaptiveJson (Get-Content -LiteralPath $Path -Raw)
}
function Initialize-AdaptiveStageOwnership {
    param([string]$Directory,[string]$Digest,[byte[]]$RawManifest)
    $ownerPath=Join-Path $Directory 'stage-owner.json'
    $manifestPath=Join-Path $Directory 'manifest.json'
    if ([IO.File]::Exists($ownerPath)) {
        $null=Get-AdaptiveStageOwnership $Directory $Digest
        return
    }
    # No retroactive ownership: a legacy or foreign nonempty directory is
    # reusable by the existing verifier but cannot be reclaimed by this module.
    if (@([IO.Directory]::EnumerateFileSystemEntries($Directory)).Count -ne 0) {return}
    Write-AdaptiveAtomicBytes $manifestPath $RawManifest
    Write-AdaptiveAtomicBytes $ownerPath (Get-AdaptiveJsonBytes ([ordered]@{
        Schema=1;ManifestDigest=$Digest;Storage='PRIVATE_STAGING_ONLY';CreatedUtc=[datetime]::UtcNow.ToString('o')
    }))
}
function Get-AdaptiveStageOwnership {
    param([string]$Directory,[string]$Digest)
    if ($Digest -cnotmatch '^[a-f0-9]{64}$' -or [IO.Path]::GetFileName($Directory) -cne $Digest) {throw 'RETENTION: invalid directory identity.'}
    $ownerPath=Assert-AdaptiveStagePath (Join-Path $Directory 'stage-owner.json') -MayNotExist
    if (![IO.File]::Exists($ownerPath)) {return}
    $owner=Read-AdaptiveStageJson $ownerPath
    if ($owner.Schema -ne 1 -or $owner.Storage -cne 'PRIVATE_STAGING_ONLY' -or $owner.ManifestDigest -cne $Digest) {throw 'RETENTION: invalid ownership record.'}
    $manifestPath=Assert-AdaptiveStagePath (Join-Path $Directory 'manifest.json')
    if ([IO.FileInfo]::new($manifestPath).Length -gt 2MB) {throw 'RETENTION: oversized manifest.'}
    ConvertFrom-AdaptiveRegistryManifest ([IO.File]::ReadAllBytes($manifestPath)) $Digest
}
function Start-AdaptiveStageTransferIntent {
    param([string]$Directory,[string]$Digest,$Descriptor,[string]$TemporaryPath)
    if (!(Get-AdaptiveStageOwnership $Directory $Digest)) {return}
    $path=Assert-AdaptiveStagePath (Join-Path $Directory 'transfer-intent.json') -MayNotExist
    if ([IO.File]::Exists($path) -and (Read-AdaptiveStageJson $path).State -cne 'CLEARED') {throw 'RETENTION: prior transfer intent must be recovered.'}
    $name=[IO.Path]::GetFileName($TemporaryPath)
    if ($name -cnotmatch ('^sha256-'+$Descriptor.Digest+'\.[a-f0-9]{32}\.partial$') -or
        [IO.Path]::GetDirectoryName($TemporaryPath) -cne $Directory -or [IO.File]::Exists($TemporaryPath)) {throw 'RETENTION: invalid temporary transfer path.'}
    Write-AdaptiveAtomicBytes $path (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;ManifestDigest=$Digest;State='INTENT'
        BlobDigest=$Descriptor.Digest;MaximumBytes=[long]$Descriptor.Bytes;TemporaryName=$name;StartedUtc=[datetime]::UtcNow.ToString('o')})) -Replace
}
function Clear-AdaptiveStageTransferIntent {
    param([string]$Directory,[string]$Digest,[datetime]$DeadlineUtc,[scriptblock]$SafetyGuard)
    $path=Assert-AdaptiveStagePath (Join-Path $Directory 'transfer-intent.json') -MayNotExist
    if (![IO.File]::Exists($path)) {return}
    $manifest=Get-AdaptiveStageOwnership $Directory $Digest
    if (!$manifest) {throw 'RETENTION: transfer intent has no verified owner.'}
    $intent=Read-AdaptiveStageJson $path
    if ($intent.Schema -ne 1 -or $intent.ManifestDigest -cne $Digest -or
        $intent.State -cnotin @('INTENT','CLEARED') -or $intent.BlobDigest -cnotmatch '^[a-f0-9]{64}$' -or
        $intent.TemporaryName -cnotmatch ('^sha256-'+$intent.BlobDigest+'\.[a-f0-9]{32}\.partial$') -or
        !@($manifest.Descriptors|Where-Object {$_.Digest -ceq $intent.BlobDigest -and $_.Bytes -eq $intent.MaximumBytes}).Count) {throw 'RETENTION: invalid transfer intent.'}
    if ($intent.State -ceq 'CLEARED') {return}
    if ($DeadlineUtc -le [datetime]::UtcNow) {throw 'RETENTION: transfer recovery deadline reached.'}
    & $SafetyGuard
    $temp=Assert-AdaptiveStagePath (Join-Path $Directory $intent.TemporaryName) -MayNotExist
    $removed=0L
    if ([IO.File]::Exists($temp)) {
        $removed=[IO.FileInfo]::new($temp).Length
        if ($removed -gt $intent.MaximumBytes) {throw 'RETENTION: partial file exceeds recorded transfer size.'}
        [IO.File]::Delete($temp)
        if ([IO.File]::Exists($temp)) {throw 'RETENTION: partial removal not confirmed.'}
    }
    $intent.State='CLEARED';$intent.RemovedPartialBytes=$removed;$intent.FinishedUtc=[datetime]::UtcNow.ToString('o')
    Write-AdaptiveAtomicBytes $path (Get-AdaptiveJsonBytes $intent) -Replace
}
function Get-AdaptiveStageRetentionDecision {
    param([string]$Root,[string]$Digest)
    $path=Assert-AdaptiveStagePath (Join-Path $Root "retention-decisions/$Digest.json") -MayNotExist
    if (![IO.File]::Exists($path)) {return}
    $decision=Read-AdaptiveStageJson $path
    if ($decision.Schema -ne 1 -or $decision.ManifestDigest -cne $Digest -or
        $decision.Storage -cne 'PRIVATE_STAGING_ONLY' -or $decision.State -cnotin @('ABANDONED','REJECTED','COMPLETED','RETRYABLE') -or
        $decision.Protected -isnot [bool] -or $decision.PendingWork -isnot [bool] -or
        $decision.Resumable -isnot [bool] -or $decision.Noncompetitive -isnot [bool] -or
        $decision.CheckpointSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $decision.CheckpointPath -cnotmatch '^[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+$' -or
        @($decision.CheckpointPath.Split('/')|Where-Object {$_ -in @('.','..')}).Count) {throw 'RETENTION: invalid decision.'}
    # The checkpoint is outside staging, so eviction cannot destroy it.
    $base=[IO.Path]::GetDirectoryName($Root)
    if ($decision.CheckpointPath.Split('/')[0] -ieq 'download-staging') {throw 'RETENTION: checkpoint must be outside staging.'}
    $evidence=Assert-AdaptiveStagePath (Join-Path $base $decision.CheckpointPath)
    if ((Get-FileHash -LiteralPath $evidence -Algorithm SHA256).Hash -ine $decision.CheckpointSha256) {throw 'RETENTION: decision checkpoint changed.'}
    if ($decision.Protected -or ($decision.PendingWork -and !$decision.Resumable) -or
        ($decision.PendingWork -and $decision.State -ne 'RETRYABLE') -or
        (!$decision.PendingWork -and $decision.State -eq 'RETRYABLE')) {return}
    $last=[datetime]::MinValue
    if (![datetime]::TryParse([string]$decision.LastUsedUtc,[ref]$last)) {throw 'RETENTION: invalid last-use time.'}
    $priority=switch ($decision.State) {
        'ABANDONED' {0}
        'REJECTED' {1}
        'COMPLETED' {if($decision.Noncompetitive){2}else{3}}
        'RETRYABLE' {4}
    }
    [ordered]@{Decision=$decision;DecisionHash=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant();Priority=$priority;LastUsed=$last}
}
function Invoke-AdaptiveStageEvictionLocked {
    param([string]$Root,[string]$Digest,$Decision,[datetime]$DeadlineUtc,[scriptblock]$DiskFreeBytes,
        [scriptblock]$SafetyGuard,[scriptblock]$RemoveFile)
    $directory=Assert-AdaptiveStagePath (Join-Path $Root $Digest)
    $manifest=Get-AdaptiveStageOwnership $directory $Digest
    if (!$manifest) {throw 'RETENTION: no verified stage ownership.'}
    $journalPath=Assert-AdaptiveStagePath (Join-Path $directory 'eviction.json') -MayNotExist
    $receiptPath=Assert-AdaptiveStagePath (Join-Path $directory 'staged.json') -MayNotExist
    $journal=$null
    if ([IO.File]::Exists($journalPath)) {
        $journal=Read-AdaptiveStageJson $journalPath
        if ($journal.ManifestDigest -cne $Digest -or $journal.Schema -ne 1 -or $journal.State -cnotin @('INTENT','DONE')) {throw 'RETENTION: invalid eviction journal.'}
        if ($journal.State -ceq 'INTENT' -and $journal.DecisionHash -cne $Decision.DecisionHash) {throw 'RETENTION: interrupted eviction decision changed.'}
    }
    $descriptors=@($manifest.Descriptors|Group-Object {$_.Digest}|ForEach-Object {$_.Group[0]}|Sort-Object {$_.Digest})
    $files=[Collections.Generic.List[object]]::new()
    foreach($desc in $descriptors) {
        & $SafetyGuard
        if ($DeadlineUtc -le [datetime]::UtcNow) {throw 'RETENTION: deadline reached.'}
        $path=Assert-AdaptiveStagePath (Join-Path $directory "sha256-$($desc.Digest)") -MayNotExist
        if ([IO.File]::Exists($path)) {
            if ((Get-AdaptiveStagedBlobHash $path $desc.Bytes $DeadlineUtc $SafetyGuard) -cne $desc.Digest) {throw 'RETENTION: staged blob identity mismatch.'}
            $files.Add([ordered]@{Name="sha256-$($desc.Digest)";Bytes=[long]$desc.Bytes})
        }
    }
    if (!$files.Count -and (!$journal -or $journal.State -ceq 'DONE')) {return}
    if (!$journal -or $journal.State -ceq 'DONE') {
        if ($journal) {
            $archive=Assert-AdaptiveStagePath (Join-Path $directory "eviction-$($journal.Id).json") -MayNotExist
            if ($journal.Id -cnotmatch '^[a-f0-9]{32}$' -or [IO.File]::Exists($archive)) {throw 'RETENTION: invalid journal archive.'}
            Write-AdaptiveAtomicBytes $archive (Get-AdaptiveJsonBytes $journal)
        }
        $journal=[ordered]@{Schema=1;Id=[guid]::NewGuid().ToString('N');ManifestDigest=$Digest;State='INTENT'
            DecisionHash=$Decision.DecisionHash;Reason=$Decision.Decision.State;PendingWork=$Decision.Decision.PendingWork
            CheckpointSha256=$Decision.Decision.CheckpointSha256;Files=$files.ToArray()
            BeforeFreeBytes=[long](& $DiskFreeBytes $Root);StartedUtc=[datetime]::UtcNow.ToString('o')}
        Write-AdaptiveAtomicBytes $journalPath (Get-AdaptiveJsonBytes $journal) -Replace
    }
    # On crash recovery, never delete a blob that was not in the original intent.
    foreach($file in $files) {
        if (@($journal.Files|Where-Object {$_.Name -ceq $file.Name -and $_.Bytes -eq $file.Bytes}).Count -ne 1) {throw 'RETENTION: file outside original eviction intent.'}
    }
    $receipt=[ordered]@{Schema=1;ManifestDigest=$Digest;Status='EVICTION_PENDING';Descriptors=$descriptors;Bytes=$manifest.SizeBytes}
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
    foreach($file in $files) {
        & $SafetyGuard
        if ($DeadlineUtc -le [datetime]::UtcNow) {throw 'RETENTION: deadline reached.'}
        # Recheck path immediately before the exact unlink, never recurse.
        $path=Assert-AdaptiveStagePath (Join-Path $directory $file.Name)
        & $RemoveFile $path
        if ([IO.File]::Exists($path)) {throw 'RETENTION: file removal not confirmed.'}
    }
    $receipt.Status='EVICTED'
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
    $journal.State='DONE';$journal.FinishedUtc=[datetime]::UtcNow.ToString('o')
    $journal.AfterFreeBytes=[long](& $DiskFreeBytes $Root)
    $journal.PlannedBytes=[long](($journal.Files|ForEach-Object {$_.Bytes}|Measure-Object -Sum).Sum)
    $journal.ObservedFreeDeltaBytes=$journal.AfterFreeBytes-$journal.BeforeFreeBytes
    Write-AdaptiveAtomicBytes $journalPath (Get-AdaptiveJsonBytes $journal) -Replace
    $journal
}
function Invoke-AdaptiveStageReclamationLocked {
    param([string]$Root,[long]$AdditionalBytes,[string]$ExcludeDigest,[datetime]$DeadlineUtc,
        [scriptblock]$DiskFreeBytes,[scriptblock]$SafetyGuard,
        [scriptblock]$RemoveFile={param($path) [IO.File]::Delete($path)})
    $p=Get-AdaptivePolicy
    $floor=[math]::Max($p.ModelDiskReserveBytes,$p.ReportDiskReserveBytes)
    if ($AdditionalBytes -lt 0) {throw 'RETENTION: invalid required bytes.'}
    $candidates=[Collections.Generic.List[object]]::new()
    foreach($directory in @([IO.Directory]::EnumerateDirectories($Root))) {
        $digest=[IO.Path]::GetFileName($directory)
        if ($digest -cnotmatch '^[a-f0-9]{64}$') {continue}
        $null=Assert-AdaptiveStagePath $directory
        if (!(Get-AdaptiveStageOwnership $directory $digest)) {continue}
        # The staging lock proves no compliant transfer is still active.
        # Recover only the exact recorded partial path, even for the next target.
        Clear-AdaptiveStageTransferIntent $directory $digest $DeadlineUtc $SafetyGuard
        # A promoted or in-flight digest belongs to the isolated store
        # lifecycle, not staging eviction. Do not touch its receipts.
        $promotion=Assert-AdaptiveStagePath (Join-Path $directory 'promotion.json') -MayNotExist
        if ([IO.File]::Exists($promotion)) {continue}
        if ($digest -ceq $ExcludeDigest) {continue}
        $eviction=Assert-AdaptiveStagePath (Join-Path $directory 'eviction.json') -MayNotExist
        $interrupted=[IO.File]::Exists($eviction) -and (Read-AdaptiveStageJson $eviction).State -ceq 'INTENT'
        $decision=Get-AdaptiveStageRetentionDecision $Root $digest
        if (!$decision) {
            if ($interrupted) {throw 'RETENTION: interrupted eviction has no current safe decision.'}
            continue
        }
        $candidates.Add([ordered]@{Digest=$digest;Decision=$decision;Priority=if($interrupted){-1}else{$decision.Priority};LastUsed=$decision.LastUsed})
    }
    $events=[Collections.Generic.List[object]]::new()
    foreach($candidate in @($candidates.ToArray()|Sort-Object {$_.Priority},{$_.LastUsed},{$_.Digest})) {
        # Rejected/abandoned owned artifacts are removed even without pressure;
        # completed and resumable pending work only when actual free space is short.
        $free=[long](& $DiskFreeBytes $Root)
        if ($candidate.Priority -ge 2 -and $free -ge $floor -and $AdditionalBytes -le $free-$floor) {break}
        & $SafetyGuard
        $evictionEvent=Invoke-AdaptiveStageEvictionLocked $Root $candidate.Digest $candidate.Decision $DeadlineUtc $DiskFreeBytes $SafetyGuard $RemoveFile
        if ($evictionEvent) {$events.Add($evictionEvent)}
    }
    $free=[long](& $DiskFreeBytes $Root)
    [ordered]@{Status=if($free -ge $floor -and $AdditionalBytes -le $free-$floor){'SPACE_AVAILABLE'}else{'DISK_ADMISSION_DEFERRED'}
        FreeBytes=$free;AdditionalBytes=$AdditionalBytes;Events=$events.ToArray()}
}
function Invoke-AdaptiveStageReclamation {
    param([Parameter(Mandatory)][string]$BenchmarkRoot,[Parameter(Mandatory)][datetime]$DeadlineUtc,
        [long]$AdditionalBytes=0,[scriptblock]$DiskFreeBytes={param($directory) [IO.DriveInfo]::new([IO.Path]::GetPathRoot($directory)).AvailableFreeSpace},
        [scriptblock]$SafetyGuard={if ((Get-AdaptivePhysicalFreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes) {throw 'RETENTION: RAM reserve reached.'}})
    # The caller holds the outer campaign locks. This lock also excludes
    # a concurrent staging transfer; never break or remove the lock file.
    $root=Assert-AdaptiveStagePath (Join-Path $BenchmarkRoot 'download-staging')
    $lockPath=Assert-AdaptiveStagePath (Join-Path $root 'staging.lock') -MayNotExist
    $lock=[IO.FileStream]::new($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {Invoke-AdaptiveStageReclamationLocked $root $AdditionalBytes '' $DeadlineUtc $DiskFreeBytes $SafetyGuard}
    finally {$lock.Dispose()}
}
