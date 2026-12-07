#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Checkpoint','RemoteCatalog','Download','AutoInputs')){. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$groups=@(@([ordered]@{Status='AUTO_REVIEWED'},[ordered]@{Status='LICENSE_REVIEW_REQUIRED'},[ordered]@{Status='LICENSE_REVIEW_REQUIRED'})|Group-Object -Property { [string]$_['Status'] })
Assert-Equal $groups.Count 2 'dictionary status keys remain distinct'
Assert-Equal ($groups|Where-Object {$_.Name -ceq 'LICENSE_REVIEW_REQUIRED'}).Count 2 'status label and count retained'
$root=Join-Path ([IO.Path]::GetTempPath()) ('automatic-inputs-'+[guid]::NewGuid())
$identity=[ordered]@{Schema=1;TotalRamBytes=16GB;Policy='fixture'}
$script:discoveries=0;$script:reviews=0
$discover={param($until)$script:discoveries++;@{Candidates=@(@{Name='fixture:latest'})}}
$enrich={param($d,$until) [ordered]@{SchemaVersion=1;Method='official-remote-metadata-v1';OllamaVersion='0.40.21';Candidates=$d.Candidates;FixtureRevision=$script:discoveries}}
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
    Assert-Equal ($empty.Catalog.Sha256 -cne $retried.Catalog.Sha256) $true 'empty review triggers fresh bounded discovery'
    Assert-Equal ([IO.File]::Exists($empty.Catalog.Path)) $true 'empty historic catalog preserved'
    [IO.File]::AppendAllText($resumed.Review.Path,' ')
    Assert-Throws {Get-AdaptiveAutomaticQueueInputs $root $other $deadline -Discover $discover -Enrich $enrich -Review $review} 'tampered snapshot refused'
}finally{if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
Write-Host 'Automatic input snapshot controls passed.'
