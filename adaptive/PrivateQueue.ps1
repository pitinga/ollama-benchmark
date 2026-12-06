#requires -Version 7.2
# Explicit reviewed-candidate queue. No automatic trust in discovered tags,
# no scoring of blocked candidates, no inference on the user's model store.
function New-AdaptivePrivateQueue {
    param([Parameter(Mandatory)]$Catalog,[Parameter(Mandatory)]$ReviewDocument)
    if ($ReviewDocument.Schema -ne 1 -or $ReviewDocument.Reviews -isnot [Collections.IList]) {throw 'QUEUE: invalid review document.'}
    $reviews=@{}
    foreach($review in $ReviewDocument.Reviews) {
        $digest=ConvertTo-AdaptiveDigest $review.ManifestDigest
        if (!$digest -or $reviews.ContainsKey($digest) -or $review.LocalUseApproved -isnot [bool] -or
            $review.GeometryVerified -isnot [bool] -or $review.Context -ne 2048 -or
            $review.ContextBufferBytes -isnot [ValueType] -or $review.ContextBufferBytes -is [bool] -or
            $review.ContextBufferBytes -le 0 -or $review.ContextBufferBytes -gt 10TB -or
            [math]::Floor([double]$review.ContextBufferBytes) -ne $review.ContextBufferBytes) {throw 'QUEUE: invalid or duplicate review.'}
        $reviews[$digest]=$review
    }
    $rows=[Collections.Generic.List[object]]::new()
    $names=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $digests=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $sorted=@($Catalog.Candidates|Sort-Object @{Expression={if($_.Tag -ceq 'latest'){1}else{0}}},{$_.Name})
    foreach($item in $sorted) {
        if ($item.Family -cnotmatch '^[a-z0-9][a-z0-9._-]*$' -or $item.Tag -cnotmatch '^[a-zA-Z0-9_][a-zA-Z0-9._-]*$' -or
            $item.Name -cne "$($item.Family):$($item.Tag)" -or !$names.Add($item.Name)) {throw 'QUEUE: invalid catalog name.'}
        $digest=ConvertTo-AdaptiveDigest $item.Digest
        $review=if($digest){$reviews[$digest]}else{$null}
        $status=[string]$item.Status
        if ($status -cnotin @('EXCLUDED_REMOTE','EXCLUDED_WEIGHT_QUANTIZATION','UNSUPPORTED_PROFILE','EXCLUDED_VERSION_REQUIREMENT')) {
            $status='REMOTE_METADATA_REQUIRED'
            if ($digest -and $item.Status -ceq 'REMOTE_REVIEW_REQUIRED' -and $item.Installed -eq $false -and
                $item.Locality -ceq 'REMOTE_LOCAL_WEIGHTS_VERIFIED' -and $item.TextGeneration -eq $true -and
                $item.ModelFormat -ceq 'gguf' -and $item.SizeBytes -gt 0 -and $item.Quantization -in (Get-AdaptivePolicy).AllowedWeightQuantizations) {
                $status='REMOTE_REVIEW_REQUIRED'
                $licenses=@($item.LicenseDigests|Sort-Object -Unique)
                $reviewLicenses=@($review.LicenseDigests|Sort-Object -Unique)
                if ($review -and $review.LocalUseApproved -eq $true -and $review.GeometryVerified -eq $true -and $licenses.Count -gt 0 -and
                    ($licenses -join ',') -ceq ($reviewLicenses -join ',') -and
                    @($licenses|Where-Object {$_ -cnotmatch '^[a-f0-9]{64}$'}).Count -eq 0) {
                    $status=if($item.Quantization -ieq 'Q5_K_M'){'WAITING_Q4_EVIDENCE'}else{'PENDING'}
                    if ($status -ceq 'PENDING' -and !$digests.Add($digest)) {$status='DUPLICATE_DIGEST'}
                }
            }
        }
        $rows.Add([ordered]@{Name=$item.Name;Family=$item.Family;Tag=$item.Tag;Digest=$digest;ParametersB=$item.ParametersB
            Quantization=$item.Quantization;SizeBytes=$item.SizeBytes;Status=$status;InitialStatus=$status;Profiles=@()
            Candidate=$item;Review=$review;Attempted=$false})
    }
    # Unknown review digests cannot silently authorize a future catalog.
    foreach($digest in $reviews.Keys){if (!@($rows|Where-Object {$_.Digest -ceq $digest}).Count){throw 'QUEUE: review digest absent from catalog.'}}
    return ,$rows.ToArray()
}
function Get-AdaptivePrivateQueueProfileEvidence {
    param([string]$Root,$Profile,[string]$Digest,[string]$QueueIdentity)
    if ($Profile.Cache -cnotin @('q8_0','q4_0') -or $Profile.Campaign -cnotmatch '^[a-f0-9]{64}$' -or
        $Profile.SummarySha256 -cnotmatch '^[a-f0-9]{64}$') {throw 'QUEUE: invalid profile reference.'}
    $directory=Join-Path $Root $Profile.Campaign
    $path=Assert-AdaptiveStagePath (Join-Path $directory 'performance-summary.json')
    $identityPath=Assert-AdaptiveStagePath (Join-Path $directory 'identity.json')
    if ((Get-FileHash -LiteralPath $identityPath -Algorithm SHA256).Hash -ine $Profile.Campaign -or
        (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $Profile.SummarySha256) {throw 'QUEUE: profile evidence changed.'}
    $identity=Read-AdaptiveStageJson $identityPath
    $data=Read-AdaptiveStageJson $path
    if ($QueueIdentity -cnotmatch '^[a-f0-9]{64}$' -or $identity.QueueIdentity -cne $QueueIdentity -or
        $identity.Protocol -cne '3.8' -or $identity.Mode -cne 'PRIVATE_STAGED_MODEL_PILOT' -or
        $identity.ManifestDigest -cne $Digest -or $identity.RuntimeProfile.RequestedKvCache -cne $Profile.Cache -or
        $data.Campaign -cne $Profile.Campaign -or $data.Coverage -cne 'SINGLE_PRIVATE_STAGED_MODEL_PILOT' -or
        @($data.Candidates).Count -ne 1 -or (ConvertTo-AdaptiveDigest $data.Candidates[0].Digest) -cne $Digest) {throw 'QUEUE: profile not bound to candidate.'}
    foreach($measurement in @($data.Qualifications|ForEach-Object {$_.Measurements}|Where-Object {$_.Status -ceq 'OK'})) {
        if ($measurement.EffectiveProfile.Status -cne 'VERIFIED' -or
            $measurement.EffectiveProfile.EffectiveKvCache -cne $Profile.Cache -or
            $measurement.EffectiveProfile.FlashAttention -ne $true) {throw 'QUEUE: measured cache/FA evidence mismatch.'}
    }
    $data
}
function Get-AdaptivePrivateQueueOutcome {
    param([string]$Root,$Node,[string]$QueueIdentity)
    $profiles=@($Node.Profiles)
    if (@($profiles|Group-Object Cache|Where-Object Count -gt 1).Count) {throw 'QUEUE: duplicate cache evidence.'}
    $evidence=@(foreach($profile in $profiles){Get-AdaptivePrivateQueueProfileEvidence $Root $profile $Node.Digest $QueueIdentity})
    if ($profiles.Count -ne 2) {return 'PROFILE_PENDING'}
    # Never label a model rejected on a single cache profile.
    $rejections=@(foreach($data in $evidence){Get-AdaptivePrivatePilotRejection $data $Node.Digest})
    if ($rejections.Count -eq 2) {return 'CONFIRMED_REJECTED'}
    if (@($evidence|Where-Object {$_.Completed -ne $true -or $_.TraversalFinished -ne $true}).Count) {return 'PERFORMANCE_DEFERRED'}
    if (@($evidence|ForEach-Object {$_.Qualifications}|Where-Object {$_.QualityEligible -eq $true}).Count) {return 'QUALITY_PENDING'}
    # Full performance alone is not full quality/comparison completion.
    'PERFORMANCE_RECORDED'
}
function Write-AdaptivePrivateQueueRejection {
    param([string]$Root,$Node,[string]$QueueIdentity)
    if ((Get-AdaptivePrivateQueueOutcome $Root $Node $QueueIdentity) -cne 'CONFIRMED_REJECTED') {throw 'QUEUE: incomplete rejection evidence.'}
    $directory=Assert-AdaptiveStagePath (Join-Path $Root 'download-staging/retention-decisions') -MayNotExist
    $null=[IO.Directory]::CreateDirectory($directory)
    $evidenceDir=Assert-AdaptiveStagePath (Join-Path $Root "private-queues/$QueueIdentity/rejections") -MayNotExist
    $null=[IO.Directory]::CreateDirectory($evidenceDir)
    $relative="private-queues/$QueueIdentity/rejections/$($Node.Digest).json"
    $evidencePath=Join-Path $Root $relative
    $evidenceBytes=Get-AdaptiveJsonBytes ([ordered]@{Schema=1;ManifestDigest=$Node.Digest;Profiles=$Node.Profiles;State='CONFIRMED_REJECTED'})
    $hash=Get-AdaptiveSha256 $evidenceBytes
    if (![IO.File]::Exists($evidencePath)){Write-AdaptiveAtomicBytes $evidencePath $evidenceBytes}
    if ((Get-FileHash -LiteralPath $evidencePath -Algorithm SHA256).Hash -ine $hash) {throw 'QUEUE: rejection evidence collision.'}
    $path=Join-Path $directory "$($Node.Digest).json"
    if ([IO.File]::Exists($path)) {
        $old=Get-AdaptiveStageRetentionDecision (Join-Path $Root 'download-staging') $Node.Digest
        if (!$old -or $old.Decision.State -cne 'REJECTED' -or $old.Decision.CheckpointSha256 -cne $hash) {throw 'QUEUE: existing retention decision requires review.'}
        return
    }
    Write-AdaptiveAtomicBytes $path (Get-AdaptiveJsonBytes ([ordered]@{Schema=1;ManifestDigest=$Node.Digest;Storage='PRIVATE_STAGING_ONLY'
        State='REJECTED';Protected=$false;PendingWork=$false;Resumable=$false;Noncompetitive=$true;LastUsedUtc=[datetime]::UtcNow.ToString('o')
        CheckpointPath=$relative;CheckpointSha256=$hash}))
}
function Invoke-AdaptivePrivateQueue {
    param([Parameter(Mandatory)]$Nodes,[Parameter(Mandatory)][datetime]$DeadlineUtc,
        [Parameter(Mandatory)][scriptblock]$Prepare,[Parameter(Mandatory)][scriptblock]$RunProfile,
        [Parameter(Mandatory)][scriptblock]$Save,[Parameter(Mandatory)][scriptblock]$Evaluate,
        [Parameter(Mandatory)][scriptblock]$Reject)
    # One attempt per candidate per invocation; resource deferrals remain
    # retryable on a later run. No global family pruning on tag metadata.
    $history=[Collections.Generic.List[string]]::new()
    & $Save $Nodes
    while($DeadlineUtc -gt [datetime]::UtcNow.AddSeconds(90)) {
        $eligible=@($Nodes|Where-Object {$_.Status -ceq 'PENDING' -and !$_.Attempted})
        $node=Get-AdaptiveNextCandidate $eligible $history.ToArray()
        if (!$node) {break}
        $node.Attempted=$true;$history.Add($node.Family)
        & $Save $Nodes
        $prepared=& $Prepare $node $DeadlineUtc
        if ($prepared.Status -cne 'READY') {$node.Status=$prepared.Status;& $Save $Nodes;continue}
        foreach($cache in @('q8_0','q4_0')) {
            if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(90)) {break}
            if (@($node.Profiles|Where-Object {$_.Cache -ceq $cache}).Count) {continue}
            $out=& $RunProfile $node $cache $DeadlineUtc
            if ($out.Status -cne 'PERFORMANCE_RECORDED') {$node.Status=$out.Status;break}
            if ($out.Profile.Cache -cne $cache) {throw 'QUEUE: profile result mismatch.'}
            $node.Profiles=@($node.Profiles)+@($out.Profile)
            & $Save $Nodes
        }
        if ($node.Status -ceq 'PENDING') {
            $node.Status=& $Evaluate $node
            # Save the decision before eviction; a failed eviction can be
            # recovered from the durable per-digest evidence.
            & $Save $Nodes
            if ($node.Status -ceq 'CONFIRMED_REJECTED') {& $Reject $node $DeadlineUtc}
        }
        & $Save $Nodes
    }
    & $Save $Nodes
}
