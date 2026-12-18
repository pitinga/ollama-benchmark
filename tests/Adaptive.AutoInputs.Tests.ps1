#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Checkpoint','Catalog','RemoteCatalog','Download','AutoInputs')){. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$groups=@(@([ordered]@{Status='AUTO_REVIEWED'},[ordered]@{Status='LICENSE_REVIEW_REQUIRED'},[ordered]@{Status='LICENSE_REVIEW_REQUIRED'})|Group-Object -Property { [string]$_['Status'] })
Assert-Equal $groups.Count 2 'dictionary status keys remain distinct'
Assert-Equal ($groups|Where-Object {$_.Name -ceq 'LICENSE_REVIEW_REQUIRED'}).Count 2 'status label and count retained'
$root=Join-Path ([IO.Path]::GetTempPath()) ('automatic-inputs-'+[guid]::NewGuid())
$identity=[ordered]@{Schema=1;TotalRamBytes=16GB;Policy='fixture'}
$script:discoveries=0;$script:reviews=0;$script:enrichments=0
$discover={param($until)$script:discoveries++;@{SchemaVersion=1;Source='https://ollama.com/library';Method='official-html-links-v1';Candidates=@(@{Name='fixture:a'},@{Name='fixture:b'},@{Name='fixture:c'})}}
$enrich={param($d,$until,$priorNames)
    $script:enrichments++
    $next=@($d.Candidates|Where-Object {$_.Name -cnotin @($priorNames)}|Select-Object -First 1)
    [ordered]@{SchemaVersion=1;Method='official-remote-metadata-v1';OllamaVersion='0.40.21';Candidates=@(foreach($item in $d.Candidates){@{Name=$item.Name;MetadataAttempted=($item.Name -cin @($next.Name))}});FixtureRevision=$script:enrichments}
}
$review={param($catalog,$sha,$until,$ram)$script:reviews++;@{Schema=1;CatalogSha256=$sha;Method='BOUNDED_AUTO_REVIEW_V1';Reviews=@(@{Fixture=$script:reviews})}}
$deadline=[datetime]::UtcNow.AddMinutes(10)
try{
    $first=Get-AdaptiveAutomaticQueueInputs $root $identity $deadline -Discover $discover -Enrich $enrich -Review $review
    $second=Get-AdaptiveAutomaticQueueInputs $root $identity $deadline -Discover {throw 'unexpected discovery'} -Enrich {throw 'unexpected enrichment'} -Review {throw 'unexpected review'}
    Assert-Equal $second.Catalog.Sha256 $first.Catalog.Sha256 'same catalog on resume'
    Assert-Equal $second.Review.Sha256 $first.Review.Sha256 'same review on resume'
    $third=Get-AdaptiveAutomaticQueueInputs $root $identity $deadline -Refresh -Discover $discover -Enrich $enrich -Review $review
    Assert-Equal ($third.Catalog.Sha256 -cne $first.Catalog.Sha256) $true 'explicit refresh creates new snapshot'
    Assert-Equal ([IO.File]::Exists($first.Review.Path)) $true 'old snapshot preserved'
    Assert-Equal $script:discoveries 2 'two explicit discoveries'
    $other=[ordered]@{Schema=1;TotalRamBytes=16GB;Policy='interrupted'}
    Assert-Throws {Get-AdaptiveAutomaticQueueInputs $root $other $deadline -Discover $discover -Enrich $enrich -Review {throw 'interrupted review'}} 'review interrupted'
    $resumed=Get-AdaptiveAutomaticQueueInputs $root $other $deadline -Discover {throw 'unexpected discovery'} -Enrich {throw 'unexpected enrichment'} -Review $review
    Assert-Equal $script:discoveries 3 'catalog retained before review failure'
    $emptyIdentity=[ordered]@{Schema=1;TotalRamBytes=16GB;Policy='empty-review-retry'}
    $emptyReview={param($catalog,$sha,$until,$ram)@{Schema=1;CatalogSha256=$sha;Method='BOUNDED_AUTO_REVIEW_V1';Reviews=@();Outcomes=@()}}
    $empty=Get-AdaptiveAutomaticQueueInputs $root $emptyIdentity $deadline -Discover $discover -Enrich $enrich -Review $emptyReview
    $retried=Get-AdaptiveAutomaticQueueInputs $root $emptyIdentity $deadline -Discover $discover -Enrich $enrich -Review $review
    Assert-Equal ($empty.Catalog.Sha256 -cne $retried.Catalog.Sha256) $true 'empty review triggers fresh bounded metadata batch'
    Assert-Equal $script:discoveries 4 'empty retry reuses verified discovery'
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $retried @(@{InitialStatus='PENDING';Status='PERFORMANCE_DEFERRED'})) $false 'unfinished profiles block rotation'
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $retried @(@{InitialStatus='WAITING_Q4_EVIDENCE';Status='WAITING_Q4_EVIDENCE'})) $false 'conditional evidence blocks rotation'
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $retried @(@{InitialStatus='PENDING';Status='QUALITY_PENDING'})) $false 'unfinished quality blocks rotation'
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $retried @(@{InitialStatus='PENDING';Status='PERFORMANCE_RECORDED'})) $true 'settled batch can rotate'
    $advanced=Get-AdaptiveAutomaticQueueInputs $root $emptyIdentity $deadline -Discover {throw 'must reuse discovery'} -Enrich $enrich -Review $review
    $advancedCatalog=Read-AdaptiveRemoteCatalog $advanced.Catalog.Path $advanced.Catalog.Sha256 '0.40.21'
    Assert-Equal (@($advancedCatalog.Candidates|Where-Object MetadataAttempted)[0].Name) 'fixture:c' 'cumulative attempts survive empty and settled batches'
    Assert-Equal ([IO.File]::Exists($retried.Review.Path)) $true 'previous approved review preserved'
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $advanced @(@{InitialStatus='PENDING';Status='PERFORMANCE_RECORDED'})) $false 'no unvisited tags means no redundant rotation'
    # The next batch can be prepared without finishing or changing the
    # current queue. No new crawl and no repeated metadata/review on resume.
    $lookIdentity=[ordered]@{Schema=1;TotalRamBytes=16GB;Policy='lookahead'}
    $active=Get-AdaptiveAutomaticQueueInputs $root $lookIdentity $deadline -Discover $discover -Enrich $enrich -Review $review -PrefetchNext -LookaheadFreeBytes {8GB}
    $beforeDiscover=$script:discoveries;$beforeEnrich=$script:enrichments;$beforeReview=$script:reviews
    $short=Get-AdaptiveAutomaticQueueInputs $root $lookIdentity ([datetime]::UtcNow.AddSeconds(120)) -PrefetchNext -LookaheadFreeBytes {throw 'too late to sample'} -Discover {throw 'unexpected crawl'} -Enrich {throw 'too late to enrich'} -Review {throw 'too late to review'}
    Assert-Equal $short.Catalog.Sha256 $active.Catalog.Sha256 'short session preserves active batch'
    $pressure=Get-AdaptiveAutomaticQueueInputs $root $lookIdentity $deadline -PrefetchNext -LookaheadFreeBytes {400MB} -Discover {throw 'unexpected crawl'} -Enrich {throw 'low RAM must not enrich'} -Review {throw 'low RAM must not review'}
    Assert-Equal $pressure.Review.Sha256 $active.Review.Sha256 'RAM pressure preserves active batch'
    $lookPointer=Join-Path $root "automatic-inputs/$($active.Selection).json"
    $beforePointerHash=(Get-FileHash -LiteralPath $lookPointer -Algorithm SHA256).Hash
    Assert-Throws {Get-AdaptiveAutomaticQueueInputs $root $lookIdentity $deadline -PrefetchNext -LookaheadFreeBytes {8GB} -Discover {throw 'unexpected crawl'} -Enrich $enrich -Review {throw 'interrupted lookahead review'}} 'interrupted lookahead review'
    Assert-Equal (Get-FileHash -LiteralPath $lookPointer -Algorithm SHA256).Hash $beforePointerHash 'interrupted preparation leaves original pointer intact'
    $beforeEnrich=$script:enrichments
    $preparedActive=Get-AdaptiveAutomaticQueueInputs $root $lookIdentity $deadline -PrefetchNext -LookaheadFreeBytes {8GB} -Discover {throw 'must use cached discovery'} -Enrich $enrich -Review $review
    Assert-Equal $preparedActive.Catalog.Sha256 $active.Catalog.Sha256 'lookahead does not rotate active catalog'
    Assert-Equal $preparedActive.Review.Sha256 $active.Review.Sha256 'lookahead does not rotate active review'
    Assert-Equal $script:discoveries $beforeDiscover 'no fresh discovery'
    Assert-Equal $script:enrichments ($beforeEnrich+1) 'one next metadata batch'
    Assert-Equal $script:reviews ($beforeReview+1) 'one next review'
    $lookPointer=Join-Path $root "automatic-inputs/$($active.Selection).json"
    $lookRecord=Read-AdaptiveStageJson $lookPointer
    Assert-Equal ($lookRecord.NextBatch.CatalogSha256 -cne $active.Catalog.Sha256) $true 'separate next snapshot'
    $stillActive=Get-AdaptiveAutomaticQueueInputs $root $lookIdentity $deadline -PrefetchNext -LookaheadFreeBytes {8GB} -Discover {throw 'unexpected crawl'} -Enrich {throw 'already prepared'} -Review {throw 'already reviewed'}
    Assert-Equal $stillActive.Catalog.Sha256 $active.Catalog.Sha256 'next snapshot stays bounded to one'
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $stillActive @(@{InitialStatus='PENDING';Status='PROFILE_PENDING'})) $false 'pending profile still blocks activation'
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $stillActive @(@{InitialStatus='PENDING';Status='PERFORMANCE_RECORDED'})) $true 'settled batch enables prepared activation'
    $next=Get-AdaptiveAutomaticQueueInputs $root $lookIdentity $deadline -PrefetchNext -LookaheadFreeBytes {8GB} -Discover {throw 'unexpected crawl'} -Enrich {throw 'prepared metadata must be reused'} -Review {throw 'prepared review must be reused'}
    Assert-Equal $next.Catalog.Sha256 $lookRecord.NextBatch.CatalogSha256 'exact prepared catalog activated'
    Assert-Equal $next.Review.Sha256 $lookRecord.NextBatch.ReviewSha256 'exact prepared review activated'
    Assert-Equal ((Read-AdaptiveStageJson $lookPointer).AttemptedNames -join ',') 'fixture:a,fixture:b' 'attempt history committed at activation'
    Assert-Equal ([IO.File]::Exists($active.Review.Path)) $true 'active historical review preserved'
    # Corrupt prepared bytes cannot replace an approved active snapshot.
    $tamperedNext=Get-AdaptiveAutomaticQueueInputs $root $lookIdentity $deadline -PrefetchNext -LookaheadFreeBytes {8GB} -Discover {throw 'unexpected crawl'} -Enrich $enrich -Review $review
    $lookRecord=Read-AdaptiveStageJson $lookPointer
    $preparedReviewPath=Join-Path $root "automatic-reviews/$($lookRecord.NextBatch.ReviewSha256).json"
    [IO.File]::AppendAllText($preparedReviewPath,' ')
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $tamperedNext @(@{InitialStatus='PENDING';Status='PERFORMANCE_RECORDED'})) $true 'activation requested'
    Assert-Throws {Get-AdaptiveAutomaticQueueInputs $root $lookIdentity $deadline -Discover {throw 'no fallback crawl'} -Enrich {throw 'no fallback enrichment'} -Review {throw 'no fallback review'}} 'tampered prepared review refused'
    Assert-Equal (Read-AdaptiveStageJson $lookPointer).CatalogSha256 $next.Catalog.Sha256 'failed activation preserves active pointer'
    $alternatingIdentity=[ordered]@{Schema=1;TotalRamBytes=16GB;Policy='alternate'}
    $digestReview={param($catalog,$sha,$until,$ram)
        $name=($catalog.Candidates|Where-Object MetadataAttempted|Select-Object -First 1).Name
        $digest=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($name))
        @{Schema=1;CatalogSha256=$sha;Method='BOUNDED_AUTO_REVIEW_V1';Reviews=@(@{ManifestDigest=$digest})}
    }
    $primary=Get-AdaptiveAutomaticQueueInputs $root $alternatingIdentity $deadline -Discover $discover -Enrich $enrich -Review $digestReview -PrefetchNext -AlternateBatches -LookaheadFreeBytes {8GB}
    Assert-Equal $primary.BatchRole 'PRIMARY' 'cold session stays primary'
    $secondary=Get-AdaptiveAutomaticQueueInputs $root $alternatingIdentity $deadline -Discover {throw 'unexpected crawl'} -Enrich $enrich -Review $digestReview -PrefetchNext -AlternateBatches -LookaheadFreeBytes {8GB}
    Assert-Equal $secondary.BatchRole 'NEXT' 'unfinished primary can yield one session'
    Assert-Equal ($secondary.Catalog.Sha256 -cne $primary.Catalog.Sha256) $true 'independent catalog identity'
    Assert-Equal ($secondary.Review.Sha256 -cne $primary.Review.Sha256) $true 'independent review identity'
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $secondary @(@{InitialStatus='PENDING';Status='PROFILE_PENDING'})) $false 'unfinished next remains resumable'
    $back=Get-AdaptiveAutomaticQueueInputs $root $alternatingIdentity $deadline -AlternateBatches
    Assert-Equal $back.BatchRole 'PRIMARY' 'next session returns to primary even without completion'
    Assert-Equal $back.Catalog.Sha256 $primary.Catalog.Sha256 'primary exact identity preserved'
    $again=Get-AdaptiveAutomaticQueueInputs $root $alternatingIdentity $deadline -AlternateBatches
    Assert-Equal $again.BatchRole 'NEXT' 'second queue dispatched again'
    Assert-Equal $again.Review.Sha256 $secondary.Review.Sha256 'next exact review reused'
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $again @(@{InitialStatus='PENDING';Status='PERFORMANCE_RECORDED'})) $true 'next completion saved separately'
    $primaryAgain=Get-AdaptiveAutomaticQueueInputs $root $alternatingIdentity $deadline -AlternateBatches
    Assert-Equal $primaryAgain.Catalog.Sha256 $primary.Catalog.Sha256 'completed next does not starve primary'
    $primaryAgain=Get-AdaptiveAutomaticQueueInputs $root $alternatingIdentity $deadline -AlternateBatches
    Assert-Equal $primaryAgain.BatchRole 'PRIMARY' 'settled next not repeatedly dispatched'
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $primaryAgain @(@{InitialStatus='PENDING';Status='PERFORMANCE_RECORDED'})) $true 'primary can settle independently'
    $promoted=Get-AdaptiveAutomaticQueueInputs $root $alternatingIdentity $deadline -AlternateBatches
    Assert-Equal $promoted.Catalog.Sha256 $secondary.Catalog.Sha256 'promotion retains existing second queue identity'
    $overlapIdentity=[ordered]@{Schema=1;TotalRamBytes=16GB;Policy='overlap'}
    $sameDigestReview={param($catalog,$sha,$until,$ram)@{Schema=1;CatalogSha256=$sha;Method='BOUNDED_AUTO_REVIEW_V1';Reviews=@(@{ManifestDigest=('a'*64)})}}
    $overlapPrimary=Get-AdaptiveAutomaticQueueInputs $root $overlapIdentity $deadline -Discover $discover -Enrich $enrich -Review $sameDigestReview -PrefetchNext -AlternateBatches -LookaheadFreeBytes {8GB}
    $overlap=Get-AdaptiveAutomaticQueueInputs $root $overlapIdentity $deadline -Discover {throw 'unexpected crawl'} -Enrich $enrich -Review $sameDigestReview -PrefetchNext -AlternateBatches -LookaheadFreeBytes {8GB}
    Assert-Equal $overlap.Catalog.Sha256 $overlapPrimary.Catalog.Sha256 'shared digest blocks alternation'
    Assert-Equal $overlap.BatchRole 'PRIMARY' 'shared retention ownership remains exclusive'
    # The prepared batch contains one alias of the primary and one new
    # digest. The alias remains visible without blocking the new candidate.
    $mixedIdentity=@{Schema=1;TotalRamBytes=16GB;Policy='mixed-alias'}
    $mixedDiscover={param($until)
        @{SchemaVersion=1;Source='https://ollama.com/library';Method='official-html-links-v1'
            Candidates=@('a','b','c','d'|ForEach-Object {@{Name="fixture:$_"}})}
    }
    $firstEnrich={param($discovery,$until,$prior)
        $licenseDigest=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes('fixture license'))
        @{LicenseTexts=@{$licenseDigest='fixture license'};SchemaVersion=1;Method='official-remote-metadata-v1';OllamaVersion='0.40.21';Candidates=@(
            @{Name='fixture:a';Digest=('a'*64);Status='REMOTE_REVIEW_REQUIRED';MetadataAttempted=$true}
            @{Name='fixture:d';Digest=('d'*64);LicenseDigests=@($licenseDigest);Status='REMOTE_REVIEW_REQUIRED';MetadataAttempted=$true})}
    }
    $firstReview={param($catalog,$sha,$until,$ram)
        @{Schema=1;CatalogSha256=$sha;Method='BOUNDED_AUTO_REVIEW_V1';Reviews=@(@{ManifestDigest=('a'*64)})
            Outcomes=@(@{Name='fixture:d';Digest=('d'*64);Status='REVIEW_BUDGET_DEFERRED'})}
    }
    $mixedPrimary=Get-AdaptiveAutomaticQueueInputs $root $mixedIdentity $deadline -Discover $mixedDiscover -Enrich $firstEnrich -Review $firstReview
    $mixedEnrich={param($discovery,$until,$prior)
        @{SchemaVersion=1;Method='official-remote-metadata-v1';OllamaVersion='0.40.21';Candidates=@(
            @{Name='fixture:b';Digest=('a'*64);Status='REMOTE_REVIEW_REQUIRED';MetadataAttempted=$true}
            @{Name='fixture:c';Digest=('b'*64);Status='REMOTE_REVIEW_REQUIRED';MetadataAttempted=$true}
            @{Name='fixture:d';Status='REMOTE_METADATA_REQUIRED';MetadataIssue='PRIOR_BATCH_ATTEMPTED';MetadataAttempted=$false})}
    }
    $mixedReview={param($catalog,$sha,$until,$ram)
        $reviews=@(foreach($row in $catalog.Candidates){if($row.Status -ceq 'REMOTE_REVIEW_REQUIRED'){@{ManifestDigest=$row.Digest}}})
        @{Schema=1;CatalogSha256=$sha;Method='BOUNDED_AUTO_REVIEW_V1';Reviews=$reviews}
    }
    $mixed=Get-AdaptiveAutomaticQueueInputs $root $mixedIdentity $deadline -PrefetchNext -AlternateBatches -Enrich $mixedEnrich -Review $mixedReview -LookaheadFreeBytes {8GB}
    Assert-Equal $mixed.BatchRole 'NEXT' 'unrelated digest proceeds alongside an alias'
    $mixedCatalog=Read-AdaptiveRemoteCatalog $mixed.Catalog.Path $mixed.Catalog.Sha256 '0.40.21'
    Assert-Equal $mixedCatalog.Candidates[0].Status 'DUPLICATE_DIGEST' 'overlapping manifest excluded before review'
    Assert-Equal $mixedCatalog.Candidates[0].DuplicateOfCatalogSha256 $mixedPrimary.Catalog.Sha256 'alias points to original catalog'
    Assert-Equal $mixedCatalog.Candidates[2].ReviewRetryOfCatalogSha256 $mixedPrimary.Catalog.Sha256 'retry bound to frozen source'
    $retriedLicense=$mixedCatalog.Candidates[2].LicenseDigests[0]
    Assert-Equal $mixedCatalog.LicenseTexts[$retriedLicense] 'fixture license' 'retry carries license bytes for independent verification'
    Assert-Equal $mixedCatalog.Candidates[2].MetadataAttempted $false 'review retry does not count as a metadata fetch'
    Assert-Equal ((Read-AdaptiveStageJson $mixed.Review.Path).Reviews.Count) 2 'new and deferred manifests reviewed'
    $finalDiscovery={param($until)
        @{SchemaVersion=1;Source='https://ollama.com/library';Method='official-html-links-v1';Candidates=@(@{Name='fixture:a'},@{Name='fixture:d'})}
    }
    $finalIdentity=@{Schema=1;TotalRamBytes=16GB;Policy='last-deferred'}
    $finalPrimary=Get-AdaptiveAutomaticQueueInputs $root $finalIdentity $deadline -Discover $finalDiscovery -Enrich $firstEnrich -Review $firstReview
    $finalRetry=Get-AdaptiveAutomaticQueueInputs $root $finalIdentity $deadline -PrefetchNext -AlternateBatches -Enrich {throw 'no remaining tags'} -Review $mixedReview -LookaheadFreeBytes {8GB}
    Assert-Equal $finalRetry.BatchRole 'NEXT' 'review-only batch can run after last metadata tag'
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $finalPrimary @(@{InitialStatus='PENDING';Status='PERFORMANCE_RECORDED'})) $true 'final retry can be promoted'
    $activated=Get-AdaptiveAutomaticQueueInputs $root $finalIdentity $deadline -Discover {throw 'no new sweep'} -Enrich {throw 'no enrichment'}
    Assert-Equal $activated.Review.Sha256 $finalRetry.Review.Sha256 'exact last review reused'
    $failedIdentity=@{Schema=1;TotalRamBytes=16GB;Policy='last-deferred-fails'}
    $failedPrimary=Get-AdaptiveAutomaticQueueInputs $root $failedIdentity $deadline -Discover $finalDiscovery -Enrich $firstEnrich -Review $firstReview
    $null=Get-AdaptiveAutomaticQueueInputs $root $failedIdentity $deadline -PrefetchNext -Review $emptyReview -LookaheadFreeBytes {8GB}
    $afterFailure=Get-AdaptiveAutomaticQueueInputs $root $failedIdentity $deadline -PrefetchNext -Review {throw 'no repeated failed review'} -LookaheadFreeBytes {8GB}
    Assert-Equal $afterFailure.Catalog.Sha256 $failedPrimary.Catalog.Sha256 'empty retry preserves primary'
    $retryIdentity=@{Schema=1;TotalRamBytes=16GB;Policy='transient-review'}
    $deferredReview={param($catalog,$sha,$until,$ram)
        @{Schema=1;CatalogSha256=$sha;Method='BOUNDED_AUTO_REVIEW_V1';Reviews=@();Outcomes=@(@{Status='REMOTE_METADATA_REQUIRED'})}
    }
    $deferred=Get-AdaptiveAutomaticQueueInputs $root $retryIdentity $deadline -Discover $discover -Enrich $enrich -Review $deferredReview
    $retry=Get-AdaptiveAutomaticQueueInputs $root $retryIdentity $deadline -Discover {throw 'unexpected crawl'} -Enrich {throw 'unexpected enrichment'} -Review $deferredReview
    Assert-Equal $retry.Catalog.Sha256 $deferred.Catalog.Sha256 'transient review retries frozen catalog once'
    $next=Get-AdaptiveAutomaticQueueInputs $root $retryIdentity $deadline -Discover {throw 'unexpected crawl'} -Enrich $enrich -Review $review
    Assert-Equal ($next.Catalog.Sha256 -cne $deferred.Catalog.Sha256) $true 'persistent remote failure permits next metadata batch'
    $tamperIdentity=[ordered]@{Schema=1;TotalRamBytes=16GB;Policy='tampered-discovery'}
    $tamper=Get-AdaptiveAutomaticQueueInputs $root $tamperIdentity $deadline -Discover $discover -Enrich $enrich -Review $review
    Assert-Equal (Set-AdaptiveAutomaticBatchAdvance $root $tamper @(@{InitialStatus='PENDING';Status='PERFORMANCE_RECORDED'})) $true 'tamper fixture can rotate'
    $tamperPointer=Read-AdaptiveStageJson (Join-Path $root "automatic-inputs/$($tamper.Selection).json")
    [IO.File]::AppendAllText((Join-Path $root "discovery-snapshots/$($tamperPointer.DiscoverySha256).json"),' ')
    Assert-Throws {Get-AdaptiveAutomaticQueueInputs $root $tamperIdentity $deadline -Discover {throw 'no crawl fallback'} -Enrich $enrich -Review $review} 'tampered discovery fails closed'
    Assert-Equal ([IO.File]::Exists($empty.Catalog.Path)) $true 'empty historic catalog preserved'
    [IO.File]::AppendAllText($resumed.Review.Path,' ')
    Assert-Throws {Get-AdaptiveAutomaticQueueInputs $root $other $deadline -Discover $discover -Enrich $enrich -Review $review} 'tampered snapshot refused'
}finally{if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
Write-Host 'Automatic input snapshot controls passed.'
