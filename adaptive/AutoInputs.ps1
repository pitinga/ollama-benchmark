#requires -Version 7.2
# Stable content-addressed inputs. Caller holds campaign locks.
function Save-AdaptiveInputSnapshot {
    param([string]$Directory,$Data,[long]$MaxBytes)
    $dir=Assert-AdaptiveStagePath $Directory -MayNotExist
    $null=[IO.Directory]::CreateDirectory($dir)
    $bytes=Get-AdaptiveJsonBytes $Data
    if ($bytes.Length -gt $MaxBytes){throw 'INPUT: snapshot exceeds metadata budget.'}
    $sha=Get-AdaptiveSha256 $bytes
    $path=Assert-AdaptiveStagePath (Join-Path $dir "$sha.json") -MayNotExist
    if (![IO.File]::Exists($path)){Write-AdaptiveAtomicBytes $path $bytes}
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $sha){throw 'INPUT: immutable snapshot changed.'}
    [ordered]@{Path=$path;Sha256=$sha}
}
# Advance only after the current immutable queue's admitted candidates
# are settled. Incomplete/conditional/quality work stays resumable under
# its original identity. Do not transplant profile receipts between queues.
function Set-AdaptiveAutomaticBatchAdvance {
    param([string]$Root,$Inputs,[object[]]$Nodes)
    $admitted=@($Nodes|Where-Object {$_.InitialStatus -cin @('PENDING','WAITING_Q4_EVIDENCE')})
    if (!$admitted.Count -or @($admitted|Where-Object {$_.Status -cnotin @('PERFORMANCE_RECORDED','CONFIRMED_REJECTED','QUALITY_COMPLETED','LOCAL_CAPABILITY_UNSUPPORTED','SKIPPED_ANCESTOR_BELOW_FLOOR')}).Count){return $false}
    # Branch skips are terminal only for scheduling; never grant retention or score.
    foreach($skipped in @($admitted|Where-Object Status -ceq 'SKIPPED_ANCESTOR_BELOW_FLOOR')){
        if(!$skipped.BranchPrune -or $skipped.BranchPruneSha256 -cnotmatch '^[a-f0-9]{64}$' -or
            (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $skipped.BranchPrune)) -cne $skipped.BranchPruneSha256 -or
            $skipped.BranchPrune.DescendantDigest -cne $skipped.Digest -or @($skipped.Profiles).Count){return $false}
    }
    if ($Inputs.Selection -cnotmatch '^[a-f0-9]{64}$'){throw 'INPUT: invalid selection identity.'}
    $pointer=Assert-AdaptiveStagePath (Join-Path $Root "automatic-inputs/$($Inputs.Selection).json")
    $record=Read-AdaptiveStageJson $pointer
    if ($record.Schema -ne 1 -or $record.Selection -cne $Inputs.Selection){throw 'INPUT: current selection binding changed.'}
    if ($Inputs.BatchRole -ceq 'NEXT'){
        $prepared=Get-AdaptivePreparedBatch $Root $record
        if (!$prepared -or $prepared.Catalog.Sha256 -cne $Inputs.Catalog.Sha256 -or
            $prepared.Review.Sha256 -cne $Inputs.Review.Sha256 -or $record.LastDispatchedBatch -cne 'NEXT'){
            throw 'INPUT: dispatched next batch binding changed.'
        }
        # Record scheduling completion only, never a measurement or eviction
        # authorization. The normal queue resume revalidates its receipts.
        $record.NextBatch.Settled=$true
        Write-AdaptiveAtomicBytes $pointer (Get-AdaptiveJsonBytes $record) -Replace
        Write-Host '[INPUT] Next batch settled; returning to primary batch on resume.'
        return $true
    }
    if ($record.CatalogSha256 -cne $Inputs.Catalog.Sha256 -or $record.ReviewSha256 -cne $Inputs.Review.Sha256){throw 'INPUT: current batch binding changed.'}
    if ($record.DiscoverySha256 -cnotmatch '^[a-f0-9]{64}$'){return $false}
    $discoveryPath=Assert-AdaptiveStagePath (Join-Path $Root "discovery-snapshots/$($record.DiscoverySha256).json")
    if ([IO.FileInfo]::new($discoveryPath).Length -gt 64MB){throw 'INPUT: discovery snapshot exceeds metadata budget.'}
    $discovery=Read-OfficialCatalogSnapshot $discoveryPath $record.DiscoverySha256
    $attempted=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($name in @($record.AttemptedNames)){if($name){$null=$attempted.Add([string]$name)}}
    if (!$record.NextBatch -and !@($discovery.Candidates|Where-Object {!$attempted.Contains([string]$_.Name) -and $_.Name -notmatch '(?i)(:cloud$|-cloud(?::|$)|@cloud)'}).Count){return $false}
    $record.AdvanceDiscovery=$true
    Write-AdaptiveAtomicBytes $pointer (Get-AdaptiveJsonBytes $record) -Replace
    Write-Host '[INPUT] Current batch settled; next session can enrich unvisited tags without changing prior queue receipts.'
    return $true
}
# Lookahead never changes the active queue identity. A prepared pair is
# immutable and bound to the current catalog, review and discovery sweep.
# The caller holds campaign locks and reserves inference time.
function Get-AdaptivePreparedBatch {
    param([string]$Root,$Record)
    $next=$Record.NextBatch
    if (!$next){return}
    if (($null -ne $next.Settled -and $next.Settled -isnot [bool]) -or $next.Schema -ne 1 -or $next.ParentCatalogSha256 -cne $Record.CatalogSha256 -or
        $next.ParentReviewSha256 -cne $Record.ReviewSha256 -or $next.DiscoverySha256 -cne $Record.DiscoverySha256 -or
        $next.CatalogSha256 -cnotmatch '^[a-f0-9]{64}$' -or $next.ReviewSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $next.CatalogSha256 -ceq $Record.CatalogSha256){throw 'INPUT: invalid prepared batch binding.'}
    $catalogRef=@{Path=(Join-Path $Root "catalogs/$($next.CatalogSha256).json");Sha256=$next.CatalogSha256}
    $reviewRef=@{Path=(Join-Path $Root "automatic-reviews/$($next.ReviewSha256).json");Sha256=$next.ReviewSha256}
    $catalog=Read-AdaptiveRemoteCatalog (Assert-AdaptiveStagePath $catalogRef.Path) $catalogRef.Sha256 '0.40.21'
    $reviewPath=Assert-AdaptiveStagePath $reviewRef.Path
    if ([IO.FileInfo]::new($reviewPath).Length -gt 4MB -or (Get-FileHash -LiteralPath $reviewPath -Algorithm SHA256).Hash -ine $reviewRef.Sha256){throw 'INPUT: prepared review snapshot changed.'}
    $review=Read-AdaptiveStageJson $reviewPath
    if ($review.Schema -ne 1 -or $review.Method -cne 'BOUNDED_AUTO_REVIEW_V1' -or
        $review.CatalogSha256 -cne $catalogRef.Sha256 -or $review.Reviews -isnot [Collections.IList]){throw 'INPUT: invalid prepared review.'}
    $oldNames=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($name in @($Record.AttemptedNames)){if($name){$null=$oldNames.Add([string]$name)}}
    $parentPath=Assert-AdaptiveStagePath (Join-Path $Root "catalogs/$($Record.CatalogSha256).json")
    $parent=Read-AdaptiveRemoteCatalog $parentPath $Record.CatalogSha256 '0.40.21'
    if (@($parent.Candidates|Where-Object {$_.MetadataAttempted -and !$oldNames.Contains([string]$_.Name)}).Count){
        throw 'INPUT: prepared batch missing parent attempt history.'
    }
    # Recheck the discovery bytes at activation too, not only preparation.
    if ($Record.DiscoverySha256 -cnotmatch '^[a-f0-9]{64}$'){throw 'INPUT: invalid prepared discovery digest.'}
    $discoveryPath=Assert-AdaptiveStagePath (Join-Path $Root "discovery-snapshots/$($Record.DiscoverySha256).json")
    if ([IO.FileInfo]::new($discoveryPath).Length -gt 64MB){throw 'INPUT: discovery snapshot exceeds metadata budget.'}
    $null=Read-OfficialCatalogSnapshot $discoveryPath $Record.DiscoverySha256
    $newNames=@($catalog.Candidates|Where-Object MetadataAttempted|ForEach-Object Name)
    if (!$newNames.Count){
        $retryNames=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach($row in $catalog.Candidates){
            if ($row.ReviewRetryOfCatalogSha256 -cne $Record.CatalogSha256 -or !$oldNames.Contains([string]$row.Name) -or
                !$retryNames.Add([string]$row.Name) -or !@($parent.Candidates|Where-Object {$_.MetadataAttempted -and $_.Name -ceq $row.Name -and $_.Digest -ceq $row.Digest}).Count){
                throw 'INPUT: invalid retry-only batch.'
            }
        }
        if ($retryNames.Count -notin (1..8)){throw 'INPUT: retry-only batch exceeds review bound.'}
    }
    if (@($newNames|Where-Object {$_ -isnot [string] -or
        $_ -cnotmatch '^[a-z0-9][a-z0-9._-]*:[a-zA-Z0-9_][a-zA-Z0-9._-]*$' -or !$oldNames.Add($_)}).Count){
        throw 'INPUT: prepared batch repeated or invalid metadata attempts.'
    }
    if ($oldNames.Count -gt 100000){throw 'INPUT: prepared attempt history exceeds bound.'}
    [ordered]@{Catalog=$catalogRef;Review=$reviewRef;ReviewCount=$review.Reviews.Count;ReviewDocument=$review;AttemptedNames=@($oldNames|Sort-Object -CaseSensitive)}
}
function Set-AdaptiveAutomaticBatchLookahead {
    param([string]$Root,[string]$Pointer,$Record,[datetime]$Deadline,[long]$TotalRamBytes,
        $PrimaryCatalog,$PrimaryReview,[scriptblock]$Enrich,[scriptblock]$Review,[scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes})
    if ($Record.NextBatch -or $Record.ReviewRetryExhausted -eq $true -or $Record.AdvanceDiscovery -or $Record.DiscoverySha256 -cnotmatch '^[a-f0-9]{64}$'){return}
    # At most one prepared batch and 10% of the remaining session, capped
    # at 60 seconds. Never start within three minutes of the deadline.
    $remaining=($Deadline-[datetime]::UtcNow).TotalSeconds
    if ($remaining -lt 180 -or [long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes+64MB){return}
    $seconds=[math]::Min(60,[math]::Floor($remaining*0.10))
    $until=[datetime]::UtcNow.AddSeconds($seconds)
    $discoveryPath=Assert-AdaptiveStagePath (Join-Path $Root "discovery-snapshots/$($Record.DiscoverySha256).json")
    if ([IO.FileInfo]::new($discoveryPath).Length -gt 64MB){throw 'INPUT: discovery snapshot exceeds metadata budget.'}
    $discovery=Read-OfficialCatalogSnapshot $discoveryPath $Record.DiscoverySha256
    $visited=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($name in @($Record.AttemptedNames)){if($name){$null=$visited.Add([string]$name)}}
    # The current queue owns reviewed manifests, including conditional Q5.
    # Keep each alias visible in the prepared catalog while excluding it
    # from review and execution under a second queue identity.
    $owned=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($entry in $PrimaryReview.Reviews){
        $digest=ConvertTo-AdaptiveDigest $entry.ManifestDigest
        if ($digest){$null=$owned.Add($digest)}
    }
    # Retry a bounded subset of previously deferred reviews alongside new
    # metadata. Reuse only the metadata row; the new review fetches and
    # verifies the manifest again. Never retry an already retried row.
    $deferredNames=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($outcome in $PrimaryReview.Outcomes){
        if ($outcome.Status -cin @('REMOTE_METADATA_REQUIRED','REVIEW_BUDGET_DEFERRED')){
            $null=$deferredNames.Add([string]$outcome.Name)
        }
    }
    $retryRows=@{}
    foreach($prior in $PrimaryCatalog.Candidates){
        if ($retryRows.Count -ge 8){break}
        if ($prior.MetadataAttempted -and $prior.Status -ceq 'REMOTE_REVIEW_REQUIRED' -and
            $deferredNames.Contains([string]$prior.Name) -and !$owned.Contains((ConvertTo-AdaptiveDigest $prior.Digest))){
            $retryRows[$prior.Name]=$prior
        }
    }
    $unvisited=@($discovery.Candidates|Where-Object {!$visited.Contains([string]$_.Name) -and $_.Name -notmatch '(?i)(:cloud$|-cloud(?::|$)|@cloud)'})
    if ($unvisited.Count){
        $metadataUntil=[datetime]::UtcNow.AddSeconds(($until-[datetime]::UtcNow).TotalSeconds*0.6)
        if ($metadataUntil -le [datetime]::UtcNow.AddSeconds(2)){return}
        Write-Host '[INPUT] Preparing next metadata batch while current queue remains resumable.'
        $catalog=& $Enrich $discovery $metadataUntil @($Record.AttemptedNames)
        if (!$catalog.Candidates.Count -or !@($catalog.Candidates|Where-Object MetadataAttempted).Count){return}
    }elseif($retryRows.Count){
        $catalog=[ordered]@{}
        foreach($key in $PrimaryCatalog.Keys){$catalog[$key]=$PrimaryCatalog[$key]}
        $catalog.Coverage='REVIEW_RETRY_FROM_FROZEN_METADATA'
        $catalog.ManifestAttempts=0
        $catalog.LicenseBlobBytes=0L
        $catalog.LicenseTexts=[ordered]@{}
        $catalog.Candidates=@(foreach($name in @($retryRows.Keys|Sort-Object)){
            @{Name=$name;MetadataAttempted=$false;MetadataIssue='PRIOR_BATCH_ATTEMPTED'}
        })
    }else{return}
    $retainedLicenseBytes=0L
    for($i=0;$i -lt $catalog.Candidates.Count;$i++){
        $row=$catalog.Candidates[$i]
        if (!$row.MetadataAttempted -and $row.MetadataIssue -ceq 'PRIOR_BATCH_ATTEMPTED' -and $retryRows.ContainsKey($row.Name)){
            $copy=[ordered]@{}
            foreach($key in $retryRows[$row.Name].Keys){$copy[$key]=$retryRows[$row.Name][$key]}
            foreach($licenseDigest in $copy.LicenseDigests){
                if (!$PrimaryCatalog.LicenseTexts -or !$PrimaryCatalog.LicenseTexts.Contains($licenseDigest)){continue}
                if (!$catalog.LicenseTexts){$catalog.LicenseTexts=[ordered]@{}}
                if ($catalog.LicenseTexts.Contains($licenseDigest)){continue}
                $licenseText=$PrimaryCatalog.LicenseTexts[$licenseDigest]
                $licenseSize=[Text.Encoding]::UTF8.GetByteCount($licenseText)
                if ($licenseSize -gt 256KB -or $catalog.LicenseBlobBytes+$retainedLicenseBytes+$licenseSize -gt 8MB){continue}
                $catalog.LicenseTexts[$licenseDigest]=$licenseText
                $retainedLicenseBytes+=$licenseSize
            }
            $copy.MetadataAttempted=$false
            $copy.ReviewRetryOfCatalogSha256=$Record.CatalogSha256
            $catalog.Candidates[$i]=$copy
        }
    }
    if ($retainedLicenseBytes){$catalog.RetainedLicenseBytes=$retainedLicenseBytes}
    foreach($row in $catalog.Candidates){
        if ($row.Status -ceq 'REMOTE_REVIEW_REQUIRED' -and $owned.Contains((ConvertTo-AdaptiveDigest $row.Digest))){
            $row.Status='DUPLICATE_DIGEST'
            $row.DuplicateOfCatalogSha256=$Record.CatalogSha256
        }
    }
    $catalogRef=Save-AdaptiveInputSnapshot (Join-Path $Root 'catalogs') $catalog 64MB
    if ($until -le [datetime]::UtcNow.AddSeconds(2) -or [long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes+64MB){return}
    $reviewData=& $Review $catalog $catalogRef.Sha256 $until $TotalRamBytes
    if ($reviewData.Schema -ne 1 -or $reviewData.CatalogSha256 -cne $catalogRef.Sha256 -or
        $reviewData.Method -cne 'BOUNDED_AUTO_REVIEW_V1' -or $reviewData.Reviews -isnot [Collections.IList]){throw 'INPUT: invalid lookahead review.'}
    if (!$unvisited.Count -and !$reviewData.Reviews.Count){
        $Record.ReviewRetryExhausted=$true
        Write-AdaptiveAtomicBytes $Pointer (Get-AdaptiveJsonBytes $Record) -Replace
        return
    }
    $reviewRef=Save-AdaptiveInputSnapshot (Join-Path $Root 'automatic-reviews') $reviewData 4MB
    $Record.NextBatch=[ordered]@{Schema=1;ParentCatalogSha256=$Record.CatalogSha256;ParentReviewSha256=$Record.ReviewSha256
        DiscoverySha256=$Record.DiscoverySha256;CatalogSha256=$catalogRef.Sha256;ReviewSha256=$reviewRef.Sha256}
    # Validate immutable refs and attempted-name disjointness before commit.
    $null=Get-AdaptivePreparedBatch $Root $Record
    Write-AdaptiveAtomicBytes $Pointer (Get-AdaptiveJsonBytes $Record) -Replace
    Write-Host ("[INPUT] Next batch prepared; {0} approved manifests; active queue unchanged." -f $reviewData.Reviews.Count)
}
# Both batches own independent queue identities. A shared reviewed digest
# could conflict with global per-digest retention decisions, so do not
# alternate overlapping batches until cross-queue ownership is reconciled.
function Test-AdaptiveDisjointBatchReviews {
    param($PrimaryReview,$NextReview)
    $primary=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($item in $PrimaryReview.Reviews){
        $digest=ConvertTo-AdaptiveDigest $item.ManifestDigest
        if (!$digest -or !$primary.Add($digest)){throw 'INPUT: invalid primary review digest.'}
    }
    $next=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($item in $NextReview.Reviews){
        $digest=ConvertTo-AdaptiveDigest $item.ManifestDigest
        if (!$digest -or !$next.Add($digest)){throw 'INPUT: invalid next review digest.'}
    }
    return !$primary.Overlaps($next)
}
function Get-AdaptiveAutomaticQueueInputs {
    param([string]$Root,$Identity,[datetime]$Deadline,[switch]$Refresh,
        [string]$PinnedCatalogPath,[string]$PinnedCatalogSha256,[switch]$PrefetchNext,[switch]$AlternateBatches,
        [scriptblock]$LookaheadFreeBytes={Get-AdaptivePhysicalFreeBytes},
        [scriptblock]$Discover={param($until) Get-OfficialLibraryDiscovery -Deadline $until},
        [scriptblock]$Enrich={param($discovery,$until,$priorNames) Get-AdaptiveAutomaticRemoteCatalog $discovery $until $priorNames -MetadataCacheDirectory (Join-Path $Root 'metadata-blobs') -PreferredWeight $PreferredWeight},
        [scriptblock]$Review={param($catalog,$sha,$until,$ram) New-AdaptiveAutomaticReviews $catalog $sha $until $ram -PreferredWeight $PreferredWeight},[string]$PreferredWeight='Q2_K')
    $selection=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $Identity)
    $dir=Assert-AdaptiveStagePath (Join-Path $Root 'automatic-inputs') -MayNotExist
    $null=[IO.Directory]::CreateDirectory($dir)
    $pointer=Assert-AdaptiveStagePath (Join-Path $dir "$selection.json") -MayNotExist
    $catalogDir=Join-Path $Root 'catalogs';$reviewDir=Join-Path $Root 'automatic-reviews'
    $catalogRef=$null;$reviewRef=$null;$priorAttemptedNames=@();$discoverySha=$null;$batchAttemptedNames=@();$reusedActive=$false
    $retryingReview=$false
    $inputBudget=[math]::Max(4,($Deadline-[datetime]::UtcNow).TotalSeconds-90)
    if ([IO.File]::Exists($pointer) -and !$Refresh){
        $record=Read-AdaptiveStageJson $pointer
        if ($record.Schema -ne 1 -or $record.Selection -cne $selection -or
            $record.CatalogSha256 -cnotmatch '^[a-f0-9]{64}$' -or
            ($record.ReviewSha256 -and $record.ReviewSha256 -cnotmatch '^[a-f0-9]{64}$') -or
            ($record.DiscoverySha256 -and $record.DiscoverySha256 -cnotmatch '^[a-f0-9]{64}$') -or
            ($null -ne $record.AttemptedNames -and ($record.AttemptedNames -isnot [Collections.IList] -or @($record.AttemptedNames).Count -gt 100000 -or
                @($record.AttemptedNames|Where-Object {$_ -isnot [string] -or $_ -cnotmatch '^[a-z0-9][a-z0-9._-]*:[a-zA-Z0-9_][a-zA-Z0-9._-]*$'}).Count))){throw 'INPUT: invalid saved selection.'}
        if ($null -ne $record.LastDispatchedBatch -and $record.LastDispatchedBatch -cnotin @('PRIMARY','NEXT')){throw 'INPUT: invalid batch scheduling cursor.'}
        if ($PinnedCatalogSha256 -and $record.CatalogSha256 -cne $PinnedCatalogSha256){throw 'INPUT: pinned catalog changed.'}
        $catalogRef=@{Path=(Join-Path $catalogDir "$($record.CatalogSha256).json");Sha256=$record.CatalogSha256}
        if ($record.ReviewSha256){$reviewRef=@{Path=(Join-Path $reviewDir "$($record.ReviewSha256).json");Sha256=$record.ReviewSha256}}
        $discoverySha=$record.DiscoverySha256
        $batchAttemptedNames=@($record.AttemptedNames|Where-Object {$_})
        if (@($batchAttemptedNames|Sort-Object -CaseSensitive -Unique).Count -ne $batchAttemptedNames.Count){throw 'INPUT: duplicate attempted tag names.'}
        if (!$PinnedCatalogPath -and !$PinnedCatalogSha256 -and (($record.RetryDiscovery -eq $true -and !$reviewRef) -or ($record.AdvanceDiscovery -eq $true -and $reviewRef))){
            $previousCatalog=Read-AdaptiveRemoteCatalog (Assert-AdaptiveStagePath $catalogRef.Path) $catalogRef.Sha256 '0.40.21'
            if ($reviewRef){
                $priorReviewPath=Assert-AdaptiveStagePath $reviewRef.Path
                if ([IO.FileInfo]::new($priorReviewPath).Length -gt 4MB -or (Get-FileHash -LiteralPath $priorReviewPath -Algorithm SHA256).Hash -ine $reviewRef.Sha256){throw 'INPUT: previous review snapshot changed.'}
                $priorReview=Read-AdaptiveStageJson $priorReviewPath
                if ($priorReview.CatalogSha256 -cne $catalogRef.Sha256 -or $priorReview.Schema -ne 1 -or $priorReview.Method -cne 'BOUNDED_AUTO_REVIEW_V1'){throw 'INPUT: previous review/catalog binding changed.'}
            }
            $priorAttemptedNames=@(@($batchAttemptedNames)+@($previousCatalog.Candidates|Where-Object MetadataAttempted|ForEach-Object Name)|Sort-Object -CaseSensitive -Unique)
            if ($record.AdvanceDiscovery -eq $true -and $record.NextBatch){
                $prepared=Get-AdaptivePreparedBatch $Root $record
                $catalogRef=$prepared.Catalog;$reviewRef=$prepared.Review
                $batchAttemptedNames=$prepared.AttemptedNames
                $newRecord=[ordered]@{Schema=1;Selection=$selection;CatalogSha256=$catalogRef.Sha256;ReviewSha256=$reviewRef.Sha256
                    DiscoverySha256=$discoverySha;AttemptedNames=$batchAttemptedNames}
                if (!$prepared.ReviewCount){$newRecord.ReviewSha256=$null;$newRecord.RetryDiscovery=$true}
                Write-AdaptiveAtomicBytes $pointer (Get-AdaptiveJsonBytes $newRecord) -Replace
                Write-Host '[INPUT] Activating prepared immutable batch; prior queue receipts preserved.'
            }else{
                $catalogRef=$null;$reviewRef=$null
                Write-Host '[INPUT] New bounded metadata batch. Historical snapshots and queue identities preserved.'
            }
        } else {
            $retryingReview=$record.RetryReview -eq $true
            $reusedActive=($null -ne $reviewRef)
            Write-Host '[INPUT] Reusing immutable catalog snapshot.'
        }
    }
    if (!$catalogRef){
        if ($PinnedCatalogPath){
            $catalog=Read-AdaptiveRemoteCatalog (Assert-AdaptiveStagePath $PinnedCatalogPath) $PinnedCatalogSha256 '0.40.21'
            $raw=[IO.File]::ReadAllBytes($PinnedCatalogPath)
            if ((Get-AdaptiveSha256 $raw) -cne $PinnedCatalogSha256){throw 'INPUT: pinned catalog changed.'}
            $null=[IO.Directory]::CreateDirectory((Assert-AdaptiveStagePath $catalogDir -MayNotExist))
            $path=Assert-AdaptiveStagePath (Join-Path $catalogDir "$PinnedCatalogSha256.json") -MayNotExist
            if (![IO.File]::Exists($path)){Write-AdaptiveAtomicBytes $path $raw}
            $catalogRef=@{Path=$path;Sha256=$PinnedCatalogSha256}
        }else{
            $until=[datetime]::UtcNow.AddSeconds([math]::Min(1200,$inputBudget*0.4))
            if ($until -gt $Deadline.AddSeconds(-90)){$until=$Deadline.AddSeconds(-90)}
            if ($until -le [datetime]::UtcNow.AddSeconds(2)){throw 'INPUT: insufficient discovery budget.'}
            $discovery=$null
            if ($discoverySha){
                $discoveryPath=Assert-AdaptiveStagePath (Join-Path $Root "discovery-snapshots/$discoverySha.json")
                if ([IO.FileInfo]::new($discoveryPath).Length -gt 64MB){throw 'INPUT: discovery snapshot exceeds metadata budget.'}
                $discovery=Read-OfficialCatalogSnapshot $discoveryPath $discoverySha
                $visited=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                foreach($name in $priorAttemptedNames){$null=$visited.Add($name)}
                if (!@($discovery.Candidates|Where-Object {!$visited.Contains([string]$_.Name) -and $_.Name -notmatch '(?i)(:cloud$|-cloud(?::|$)|@cloud)'}).Count){
                    # An empty-review cycle may retry after the observed tags
                    # have been visited. This is not evidence of exhaustion
                    # of the official registry. Start a new bounded sweep.
                    $discovery=$null;$priorAttemptedNames=@()
                }else{Write-Host '[INPUT] Reusing verified discovery snapshot for incremental enrichment.'}
            }
            if (!$discovery){
                $half=[datetime]::UtcNow.AddSeconds(($until-[datetime]::UtcNow).TotalSeconds/2)
                $discovery=& $Discover $half
                if ($discovery.SchemaVersion -ne 1 -or $discovery.Source -cne 'https://ollama.com/library' -or $discovery.Method -cne 'official-html-links-v1' -or $discovery.Candidates -isnot [Collections.IList]){throw 'INPUT: invalid discovery snapshot.'}
                $discoveryRef=Save-AdaptiveInputSnapshot (Join-Path $Root 'discovery-snapshots') $discovery 64MB
                $discoverySha=$discoveryRef.Sha256
            }
            if (!$discovery.Candidates.Count){Write-Warning '[INPUT] No tags observed; attempting independently reviewed bootstrap only.'}
            $catalog=& $Enrich $discovery $until $priorAttemptedNames
            if (!$catalog.Candidates.Count){throw 'INPUT: empty enriched catalog.'}
            $catalogRef=Save-AdaptiveInputSnapshot $catalogDir $catalog 64MB
            $batchAttemptedNames=@(@($priorAttemptedNames)+@($catalog.Candidates|Where-Object MetadataAttempted|ForEach-Object Name)|Sort-Object -CaseSensitive -Unique)
        }
        Write-AdaptiveAtomicBytes $pointer (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;Selection=$selection;CatalogSha256=$catalogRef.Sha256;ReviewSha256=$null;DiscoverySha256=$discoverySha;AttemptedNames=$batchAttemptedNames})) -Replace
    }
    $catalog=Read-AdaptiveRemoteCatalog (Assert-AdaptiveStagePath $catalogRef.Path) $catalogRef.Sha256 '0.40.21'
    if (!$reviewRef){
        $until=[datetime]::UtcNow.AddSeconds([math]::Min(1200,$inputBudget*0.2))
        if ($until -gt $Deadline.AddSeconds(-90)){$until=$Deadline.AddSeconds(-90)}
        if ($until -le [datetime]::UtcNow.AddSeconds(2)){throw 'INPUT: insufficient review budget; catalog preserved.'}
        Write-Host '[INPUT] Reviewing licenses and GGUF geometry.'
        $reviewData=& $Review $catalog $catalogRef.Sha256 $until $Identity.TotalRamBytes
        if ($reviewData.Schema -ne 1 -or $reviewData.CatalogSha256 -cne $catalogRef.Sha256 -or
            $reviewData.Method -cne 'BOUNDED_AUTO_REVIEW_V1' -or $reviewData.Reviews -isnot [Collections.IList]){throw 'INPUT: invalid automatic review.'}
        $reviewRef=Save-AdaptiveInputSnapshot $reviewDir $reviewData 4MB
        # Useful partial review remains frozen; empty reviews can retry.
        if ($reviewData.Reviews.Count){
            Write-AdaptiveAtomicBytes $pointer (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;Selection=$selection;CatalogSha256=$catalogRef.Sha256;ReviewSha256=$reviewRef.Sha256;DiscoverySha256=$discoverySha;AttemptedNames=$batchAttemptedNames})) -Replace
        } elseif (!$PinnedCatalogPath -and !$PinnedCatalogSha256){
            # Give transient metadata failures one review of the same frozen
            # catalog next session. A second empty review advances discovery.
            $retryReview=!$retryingReview -and @($reviewData.Outcomes|Where-Object {$_.Status -cin @('REMOTE_METADATA_REQUIRED','REVIEW_BUDGET_DEFERRED')}).Count -gt 0
            Write-AdaptiveAtomicBytes $pointer (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;Selection=$selection;CatalogSha256=$catalogRef.Sha256;ReviewSha256=$null;RetryReview=$retryReview;RetryDiscovery=(!$retryReview);DiscoverySha256=$discoverySha;AttemptedNames=$batchAttemptedNames})) -Replace
        }
        Write-Host ("[{0:HH:mm:ss}] [REVIEW] Approved manifests: {1}" -f (Get-Date),$reviewData.Reviews.Count)
        foreach($reviewGroup in @($reviewData.Outcomes|Group-Object -Property { [string]$_['Status'] }|Sort-Object Count -Descending)){
            Write-Host ("[REVIEW] {0}: {1}" -f $reviewGroup.Name,$reviewGroup.Count)
        }
    }
    $path=Assert-AdaptiveStagePath $reviewRef.Path
    if ([IO.FileInfo]::new($path).Length -gt 4MB -or (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $reviewRef.Sha256){throw 'INPUT: review snapshot changed.'}
    $data=Read-AdaptiveStageJson $path
    if ($data.Schema -ne 1 -or $data.CatalogSha256 -cne $catalogRef.Sha256 -or $data.Method -cne 'BOUNDED_AUTO_REVIEW_V1'){throw 'INPUT: review/catalog binding changed.'}
    if ($PrefetchNext -and $reusedActive -and !$PinnedCatalogPath -and !$PinnedCatalogSha256 -and !$Refresh){
        Set-AdaptiveAutomaticBatchLookahead $Root $pointer $record $Deadline $Identity.TotalRamBytes $catalog $data $Enrich $Review -FreeBytes $LookaheadFreeBytes
    }
    # One exclusive queue per session; persist the cursor before dispatch.
    # No new queue identity is synthesized and no receipt is transplanted.
    if ($AlternateBatches -and $reusedActive -and !$PinnedCatalogPath -and !$PinnedCatalogSha256 -and !$Refresh -and
        $record.NextBatch -and $record.NextBatch.Settled -ne $true -and !$record.AdvanceDiscovery -and
        $Deadline -gt [datetime]::UtcNow.AddSeconds(180)){
        $prepared=Get-AdaptivePreparedBatch $Root $record
        if ($prepared.ReviewCount -gt 0 -and (Test-AdaptiveDisjointBatchReviews $data $prepared.ReviewDocument)){
            if ($record.LastDispatchedBatch -cne 'NEXT'){
                $record.LastDispatchedBatch='NEXT'
                Write-AdaptiveAtomicBytes $pointer (Get-AdaptiveJsonBytes $record) -Replace
                Write-Host '[INPUT] Dispatching next batch for this session; primary remains resumable.'
                return [ordered]@{Catalog=$prepared.Catalog;Review=$prepared.Review;Selection=$selection;BatchRole='NEXT'}
            }
            $record.LastDispatchedBatch='PRIMARY'
            Write-AdaptiveAtomicBytes $pointer (Get-AdaptiveJsonBytes $record) -Replace
            Write-Host '[INPUT] Returning to primary batch for this session.'
        }elseif($prepared.ReviewCount -gt 0){
            Write-Host '[INPUT] Shared reviewed digest; keeping primary batch exclusive.'
        }
    }
    [ordered]@{Catalog=$catalogRef;Review=$reviewRef;Selection=$selection;BatchRole='PRIMARY'}
}
