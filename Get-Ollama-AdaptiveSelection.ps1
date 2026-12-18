#requires -Version 7.2
<#
.SYNOPSIS
Classify a verified complete CAT-01 catalog without fetching weights.
.DESCRIPTION
Produce an immutable classified catalog/CSV, never modifying the input.
Unresolved provenance remains review-required; source coverage is bounded.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{64}$')][string]$CatalogSha256,
    [ValidatePattern('^[a-f0-9]{64}$')][string]$ResumeSelectionSha256,
    [Parameter(Mandatory)][string]$OllamaVersion,[ValidateRange(1,60)][int]$Minutes=5,
    [ValidateRange(1,64)][int]$MaximumRepositories=64,[ValidateRange(1,64)][int]$ThrottleLimit=16,[switch]$PassThru,[switch]$FinalizePendingByName)
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Catalog','Metadata','Checkpoint','RemoteCatalog','Download','SourceInventory')){
    . (Join-Path $PSScriptRoot "adaptive/$module.ps1")
}
$base=Assert-AdaptiveStagePath (Join-Path $PSScriptRoot 'ollama-benchmark-adaptive')
$root=Assert-AdaptiveStagePath (Join-Path $base 'catalogs')
$inputPath=Assert-AdaptiveStagePath (Join-Path $root "$CatalogSha256.json")
$catalog=Read-AdaptiveRemoteCatalog $inputPath $CatalogSha256 $OllamaVersion
if($catalog.InventoryContract -cne 'COMPLETE_METADATA_V2' -or !$catalog.MetadataSweepComplete){throw 'SELECTION: verified complete observed catalog required.'}
$before=@($catalog.Candidates|ForEach-Object {"$($_.Name)|$($_.Digest)|$($_.InventoryStatus)|$($_.Status)"})
$previous=$null
if($ResumeSelectionSha256){
    if($ResumeSelectionSha256 -ceq $CatalogSha256){throw 'SELECTION: resume must reference a classified snapshot.'}
    $previousPath=Assert-AdaptiveStagePath (Join-Path $root "$ResumeSelectionSha256.json")
    $previous=Read-AdaptiveRemoteCatalog $previousPath $ResumeSelectionSha256 $OllamaVersion
    if($previous.SelectionInputCatalogSha256 -cne $CatalogSha256 -or !$previous.SourcePublisherDiscovery -or
        $previous.InventoryContract -cne 'COMPLETE_METADATA_V2' -or !$previous.MetadataSweepComplete){throw 'SELECTION: resume snapshot not bound to input catalog.'}
    $priorRows=@($previous.Candidates|ForEach-Object {"$($_.Name)|$($_.Digest)|$($_.InventoryStatus)|$($_.Status)"})
    if(($before -join '|') -cne ($priorRows -join '|')){throw 'SELECTION: resume inventory changed.'}
}
if($FinalizePendingByName){
    if(!$previous){throw 'SELECTION: temporary finalization requires a hash-verified prior catalog.'}
    $catalog=Complete-AdaptiveV38PendingNameSelection $previous
}else{
    $catalog=Set-AdaptiveAutomaticReviewedSelection $catalog ([datetime]::UtcNow.AddMinutes($Minutes)) -EnablePublisherDiscovery -EnableHistoricalSources -EnablePagination -EnableDocumentedRegistry -PreviousSelection $previous -MaximumDynamicRepositories $MaximumRepositories -SourceThrottleLimit $ThrottleLimit
}
$catalog.SelectionParentCatalogSha256=$ResumeSelectionSha256
if($previous){
    $currentIndex=@{};foreach($item in $catalog.Candidates){$currentIndex[$item.Name]=$item}
    foreach($item in @($previous.Candidates|Where-Object {$_.SelectionEvidence.Method -cin @('RULE_VERIFIED_FIRST_PARTY_SOURCE_V1','PUBLISHER_DOCUMENTED_REGISTRY_V1')})){
        if($currentIndex[$item.Name].SelectionEvidence.Method -cne 'RULE_VERIFIED_FIRST_PARTY_SOURCE_V1' -and
            $currentIndex[$item.Name].SelectionEvidence.Method -cne 'EXPLICIT_REVIEWED_MODEL_SOURCE_V1' -and
            !($item.SelectionEvidence.Method -ceq 'PUBLISHER_DOCUMENTED_REGISTRY_V1' -and $currentIndex[$item.Name].SelectionEvidence.Method -ceq 'PUBLISHER_DOCUMENTED_REGISTRY_V1') -and
            $item.Name -cnotin @($catalog.SourceReviewConflicts)){throw 'SELECTION: prior verified source evidence lost.'}
    }
}
$catalog.SelectionInputCatalogSha256=$CatalogSha256
$after=@($catalog.Candidates|ForEach-Object {"$($_.Name)|$($_.Digest)|$($_.InventoryStatus)|$($_.Status)"})
if(($before -join '|') -cne ($after -join '|')){throw 'SELECTION: catalog inventory or technical status changed.'}
[byte[]]$bytes=Get-AdaptiveJsonBytes $catalog
if($bytes.Length -gt 64MB){throw 'SELECTION: snapshot exceeds 64 MiB.'}
$sha=Get-AdaptiveSha256 $bytes;$path=Assert-AdaptiveStagePath (Join-Path $root "$sha.json") -MayNotExist
if(![IO.File]::Exists($path)){
    if([IO.DriveInfo]::new([IO.Path]::GetPathRoot($path)).AvailableFreeSpace-$bytes.Length -lt (Get-AdaptivePolicy).ReportDiskReserveBytes){throw 'SELECTION: report disk reserve.'}
    Write-AdaptiveAtomicBytes $path $bytes
}
$null=Read-AdaptiveRemoteCatalog $path $sha $OllamaVersion
$csv=Export-AdaptiveCatalogCsv $catalog (Join-Path $root "$sha.csv") $sha
if((Get-FileHash -LiteralPath $inputPath -Algorithm SHA256).Hash -ine $CatalogSha256){throw 'SELECTION: input catalog changed.'}
$rules=@($catalog.Candidates|Where-Object {$_.SelectionEvidence.Method -ceq 'RULE_VERIFIED_FIRST_PARTY_SOURCE_V1'})
$technicalRules=@($rules|Where-Object {$_.Status -ceq 'REMOTE_REVIEW_REQUIRED' -and $_.SelectionStatus -ceq 'SELECTION_CANDIDATE'})
$qwen=@($catalog.Candidates|Where-Object {$_.SelectionEvidence.ActualDeveloper -ceq 'Alibaba / Qwen' -and $_.SelectionStatus -ceq 'SELECTION_CANDIDATE' -and $_.Status -ceq 'REMOTE_REVIEW_REQUIRED'})
$receipt=[ordered]@{InputCatalogSha256=$CatalogSha256;ParentSelectionSha256=$ResumeSelectionSha256;Sha256=$sha;Path=$path;Csv=$csv;ObservedTags=$catalog.Candidates.Count
    SelectionCounts=$catalog.SelectionCounts;PublisherDiscovery=$catalog.SourcePublisherDiscovery
    RuleBoundTags=$rules.Count;RuleTechnicalCandidates=$technicalRules.Count;RuleTechnicalCandidateDigests=@($technicalRules.Digest|Sort-Object -Unique).Count
    RuleTechnicalDevelopers=@($technicalRules|Group-Object {$_.SelectionEvidence.ActualDeveloper}|Sort-Object Name|ForEach-Object {[ordered]@{Developer=$_.Name;Tags=$_.Count}})
    QwenTechnicalCandidates=$qwen.Count;QwenRuleTechnicalCandidates=@($qwen|Where-Object {$_.SelectionEvidence.Method -ceq 'RULE_VERIFIED_FIRST_PARTY_SOURCE_V1'}).Count
    QwenDocumentedTechnicalCandidates=@($qwen|Where-Object {$_.SelectionEvidence.Method -ceq 'PUBLISHER_DOCUMENTED_REGISTRY_V1'}).Count
    PublicationDocuments=@($catalog.RegistryPublicationEvidence.Documents|Where-Object {$_}).Count;PublicationBindings=@($catalog.RegistryPublicationEvidence.Bindings|Where-Object {$_}).Count
    QwenTechnicalCandidateDigests=@($qwen.Digest|Sort-Object -Unique).Count
    TemporaryNameResolution=$catalog.V38TemporaryNameResolution
    TemporaryNameTags=@($catalog.Candidates|Where-Object {$_.SelectionEvidence.Method -ceq 'OWNER_APPROVED_NAME_REGEX_V38'}).Count
    TemporaryNameTechnicalCandidates=@($catalog.Candidates|Where-Object {$_.SelectionEvidence.Method -ceq 'OWNER_APPROVED_NAME_REGEX_V38' -and $_.Status -ceq 'REMOTE_REVIEW_REQUIRED' -and $_.SelectionStatus -ceq 'SELECTION_CANDIDATE'}).Count
    Scope='BOUNDED_SOURCE_CLASSIFICATION_NOT_FULL_ADMISSION'}
Write-Host "Selection snapshot: $path; SHA256: $sha"
Write-Host "Observed tags: $($receipt.ObservedTags); rule-bound tags: $($receipt.RuleBoundTags); Qwen technical candidates: $($receipt.QwenTechnicalCandidates)"
$catalog.Candidates|Group-Object SelectionStatus|Select-Object Name,Count|Format-Table|Out-Host
if($PassThru){$receipt}
