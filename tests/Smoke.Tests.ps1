#requires -Version 7.2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../Ollama-Benchmark.ps1')
function Assert-That([bool]$Condition,[string]$Message) {
    if (!$Condition) {throw "Assertion failed: $Message"}
    Write-Host "PASS: $Message" -ForegroundColor Green
}
function Assert-Fails([scriptblock]$Action,[string]$Pattern) {
    $caught=$null
    try { $null=& $Action } catch { $caught=$_.Exception.Message }
    Assert-That ($null -ne $caught -and $caught -match $Pattern) "Expected failure: $Pattern (actual: $caught)"
}
# Deterministic resource probes: real Windows resource counters are checked separately.
function Get-FreeRamGiB { 12.0 }
function Get-DiskFreeGiB([string]$Path) { 100.0 }
function Measure-Ram([switch]$Force,[switch]$Guard) {
    $script:minimumRam=[math]::Min($script:minimumRam,(Get-FreeRamGiB))
    if ($Guard -and (Get-FreeRamGiB) -lt $AbortFreeRamGiB) { $script:peakPressure=$true;throw 'RAM_HARD: simulated pressure' }
}
$script:root=Join-Path ([IO.Path]::GetTempPath()) ('ollama-test-'+[guid]::NewGuid())
$null=New-Item -ItemType Directory -Path $script:root
foreach ($d in @('records','models','recommended','in-progress')) { $null=New-Item -ItemType Directory -Path (Join-Path $script:root $d) }
$ready=Join-Path $script:root 'port.txt'
$proc=$null
try {
    $mock=Join-Path $PSScriptRoot 'mock_ollama.py'
    $proc=Start-Process -FilePath python -ArgumentList @(('"{0}"' -f $mock),('"{0}"' -f $ready)) -PassThru -NoNewWindow
    for ($i=0;$i -lt 100 -and !(Test-Path $ready);$i++) {if ($proc.HasExited) {throw 'Mock server exited'};Start-Sleep -Milliseconds 100}
    if (!(Test-Path $ready)) {throw 'Mock server startup timed out'}
    $base='http://127.0.0.1:'+(Get-Content $ready -Raw).Trim()
    $script:models=[ordered]@{'mock:3b'=2.0}
    $script:state=[ordered]@{ChargedDownloads=@();DownloadBudgetUsed=0.0}
    $script:Model='mock:3b'
    Assert-That ((Invoke-Api '/api/version').version -eq 'mock-1') 'API version and loopback'
    Assert-That (Prepare-Model 'mock:3b') 'Prepare installed model'
    Assert-That ($script:metadata['mock:3b'].Blocks -eq 32) 'Architecture block count'
    Assert-That ($script:metadata['mock:3b'].GpuLayers.Count -eq 9) 'Nine placement choices'
    Assert-That ((Get-Options -1 0 8192 64).ContainsKey('num_thread') -eq $false) 'Auto threads omitted'
    Assert-That ((Get-Options 16 8 8192 64).num_thread -eq 8) 'Explicit threads'
    Assert-That ((Get-Median @(4,2,1,3)) -eq 2.5) 'Median'
    Assert-That ((Get-Rate 100 1000000000) -eq 100) 'Token rate'
    Assert-That ($script:cases.Count -eq 14) 'Fourteen code-review fixtures'
    $jobs=@(New-Job 'review-1k' 'Performance' 1000 96)
    $row=Test-Run 'Pilot' -1 8 8192 'smoke' $jobs
    Assert-That ($row.Status -eq 'OK') "Successful configuration ($($row.Error))"
    Assert-That ($row.GpuPct -eq 100 -and $row.ActualContext -eq 8192) 'Runtime GPU placement and context'
    Assert-That ($row.Samples[0].PromptTokens -eq 1000 -and $row.Samples[0].OutputTokens -eq 96) 'Metrics from streamed response'
    Assert-That (@(Get-Running).Count -eq 0) 'Successful unload'
    $n=(Invoke-Api '/calls').calls
    $again=Test-Run 'Pilot' -1 8 8192 'smoke' $jobs
    Assert-That ($again.Key -eq $row.Key -and (Invoke-Api '/calls').calls -eq $n) 'Checkpoint skips completed configuration'
    Assert-That (Test-Path (Join-Path (Join-Path $script:root 'records') "$($row.Key).json")) 'Atomic record persisted'
    Assert-That (!(Test-Path (Join-Path (Join-Path $script:root 'in-progress') "$($row.Key).json"))) 'Partial record removed after commit'
    $script:records.Clear();$script:recordKeys.Clear()
    foreach ($f in Get-ChildItem (Join-Path $script:root 'records') -Filter '*.json') {
        $record=Get-Content $f.FullName -Raw|ConvertFrom-Json
        $script:recordKeys[$record.Key]=$record;$script:records.Add($record)
    }
    $again=Test-Run 'Pilot' -1 8 8192 'smoke' $jobs
    Assert-That ($again.Key -eq $row.Key -and (Invoke-Api '/calls').calls -eq $n) 'Checkpoint reload after restart'
    Save-Reports -Force
    Assert-That (Test-Path (Join-Path $script:root 'report.html')) 'HTML generated'
    Assert-That ((Import-Csv (Join-Path $script:root 'samples.csv')).Count -eq 1) 'CSV sample exported'
    $case=$script:cases | Where-Object Id -eq 'powershell'
    $qualityJobs=@(New-Job $case.Id 'Quality' 0 256 $case)
    $qualityRow=Test-Run 'Quality' -1 8 8192 'quality-smoke' $qualityJobs
    Assert-That ($qualityRow.Status -eq 'OK' -and $qualityRow.Samples[0].Quality.JsonFormatOk) 'JSON quality response parsed'
    Assert-That ($qualityRow.Samples[0].Quality.PowerShellParseErrors -eq 0) 'Generated PowerShell syntax parsed, never executed'
    $contextJobs=@(New-Job 'retrieval' 'Retrieval' 1000 48)
    $contextRow=Test-Run 'Context' -1 8 8192 'retrieval-smoke' $contextJobs
    Assert-That ($contextRow.Status -eq 'OK' -and $contextRow.RetrievalPassed -eq 1) 'Repository retrieval sentinel'
    $badCase=[pscustomobject]@{Id='failure';Technology='Test';Prompt='FAIL_CONFIGURATION';Checks=@('never');Output=64}
    $badRow=Test-Run 'Quality' -1 8 8192 'failure-smoke' @(New-Job 'failure' 'Quality' 0 64 $badCase)
    Assert-That ($badRow.Status -eq 'ERROR' -and $badRow.Error -match 'HTTP 500') 'Failed configuration captured without stopping campaign'
    Assert-That (@(Get-Running).Count -eq 0) 'Model unloaded after failed configuration'
    $next=Test-Run 'Screen' 0 4 8192 'after-failure' $jobs
    Assert-That ($next.Status -eq 'OK' -and $next.GpuPct -eq 0) 'Next configuration succeeds after failure'
    Save-Reports -Force
    Assert-That (Test-Path (Join-Path $script:root 'quality.csv')) 'Quality report generated'
    $script:models['download:3b']=1.0
    $script:models['missing:3b']=1.0
    Assert-That (Prepare-Model 'download:3b') 'Download and local metadata verification'
    Assert-That ($script:state.DownloadBudgetUsed -eq 1.0) 'Download budget charged'
    Assert-That (!(Prepare-Model 'missing:3b')) 'Missing model skipped without aborting campaign'
    Assert-That ($script:modelNotes['missing:3b'] -match '404|Not Found') 'Failed pull recorded'
    $script:Model='mock:3b'
    $opts=Get-Options -1 8 8192 64
    Assert-Fails { Invoke-Stream 'http-error' $opts 'HTTP failure' } 'HTTP 500'
    Assert-Fails { Invoke-Stream 'stream-error' $opts 'Stream failure' } 'simulated stream error'
    Assert-Fails { Invoke-Stream 'missing-done' $opts 'Incomplete stream' } 'without final metrics'
    Clear-Model
    Assert-That (@(Get-Running).Count -eq 0) 'Cleanup after stream failures'
    $script:Deadline=[datetime]::UtcNow.AddSeconds(-1)
    Assert-Fails { Assert-Time } 'TIME_BUDGET'
    $script:Deadline=[datetime]::UtcNow.AddMinutes(2)
    Assert-That ($MinFreeRamGiB -eq 2.0 -and $AbortFreeRamGiB -eq 1.5) 'Revised RAM guard defaults'
    function Get-FreeRamGiB { 2.0 }
    Measure-Ram -Force -Guard
    Assert-That (!$script:peakPressure) '2 GiB does not trigger emergency guard'
    function Get-FreeRamGiB { 1.5 }
    Measure-Ram -Force -Guard
    Assert-That (!$script:peakPressure) 'Emergency floor equality is allowed'
    function Get-FreeRamGiB { 1.4 }
    Assert-Fails { Measure-Ram -Force -Guard } 'RAM_HARD'
    Write-Host 'All deterministic smoke tests passed.' -ForegroundColor Green
} finally {
    if ($proc -and !$proc.HasExited) {Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue}
    $client.Dispose()
    Remove-Item -LiteralPath $script:root -Recurse -Force -ErrorAction SilentlyContinue
}
