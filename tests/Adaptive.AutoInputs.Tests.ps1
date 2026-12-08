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
