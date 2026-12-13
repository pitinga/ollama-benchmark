#requires -Version 7.2
# Presentation only: no storage, measurement, admission or evidence mutation.
function ConvertTo-AdaptiveReportCell {
    param($Value)
    if ($null -eq $Value) {return '-'}
    ([string]$Value).Replace('\','\\').Replace('|','\|').Replace([char]13,' ').Replace([char]10,' ').Replace('<','&lt;').Replace('>','&gt;')
}
function ConvertTo-AdaptiveReportMarkdown {
    param([Parameter(Mandatory)]$Report)
    $lines=[Collections.Generic.List[string]]::new()
    $lines.Add('# Ollama Benchmark V3.8')
    $lines.Add('')
    $lines.Add("Coverage: $($report.Coverage). Stage: $($report.EvaluationStage). Stage traversal: $($report.TraversalFinished). Screening complete: $($report.ScreeningCompleted). Full performance complete: $($report.PerformanceCompleted). Global catalog completeness is not asserted.")
    $lines.Add("Candidates: $($report.StatusCounts.Total); measured: $($report.StatusCounts.Measured); quality eligible: $($report.StatusCounts.Qualified); pending: $($report.StatusCounts.PendingQueue); blocked: $($report.StatusCounts.Blocked).")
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
    $lines.Add('| Model | Context | Outcome | Generation t/s (min) | Prompt t/s | TTFT s | Min free RAM GiB | GPU layers | Threads | Batch | Draft tokens |')
    $lines.Add('|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|')
    foreach ($row in $report.Models) {foreach ($rung in $row.Rungs) {
        $values=@($row.Model,$rung.Context,$rung.Outcome,$rung.GenerationTokSec,$rung.PromptTokSec,$rung.TTFTSec,$rung.FreeRamGiB,$rung.GpuLayers,$rung.Threads,$rung.Batch,$rung.DraftEffective)
        $lines.Add('| '+(($values|ForEach-Object {ConvertTo-AdaptiveReportCell $_}) -join ' | ')+' |')
    }}
    $lines.Add('')
    $lines.Add('## Speculative decoding trials')
    $lines.Add('| Model | Context | Draft tokens | Baseline probe | Status | Generation t/s (min) | Drafted | Accepted |')
    $lines.Add('|---|---:|---:|---|---|---:|---:|---:|')
    foreach($modelRow in $report.Models){foreach($contextRow in $modelRow.Rungs){foreach($draftTrial in @($contextRow.SpeculativeTrials)){
        if(!$draftTrial){continue}
        $values=@($modelRow.Model,$contextRow.Context,$draftTrial.DraftTokens,$draftTrial.Reference,$draftTrial.Status,$draftTrial.MinimumRate,$draftTrial.DraftGenerated,$draftTrial.DraftAccepted)
        $lines.Add('| '+(($values|ForEach-Object {ConvertTo-AdaptiveReportCell $_}) -join ' | ')+' |')
    }}}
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
    $lines -join [Environment]::NewLine
}
