#requires -Version 7.2
# Hosted admission-only preflight. No model pull, runner, benchmark score
# or release authorization. Use the same production input/review pipeline
# and exact source/geometry gates before expensive inference.
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
if(!$IsWindows -or !$env:RUNNER_TEMP){throw 'Hosted Windows source preflight required.'}
$repo=Split-Path -Parent $PSScriptRoot
foreach($module in @('Policy','Metadata','Catalog','RemoteCatalog','SourceInventory','Hardware','Compression','Scheduler','Qualification','Transport','Advanced','Runtime','Checkpoint','Campaign','Functional','Heuristic','Reports','Download','PrivateStore','OwnedServer','PrivatePilot','PrivateQueue','PrivateBroker','PrivateQuality','AutoReview','AutoInputs','Frontier','FrontierQueue')){
    . (Join-Path $repo "adaptive/$module.ps1")
}
$fp=Get-AdaptiveFrontierPolicy
$root=Join-Path $env:RUNNER_TEMP ('source-admission-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($root)
$receiptPath=Join-Path $env:RUNNER_TEMP 'qwen-source-admission.json'
$receipt=[ordered]@{Schema=1;Commit=$env:GITHUB_SHA;Scope='HOSTED_METADATA_AND_GEOMETRY_ONLY';PolicySha256=$fp.PolicySha256;InitialWeight=$fp.InitialWeight;MinimumContext=$fp.MinimumContext;Status='STARTED';Admitted=@();Candidates=@()}
try{
    $hardware=Get-AdaptivePilotHardware
    # Use the existing 15-minute campaign input allocation, not a larger
    # production budget. This isolated identity is not a runnable queue.
    $identity=[ordered]@{Schema=1;Purpose='HOSTED_SOURCE_ADMISSION_ONLY';PolicySha256=$fp.PolicySha256;TotalRamBytes=$hardware.RamBytes;Hardware=$hardware}
    $inputs=Get-AdaptiveAutomaticQueueInputs $root $identity ([datetime]::UtcNow.AddMinutes(15))
    $catalog=Read-AdaptiveRemoteCatalog $inputs.Catalog.Path $inputs.Catalog.Sha256 '0.40.21'
    if((Get-FileHash -LiteralPath $inputs.Review.Path -Algorithm SHA256).Hash -ine $inputs.Review.Sha256){throw 'SOURCE: review snapshot digest changed.'}
    $reviews=Read-AdaptiveStageJson $inputs.Review.Path
    if($catalog.SelectionPolicy -cne 'REVIEWED_SOURCE_V1' -or $reviews.CatalogSha256 -cne $inputs.Catalog.Sha256){throw 'SOURCE: strict admission snapshot mismatch.'}
    $nodes=New-AdaptivePrivateQueue $catalog $reviews
    $receipt.CatalogSha256=$inputs.Catalog.Sha256;$receipt.ReviewSha256=$inputs.Review.Sha256
    $receipt.Discovered=@($nodes).Count
    $receipt.PublisherDiscovery=$catalog.SourcePublisherDiscovery
    $receipt.PublicationIssues=$catalog.RegistryPublicationEvidence.Issues
    $receipt.SourceObservations=@(foreach($source in @($catalog.SourceReviewObservations|Where-Object {$_.Repository -cmatch '^Qwen/'})){
        [ordered]@{Repository=$source.Repository;Revision=$source.Revision;Status=$source.Status;ErrorStage=$source.ErrorStage;ErrorType=$source.ErrorType;ErrorSha256=$source.ErrorSha256;RuleDecision=$source.RuleDecision;GgufFiles=$source.GgufFiles}
    })
    $receipt.Candidates=@(foreach($n in @($nodes|Where-Object {$_.Family -match '^qwen(?:[0-9.]+)?(?:-.*)?$' -and ($_.Candidate.MetadataAttempted -or $_.Digest)})){
        $minimumEstimate=if($n.Review){Get-AdaptiveReviewedContextBufferEstimate $n.Review $fp.MinimumContext}
        $required=if($minimumEstimate){[long]$n.SizeBytes+[long]$minimumEstimate.Bytes+[long](Get-AdaptivePolicy).ReserveRamBytes}
        [ordered]@{Name=$n.Name;Digest=$n.Digest;Weight=$n.Quantization;Status=$n.InitialStatus;ReviewStatus=$n.ReviewStatus;MetadataIssue=$n.Candidate.MetadataIssue;CapabilityEvidence=$n.Candidate.CapabilityEvidence
            Selection=$n.SelectionDecision;WeightDescriptors=$n.Candidate.ModelWeightDescriptors;MinimumEstimateBytes=$required;MinimumContextAdmitted=([bool]($minimumEstimate -and $required -le $hardware.RamBytes))}
    })
    $receipt.Admitted=@($receipt.Candidates|Where-Object {$_.Status -ceq 'PENDING' -and $_.Weight -ceq $fp.InitialWeight -and $_.MinimumContextAdmitted -and
        $_.Selection.Status -ceq 'SELECTION_CANDIDATE' -and $_.Selection.ActualDeveloper -ceq 'Alibaba / Qwen' -and $_.Selection.Confidence -cin @('PUBLISHER_DOCUMENTED_OLLAMA_DISTRIBUTION','FIRST_PARTY_CARD_RULE_AND_EXACT_WEIGHT')})
    if(!$receipt.Admitted.Count){$receipt.Status='NO_VERIFIED_QWEN_INITIAL_WEIGHT';throw 'CAT-09: no verified Qwen initial-weight candidate with minimum-context geometry; no inference attempted.'}
    # Export exactly the immutable inputs that passed the production gate.
    # The downstream job validates both hashes, source and review linkage,
    # then repeats its own hardware and full installed-artifact checks.
    $export=Join-Path $env:RUNNER_TEMP 'verified-source-inputs'
    $null=[IO.Directory]::CreateDirectory($export)
    [IO.File]::Copy($inputs.Catalog.Path,(Join-Path $export 'catalog.json'),$false)
    [IO.File]::Copy($inputs.Review.Path,(Join-Path $export 'review.json'),$false)
    if((Get-FileHash -LiteralPath (Join-Path $export 'catalog.json') -Algorithm SHA256).Hash -ine $inputs.Catalog.Sha256 -or
        (Get-FileHash -LiteralPath (Join-Path $export 'review.json') -Algorithm SHA256).Hash -ine $inputs.Review.Sha256){throw 'SOURCE: exported input identity changed.'}
    [ordered]@{Schema=1;Commit=$env:GITHUB_SHA;PolicySha256=$fp.PolicySha256;CatalogSha256=$inputs.Catalog.Sha256;ReviewSha256=$inputs.Review.Sha256}|ConvertTo-Json -Compress|Set-Content -LiteralPath (Join-Path $export 'identity.json') -Encoding utf8
    $receipt.Status='SOURCE_ADMISSION_PASSED_NOT_MEASURED'
    Write-Host ("[SOURCE] Verified Qwen admission: {0}; runtime qualification remains mandatory." -f $receipt.Admitted.Count)
}catch{
    if($receipt.Status -ceq 'STARTED'){$receipt.Status='SOURCE_PREFLIGHT_FAILED'}
    $receipt.Error=$_.Exception.Message
    throw
}finally{
    $receipt|ConvertTo-Json -Depth 32|Set-Content -LiteralPath $receiptPath -Encoding utf8
}
