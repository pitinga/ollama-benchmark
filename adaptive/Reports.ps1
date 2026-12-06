#requires -Version 7.2
# Allowlisted report fields only. Never export prompts, answers, test contents,
# raw errors, process identities, paths, host hashes or private model names.
function Get-AdaptiveReportedNumber {
    param($Value,[switch]$Positive)
    if ($null -eq $Value -or $Value -is [string] -or $Value -is [bool]) {return $null}
    try {$number=[double]$Value}catch{return $null}
    if (![double]::IsFinite($number) -or $number -lt 0 -or ($Positive -and $number -le 0)) {return $null}
    [math]::Round($number,3)
}
function Get-AdaptiveFunctionalSummaries {
    param([Parameter(Mandatory)]$Store,[Parameter(Mandatory)]$Performance)
    $root=Join-Path $Store.Directory 'functional'
    if (![IO.Directory]::Exists($root)) {return}
    $admissions=@{}
    $deferredAdmissions=@{}
    foreach ($file in @(Get-ChildItem -LiteralPath $Store.Directory -File -Filter 'functional-admission-*.json')) {
        if ($file.Name -cnotmatch '^functional-admission-([a-f0-9]{64})\.json$') {continue}
        $hash=$Matches[1]
        if ((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -ine $hash) {throw 'REPORT: functional admission integrity mismatch.'}
        $ad=Get-Content -LiteralPath $file.FullName -Raw|ConvertFrom-Json -AsHashtable
        $matches=@($Performance.Qualifications|Where-Object {$_.Name -ceq $ad.qualification.Name -and $_.Digest -ceq $ad.qualification.Digest -and $_.QualityEligible -eq $true})
        if ($ad.protocol -cne '3.8' -or $ad.qualification.QualityContext -ne 16384) {throw 'REPORT: invalid functional admission.'}
        # During replay, prior functional artifacts can precede rehydration of
        # their corresponding performance qualification. Do not publish them
        # until the exact qualification has been restored and checked.
        if ($matches.Count -eq 0 -and !$Performance.TraversalFinished -and @($Performance.Candidates|Where-Object {$_.Name -ceq $ad.qualification.Name -and $_.Digest -ceq $ad.qualification.Digest}).Count -eq 1) {
            $deferredAdmissions[$hash]=$true
            continue
        }
        if ($matches.Count -ne 1) {throw 'REPORT: functional admission is not linked to this campaign.'}
        $expected=Get-AdaptiveFunctionalAdmission $matches[0] $ad.ollama
        if ((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $expected)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $ad))) {throw 'REPORT: qualification evidence changed.'}
        $admissions[$hash]=$ad
    }
    foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory|Sort-Object Name)) {
        if ($dir.Name -cnotmatch '^[a-f0-9]{64}$') {continue}
        $summary=Join-Path $dir.FullName 'summary.json'
        $manifest=Join-Path $dir.FullName 'manifest.json'
        if (![IO.File]::Exists($summary)) {continue}
        if (![IO.File]::Exists($manifest)) {throw 'REPORT: missing functional manifest.'}
        $data=Get-Content -LiteralPath $summary -Raw|ConvertFrom-Json -AsHashtable
        $meta=Get-Content -LiteralPath $manifest -Raw|ConvertFrom-Json -AsHashtable
        if ((Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $data.manifest)) -cne (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $meta))) {throw 'REPORT: functional summary manifest mismatch.'}
        if ($deferredAdmissions.ContainsKey([string]$meta.source.admission_sha256)) {continue}
        $ad=$admissions[[string]$meta.source.admission_sha256]
        if (!$ad -or $meta.protocol -cne 'functional-adaptive-v2' -or $meta.model -cne $ad.qualification.Name -or
            (ConvertTo-AdaptiveDigest $meta.digest) -cne (ConvertTo-AdaptiveDigest $ad.qualification.Digest) -or
            $meta.options.num_ctx -ne 16384 -or $meta.bundle_sha256 -cnotmatch '^[a-f0-9]{64}$') {throw 'REPORT: unlinked functional summary.'}
        $suites=@(foreach ($suite in @($data.results.Keys|Sort-Object)) {
            if ($suite -cnotmatch '^[a-z0-9-]{1,80}$') {throw 'REPORT: invalid suite name.'}
            $score=$data.results[$suite]
            $n=$score.scheduled;$attempted=$score.attempted;$passed=$score.passed
            if ($n -ne 15 -or $null -eq $attempted -or $null -eq $passed -or
                $attempted -lt 0 -or $attempted -gt $n -or $passed -lt 0 -or $passed -gt $attempted) {throw 'REPORT: invalid functional denominator.'}
            $lower=[double]$passed/$n;$upper=[double]($passed+$n-$attempted)/$n
            if ($null -ne $score.pass_at_1 -and ($attempted -ne $n -or [math]::Abs($score.pass_at_1-$lower) -gt 0.000001)) {throw 'REPORT: invalid incomplete score.'}
            [ordered]@{Suite=$suite;Scheduled=$n;Attempted=$attempted;Passed=$passed;Unexecuted=$n-$attempted
                Failed=$score.failed;Timeouts=$score.timeouts;InvalidOutput=$score.invalid_output
                Decision=$score.decision;PassAt1=if($attempted -eq $n){[math]::Round($lower,6)}else{$null}
                LowerBound=[math]::Round($lower,6);UpperBound=[math]::Round($upper,6)}
        })
        [ordered]@{Name=$meta.model;Digest=(ConvertTo-AdaptiveDigest $meta.digest);Run=$dir.Name
            BundleSha256=$meta.bundle_sha256;Context=16384;Suites=$suites}
    }
}
function New-AdaptiveReport {
    param([Parameter(Mandatory)]$Performance,$Heuristic,[object[]]$Functional=@(),
        [datetime]$DeadlineUtc=[datetime]::MinValue,[datetime]$SessionStartUtc=[datetime]::MinValue,[switch]$Sanitized)
    if ($Performance.Protocol -cne '3.8') {throw 'REPORT: incompatible performance protocol.'}
    if ($Heuristic -and ($Heuristic.Protocol -cne '3.8' -or $Heuristic.Campaign -cne $Performance.Campaign)) {throw 'REPORT: incompatible heuristic summary.'}
    $families=[ordered]@{}
    $rows=[Collections.Generic.List[object]]::new()
    $times=[Collections.Generic.List[double]]::new()
    $names=@{}
    $sorted=@($Performance.Candidates|Sort-Object Family,ParametersB,Name)
    for($i=0;$i -lt $sorted.Count;$i++) {$names[[string]$sorted[$i].Name]='model-{0:0000}' -f ($i+1)}
    foreach ($c in $sorted) {
        $family=[string]$c.Family
        if (!$family) {$family='unknown'}
        if (!$families.Contains($family)) {$families[$family]='family-{0:0000}' -f (1+$families.Count)}
        $name=if($Sanitized){$names[[string]$c.Name]}else{[string]$c.Name}
        $familyLabel=if($Sanitized){$families[$family]}else{$family}
        $match=@($Performance.Qualifications|Where-Object {$_.Name -ceq $c.Name -and $_.Digest -ceq $c.Digest})
        if ($match.Count -gt 1) {throw 'REPORT: duplicate qualification.'}
        $q=if($match.Count){$match[0]}else{$null}
        $rungs=@(foreach ($rung in @($q.ContextResults|Where-Object {$_})) {
            $m=@($q.Measurements|Where-Object {$_.Id -ceq $rung.BestSettings.Id -and $_.Context -eq $rung.Context})
            $valid=$m.Count -eq 1 -and $m[0].Status -ceq 'OK' -and $rung.Decision.RateEvidenceValid -eq $true
            [ordered]@{Context=$rung.Context;Outcome=$rung.Outcome;GenerationTokSec=if($valid){Get-AdaptiveReportedNumber $rung.Decision.MinimumRate -Positive}else{$null}
                PromptTokSec=if($valid){Get-AdaptiveReportedNumber $m[0].MedianPromptRate -Positive}else{$null}
                TTFTSec=if($valid){Get-AdaptiveReportedNumber $m[0].MedianTtftSec -Positive}else{$null}
                FreeRamGiB=if($valid -and $null -ne $m[0].MinFreeRamBytes){Get-AdaptiveReportedNumber ($m[0].MinFreeRamBytes/1GB)}else{$null}
                GpuLayers=if($valid){$rung.BestSettings.Gpu}else{$null};Threads=if($valid){$rung.BestSettings.Threads}else{$null}
                Batch=if($valid){$rung.BestSettings.Batch}else{$null};MMapRequested=if($valid){$rung.BestSettings.UseMMap}else{$null}
                MMapEffective=if($valid -and $m[0].EffectiveProfile.Status -ceq 'VERIFIED'){$m[0].EffectiveProfile.MMapEnabled}else{$null};Probes=$rung.ProbeCount}
        })
        $elapsed=$null
        if ($q -and $q.Measurements.Count) {
            $recorded=@($q.Measurements|Where-Object {$null -ne $_.ElapsedSec -and $_.ElapsedSec -gt 0})
            if ($recorded.Count -eq $q.Measurements.Count) {
                $elapsed=Get-AdaptiveReportedNumber (($recorded.ElapsedSec|Measure-Object -Sum).Sum)
                if ($elapsed -gt 0 -and !$c.DeferredProbes -and $c.StopReason -ne 'UNCONFIRMED' -and $c.Status -in @('QUALIFIED','PERFORMANCE_QUALIFIED','REDUCED_TUNING_EXHAUSTED','BELOW_PERFORMANCE_FLOOR')) {$times.Add($elapsed)}
            }
        }
        $heur=@($Heuristic.Models|Where-Object {$q.QualityEligible -eq $true -and $_.Name -ceq $c.Name -and $_.Digest -ceq $c.Digest})
        if ($heur.Count -gt 1) {throw 'REPORT: duplicate heuristic result.'}
        $heuristicScore=if($heur.Count -eq 1){[ordered]@{Type='HEURISTIC_LEXICAL_EVIDENCE';Scheduled=14;Attempted=$heur[0].Attempted;Valid=$heur[0].Valid
            EvidencePct=if($heur[0].Completed -eq $true -and $heur[0].Attempted -eq 14){Get-AdaptiveReportedNumber $heur[0].EvidencePct}else{$null}}}else{$null}
        $runs=@(foreach($f in @($Functional|Where-Object {$_.Name -ceq $c.Name -and (ConvertTo-AdaptiveDigest $_.Digest) -ceq (ConvertTo-AdaptiveDigest $c.Digest)})) {
            # Keep different dataset/image/runner manifests independent.
            [ordered]@{Run=$f.Run;BundleSha256=$f.BundleSha256;Context=$f.Context;Suites=$f.Suites}
        })
        $row=[ordered]@{Family=$familyLabel;Model=$name;ParametersB=Get-AdaptiveReportedNumber $c.ParametersB -Positive
            Quantization=if($c.Quantization -match '^[A-Za-z0-9_]{1,30}
            SizeGiB=if($c.SizeBytes -gt 0){Get-AdaptiveReportedNumber ($c.SizeBytes/1GB)}else{$null}
            Status=$c.Status;StopReason=$c.StopReason;PrunedBy=if($c.PrunedBy){if($Sanitized){$names[[string]$c.PrunedBy]}else{$c.PrunedBy}}else{$null}
            MaximumQualifiedContext=$q.MaximumQualifiedContext;QualityEligible=($q.QualityEligible -eq $true)
            Rungs=$rungs;DeferredProbes=$c.DeferredProbes;RecordedProbeElapsedSec=$elapsed;Heuristic=$heuristicScore;FunctionalRuns=$runs}
        $rows.Add($row)
    }
    $pending=@($rows|Where-Object Status -in @('PENDING','WAITING_Q4_EVIDENCE')).Count
    $blocked=@($rows|Where-Object {$_.Status -in @('METADATA_REQUIRED','REMOTE_METADATA_REQUIRED','REMOTE_REVIEW_REQUIRED','UNCONFIRMED','PROFILE_UNVERIFIED','RAM_ADMISSION_DEFERRED','DISK_ADMISSION_DEFERRED','DOWNLOAD_BUDGET_DEFERRED') -or $_.StopReason -eq 'UNCONFIRMED' -or $_.DeferredProbes -gt 0}).Count
    $range=$null
    if ($pending -eq 0) {$range=[ordered]@{LowerSec=0;UpperSec=0;MeasuredCandidates=$times.Count}}
    elseif ($times.Count -ge 2) {
        $range=[ordered]@{LowerSec=[math]::Round($pending*($times|Measure-Object -Minimum).Minimum);UpperSec=[math]::Round($pending*($times|Measure-Object -Maximum).Maximum);MeasuredCandidates=$times.Count}
    }
    [ordered]@{Protocol='3.8';Campaign=if($Sanitized){$null}else{$Performance.Campaign};Sanitized=[bool]$Sanitized
        Coverage=$Performance.Coverage;TraversalFinished=$Performance.TraversalFinished;PerformanceCompleted=$Performance.Completed
        GlobalCoverageComplete=$false;StatusCounts=[ordered]@{Total=$rows.Count;Measured=@($rows|Where-Object {@($_.Rungs|Where-Object {$null -ne $_.GenerationTokSec}).Count -gt 0}).Count
            Qualified=@($rows|Where-Object QualityEligible).Count;PendingQueue=$pending;Blocked=$blocked}
        Timing=[ordered]@{SessionElapsedSec=if($SessionStartUtc -ne [datetime]::MinValue){[math]::Round([math]::Max(0,([datetime]::UtcNow-$SessionStartUtc).TotalSeconds),1)}else{$null}
            SessionRemainingSec=if($DeadlineUtc -ne [datetime]::MinValue){[math]::Round([math]::Max(0,($DeadlineUtc-[datetime]::UtcNow).TotalSeconds),1)}else{$null}
            MeasuredProbeElapsedSec=if(@($rows|Where-Object {$null -ne $_.RecordedProbeElapsedSec}).Count){Get-AdaptiveReportedNumber (($rows.RecordedProbeElapsedSec|Measure-Object -Sum).Sum)}else{$null}
            RemainingPerformanceRange=$range;EstimateScope='PENDING_QUEUE_ONLY_EMPIRICAL_RANGE_NOT_A_DEADLINE; excludes blocked/unknown, discovery, downloads and quality'}
        Models=$rows.ToArray()}
}
function ConvertTo-AdaptiveReportCell {
    param($Value)
    if ($null -eq $Value) {return '-'}
    ([string]$Value).Replace('\','\\').Replace('|','\|').Replace([char]13,' ').Replace([char]10,' ').Replace('<','&lt;').Replace('>','&gt;')
}
function Write-AdaptiveCampaignReport {
    param([Parameter(Mandatory)]$Store,[Parameter(Mandatory)]$Performance,[datetime]$DeadlineUtc=[datetime]::MinValue,[datetime]$SessionStartUtc=[datetime]::MinValue,[switch]$ExportSanitized)
    if ($Performance.Campaign -cne $Store.IdentityHash) {throw 'REPORT: campaign mismatch.'}
    $heuristic=$null
    $hp=Join-Path $Store.Directory 'heuristic-summary.json'
    if ([IO.File]::Exists($hp)) {$heuristic=Get-Content -LiteralPath $hp -Raw|ConvertFrom-Json -AsHashtable}
    $functional=@(Get-AdaptiveFunctionalSummaries $Store $Performance)
    $modes=if($ExportSanitized){@($false,$true)}else{@($false)}
    foreach ($public in $modes) {
        $report=New-AdaptiveReport -Performance $Performance -Heuristic $heuristic -Functional $functional -DeadlineUtc $DeadlineUtc -SessionStartUtc $SessionStartUtc -Sanitized:$public
        $prefix=if($public){'public-summary'}else{'campaign-report'}
        Write-AdaptiveAtomicBytes (Join-Path $Store.Directory "$prefix.json") (Get-AdaptiveJsonBytes $report) -Replace
        $lines=[Collections.Generic.List[string]]::new()
        $lines.Add('# Ollama Benchmark V3.8')
        $lines.Add('')
        $lines.Add("Coverage: $($report.Coverage). Queue traversal: $($report.TraversalFinished). Performance complete: $($report.PerformanceCompleted). Global catalog completeness is not asserted.")
        $lines.Add("Candidates: $($report.StatusCounts.Total); measured: $($report.StatusCounts.Measured); 16K quality eligible: $($report.StatusCounts.Qualified); pending: $($report.StatusCounts.PendingQueue); blocked: $($report.StatusCounts.Blocked).")
        $lines.Add("Recorded probe seconds (including reused checkpoints): $(ConvertTo-AdaptiveReportCell $report.Timing.MeasuredProbeElapsedSec). Current session seconds: $(ConvertTo-AdaptiveReportCell $report.Timing.SessionElapsedSec); remaining session seconds: $(ConvertTo-AdaptiveReportCell $report.Timing.SessionRemainingSec).")
        $range=$report.Timing.RemainingPerformanceRange
        if ($null -ne $range) {$lines.Add("Empirical pending-queue range: $($range.LowerSec)-$($range.UpperSec) seconds; not a completion guarantee.")}
        else {$lines.Add('Empirical pending-queue range: insufficient comparable observations.')}
        $lines.Add('')
        $lines.Add('| Family | Model | Quant | Parameters B | Status | Max qualified ctx | Quality eligible | Heuristic evidence % |')
        $lines.Add('|---|---|---|---:|---|---:|---|---:|')
        foreach ($row in $report.Models) {
            $values=@($row.Family,$row.Model,$row.Quantization,$row.ParametersB,$row.Status,$row.MaximumQualifiedContext,$row.QualityEligible,$row.Heuristic.EvidencePct)
            $lines.Add('| '+(($values|ForEach-Object {ConvertTo-AdaptiveReportCell $_}) -join ' | ')+' |')
        }
        $lines.Add('')
        $lines.Add('## Measured context rungs')
        $lines.Add('| Model | Context | Outcome | Generation t/s (min) | Prompt t/s | TTFT s | Min free RAM GiB | GPU layers | Threads | Batch |')
        $lines.Add('|---|---:|---|---:|---:|---:|---:|---:|---:|---:|')
        foreach ($row in $report.Models) {foreach ($rung in $row.Rungs) {
            $values=@($row.Model,$rung.Context,$rung.Outcome,$rung.GenerationTokSec,$rung.PromptTokSec,$rung.TTFTSec,$rung.FreeRamGiB,$rung.GpuLayers,$rung.Threads,$rung.Batch)
            $lines.Add('| '+(($values|ForEach-Object {ConvertTo-AdaptiveReportCell $_}) -join ' | ')+' |')
        }}
        $lines.Add('')
        $lines.Add('## Functional cohorts (separate run manifests; no aggregate score)')
        $lines.Add('| Model | Run | Suite | Passed | Attempted | Scheduled | Pass@1 | Lower | Upper |')
        $lines.Add('|---|---|---|---:|---:|---:|---:|---:|---:|')
        foreach ($row in $report.Models) {foreach ($run in $row.FunctionalRuns) {foreach ($suite in $run.Suites) {
            $values=@($row.Model,$run.Run.Substring(0,12),$suite.Suite,$suite.Passed,$suite.Attempted,$suite.Scheduled,$suite.PassAt1,$suite.LowerBound,$suite.UpperBound)
            $lines.Add('| '+(($values|ForEach-Object {ConvertTo-AdaptiveReportCell $_}) -join ' | ')+' |')
        }}}
        $lines.Add('')
        $lines.Add('Unmeasured values are missing, never zero. Heuristic lexical evidence is not functional correctness. The empirical timing range covers only pending known performance candidates; unknown discovery and quality work are excluded.')
        Write-AdaptiveAtomicBytes (Join-Path $Store.Directory "$prefix.md") ([Text.UTF8Encoding]::new($false).GetBytes(($lines -join [Environment]::NewLine))) -Replace
    }
}
){$c.Quantization}else{$null}
            Architecture=if($c.Architecture -in @('llama','qwen2','qwen3','qwen3moe','qwen35','qwen35moe','gemma2','gemma3','mistral','phi3','phi4','granite')){$c.Architecture}else{$null}
            ExpertCount=$c.ExpertGeometry.ExpertCount;ExpertsUsed=$c.ExpertGeometry.ExpertsUsed
            AttentionBlocks=$c.HybridGeometry.AttentionBlocks;RecurrentBlocks=$c.HybridGeometry.RecurrentBlocks
            SizeGiB=if($c.SizeBytes -gt 0){Get-AdaptiveReportedNumber ($c.SizeBytes/1GB)}else{$null}
            Status=$c.Status;StopReason=$c.StopReason;PrunedBy=if($c.PrunedBy){if($Sanitized){$names[[string]$c.PrunedBy]}else{$c.PrunedBy}}else{$null}
            MaximumQualifiedContext=$q.MaximumQualifiedContext;QualityEligible=($q.QualityEligible -eq $true)
            Rungs=$rungs;DeferredProbes=$c.DeferredProbes;RecordedProbeElapsedSec=$elapsed;Heuristic=$heuristicScore;FunctionalRuns=$runs}
        $rows.Add($row)
    }
    $pending=@($rows|Where-Object Status -in @('PENDING','WAITING_Q4_EVIDENCE')).Count
    $blocked=@($rows|Where-Object {$_.Status -in @('METADATA_REQUIRED','REMOTE_METADATA_REQUIRED','REMOTE_REVIEW_REQUIRED','UNCONFIRMED','PROFILE_UNVERIFIED','RAM_ADMISSION_DEFERRED','DISK_ADMISSION_DEFERRED','DOWNLOAD_BUDGET_DEFERRED') -or $_.StopReason -eq 'UNCONFIRMED' -or $_.DeferredProbes -gt 0}).Count
    $range=$null
    if ($pending -eq 0) {$range=[ordered]@{LowerSec=0;UpperSec=0;MeasuredCandidates=$times.Count}}
    elseif ($times.Count -ge 2) {
        $range=[ordered]@{LowerSec=[math]::Round($pending*($times|Measure-Object -Minimum).Minimum);UpperSec=[math]::Round($pending*($times|Measure-Object -Maximum).Maximum);MeasuredCandidates=$times.Count}
    }
    [ordered]@{Protocol='3.8';Campaign=if($Sanitized){$null}else{$Performance.Campaign};Sanitized=[bool]$Sanitized
        Coverage=$Performance.Coverage;TraversalFinished=$Performance.TraversalFinished;PerformanceCompleted=$Performance.Completed
        GlobalCoverageComplete=$false;StatusCounts=[ordered]@{Total=$rows.Count;Measured=@($rows|Where-Object {@($_.Rungs|Where-Object {$null -ne $_.GenerationTokSec}).Count -gt 0}).Count
            Qualified=@($rows|Where-Object QualityEligible).Count;PendingQueue=$pending;Blocked=$blocked}
        Timing=[ordered]@{SessionElapsedSec=if($SessionStartUtc -ne [datetime]::MinValue){[math]::Round([math]::Max(0,([datetime]::UtcNow-$SessionStartUtc).TotalSeconds),1)}else{$null}
            SessionRemainingSec=if($DeadlineUtc -ne [datetime]::MinValue){[math]::Round([math]::Max(0,($DeadlineUtc-[datetime]::UtcNow).TotalSeconds),1)}else{$null}
            MeasuredProbeElapsedSec=if(@($rows|Where-Object {$null -ne $_.RecordedProbeElapsedSec}).Count){Get-AdaptiveReportedNumber (($rows.RecordedProbeElapsedSec|Measure-Object -Sum).Sum)}else{$null}
            RemainingPerformanceRange=$range;EstimateScope='PENDING_QUEUE_ONLY_EMPIRICAL_RANGE_NOT_A_DEADLINE; excludes blocked/unknown, discovery, downloads and quality'}
        Models=$rows.ToArray()}
}
function ConvertTo-AdaptiveReportCell {
    param($Value)
    if ($null -eq $Value) {return '-'}
    ([string]$Value).Replace('\','\\').Replace('|','\|').Replace([char]13,' ').Replace([char]10,' ').Replace('<','&lt;').Replace('>','&gt;')
}
function Write-AdaptiveCampaignReport {
    param([Parameter(Mandatory)]$Store,[Parameter(Mandatory)]$Performance,[datetime]$DeadlineUtc=[datetime]::MinValue,[datetime]$SessionStartUtc=[datetime]::MinValue,[switch]$ExportSanitized)
    if ($Performance.Campaign -cne $Store.IdentityHash) {throw 'REPORT: campaign mismatch.'}
    $heuristic=$null
    $hp=Join-Path $Store.Directory 'heuristic-summary.json'
    if ([IO.File]::Exists($hp)) {$heuristic=Get-Content -LiteralPath $hp -Raw|ConvertFrom-Json -AsHashtable}
    $functional=@(Get-AdaptiveFunctionalSummaries $Store $Performance)
    $modes=if($ExportSanitized){@($false,$true)}else{@($false)}
    foreach ($public in $modes) {
        $report=New-AdaptiveReport -Performance $Performance -Heuristic $heuristic -Functional $functional -DeadlineUtc $DeadlineUtc -SessionStartUtc $SessionStartUtc -Sanitized:$public
        $prefix=if($public){'public-summary'}else{'campaign-report'}
        Write-AdaptiveAtomicBytes (Join-Path $Store.Directory "$prefix.json") (Get-AdaptiveJsonBytes $report) -Replace
        $lines=[Collections.Generic.List[string]]::new()
        $lines.Add('# Ollama Benchmark V3.8')
        $lines.Add('')
        $lines.Add("Coverage: $($report.Coverage). Queue traversal: $($report.TraversalFinished). Performance complete: $($report.PerformanceCompleted). Global catalog completeness is not asserted.")
        $lines.Add("Candidates: $($report.StatusCounts.Total); measured: $($report.StatusCounts.Measured); 16K quality eligible: $($report.StatusCounts.Qualified); pending: $($report.StatusCounts.PendingQueue); blocked: $($report.StatusCounts.Blocked).")
        $lines.Add("Recorded probe seconds (including reused checkpoints): $(ConvertTo-AdaptiveReportCell $report.Timing.MeasuredProbeElapsedSec). Current session seconds: $(ConvertTo-AdaptiveReportCell $report.Timing.SessionElapsedSec); remaining session seconds: $(ConvertTo-AdaptiveReportCell $report.Timing.SessionRemainingSec).")
        $range=$report.Timing.RemainingPerformanceRange
        if ($null -ne $range) {$lines.Add("Empirical pending-queue range: $($range.LowerSec)-$($range.UpperSec) seconds; not a completion guarantee.")}
        else {$lines.Add('Empirical pending-queue range: insufficient comparable observations.')}
        $lines.Add('')
        $lines.Add('| Family | Model | Quant | Parameters B | Status | Max qualified ctx | Quality eligible | Heuristic evidence % |')
        $lines.Add('|---|---|---|---:|---|---:|---|---:|')
        foreach ($row in $report.Models) {
            $values=@($row.Family,$row.Model,$row.Quantization,$row.ParametersB,$row.Status,$row.MaximumQualifiedContext,$row.QualityEligible,$row.Heuristic.EvidencePct)
            $lines.Add('| '+(($values|ForEach-Object {ConvertTo-AdaptiveReportCell $_}) -join ' | ')+' |')
        }
        $lines.Add('')
        $lines.Add('## Measured context rungs')
        $lines.Add('| Model | Context | Outcome | Generation t/s (min) | Prompt t/s | TTFT s | Min free RAM GiB | GPU layers | Threads | Batch |')
        $lines.Add('|---|---:|---|---:|---:|---:|---:|---:|---:|---:|')
        foreach ($row in $report.Models) {foreach ($rung in $row.Rungs) {
            $values=@($row.Model,$rung.Context,$rung.Outcome,$rung.GenerationTokSec,$rung.PromptTokSec,$rung.TTFTSec,$rung.FreeRamGiB,$rung.GpuLayers,$rung.Threads,$rung.Batch)
            $lines.Add('| '+(($values|ForEach-Object {ConvertTo-AdaptiveReportCell $_}) -join ' | ')+' |')
        }}
        $lines.Add('')
        $lines.Add('## Functional cohorts (separate run manifests; no aggregate score)')
        $lines.Add('| Model | Run | Suite | Passed | Attempted | Scheduled | Pass@1 | Lower | Upper |')
        $lines.Add('|---|---|---|---:|---:|---:|---:|---:|---:|')
        foreach ($row in $report.Models) {foreach ($run in $row.FunctionalRuns) {foreach ($suite in $run.Suites) {
            $values=@($row.Model,$run.Run.Substring(0,12),$suite.Suite,$suite.Passed,$suite.Attempted,$suite.Scheduled,$suite.PassAt1,$suite.LowerBound,$suite.UpperBound)
            $lines.Add('| '+(($values|ForEach-Object {ConvertTo-AdaptiveReportCell $_}) -join ' | ')+' |')
        }}}
        $lines.Add('')
        $lines.Add('Unmeasured values are missing, never zero. Heuristic lexical evidence is not functional correctness. The empirical timing range covers only pending known performance candidates; unknown discovery and quality work are excluded.')
        Write-AdaptiveAtomicBytes (Join-Path $Store.Directory "$prefix.md") ([Text.UTF8Encoding]::new($false).GetBytes(($lines -join [Environment]::NewLine))) -Replace
    }
}
