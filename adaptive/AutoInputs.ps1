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
function Get-AdaptiveAutomaticQueueInputs {
    param([string]$Root,$Identity,[datetime]$Deadline,[switch]$Refresh,
        [string]$PinnedCatalogPath,[string]$PinnedCatalogSha256,
        [scriptblock]$Discover={param($until) Get-OfficialLibraryDiscovery -Deadline $until},
        [scriptblock]$Enrich={param($discovery,$until,$priorNames) Get-AdaptiveAutomaticRemoteCatalog $discovery $until $priorNames},
        [scriptblock]$Review={param($catalog,$sha,$until,$ram) New-AdaptiveAutomaticReviews $catalog $sha $until $ram})
    $selection=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $Identity)
    $dir=Assert-AdaptiveStagePath (Join-Path $Root 'automatic-inputs') -MayNotExist
    $null=[IO.Directory]::CreateDirectory($dir)
    $pointer=Assert-AdaptiveStagePath (Join-Path $dir "$selection.json") -MayNotExist
    $catalogDir=Join-Path $Root 'catalogs';$reviewDir=Join-Path $Root 'automatic-reviews'
    $catalogRef=$null;$reviewRef=$null;$priorAttemptedNames=@()
    $inputBudget=[math]::Max(4,($Deadline-[datetime]::UtcNow).TotalSeconds-90)
    if ([IO.File]::Exists($pointer) -and !$Refresh){
        $record=Read-AdaptiveStageJson $pointer
        if ($record.Schema -ne 1 -or $record.Selection -cne $selection -or
            $record.CatalogSha256 -cnotmatch '^[a-f0-9]{64}$' -or
            ($record.ReviewSha256 -and $record.ReviewSha256 -cnotmatch '^[a-f0-9]{64}$')){throw 'INPUT: invalid saved selection.'}
        if ($PinnedCatalogSha256 -and $record.CatalogSha256 -cne $PinnedCatalogSha256){throw 'INPUT: pinned catalog changed.'}
        $catalogRef=@{Path=(Join-Path $catalogDir "$($record.CatalogSha256).json");Sha256=$record.CatalogSha256}
        if ($record.ReviewSha256){$reviewRef=@{Path=(Join-Path $reviewDir "$($record.ReviewSha256).json");Sha256=$record.ReviewSha256}}
        if ($record.RetryDiscovery -eq $true -and !$PinnedCatalogPath -and !$PinnedCatalogSha256 -and !$reviewRef){
            $previousCatalog=Read-AdaptiveRemoteCatalog (Assert-AdaptiveStagePath $catalogRef.Path) $catalogRef.Sha256 '0.40.21'
            $priorAttemptedNames=@($previousCatalog.Candidates|Where-Object MetadataAttempted|ForEach-Object Name)
            $catalogRef=$null
            Write-Host '[INPUT] Previous discovery admitted no candidate; new bounded metadata batch. Historical snapshots preserved.'
        } else {Write-Host '[INPUT] Reusing immutable catalog snapshot.'}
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
            $half=[datetime]::UtcNow.AddSeconds(($until-[datetime]::UtcNow).TotalSeconds/2)
            $discovery=& $Discover $half
            if (!$discovery.Candidates.Count){Write-Warning '[INPUT] No tags observed; attempting independently reviewed bootstrap only.'}
            $catalog=& $Enrich $discovery $until $priorAttemptedNames
            if (!$catalog.Candidates.Count){throw 'INPUT: empty enriched catalog.'}
            $catalogRef=Save-AdaptiveInputSnapshot $catalogDir $catalog 64MB
        }
        Write-AdaptiveAtomicBytes $pointer (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;Selection=$selection;CatalogSha256=$catalogRef.Sha256;ReviewSha256=$null})) -Replace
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
            Write-AdaptiveAtomicBytes $pointer (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;Selection=$selection;CatalogSha256=$catalogRef.Sha256;ReviewSha256=$reviewRef.Sha256})) -Replace
        } elseif (!$PinnedCatalogPath -and !$PinnedCatalogSha256){
            Write-AdaptiveAtomicBytes $pointer (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;Selection=$selection;CatalogSha256=$catalogRef.Sha256;ReviewSha256=$null;RetryDiscovery=$true})) -Replace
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
    [ordered]@{Catalog=$catalogRef;Review=$reviewRef;Selection=$selection}
}
