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
$script:mockDiskFree=100.0
function Get-DiskFreeGiB([string]$Path) { $script:mockDiskFree }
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
    $port=0
    for ($i=0;$i -lt 100;$i++) {
        if ($proc.HasExited) {throw 'Mock server exited'}
        if (Test-Path -LiteralPath $ready) {
            $value=[string](Get-Content -LiteralPath $ready -Raw)
            if ([int]::TryParse($value.Trim(),[ref]$port) -and $port -gt 0 -and $port -le 65535) {break}
        }
        Start-Sleep -Milliseconds 100
    }
    if ($port -le 0 -or $port -gt 65535) {throw 'Mock server startup timed out'}
    $base="http://127.0.0.1:$port"
    $script:models=[ordered]@{'mock:3b'=2.0}
    $script:state=[ordered]@{PendingDownload=$null;DownloadBudgetUsed=0.0}
    $script:RetryDelaySeconds=0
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
    Set-Content (Join-Path (Join-Path $script:root 'records') 'broken.json') '{"broken":'
    Set-Content (Join-Path (Join-Path $script:root 'records') 'schema.json') '{"Key":"invalid"}'
    Import-Records
    Assert-That (@(Get-ChildItem (Join-Path $script:root 'in-progress/quarantine') -File).Count -eq 2) 'Corrupt and invalid records quarantined'
    Assert-That ($script:records.Count -eq 1) 'Only valid checkpoint imported'
    $again=Test-Run 'Pilot' -1 8 8192 'smoke' $jobs
    Assert-That ($again.Key -eq $row.Key -and (Invoke-Api '/calls').calls -eq $n) 'Checkpoint reload after restart'
    Save-Reports -Force
    Assert-That (Test-Path (Join-Path $script:root 'report.html')) 'HTML generated'
    Assert-That ((Import-Csv (Join-Path $script:root 'samples.csv')).Count -eq 1) 'CSV sample exported'
    Assert-That ((Get-Content (Join-Path $script:root 'report.html') -Raw) -match 'Ollama Overnight Benchmark 3\.7') 'Dynamic report version'
    $h=Get-JobHash $jobs
    $k1=Get-RecordKey 'Pilot' 'mock:3b' 'mock-digest' -1 8 8192 'same' $false 64 $h
    $k2=Get-RecordKey 'Pilot' 'mock:3b' 'mock-digest' -1 8 8192 'same' $false 128 $h
    $k3=Get-RecordKey 'Pilot' 'mock:3b' 'mock-digest' -1 8 8192 'same' $true 64 $h
    $h2=Get-JobHash @(New-Job 'review-1k' 'Performance' 1000 128)
    Assert-That ($k1 -ne $k2 -and $k1 -ne $k3 -and $h -ne $h2) 'Checkpoint distinguishes batch, thinking and workload'
    $case=$script:cases | Where-Object Id -eq 'powershell'
    $qualityJobs=@(New-Job $case.Id 'Quality' 0 256 $case)
    $qualityRow=Test-Run 'Quality' -1 8 8192 'quality-smoke' $qualityJobs
    Assert-That ($qualityRow.Status -eq 'OK' -and $qualityRow.Samples[0].Quality.JsonFormatOk) 'JSON quality response parsed'
    Assert-That ($qualityRow.Samples[0].Quality.PowerShellParseErrors -eq 0) 'Generated PowerShell syntax parsed, never executed'
    Assert-That (!(Get-QualityResult $case '{"issues":"scalar","patch":"x","tests":["ok"]}').JsonFormatOk) 'Scalar issues rejected'
    Assert-That (!(Get-QualityResult $case '{"issues":[1],"patch":"x","tests":["ok"]}').JsonFormatOk) 'Non-string array element rejected'
    Assert-That (!(Get-QualityResult $case '{"issues":[],"patch":" ","tests":[]}').JsonFormatOk) 'Blank patch rejected'
    $contextJobs=@(New-Job 'retrieval' 'Retrieval' 1000 48)
    $contextRow=Test-Run 'Context' -1 8 8192 'retrieval-smoke' $contextJobs
    Assert-That ($contextRow.Status -eq 'OK' -and $contextRow.RetrievalPassed -eq 1) 'Repository retrieval sentinel'
    $badCase=[pscustomobject]@{Id='failure';Technology='Test';Prompt='FAIL_CONFIGURATION';Checks=@('never');Output=64}
    $badRow=Test-Run 'Quality' -1 8 8192 'failure-smoke' @(New-Job 'failure' 'Quality' 0 64 $badCase)
    Assert-That ($badRow.Status -eq 'ERROR' -and $badRow.Error -match 'HTTP 400') 'Failed configuration captured without stopping campaign'
    Assert-That (@(Get-Running).Count -eq 0) 'Model unloaded after failed configuration'
    # A transient outage must never become a terminal checkpoint.
    $countBefore=$script:recordKeys.Count
    $null=Invoke-Api '/control' @{ps_failures=3}
    Assert-Fails {Test-Run 'Screen' -1 8 8192 'recover-preflight' $jobs} '^TRANSIENT'
    Assert-That ($script:recordKeys.Count -eq $countBefore) 'Persistent transient preflight is not checkpointed'
    $script:records.Clear();$script:recordKeys.Clear()
    Import-Records
    Assert-That ($script:recordKeys.Count -eq $countBefore) 'Transient records not imported on resume'
    $recovered=Test-Run 'Screen' -1 8 8192 'recover-preflight' $jobs
    Assert-That ($recovered.Status -eq 'OK' -and $script:recordKeys.Count -eq ($countBefore+1)) 'Interrupted configuration completes after server recovers'
    $null=Invoke-Api '/control' @{stream_failures=1}
    $recoveredStream=Test-Run 'Screen' -1 8 8192 'recover-stream' $jobs
    Assert-That ($recoveredStream.Status -eq 'OK') 'Disconnected stream retried after unloading owned model'
    Assert-That (@(Get-ChildItem (Join-Path $script:root 'in-progress/attempts') -File).Count -ge 4) 'Partial attempts preserved separately'
    $beforeMalformed=$script:recordKeys.Count
    $null=Invoke-Api '/control' @{malformed_failures=3}
    Assert-Fails {Test-Run 'Screen' -1 8 8192 'malformed-retry' $jobs} '^TRANSIENT'
    Assert-That ($script:recordKeys.Count -eq $beforeMalformed -and !$script:ownsModel) 'Malformed stream remains pending after retry exhaustion'
    $script:records.Clear();$script:recordKeys.Clear()
    Import-Records
    Assert-That ($script:recordKeys.Count -eq $beforeMalformed) 'Malformed attempts excluded from resumed terminal records'
    $null=Invoke-Api '/control' @{malformed_failures=1}
    $fixedMalformed=Test-Run 'Screen' -1 8 8192 'malformed-retry' $jobs
    Assert-That ($fixedMalformed.Status -eq 'OK' -and $script:recordKeys.Count -eq ($beforeMalformed+1)) 'Malformed stream recovers and commits once'
    $baselineCount=$script:recordKeys.Count
    $null=Invoke-Api '/control' @{runner_failures=3}
    $unstable=Test-Run 'Screen' -1 8 8192 'runner-unstable' $jobs
    Assert-That ($unstable.Status -eq 'UNSTABLE' -and $null -eq $unstable.ScoreSec -and !$script:ownsModel) 'Repeated runner crash isolated after verified cleanup and responsive API'
    Assert-That ($script:recordKeys.Count -eq ($baselineCount+1)) 'Unstable configuration checkpointed once'
    $callsBefore=(Invoke-Api '/calls').calls
    $againUnstable=Test-Run 'Screen' -1 8 8192 'runner-unstable' $jobs
    Assert-That ($againUnstable.Status -eq 'UNSTABLE' -and (Invoke-Api '/calls').calls -eq $callsBefore) 'Unstable configuration not retried on resume'
    $baselineCount=$script:recordKeys.Count
    $null=Invoke-Api '/control' @{runner_failures=3;runner_health_failure=$true}
    Assert-Fails {Test-Run 'Screen' -1 8 8192 'runner-health-failed' $jobs} '^TRANSIENT'
    Assert-That ($script:recordKeys.Count -eq $baselineCount) 'No isolation checkpoint when API health fails'
    $null=Invoke-Api '/control' @{runner_health_failure=$false;tags_failures=0}
    $savedTimeout=$TimeoutSeconds
    $TimeoutSeconds=1
    $null=Invoke-Api '/control' @{delay_inference=3}
    $timed=Test-Run 'Screen' -1 8 8192 'local-timeout' $jobs
    Assert-That ($timed.Status -eq 'TIMEOUT' -and $null -eq $timed.ScoreSec -and $timed.RequestTimeoutSeconds -eq 1) 'Local inference timeout isolated without three long retries'
    $TimeoutSeconds=$savedTimeout
    $null=Invoke-Api '/control' @{delay_inference=0}
    $longJob=New-Job 'long' 'Performance' 10649 96
    $estimate=Get-InferenceTimeout $longJob -1 8 16384
    Assert-That ($estimate -ge $TimeoutSeconds -and $estimate -le $script:maxInferenceSeconds) 'Adaptive inference timeout bounded by configured cap'
    Assert-That ((Get-InferenceTimeout $jobs[0] -1 8 8192) -eq $TimeoutSeconds) 'Short workload uses original timeout'
    Assert-That ((Get-InferenceTimeout (New-Job 'long' 'Performance' 10649 96) 0 12 16384) -gt $TimeoutSeconds) 'Unmeasured long context receives extended timeout'
    $null=Invoke-Api '/control' @{external_on_inference=$true}
    $countBefore=$script:recordKeys.Count
    Assert-Fails {Test-Run 'Screen' -1 8 8192 'external-during-inference' $jobs} '^CONCURRENT'
    $stillLoaded=@(Get-Running)
    Assert-That ($stillLoaded.Count -eq 1 -and $stillLoaded[0].name -eq 'external:3b' -and !$script:ownsModel) 'Own model unloaded; external model untouched'
    Assert-That ($script:recordKeys.Count -eq $countBefore) 'Concurrency interruption does not create terminal checkpoint'
    Assert-Fails {Initialize-ModelSession} '^CONCURRENT'
    Assert-That (@(Get-Running).Count -eq 1) 'Resume does not evict unowned external model'
    $null=Invoke-Api '/control' @{external=$false;loaded=$true}
    $script:state.OwnedModel='mock:3b'
    Initialize-ModelSession
    Assert-That (@(Get-Running).Count -eq 0 -and $null -eq $script:state.OwnedModel) 'Restart reclaims only previously owned model'
    $null=Invoke-Api '/control' @{bad_ps=$true}
    Assert-Fails {Get-Running} '^TRANSIENT'
    $null=Invoke-Api '/control' @{bad_ps=$false;short_output=$true}
    $short=Test-Run 'Screen' -1 8 8192 'short-stop' $jobs
    Assert-That ($short.Status -eq 'INVALID' -and !$short.Samples[0].Valid -and $null -eq $short.ScoreSec) 'Short natural stop excluded from speed ranking'
    $null=Invoke-Api '/control' @{short_output=$false;missing_reason=$true}
    $missingReason=Test-Run 'Screen' -1 8 8192 'missing-reason' $jobs
    Assert-That ($missingReason.Status -eq 'INVALID' -and $null -eq $missingReason.ScoreSec) 'Absent done reason excludes full-count performance sample'
    $missingQualityReason=Test-Run 'Quality' -1 8 8192 'missing-quality-reason' $qualityJobs
    Assert-That (!$missingQualityReason.Samples[0].Valid -and $missingQualityReason.QualityEvidencePct -eq 0) 'Absent done reason excludes quality credit'
    $null=Invoke-Api '/control' @{missing_reason=$false}
    $invalidCase=[pscustomobject]@{Id='invalid-struct';Technology='Test';Prompt='INVALID_QUALITY';Checks=@('unsafe paths');Output=64}
    $invalid=Test-Run 'Quality' -1 8 8192 'invalid-structure' @(New-Job $invalidCase.Id 'Quality' 0 64 $invalidCase)
    Assert-That (!$invalid.Samples[0].Valid -and $invalid.Samples[0].Quality.EvidencePct -eq 100 -and $invalid.Samples[0].QualityCreditPct -eq 0 -and $invalid.QualityEvidencePct -eq 0) 'Invalid response has raw evidence but no quality credit'
    Save-Reports -Force
    $invalidCsv=Import-Csv (Join-Path $script:root 'quality.csv')|Where-Object Id -eq 'invalid-struct'
    Assert-That ([double]$invalidCsv.RawEvidencePct -eq 100 -and [double]$invalidCsv.EvidencePct -eq 0) 'CSV distinguishes raw evidence from quality credit'
    $next=Test-Run 'Screen' 0 4 8192 'after-failure' $jobs
    Assert-That ($next.Status -eq 'OK' -and $next.GpuPct -eq 0) 'Next configuration succeeds after failure'
    Save-Reports -Force
    Assert-That (Test-Path (Join-Path $script:root 'quality.csv')) 'Quality report generated'
    $script:models['download:3b']=1.0
    $script:models['missing:3b']=1.0
    Assert-That (Prepare-Model 'download:3b') 'Download and local metadata verification'
    Assert-That ((Invoke-Api '/calls').pull_attempts -eq 2) 'Transient pull retried successfully'
    Assert-That ($script:state.DownloadBudgetUsed -eq 0.0) 'No simulated disk growth means no charge'
    $script:state.PendingDownload=[ordered]@{Model='partial:3b';StartFreeGiB=100.0;ChargedGiB=0.0}
    $script:mockDiskFree=97.0
    Update-DownloadUsage -Guard
    Update-DownloadUsage -Guard
    Assert-That ($script:state.DownloadBudgetUsed -eq 3.0) 'Actual growth counted once'
    $script:mockDiskFree=98.0
    Update-DownloadUsage -Guard
    Assert-That ($script:state.DownloadBudgetUsed -eq 3.0) 'Released space does not refund budget'
    $script:mockDiskFree=96.0
    Complete-DownloadAccounting
    Assert-That ($script:state.DownloadBudgetUsed -eq 4.0 -and $null -eq $script:state.PendingDownload) 'Interrupted pull reconciled'
    $script:state.DownloadBudgetUsed=43.0
    Assert-Fails { Update-DownloadUsage -Guard } 'DOWNLOAD_BUDGET'
    $script:state.DownloadBudgetUsed=4.0
    $script:mockDiskFree=14.0
    Assert-Fails { Update-DownloadUsage -Guard } 'DISK_LIMIT'
    $script:mockDiskFree=100.0
    Assert-That (!(Prepare-Model 'missing:3b')) 'Missing model skipped without aborting campaign'
    Assert-That ($script:modelNotes['missing:3b'] -match '404|Not Found') 'Failed pull recorded'
    $missingCount=(Invoke-Api '/calls').missing_pulls
    $script:state=Get-Content (Join-Path $script:root 'state.json') -Raw|ConvertFrom-Json -AsHashtable
    Assert-That ($script:state.MissingModels.Contains('missing:3b')) 'Missing model disposition persisted'
    Assert-That (!(Prepare-Model 'missing:3b') -and (Invoke-Api '/calls').missing_pulls -eq $missingCount) 'Missing model not pulled again on resume'
    # Pull classification is based on explicit status codes and narrowly scoped
    # missing-model messages, never arbitrary "not found" strings.
    $recordCount=$script:recordKeys.Count
    $missingNames=@('missing-model:3b','missing-quoted:3b','missing-double:3b','missing-manifest:3b','missing-file:3b','missing-prefixed:3b')
    foreach ($name in $missingNames) {
        $script:models[$name]=1.0
        Assert-That (!(Prepare-Model $name)) "Explicit missing NDJSON model skipped: $name"
        Assert-That ($script:state.MissingModels.Contains($name)) "Missing disposition cached: $name"
        Assert-That ((Invoke-Api '/calls').pull_counts.$name -eq 1) "Missing model pulled once: $name"
    }
    $script:state=Get-Content (Join-Path $script:root 'state.json') -Raw|ConvertFrom-Json -AsHashtable
    foreach ($name in $missingNames) {
        Assert-That (!(Prepare-Model $name) -and (Invoke-Api '/calls').pull_counts.$name -eq 1) "Resume skips cached missing model: $name"
    }
    foreach ($name in @('local-file:3b','local-blob:3b','other-model:3b','stream-forbidden:3b','http-400:3b','http-401:3b','http-403:3b')) {
        $script:models[$name]=1.0
        Assert-That (!(Prepare-Model $name)) "Deterministic failure skips model: $name"
        Assert-That (!$script:state.MissingModels.Contains($name) -and (Invoke-Api '/calls').pull_counts.$name -eq 1) "No retry or incorrect missing cache: $name"
    }
    foreach ($name in @('http-408:3b','http-429:3b','http-500:3b','http-503:3b','stream-transient:3b')) {
        $script:models[$name]=1.0
        Assert-Fails {Prepare-Model $name} '^TRANSIENT'
        Assert-That ((Invoke-Api '/calls').pull_counts.$name -eq 3 -and !$script:state.MissingModels.Contains($name)) "Transient failure retries exactly three times without poisoning missing cache: $name"
    }
    Assert-That ($script:recordKeys.Count -eq $recordCount) 'Failed pulls never create terminal benchmark configuration records'
    foreach ($status in @(400,401,403,408,429,500,503)) {
        $retryExpected=$status -in @(408,429,500,503)
        $httpException=[Net.Http.HttpRequestException]::new('Opaque localized diagnostic',$null,[Net.HttpStatusCode]$status)
        try {throw [InvalidOperationException]::new('Wrapped HTTP failure without numeric status',$httpException)} catch {
            Assert-That ((Test-Retryable $_) -eq $retryExpected) "Typed nested HTTP status classified independently of message: $status"
        }
    }
    $oldTimeout=$TimeoutSeconds
    $TimeoutSeconds=1
    foreach ($name in @('slow-pull-headers:3b','silent-pull:3b','heartbeat-pull:3b')) {
        $watch=[Diagnostics.Stopwatch]::StartNew()
        Assert-Fails {Pull-Model $name} '^TRANSIENT: pull inactive'
        Assert-That ($watch.Elapsed.TotalSeconds -lt 3) "Inactivity guard cancels $name before server finishes"
    }
    Pull-Model 'progress-pull:3b'
    Assert-That ($true) 'Changing progress extends inactivity allowance'
    $TimeoutSeconds=$oldTimeout
    Assert-Fails {Convert-ApiLine '[]' '/api/generate'} '^TRANSIENT'
    Assert-Fails {Convert-ApiLine '404' '/api/generate'} '^TRANSIENT'
    $null=Invoke-Api '/control' @{tags_failures=0}
    $script:models['outage:3b']=1.0
    $null=Invoke-Api '/control' @{tags_failures=3}
    Assert-Fails {Prepare-Model 'outage:3b'} '^TRANSIENT'
    Assert-That (!$script:metadata.ContainsKey('outage:3b')) 'Persistent metadata outage remains pending'
    $script:Model='mock:3b'
    $opts=Get-Options -1 8 8192 64
    Assert-Fails { Invoke-Stream 'http-error' $opts 'HTTP failure' } 'HTTP 500'
    Assert-Fails { Invoke-Stream 'stream-error' $opts 'Stream failure' } 'simulated stream error'
    Assert-Fails { Invoke-Stream 'missing-done' $opts 'Incomplete stream' } 'without final metrics'
    Assert-Fails { Invoke-Stream 'malformed-stream' $opts 'Malformed stream' } 'JSON|Unexpected|Invalid'
    $oldTimeout=$TimeoutSeconds
    $TimeoutSeconds=1
    Assert-Fails { Invoke-Stream 'slow-headers' $opts 'Slow headers' } 'cancel|timeout'
    Assert-Fails { Invoke-Stream 'silent-stream' $opts 'Silent stream' } 'cancel|timeout'
    $TimeoutSeconds=$oldTimeout
    Clear-Model
    Assert-That (@(Get-Running).Count -eq 0) 'Cleanup after stream failures'
    $script:Deadline=[datetime]::UtcNow.AddMinutes(1)
    Start-CampaignSession
    Set-CampaignPhase 'PHASE TEST'
    $countBefore=$script:recordKeys.Count
    $null=Invoke-Api '/control' @{delay_inference=4}
    $script:Deadline=[datetime]::UtcNow.AddSeconds(2)
    Assert-Fails {Test-Run 'Screen' -1 8 8192 'deadline-resume' $jobs} '^TIME_BUDGET'
    Assert-That ($script:recordKeys.Count -eq $countBefore -and !$script:ownsModel) 'Deadline during real HTTP inference leaves pending configuration and cleans up'
    Assert-Fails { Assert-Time } 'TIME_BUDGET'
    $null=Invoke-Api '/control' @{delay_inference=0}
    $script:state.LastStatus='TIME_BUDGET: session ended'
    Finish-CampaignSession (Get-CampaignExitCode $script:state.LastStatus)
    Assert-That (!$script:state.Completed -and $script:state.Sessions[0].ExitCode -eq 2) 'Deadline exits with distinct resumable status'
    $script:state=Get-Content (Join-Path $script:root 'state.json') -Raw|ConvertFrom-Json -AsHashtable
    $script:Deadline=[datetime]::UtcNow.AddHours(12)
    Start-CampaignSession
    Assert-That ($script:session.Number -eq 2 -and $script:session.RecordsAtStart -eq $countBefore -and $script:state.Sessions[0].ExitCode -eq 2) 'Second 12-hour session retains first session and checkpoints'
    $afterDeadline=Test-Run 'Screen' -1 8 8192 'deadline-resume' $jobs
    Assert-That ($afterDeadline.Status -eq 'OK') 'Pending deadline configuration runs in next session'
    Start-CampaignSession
    Assert-That ($script:state.Sessions[1].Status -eq 'INTERRUPTED' -and $script:session.Number -eq 3) 'Abruptly interrupted session identified'
    Assert-That ((Get-CampaignExitCode 'TRANSIENT: server unavailable') -eq 3 -and (Get-CampaignExitCode 'COMPLETE_WITH_ELIGIBILITY_LIMITS') -eq 0 -and (Get-CampaignExitCode 'CLEANUP: failed') -eq 1) 'Exit status distinguishes completion, transient failure and fatal failure'
    $script:Deadline=[datetime]::UtcNow.AddMinutes(2)
    $oldCatalog=$script:models
    $oldMetadata=$script:metadata
    $script:models=[ordered]@{'missing:3b'=1.0}
    $script:metadata=@{}
    $code=Set-ScheduleCompleted
    Set-CampaignCompletion $code
    Assert-That ($code -eq 4 -and $script:state.Completed -and $script:state.LastStatus -eq 'COMPLETE_NO_ELIGIBLE_MODELS') 'Zero eligible models terminal with distinct non-success exit'
    $script:state.LastStatus='TRANSIENT: server unavailable'
    Set-CampaignCompletion 3
    Assert-That (!$script:state.Completed) 'Transient failure cannot mark campaign complete'
    $script:models=$oldCatalog
    $script:metadata=$oldMetadata
    $code=Set-ScheduleCompleted
    Set-CampaignCompletion $code
    Assert-That ($code -eq 0 -and $script:state.Completed) 'Valid current-model results complete normally'
    Assert-That ($MinFreeRamGiB -eq 2.0 -and $AbortFreeRamGiB -eq 1.5) 'Revised RAM guard defaults'
    function Get-FreeRamGiB { 2.0 }
    Measure-Ram -Force -Guard
    Assert-That (!$script:peakPressure) '2 GiB does not trigger emergency guard'
    function Get-FreeRamGiB { 1.5 }
    Measure-Ram -Force -Guard
    Assert-That (!$script:peakPressure) 'Emergency floor equality is allowed'
    function Get-FreeRamGiB { 1.4 }
    Assert-Fails { Measure-Ram -Force -Guard } 'RAM_HARD'
    $OutputDirectory=Join-Path $script:root 'resume-test'
    $rd=Join-Path $OutputDirectory '20261204-220000-000'
    $null=New-Item -ItemType Directory -Path (Join-Path $rd 'records') -Force
    Save-Json @{RunId='20261204-220000-000';Fingerprint='test-fingerprint';Completed=$false;DownloadBudgetUsed=4.0;PendingDownload=$null} (Join-Path $rd 'state.json')
    Set-Content (Join-Path $OutputDirectory 'current.json') '{"broken":'
    $resume=Find-ResumeState 'test-fingerprint'
    Assert-That ($resume.Root -eq $rd -and $resume.State.DownloadBudgetUsed -eq 4) 'Corrupt pointer does not prevent resume'
    Set-Content (Join-Path $rd 'state.json') '{"broken":'
    Assert-That ($null -eq (Find-ResumeState 'test-fingerprint')) 'Corrupt state preserved; fresh run required'
    Assert-That (Test-Path (Join-Path $rd 'state.json')) 'Corrupt state not deleted'
    # Build a realistic V3.4 record/state fixture in a separate campaign.
    $originalRoot=$script:root
    $originalState=$script:state
    $originalRecords=$script:records
    $originalKeys=$script:recordKeys
    $script:records=[System.Collections.Generic.List[object]]::new()
    $script:recordKeys=@{}
    $legacyId='20261204-232905-378'
    $legacyRoot=Join-Path $OutputDirectory $legacyId
    foreach ($d in @('records','models','recommended','in-progress')) {$null=New-Item -ItemType Directory -Path (Join-Path $legacyRoot $d) -Force}
    $observed=[ordered]@{Version='3.4';OllamaVersion='mock-1';PowerShell='7.7.0';CPU=@(@{Name='Mock CPU'});GPU=@(@{Name='Mock GPU'});RamBytes=16GB;ModelsDirectory=$ModelsDirectory;Models=[ordered]@{'mock:3b'=2.0};Threads=@(0,8);RamReserveGiB=2.0;HardRamFloorGiB=1.5;DiskReserveGiB=15.0;DownloadBudgetGiB=43.0;Environment=@()}
    Save-Json $observed (Join-Path $legacyRoot 'environment.json')
    Save-Json $script:cases (Join-Path $legacyRoot 'quality-rubric.json')
    $legacyRecord=ConvertFrom-Json (ConvertTo-Json -InputObject $row -Depth 30)
    $legacyRecord.Version='3.4'
    $legacyRecord.PSObject.Properties.Remove('EngineVersion')
    $script:protocolVersion='3.4'
    $legacyRecord.Key=Get-RecordKey $legacyRecord.Phase $legacyRecord.Model $legacyRecord.Digest $legacyRecord.GpuLayers $legacyRecord.Threads $legacyRecord.Context $legacyRecord.Variant $legacyRecord.Thinking $legacyRecord.Batch $legacyRecord.JobHash
    $script:protocolVersion=$script:Version
    $legacyPath=Join-Path (Join-Path $legacyRoot 'records') ($legacyRecord.Key+'.json')
    Save-Json $legacyRecord $legacyPath
    Save-Json ([ordered]@{RunId=$legacyId;Version='3.4';Fingerprint=('a'*64);Completed=$false;CompletedRecords=1;DownloadBudgetUsed=38.6;PendingDownload=$null;OwnedModel=$null;Sessions=@();LastStatus='TRANSIENT'}) (Join-Path $legacyRoot 'state.json')
    $legacyHash=(Get-FileHash -LiteralPath $legacyPath).Hash
    $legacyStateHash=(Get-FileHash -LiteralPath (Join-Path $legacyRoot 'state.json')).Hash
    $pointer=Join-Path $OutputDirectory 'current.json'
    Save-Json @{RunId=$legacyId} $pointer
    $legacy=Find-LegacyCampaign $pointer $observed
    Assert-That ($legacy.Root -eq $legacyRoot) 'Compatible V3.4 campaign detected'
    $observed.RamBytes=8GB
    Assert-Fails {Find-LegacyCampaign $pointer $observed} '^MIGRATION: incompatible RamBytes'
    $observed.RamBytes=16GB
    $migration=Copy-LegacyCampaign $legacy 'new-fingerprint' $observed
    Assert-That ($migration.State.ImportedRecords -eq 1 -and $migration.State.ProtocolVersion -eq '3.4' -and $migration.State.Version -eq $script:Version -and $migration.State.DownloadBudgetUsed -eq 38.6) 'Migration preserves protocol, checkpoint count and download budget'
    Assert-That ((Get-FileHash -LiteralPath $legacyPath).Hash -eq $legacyHash -and (Get-FileHash -LiteralPath (Join-Path $legacyRoot 'state.json')).Hash -eq $legacyStateHash) 'Original legacy record and state unchanged'
    $script:root=$migration.Root;$script:state=$migration.State;$script:protocolVersion='3.4'
    $script:records.Clear();$script:recordKeys.Clear()
    Import-Records -Strict
    $callsBefore=(Invoke-Api '/calls').calls
    $script:Model=$legacyRecord.Model
    $resumed=Test-Run $legacyRecord.Phase $legacyRecord.GpuLayers $legacyRecord.Threads $legacyRecord.Context $legacyRecord.Variant $jobs
    Assert-That ($resumed.Key -eq $legacyRecord.Key -and (Invoke-Api '/calls').calls -eq $callsBefore) 'Migrated V3.4 workload reuses original key without rerunning'
    $script:root=$originalRoot;$script:state=$originalState;$script:protocolVersion=$script:Version
    $script:records=$originalRecords;$script:recordKeys=$originalKeys
    Write-Host 'All deterministic smoke tests passed.' -ForegroundColor Green
} finally {
    if ($proc -and !$proc.HasExited) {Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue}
    $client.Dispose()
    Remove-Item -LiteralPath $script:root -Recurse -Force -ErrorAction SilentlyContinue
}
