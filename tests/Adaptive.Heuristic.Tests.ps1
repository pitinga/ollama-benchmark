#requires -Version 7.2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../adaptive/Heuristic.ps1')
$cases=@(Get-AdaptiveReviewCases)
if ($cases.Count -ne 14 -or @($cases.Id|Sort-Object -Unique).Count -ne 14) {throw 'Expected all 14 unique original fixtures.'}
$legacy=Get-Content -LiteralPath (Join-Path $PSScriptRoot '../Ollama-Benchmark.ps1') -Raw
$extracted=Get-Content -LiteralPath (Join-Path $PSScriptRoot '../adaptive/Heuristic.ps1') -Raw
$fixture=$legacy.Substring($legacy.IndexOf('$script:cases = @('),$legacy.IndexOf("`nfunction Get-QualityResult")-$legacy.IndexOf('$script:cases = @('))
if (!$extracted.Contains($fixture.Replace('$script:cases = @(','@('))) {throw 'Original fixture text changed.'}
$case=$cases|Where-Object Id -eq 'powershell'
$answer='{"issues":["one"],"patch":"$out = Join-Path $PSScriptRoot ''output''","tests":["one"]}'
$result=Get-AdaptiveReviewEvidence $case $answer
if (!$result.JsonFormatOk -or $result.PowerShellParseErrors -ne 0 -or $result.Matched -lt 1) {throw 'Valid review not scored.'}
$invalid=Get-AdaptiveReviewEvidence $case '{"issues":[],"patch":"if (","tests":[]}'
if ($invalid.PowerShellParseErrors -lt 1) {throw 'Parser failure not detected.'}
Write-Host 'Original heuristic fixtures and lexical evaluator verified.'
