#requires -Version 7.2
# Production adapter: verified branches, exact profile receipts, functional
# finalists. Unknown comparison identities never inherit a cut.
function Get-AdaptiveFrontierQueueVariants {
    param([object[]]$Nodes)
    $fp=Get-AdaptiveFrontierPolicy
    $entries=@(foreach($n in @($Nodes|Where-Object {$_.InitialStatus -cin @('PENDING','WAITING_Q4_EVIDENCE')})){
        if($n.Quantization -cnotin $fp.Weights){$n.Status='FRONTIER_WEIGHT_NOT_SELECTED';continue}
        if($n.Review.ExternalDraft -or $n.Candidate.DraftConfig -or !$n.ParametersB -or $n.ParametersB -le 0){$n.Status='FRONTIER_UNSUPPORTED_COMPARISON';continue}
        $branch=Get-AdaptivePrivateReviewedBranch $n
        $identity=if($branch){$branch.Identity}else{Get-AdaptiveFirstPartyComparableIdentity $n.Candidate $n.Review $n.SelectionDecision}
        $key=Get-AdaptiveFrontierComparisonKey $identity
        [ordered]@{Node=$n;Key=$key;Pair=(Get-AdaptiveReviewedPairKey $n)}
    })
    foreach($entry in $entries){
        if(!$entry.Key -and $entry.Pair){
            $anchors=@($entries|Where-Object {$_.Pair -ceq $entry.Pair -and $_.Key}|ForEach-Object {$_.Key}|Sort-Object -Unique)
            if($anchors.Count -eq 1){$entry.Key=$anchors[0]}
            elseif(!$anchors.Count){$entry.Key="pair-$($entry.Pair)"}
        }
    }
    $groups=@{};$byDigest=@{}
    foreach($entry in $entries){
        $n=$entry.Node;$byDigest[$n.Digest]=$n
        $key=if($entry.Key){$entry.Key}else{"singleton-$($n.Digest)"}
        if(!$groups.ContainsKey($key)){$groups[$key]=[Collections.Generic.List[object]]::new()}
        $groups[$key].Add([ordered]@{BranchKey=$key;BranchVerified=$true;SizeKey=([double]$n.ParametersB).ToString('R',[cultureinfo]::InvariantCulture)
            ParametersB=[double]$n.ParametersB;Name=$n.Name;Digest=$n.Digest;Quantization=$n.Quantization;Family=$n.Family
            Preferred=($n.SelectionDecision.ActualDeveloper -ceq 'Alibaba / Qwen' -and $n.SelectionDecision.Confidence -cne 'TEMPORARY_NAME_ONLY_NOT_WEIGHT_PROOF')})
    }
    foreach($key in @($groups.Keys|Sort-Object)){
        $members=$groups[$key].ToArray()
        if(@($members|Group-Object -Property {"$($_.SizeKey)/$($_.Quantization)"}|Where-Object Count -gt 1).Count){
            foreach($v in $members){$byDigest[$v.Digest].Status='FRONTIER_PAIR_AMBIGUOUS'}
            continue
        }
        [ordered]@{Key=$key;Variants=$members;Attempted=(@($members|Where-Object {$byDigest[$_.Digest].EverAttempted}).Count -gt 0);Preferred=(@($members|Where-Object {$_.Preferred -and $_.Quantization -ceq $fp.InitialWeight}).Count -gt 0)
            HasQ2=(@($members|Where-Object Quantization -ceq $fp.InitialWeight).Count -gt 0)
            MinimumInitialParametersB=($members|Where-Object Quantization -ceq $fp.InitialWeight|Measure-Object ParametersB -Minimum).Minimum}
    }
}

function Get-AdaptiveFrontierFamilyRanking {
    param([object[]]$Rows)
    $groups=@{}
    foreach($r in $Rows){
        $f=$r.Quality.Functional
        if(!$r.Quality.FunctionalComplete -or !$f.Complete -or !$f.BundleSha256 -or !$f.Profile){continue}
        $s=@($f.Suites|Sort-Object Suite)
        if(!$s.Count -or @($s|Where-Object {$_.Scheduled -le 0 -or $_.Attempted -ne $_.Scheduled -or $_.Passed -lt 0 -or $_.Passed -gt $_.Scheduled}).Count){continue}
        $key=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @($r.Family,$f.BundleSha256,$f.Profile,@($s|ForEach-Object {"$($_.Suite):$($_.Scheduled)"})))
        if(!$groups.ContainsKey($key)){$groups[$key]=[Collections.Generic.List[object]]::new()}
        $total=($s|ForEach-Object {$_.Scheduled}|Measure-Object -Sum).Sum;$passed=($s|ForEach-Object {$_.Passed}|Measure-Object -Sum).Sum
        $groups[$key].Add([ordered]@{Family=$r.Family;Name=$r.Name;Digest=$r.Digest;Cache=$r.Cache;Context=$r.Context
            Quantization=$r.Quantization;Passed=$passed;Scheduled=$total;ScorePct=[math]::Round(100.0*$passed/$total,4)
            Cohort=$key;BundleSha256=$f.BundleSha256;Profile=$f.Profile})
    }
    foreach($key in @($groups.Keys|Sort-Object)){
        $ranked=@($groups[$key].ToArray()|Sort-Object @{Expression={$_.ScorePct};Descending=$true},@{Expression={$_.Name}},@{Expression={$_.Cache}})
        [ordered]@{Family=$ranked[0].Family;Cohort=$key;Scope='MEASURED_COMPLETE_COHORT_ONLY';Winners=@($ranked|Where-Object ScorePct -eq $ranked[0].ScorePct);Candidates=$ranked}
    }
}
# Persist only terminal A receipts from independently comparable branches.
# Reopen exact original evidence on reuse; a locator is never a score.
function Save-AdaptiveFrontierHistoryCut {
    param([string]$Root,[string]$Scope,[string]$QueueIdentity,$Variant,$Reference)
    if($Variant.BranchKey -cnotmatch '^[a-f0-9]{64}$'){return}
    $receipt=Get-AdaptiveFrontierReceipt $Root $QueueIdentity $Variant $Reference 'A'
    if(!$receipt -or !$receipt.Terminal -or $receipt.Decision.StatusMinimum -cne 'BELOW_FLOOR'){return}
    $record=[ordered]@{Schema=1;Method='FRONTIER_A_HISTORY_V1';Scope=$Scope;Queue=$QueueIdentity
        BranchKey=$Variant.BranchKey;Name=$Variant.Name;Digest=$Variant.Digest;ParametersB=$Variant.ParametersB;Reference=$Reference}
    $bytes=Get-AdaptiveJsonBytes $record
    $sha=Get-AdaptiveSha256 $bytes
    $dir=Get-AdaptivePrivateBranchHistoryDirectory $Root $Scope $Variant.BranchKey
    $null=[IO.Directory]::CreateDirectory($dir)
    $path=Assert-AdaptiveStagePath (Join-Path $dir "$sha.json") -MayNotExist
    if(![IO.File]::Exists($path)){
        if([IO.DriveInfo]::new([IO.Path]::GetPathRoot($path)).AvailableFreeSpace-$bytes.Length -lt (Get-AdaptivePolicy).ReportDiskReserveBytes){return}
        Write-AdaptiveAtomicBytes $path $bytes
    }
    $null=Read-AdaptivePrivateBranchHistoryJson $path $sha
}
function Get-AdaptiveFrontierHistoricalCut {
    param([string]$Root,[string]$Scope,[string]$BranchKey,[string]$QueueIdentity,[datetime]$Deadline)
    if($BranchKey -cnotmatch '^[a-f0-9]{64}$'){return}
    $dir=Get-AdaptivePrivateBranchHistoryDirectory $Root $Scope $BranchKey
    if(![IO.Directory]::Exists($dir)){return}
    # Keep only the best fully revalidated locator. Large histories no
    # longer disable pruning; the existing deadline remains the work bound.
    $bestCut=$null
    foreach($historyPath in [IO.Directory]::EnumerateFiles($dir,'*.json')){
        if($Deadline -le [datetime]::UtcNow.AddSeconds(90)){break}
        $file=Get-Item -LiteralPath $historyPath -ErrorAction SilentlyContinue
        if(!$file -or $file.BaseName -cnotmatch '^[a-f0-9]{64}$'){continue}
        try{
            $record=Read-AdaptivePrivateBranchHistoryJson $file.FullName $file.BaseName
            if($record.Schema -ne 1 -or $record.Method -cne 'FRONTIER_A_HISTORY_V1' -or
                $record.Scope -cne $Scope -or $record.BranchKey -cne $BranchKey -or
                $record.Queue -cnotmatch '^[a-f0-9]{64}$' -or $record.Queue -ceq $QueueIdentity){continue}
            $identity=Read-AdaptivePrivateBranchHistoryJson (Join-Path $Root "private-queues/$($record.Queue)/identity.json") $record.Queue
            if((Get-AdaptivePrivateBranchHistoryScope $identity) -cne $Scope){continue}
            $catalog=Read-AdaptiveRemoteCatalog (Assert-AdaptiveStagePath (Join-Path $Root "catalogs/$($identity.CatalogSha256).json")) $identity.CatalogSha256 $identity.OllamaVersion
            $review=Read-AdaptivePrivateBranchHistoryJson (Join-Path $Root "automatic-reviews/$($identity.ReviewSha256).json") $identity.ReviewSha256
            if($review.CatalogSha256 -cne $identity.CatalogSha256){continue}
            $oldNodes=New-AdaptivePrivateQueue $catalog $review
            $oldBranches=@(Get-AdaptiveFrontierQueueVariants $oldNodes|Where-Object Key -ceq $BranchKey)
            if($oldBranches.Count -ne 1){continue}
            $oldVariants=@($oldBranches[0].Variants|Where-Object {$_.Name -ceq $record.Name -and $_.Digest -ceq $record.Digest -and $_.ParametersB -eq $record.ParametersB})
            if($oldVariants.Count -ne 1){continue}
            $variant=$oldVariants[0]
            $receipt=Get-AdaptiveFrontierReceipt $Root $record.Queue $variant $record.Reference 'A'
            if(!$receipt -or !$receipt.Terminal -or $receipt.Decision.StatusMinimum -cne 'BELOW_FLOOR'){continue}
            $pilot=Read-AdaptivePrivateBranchHistoryJson (Join-Path $Root "$($record.Reference.Campaign)/identity.json") $record.Reference.Campaign
            if($pilot.OllamaVersion -cne $identity.OllamaVersion -or
                $pilot.RuntimeProfile.ExecutableSha256 -cne $identity.ExecutableSha256 -or
                (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $pilot.Hardware)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $identity.Hardware)) -or
                (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $pilot.Workload)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $identity.Workload))){continue}
            $validatedCut=[ordered]@{BranchKey=$BranchKey;ParametersB=$variant.ParametersB;Digest=$variant.Digest
                Receipt=$receipt.EvidenceSha256;Queue=$record.Queue;HistorySha256=$file.BaseName}
            if ($null -eq $bestCut) {$bestCut=$validatedCut}
            else {$bestCut=@($bestCut,$validatedCut)|Sort-Object ParametersB,Digest,Queue|Select-Object -First 1}
        }catch{
            Write-AdaptiveOperationalEvent 'FRONTIER_HISTORY_INVALID' @{EvidenceSha256=$file.BaseName;ErrorSha256=(Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($_.Exception.Message)))}
        }
    }
    $bestCut
}
# Report batch evidence separately from global catalog completeness.
function Get-AdaptiveFrontierBatchProgress {
    param([object[]]$PlannedBranches=@(),[object[]]$BranchStates=@(),[object[]]$QualityRows=@(),[object[]]$Nodes=@())
    $planned=@($PlannedBranches|ForEach-Object {$_.Key})
    $states=@($BranchStates|ForEach-Object {$_.BranchKey})
    $blocked=@($Nodes|Where-Object {$_.InitialStatus -cin @('PENDING','WAITING_Q4_EVIDENCE') -and $_.Status -cin @('FRONTIER_PAIR_AMBIGUOUS','FRONTIER_UNSUPPORTED_COMPARISON')})
    $matching=($planned.Count -gt 0 -and $states.Count -eq $planned.Count -and
        @($planned|Sort-Object -Unique).Count -eq $planned.Count -and @($states|Sort-Object -Unique).Count -eq $states.Count -and
        !@($planned|Where-Object {$_ -cnotin $states}).Count)
    $performanceComplete=($matching -and !$blocked.Count -and !@($BranchStates|Where-Object {$_.Completed -ne $true -or @($_.Unresolved).Count -gt 0}).Count)
    $finalists=@(foreach($branchResult in $BranchStates){foreach($finalist in @($branchResult.Finalists)){if($finalist){$finalist}}})
    $completeFinalists=0
    foreach($finalist in $finalists){
        $qualityMatches=@($QualityRows|Where-Object {$_.Digest -ceq $finalist.Digest -and $_.Cache -ceq $finalist.Cache -and
            $_.Context -eq $finalist.Context -and $_.Receipt -ceq $finalist.Receipt})
        if($qualityMatches.Count -eq 1 -and $qualityMatches[0].Quality.FunctionalComplete -eq $true -and
            $qualityMatches[0].Quality.Functional.Complete -eq $true -and $qualityMatches[0].Quality.Retrieval.Status -cin @('PASSED','FAILED')){$completeFinalists++}
    }
    $qualityComplete=($performanceComplete -and $finalists.Count -gt 0 -and $completeFinalists -eq $finalists.Count)
    [ordered]@{Scope='PLANNED_REVIEWED_FRONTIER_BATCH';PlannedBranches=$planned.Count;ObservedBranches=$states.Count;BlockedComparisons=$blocked.Count
        BatchPerformanceComplete=[bool]$performanceComplete;Finalists=$finalists.Count;CompletedFinalists=$completeFinalists;BatchQualityComplete=[bool]$qualityComplete
        BatchQualityStatus=if(!$performanceComplete){'PERFORMANCE_PENDING'}elseif(!$finalists.Count){'NO_QUALIFIED_FINALIST'}elseif($qualityComplete){'COMPLETE'}else{'QUALITY_PENDING'}
        GlobalCoverageComplete=$false;GlobalCoverageStatus='NOT_ATTESTED_PARTIAL_CATALOG'}
}

function Invoke-AdaptiveFrontierQueue {
    param([string]$Root,[string]$QueueIdentity,[object[]]$Nodes,[datetime]$DeadlineUtc,
        [scriptblock]$PrepareProfile,[scriptblock]$ExecuteProfile,[scriptblock]$PersistQueue,[scriptblock]$ExecuteQuality,
        [scriptblock]$ResolveQ5,$QueueIdentityRecord)
    $frontierQueuePolicy=Get-AdaptiveFrontierPolicy
    $historyScope=$null
    if($QueueIdentityRecord){
        if((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $QueueIdentityRecord)) -cne $QueueIdentity){throw 'FRONTIER: history queue identity mismatch.'}
        $historyScope=Get-AdaptivePrivateBranchHistoryScope $QueueIdentityRecord
        if(!$historyScope){throw 'FRONTIER: invalid history scope.'}
        foreach($n in @($Nodes|Where-Object {$_.InitialStatus -cin @('PENDING','WAITING_Q4_EVIDENCE')})){
            if($n.EverAttempted){Save-AdaptivePrivateBranchAttempt $Root $historyScope $n.Digest $QueueIdentity}
            if(Test-AdaptivePrivatePriorBranchAttempt $Root $historyScope $n.Digest){$n.EverAttempted=$true}
        }
    }
    $frontierBranches=@(Get-AdaptiveFrontierQueueVariants $Nodes|Sort-Object @{Expression={$_.HasQ2};Descending=$true},@{Expression={$_.Preferred};Descending=$true},@{Expression={$_.Attempted}},@{Expression={$_.MinimumInitialParametersB}},@{Expression={$_.Key}})
    $frontierStates=[ordered]@{};$frontierQuality=[Collections.Generic.List[object]]::new();$byDigest=@{}
    foreach($n in @($Nodes|Where-Object {$_.InitialStatus -cin @('PENDING','WAITING_Q4_EVIDENCE')})){$byDigest[$n.Digest]=$n}
    $flushFrontier={
        $progress=Get-AdaptiveFrontierBatchProgress $frontierBranches @($frontierStates.Values) $frontierQuality.ToArray() $Nodes
        & $PersistQueue $Nodes @($frontierStates.Values) $frontierQuality.ToArray() @(Get-AdaptiveFrontierFamilyRanking $frontierQuality.ToArray()) $progress
    }
    & $flushFrontier
    foreach($frontierBranch in $frontierBranches){
        if([datetime]::UtcNow.AddSeconds(90) -ge $DeadlineUtc){break}
        $measureFrontier={
            param($variant,$cache,$phase,[bool]$screen,$until)
            $n=$byDigest[$variant.Digest]
            $field=if($screen){'ScreeningProfiles'}else{'Profiles'}
            $old=@($n[$field]|Where-Object Cache -ceq $cache)
            if($old.Count -gt 1){throw 'FRONTIER: duplicate cache receipt.'}
            if($old.Count){
                $saved=Get-AdaptiveFrontierReceipt $Root $QueueIdentity $variant $old[0] $phase
                if($saved -and $saved.Terminal){return $saved}
            }
            if([datetime]::UtcNow.AddSeconds(90) -ge $until){return}
            if($n.Quantization -ceq 'Q5_K_M'){& $ResolveQ5 $Nodes}
            if($n.InitialStatus -ceq 'WAITING_Q4_EVIDENCE' -and !$n.Q5AuthorizationSha256){return}
            if($historyScope){Save-AdaptivePrivateBranchAttempt $Root $historyScope $n.Digest $QueueIdentity}
            $n.Attempted=$true;$n.EverAttempted=$true
            Write-Host "[FRONTIER $phase] $($n.Name) | $cache | $(if($screen){$frontierQueuePolicy.MinimumContext}else{"$($frontierQueuePolicy.MinimumContext) -> $($frontierQueuePolicy.TargetContext) if qualified"})"
            & $flushFrontier
            $ready=& $PrepareProfile $n $until
            if($ready.Status -cne 'READY'){
                $n.Status=$ready.Status;& $flushFrontier
                if($ready.Status -ceq 'HARDWARE_INELIGIBLE' -and $ready.RequiredRamBytes -gt $ready.TotalRamBytes -and $ready.TotalRamBytes -gt 0){
                    return [ordered]@{Digest=$variant.Digest;Cache=$cache;AdmissionStatus='RESOURCE_INELIGIBLE';RequiredRamBytes=$ready.RequiredRamBytes;TotalRamBytes=$ready.TotalRamBytes}
                }
                return
            }
            $out=& $ExecuteProfile $n $cache $until $screen
            if($out.Status -cne 'PERFORMANCE_RECORDED' -or !$out.Profile){$n.Status=$out.Status;& $flushFrontier;return}
            $receipt=Get-AdaptiveFrontierReceipt $Root $QueueIdentity $variant $out.Profile $phase
            $n[$field]=@($n[$field]|Where-Object Cache -cne $cache)+@($out.Profile)
            $n.Status=if($receipt -and $receipt.Terminal){'FRONTIER_PROFILE_RECORDED'}else{'FRONTIER_PROFILE_DEFERRED'}
            & $flushFrontier
            $receipt
        }
        $saveFrontier={
            param($branchState)
            $frontierStates[$branchState.BranchKey]=$branchState
            foreach($row in $branchState.PhaseA){
                foreach($v in @($frontierBranch.Variants|Where-Object SizeKey -ceq $row.SizeKey)){
                    $n=$byDigest[$v.Digest]
                    if($row.Status -ceq 'PRUNED_COMPARABLE_DESCENDANT' -and !$n.EverAttempted){$n.Status='FRONTIER_PRUNED_DESCENDANT'}
                    elseif($row.Status -ceq 'MISSING_Q2_K' -and !$n.EverAttempted){$n.Status='FRONTIER_MISSING_Q2_K'}
                    elseif($row.Status -ceq 'BELOW_FLOOR' -and $v.Digest -ceq $row.Digest){
                        $n.Status='FRONTIER_BELOW_FLOOR'
                        if($historyScope -and $DeadlineUtc -gt [datetime]::UtcNow.AddSeconds(90)){
                            $historyRefs=@($n.ScreeningProfiles|Where-Object {$_.SummarySha256 -ceq $row.Receipt})
                            if($historyRefs.Count -eq 1){Save-AdaptiveFrontierHistoryCut $Root $historyScope $QueueIdentity $v $historyRefs[0]}
                        }
                    }
                    elseif($row.Status -ceq 'NOT_QUALIFIED' -and $v.Digest -ceq $row.Digest){$n.Status='FRONTIER_CONTEXT_NOT_QUALIFIED'}
                }
            }
            & $flushFrontier
        }
        $attempted=@($frontierBranch.Variants|Where-Object {$byDigest[$_.Digest].EverAttempted}|ForEach-Object Digest)
        $historicalCut=if($historyScope){Get-AdaptiveFrontierHistoricalCut $Root $historyScope $frontierBranch.Key $QueueIdentity $DeadlineUtc}
        $state=Invoke-AdaptiveFrontierSearch $frontierBranch.Variants $measureFrontier $DeadlineUtc -Save $saveFrontier -PreviouslyAttemptedDigests $attempted -HistoricalCut $historicalCut
        if($state.Phase -cne 'C' -or !$state.Finalists.Count){continue}
        foreach($finalist in $state.Finalists){
            $n=$byDigest[$finalist.Digest]
            $ref=@($n.Profiles|Where-Object {$_.Cache -ceq $finalist.Cache -and $_.SummarySha256 -ceq $finalist.Receipt})
            if($ref.Count -ne 1){throw 'FRONTIER: finalist receipt not unique.'}
            $exact=Get-AdaptiveFrontierReceipt $Root $QueueIdentity $finalist $ref[0] 'B'
            if(!$exact -or $exact.Decision.LargestQualifiedContext -ne $finalist.Context){throw 'FRONTIER: finalist context mismatch.'}
            $finalistEvidence=[ordered]@{Cache=$finalist.Cache;Campaign=$ref[0].Campaign;SummarySha256=$ref[0].SummarySha256;Probe=$finalist.Probe}
            $quality=if(!$exact.Terminal){@{Status='FUNCTIONAL_DEFERRED_PERFORMANCE_INCOMPLETE';FunctionalComplete=$false}}
                elseif([datetime]::UtcNow.AddSeconds(90) -ge $DeadlineUtc){@{Status='FUNCTIONAL_TIME_DEFERRED';FunctionalComplete=$false}}
                else{& $ExecuteQuality $n $DeadlineUtc $finalistEvidence}
            $frontierQuality.Add([ordered]@{Family=$n.Family;Name=$n.Name;Digest=$n.Digest;Quantization=$n.Quantization
                Cache=$finalist.Cache;Context=$finalist.Context;Receipt=$finalist.Receipt;Quality=$quality})
            & $flushFrontier
        }
    }
    & $flushFrontier
}
