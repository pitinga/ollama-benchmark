#requires -Version 7.2
# Trusted evaluator protocol. Parent retains all locks and server ownership.
function Assert-AdaptivePrivateBrokerKeys {
    param($Object,[string[]]$Required,[string[]]$Optional=@())
    if ($Object -isnot [Collections.IDictionary]) {throw 'BROKER: expected object.'}
    foreach($key in $Required){if ($key -cnotin @($Object.Keys)){throw "BROKER: missing $key."}}
    foreach($key in $Object.Keys){if ($key -cnotin @($Required+$Optional)){throw "BROKER: unexpected $key."}}
}
function Test-AdaptivePrivateBrokerInteger {
    param($Value)
    ($Value -is [int] -or $Value -is [long])
}
function Assert-AdaptivePrivateFunctionalOptions {
    param($Options,$Probe)
    $expected=Get-AdaptiveRuntimeOptions $Probe 1024
    Assert-AdaptivePrivateBrokerKeys $Options @($expected.Keys) @('stop')
    foreach($key in $expected.Keys) {
        if ($expected[$key] -is [bool]) {
            if ($Options[$key] -isnot [bool] -or $Options[$key] -ne $expected[$key]) {throw "BROKER: changed option $key."}
        } elseif (!(Test-AdaptivePrivateBrokerInteger $Options[$key]) -or $Options[$key] -ne $expected[$key]) {
            throw "BROKER: changed option $key."
        }
    }
    if ($Options.Contains('stop')) {
        if ($Options.stop -isnot [Collections.IList] -or $Options.stop.Count -gt 32 -or
            @($Options.stop|Where-Object {$_ -isnot [string] -or $_.Length -gt 1024}).Count) {throw 'BROKER: invalid stop tokens.'}
    }
}
function New-AdaptivePrivateBrokerState {
    [ordered]@{Sequence=0;Owned=$false;Allocation=$null;Cursor=$null;BatchCount=0;Generated=0;Batches=0;Failed=$false}
}
function Invoke-AdaptivePrivateBrokerFrame {
    param($Frame,$State,$Candidate,$Probe,[string]$Cache,[datetime]$DeadlineUtc,[scriptblock]$Request,
        [scriptblock]$Admit,[scriptblock]$Journal,[scriptblock]$ProfileStart,[scriptblock]$ProfileVerify,
        [bool]$ThinkingSupported,[scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes})
    $policy=Get-AdaptivePolicy
    if ($State.Failed) {throw 'BROKER: failed session cannot continue.'}
    $guard={if ([long](& $FreeBytes) -lt $policy.EmergencyRamBytes) {throw 'BROKER: emergency RAM.'}}
    $reserve={& $guard;if ([long](& $FreeBytes) -lt $policy.ReserveRamBytes){throw 'BROKER: RAM reserve.'}}
    $verifyRunner={
        param($allocation)
        if ($State.Owned) {
            $effective=& $ProfileVerify $Candidate $Probe $State.Cursor
            Assert-AdaptiveRunnerProfile $allocation $Probe $State.Allocation $effective
            if ($effective.Status -cne 'VERIFIED' -or $effective.EffectiveKvCache -cne $Cache -or $effective.FlashAttention -ne $true -or
                ($null -ne $Probe.UseMMap -and ($effective.MMapEnabled -isnot [bool] -or $effective.MMapEnabled -ne $Probe.UseMMap)) -or
                ($null -ne $Probe.DraftNumPredict -and !(Test-AdaptiveDraftEvidence $Probe $effective))) {throw 'BROKER: effective runner changed.'}
        } elseif ($allocation) {throw 'BROKER: unexpected loaded runner.'}
    }
    $runner={ $allocation=Get-AdaptiveOwnedRunner (& $Request '/api/ps' $null 15 $DeadlineUtc $guard) $Candidate; & $verifyRunner $allocation }
    try {
        Assert-AdaptivePrivateBrokerKeys $Frame @('schema','id','path','body','timeout')
        if (!(Test-AdaptivePrivateBrokerInteger $Frame.schema) -or $Frame.schema -ne 1 -or
            !(Test-AdaptivePrivateBrokerInteger $Frame.id) -or $Frame.id -ne ($State.Sequence+1) -or
            !(Test-AdaptivePrivateBrokerInteger $Frame.timeout) -or $Frame.timeout -lt 1 -or $Frame.timeout -gt 1800 -or
            $Frame.path -cnotin @('/api/version','/api/tags','/api/ps','/api/show','/api/generate')) {throw 'BROKER: invalid frame.'}
        $State.Sequence=$Frame.id
        $body=$Frame.body
        if ($Frame.path -cin @('/api/version','/api/tags','/api/ps')) {
            if ($null -ne $body) {throw 'BROKER: unexpected request body.'}
            $result=& $Request $Frame.path $null ([math]::Min(30,$Frame.timeout)) $DeadlineUtc $guard
            if ($Frame.path -ceq '/api/ps') {& $verifyRunner (Get-AdaptiveOwnedRunner $result $Candidate)}
            if ($Frame.path -ceq '/api/tags') {
                $rows=$result.Data.models
                if ($rows -isnot [Collections.IList] -or $rows.Count -ne 1 -or $rows[0].name -cne $Candidate.Name -or
                    (ConvertTo-AdaptiveDigest $rows[0].digest) -cne (ConvertTo-AdaptiveDigest $Candidate.Digest)) {throw 'BROKER: inventory changed.'}
            }
            return $result.Data
        }
        if ($body -isnot [Collections.IDictionary] -or $body.model -cne $Candidate.Name -or $Candidate.Name -cne 'benchmark-model:latest') {throw 'BROKER: model identity mismatch.'}
        if ($Frame.path -ceq '/api/show') {
            Assert-AdaptivePrivateBrokerKeys $body @('model')
            $data=(& $Request '/api/show' $body 30 $DeadlineUtc $guard).Data
            if ($data.remote_model -or $data.remote_host -or $data.details.remote_model -or $data.details.remote_host -or
                'completion' -cnotin @($data.capabilities) -or 'cloud' -cin @($data.capabilities)) {throw 'BROKER: remote or unsupported model.'}
            return $data
        }
        if ($body.Contains('keep_alive') -and (Test-AdaptivePrivateBrokerInteger $body.keep_alive) -and $body.keep_alive -eq 0) {
            Assert-AdaptivePrivateBrokerKeys $body @('model','keep_alive','stream')
            if ($body.stream -isnot [bool] -or $body.stream -ne $false -or !$State.Owned) {throw 'BROKER: invalid unload request.'}
            & $runner
            $result=& $Request '/api/generate' $body 15 $DeadlineUtc $guard
            $until=[datetime]::UtcNow.AddSeconds(20)
            do {
                $loaded=Get-AdaptiveOwnedRunner (& $Request '/api/ps' $null 5 $DeadlineUtc $guard) $Candidate
                if (!$loaded -and [long](& $FreeBytes) -ge $policy.ReserveRamBytes){break}
                Start-Sleep -Milliseconds 250
            }while([datetime]::UtcNow -lt $until)
            if ($loaded -or [long](& $FreeBytes) -lt $policy.ReserveRamBytes) {throw 'BROKER: unload/RAM recovery not confirmed.'}
            $null=& $Journal 'CLEARED' $Candidate $Probe
            $State.Owned=$false;$State.Allocation=$null;$State.Cursor=$null;$State.BatchCount=0;$State.Batches++
            return $result.Data
        }
        Assert-AdaptivePrivateBrokerKeys $body @('model','prompt','options','raw','stream','keep_alive') @('think')
        if ($body.prompt -isnot [string] -or [string]::IsNullOrWhiteSpace($body.prompt) -or $body.prompt.Length -gt 1MB -or
            $body.raw -isnot [bool] -or $body.stream -isnot [bool] -or $body.stream -ne $false -or
            $body.keep_alive -cne '5m' -or $State.BatchCount -ge 5) {throw 'BROKER: invalid generation or batch limit.'}
        if (($ThinkingSupported -and (!$body.Contains('think') -or $body.think -isnot [bool] -or $body.think)) -or
            (!$ThinkingSupported -and $body.Contains('think'))) {throw 'BROKER: thinking option mismatch.'}
        Assert-AdaptivePrivateFunctionalOptions $body.options $Probe
        if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(60)) {throw 'BROKER: deadline reserve.'}
        & $reserve
        if (!$State.Owned) {
            & $runner
            $admission=& $Admit $Candidate $Probe
            if ($admission.Status -cne 'PENDING') {throw "BROKER: $($admission.Status)."}
            $State.Cursor=& $ProfileStart $Candidate $Probe
            $null=& $Journal 'OWNED_INTENT' $Candidate $Probe
            $State.Owned=$true
            $loadBody=@{model=$Candidate.Name;prompt='';options=(Get-AdaptiveRuntimeOptions $Probe 1024);stream=$false;keep_alive='5m'}
            if ($ThinkingSupported){$loadBody.think=$false}
            $load=& $Request '/api/generate' $loadBody 180 $DeadlineUtc $guard
            if ($load.Data.done -ne $true){throw 'BROKER: load not acknowledged.'}
            $State.Allocation=Get-AdaptiveOwnedRunner (& $Request '/api/ps' $null 15 $DeadlineUtc $guard) $Candidate
            & $verifyRunner $State.Allocation
        }
        & $runner
        & $reserve
        $draftBefore=$null
        if ($Probe.DraftNumPredict -gt 0){
            $draftBefore=& $ProfileVerify $Candidate $Probe $State.Cursor
            if (!(Test-AdaptiveDraftEvidence $Probe $draftBefore)){throw 'BROKER: draft configuration unverified.'}
        }
        $result=(& $Request '/api/generate' $body $Frame.timeout $DeadlineUtc $guard).Data
        & $runner
        & $reserve
        if ($draftBefore){
            $logUntil=[datetime]::UtcNow.AddSeconds(2)
            if ($logUntil -gt $DeadlineUtc){$logUntil=$DeadlineUtc}
            $observed=$false
            do{
                & $reserve
                $draftAfter=& $ProfileVerify $Candidate $Probe $State.Cursor
                if (!(Test-AdaptiveDraftEvidence $Probe $draftAfter)){throw 'BROKER: draft configuration changed.'}
                $events=$draftAfter.DraftObservations-$draftBefore.DraftObservations
                $generated=$draftAfter.DraftGenerated-$draftBefore.DraftGenerated
                $accepted=$draftAfter.DraftAccepted-$draftBefore.DraftAccepted
                if ($events -lt 0 -or $generated -lt 0 -or $accepted -lt 0 -or $accepted -gt $generated){throw 'BROKER: draft counters regressed.'}
                if ($events -gt 0 -and $generated -ge $events){$observed=$true;break}
                if ([datetime]::UtcNow -ge $logUntil){break}
                Start-Sleep -Milliseconds 100
            }while([datetime]::UtcNow -lt $logUntil)
            if (!$observed){throw 'BROKER: no fresh speculative activity for generation.'}
        }
        if ($result.done -ne $true -or $result.done_reason -cnotin @('stop','length') -or $result.response -isnot [string] -or $result.thinking -or
            !(Test-AdaptivePrivateBrokerInteger $result.prompt_eval_count) -or $result.prompt_eval_count -lt 1 -or
            !(Test-AdaptivePrivateBrokerInteger $result.eval_count) -or $result.eval_count -lt 0 -or $result.eval_count -gt 1024 -or
            ($result.prompt_eval_count+$result.eval_count) -gt $Probe.Context) {throw 'BROKER: incomplete or invalid generation metrics.'}
        $State.BatchCount++;$State.Generated++
        $result
    } catch {$State.Failed=$true;throw}
}
function Read-AdaptivePrivateBrokerFrame {
    param([IO.StreamReader]$Reader,[datetime]$DeadlineUtc,[scriptblock]$Guard)
    $buffer=[char[]]::new(4096);$line=[Text.StringBuilder]::new()
    while($true) {
        $task=$Reader.ReadAsync($buffer,0,$buffer.Length)
        while(!$task.IsCompleted){
            if ($DeadlineUtc -le [datetime]::UtcNow){throw 'BROKER: child deadline.'}
            & $Guard
            Start-Sleep -Milliseconds 100
        }
        & $Guard
        $n=$task.GetAwaiter().GetResult()
        if (!$n){if($line.Length){throw 'BROKER: truncated child frame.'};return}
        $chunk=[string]::new($buffer,0,$n)
        $index=$chunk.IndexOf([char]10)
        if ($index -ge 0) {
            if ($index -ne ($chunk.Length-1)) {throw 'BROKER: pipelined frames not allowed.'}
            $chunk=$chunk.Substring(0,$index).TrimEnd([char]13)
        }
        $null=$line.Append($chunk)
        if ($line.Length -gt 8MB) {throw 'BROKER: child frame too large.'}
        if ($index -ge 0){
            $raw=$line.ToString()
            if ([Text.Encoding]::UTF8.GetByteCount($raw) -gt 8MB){throw 'BROKER: child frame too large.'}
            return ($raw|ConvertFrom-Json -AsHashtable -Depth 32)
        }
    }
}


function Get-AdaptivePrivateFunctionalResult {
    param([string]$OutputDirectory,[string]$ReceiptPath,$Plan,$Admission,$Candidate,[int]$ExitCode)
    $result=Read-AdaptiveStageJson $ReceiptPath
    if ($result.schema -ne 1 -or $result.admission_sha256 -cne $Admission.AdmissionSha256 -or $result.exit_code -ne $ExitCode -or
        $result.run -cnotmatch '^[a-f0-9]{64}$' -or $result.summary_sha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $result.cohort_profile -cnotin @('initial','expanded-v1','expanded-v2','expanded-v3','expanded-v4','expanded-v5','expanded-v6')){throw 'BROKER: invalid child result receipt.'}
    $summaryPath=Assert-AdaptiveStagePath (Join-Path $OutputDirectory "$($result.run)/summary.json")
    if ((Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash -ine $result.summary_sha256){throw 'BROKER: child summary changed.'}
    $summary=Read-AdaptiveStageJson $summaryPath
    if ($summary.manifest.source.admission_sha256 -cne $Admission.AdmissionSha256 -or
        $summary.manifest.source.replay_sha256 -cne $Plan.ReplaySha256 -or $summary.manifest.source.transport -cne 'PRIVATE_PARENT_STDIO_V1' -or
        $summary.manifest.source.effective_kv_cache -cne $Plan.Replay.Cache -or $summary.manifest.source.flash_attention -ne $true -or
        (ConvertTo-AdaptiveDigest $summary.manifest.digest) -cne (ConvertTo-AdaptiveDigest $Candidate.Digest) -or
        $summary.manifest.model -cne $Candidate.Name -or $summary.manifest.protocol -cne 'functional-adaptive-v2') {throw 'BROKER: summary not linked to replay.'}
    if($Plan.Replay.PolicySha256 -and $summary.manifest.source.benchmark_policy_sha256 -cne $Plan.Replay.PolicySha256){throw 'BROKER: result policy identity differs from replay.'}
    if ($Plan.Replay.Probe.DraftKind -and ($summary.manifest.source.draft_kind -cne $Plan.Replay.Probe.DraftKind -or
        $summary.manifest.source.target_blob_digest -cne $Plan.Replay.Probe.TargetBlobDigest -or
        $summary.manifest.source.draft_blob_digest -cne $Plan.Replay.Probe.DraftBlobDigest)){
        throw 'BROKER: child summary external draft identity differs from replay.'
    }
    Assert-AdaptivePrivateFunctionalOptions $summary.manifest.options $Plan.Replay.Probe
    if ($summary.manifest.options.Contains('stop')) {throw 'BROKER: unexpected manifest option.'}
    $suites=@(foreach($name in @($summary.results.Keys|Sort-Object)){
        $row=$summary.results[$name]
        if ($name -cnotmatch '^[a-z0-9-]{1,80}$' -or $row.scheduled -ne 15 -or
            !(Test-AdaptivePrivateBrokerInteger $row.attempted) -or !(Test-AdaptivePrivateBrokerInteger $row.passed) -or
            $row.attempted -lt 0 -or $row.attempted -gt 15 -or $row.passed -lt 0 -or $row.passed -gt $row.attempted){throw 'BROKER: invalid functional counts.'}
        # Check the arithmetic implied by terminal policy decisions; an
        # unexecuted cohort cannot be accepted as a completed evaluation.
        $remaining=15-$row.attempted
        $validDecision=switch -CaseSensitive ($row.decision){
            'COMPLETE' {$remaining -eq 0}
            'STOPPED_MAXIMUM_BELOW_FLOOR' {$remaining -gt 0 -and ($row.passed+$remaining) -lt 7.5}
            'SUSPENDED_ZERO_FIRST_BLOCK' {$remaining -gt 0 -and $row.attempted -ge 5 -and $row.passed -eq 0 -and ($row.passed+$remaining) -ge 7.5}
            'SUSPENDED_ZERO_RESCUE' {$remaining -gt 0 -and $row.attempted -ge 10 -and $row.passed -eq 0 -and ($row.passed+$remaining) -ge 7.5}
            'CONTINUE' {$remaining -gt 0}
            default {$false}
        }
        if (!$validDecision){throw 'BROKER: inconsistent policy decision and counts.'}
        [ordered]@{Suite=$name;Scheduled=15;Attempted=$row.attempted;Passed=$row.passed;Unexecuted=15-$row.attempted
            Decision=$row.decision;LowerBound=[double]$row.passed/15;UpperBound=[double]($row.passed+15-$row.attempted)/15}
    })
    if ($ExitCode -eq 0 -and @($suites|Where-Object {$_.Decision -cnotin @('COMPLETE','STOPPED_MAXIMUM_BELOW_FLOOR','SUSPENDED_ZERO_FIRST_BLOCK','SUSPENDED_ZERO_RESCUE')}).Count) {throw 'BROKER: policy not terminal.'}
    $selected=@($summary.manifest.selected)
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($task in $selected) {
        if ($task -isnot [Collections.IList] -or $task.Count -ne 2 -or $task[0] -isnot [string] -or
            $task[1] -isnot [string] -or [string]::IsNullOrWhiteSpace($task[1]) -or !$seen.Add("$($task[0])|$($task[1])")){throw 'BROKER: invalid or duplicate selected task.'}
    }
    foreach($suite in $suites){if(@($selected|Where-Object {$_[0] -ceq $suite.Suite}).Count -ne 15){throw 'BROKER: incorrect selected cohort size.'}}
    if ($result.cohort_profile -cin @('expanded-v5','expanded-v6')) {
        $expected=@('evalplus','aider-polyglot','multipl-e','evalplus-mbpp','multipl-e-java','multipl-e-typescript',
            'aider-java','aider-javascript','exercism-java','exercism-javascript','exercism-typescript','exercism-groovy',
            'godot-llm-bench','godot-mobile','gradle-testkit')
        if ($result.cohort_profile -ceq 'expanded-v6') {
            $expected+=@('swe-polybench-java','swe-polybench-javascript','swe-polybench-typescript','swe-polybench-python',
                'multi-swe-bench-java','multi-swe-bench-javascript','multi-swe-bench-typescript')
        }
        if ((@($expected|Sort-Object) -join ',') -cne (@($suites.Suite|Sort-Object) -join ',')){throw 'BROKER: incorrect expanded cohort set.'}
    }
    $selectedSuites=@($selected|ForEach-Object {$_[0]}|Sort-Object -Unique)
    if (!$suites.Count -or ($suites.Suite -join ',') -cne ($selectedSuites -join ',') -or $selected.Count -ne (15*$suites.Count) -or
        ($result.cohort_profile -ceq 'expanded-v6' -and $suites.Count -ne 22)) {throw 'BROKER: unexpected functional cohort coverage.'}
    [ordered]@{Status=if($ExitCode -eq 0){'FUNCTIONAL_POLICY_FINISHED'}else{'FUNCTIONAL_RESUMABLE'};ExitCode=$ExitCode
        Complete=($ExitCode -eq 0 -and $result.cohort_profile -ceq 'expanded-v6' -and $suites.Count -eq 22);Profile=$result.cohort_profile
        OperationalSubsetComplete=($ExitCode -eq 0 -and $result.cohort_profile -ceq 'expanded-v5' -and $suites.Count -eq 15)
        Run=$result.run;SummarySha256=$result.summary_sha256;AdmissionSha256=$Admission.AdmissionSha256
        BundleSha256=$summary.manifest.bundle_sha256;Suites=$suites}
}
function Get-AdaptivePrivateEvaluatorSourceHash {
    param([string]$RepositoryRoot)
    $manifest=Read-AdaptiveStageJson (Assert-AdaptiveStagePath (Join-Path $RepositoryRoot 'quality/evaluator-sources.json'))
    $files=@($manifest.files)
    if($manifest.schema -ne 1 -or !$files.Count -or $files.Count -gt 256 -or @($files|Where-Object {$_ -isnot [string] -or $_ -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}@(foreach($name in $files){
        $path=Assert-AdaptiveStagePath (Join-Path $RepositoryRoot "quality/$name")
        [ordered]@{Name=$name;Sha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()}
    })
    Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $records)
}
function Get-AdaptivePrivateFunctionalCompletion {
    param($Plan,$Admission,$Candidate,[string]$TaskBundle,[string]$RepositoryRoot)
    if (!$TaskBundle -or ![IO.File]::Exists($TaskBundle)){return}
    $bundle=Assert-AdaptiveStagePath $TaskBundle
    $bundleHash=(Get-FileHash -LiteralPath $bundle -Algorithm SHA256).Hash.ToLowerInvariant()
    $sourceHash=Get-AdaptivePrivateEvaluatorSourceHash $RepositoryRoot
    $out=Assert-AdaptiveStagePath (Join-Path $Plan.Directory "private-functional/$($Admission.AdmissionSha256)") -MayNotExist
    $key=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @($bundleHash,$sourceHash))
    $path=Assert-AdaptiveStagePath (Join-Path $out "completed-$key.json") -MayNotExist
    if (![IO.File]::Exists($path)){return}
    $marker=Read-AdaptiveStageJson $path
    if ($marker.Schema -ne 1 -or $marker.ReplaySha256 -cne $Plan.ReplaySha256 -or
        $marker.AdmissionSha256 -cne $Admission.AdmissionSha256 -or $marker.BundleFileSha256 -cne $bundleHash -or
        $marker.EvaluatorSourceSha256 -cne $sourceHash -or $marker.Receipt -cnotmatch '^invocation-[a-f0-9]{32}\.json$' -or
        $marker.ReceiptSha256 -cnotmatch '^[a-f0-9]{64}$') {throw 'BROKER: invalid completion marker.'}
    $receipt=Assert-AdaptiveStagePath (Join-Path $out $marker.Receipt)
    if ((Get-FileHash -LiteralPath $receipt -Algorithm SHA256).Hash -ine $marker.ReceiptSha256){throw 'BROKER: completed receipt changed.'}
    $result=Get-AdaptivePrivateFunctionalResult $out $receipt $Plan $Admission $Candidate 0
    if ($result.Status -cne 'FUNCTIONAL_POLICY_FINISHED'){throw 'BROKER: completion marker is not terminal.'}
    $result.CompletionMarkerSha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    $result.BundleFileSha256=$bundleHash
    $result.Reused=$true
    $result
}
function Write-AdaptivePrivateFunctionalCompletion {
    param([string]$OutputDirectory,[string]$ReceiptPath,$Plan,$Admission,[string]$BundleFileSha256,[string]$EvaluatorSourceSha256)
    $key=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @($BundleFileSha256,$EvaluatorSourceSha256))
    $path=Assert-AdaptiveStagePath (Join-Path $OutputDirectory "completed-$key.json") -MayNotExist
    $bytes=Get-AdaptiveJsonBytes ([ordered]@{Schema=1;ReplaySha256=$Plan.ReplaySha256;AdmissionSha256=$Admission.AdmissionSha256
        BundleFileSha256=$BundleFileSha256;EvaluatorSourceSha256=$EvaluatorSourceSha256
        Receipt=[IO.Path]::GetFileName($ReceiptPath);ReceiptSha256=(Get-FileHash -LiteralPath $ReceiptPath -Algorithm SHA256).Hash.ToLowerInvariant()})
    if ([IO.File]::Exists($path)){throw 'BROKER: completion marker already exists; reuse before launching.'}
    Write-AdaptiveAtomicBytes $path $bytes
    (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
}
function Invoke-AdaptivePrivateDockerQuery {
    param([string]$Executable,[string[]]$Arguments)
    $info=[Diagnostics.ProcessStartInfo]::new()
    $info.FileName=$Executable;$info.UseShellExecute=$false;$info.CreateNoWindow=$true
    $info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
    foreach($arg in $Arguments){$info.ArgumentList.Add($arg)}
    $p=[Diagnostics.Process]::Start($info)
    try{
        $stdout=$p.StandardOutput.ReadToEndAsync();$stderr=$p.StandardError.ReadToEndAsync()
        if(!$p.WaitForExit(10000)){
            $p.Kill($true);$null=$p.WaitForExit(2000)
            throw 'BROKER: Docker ownership query timed out.'
        }
        if(!$stdout.Wait(1000) -or !$stderr.Wait(1000) -or $p.ExitCode -ne 0){throw 'BROKER: Docker ownership query failed.'}
        $value=$stdout.GetAwaiter().GetResult().Trim()
        if($value.Length -gt 64KB){throw 'BROKER: Docker ownership response exceeds budget.'}
        $value
    }finally{
        if(!$p.HasExited){$p.Kill($true)}
        $p.Dispose()
    }
}
function Get-AdaptivePrivateDockerOwnership {
    param([string]$Executable,[string]$Token,[scriptblock]$Query={param($exe,$arguments) Invoke-AdaptivePrivateDockerQuery $exe $arguments})
    if($Token -cnotmatch '^[a-f0-9]{32}$'){throw 'BROKER: invalid sandbox owner token.'}
    $engine=& $Query $Executable @('info','--format','{{.ID}}|{{.OSType}}')
    if($engine -isnot [string] -or $engine -cnotmatch '^[A-Za-z0-9:_-]{6,128}\|linux$'){throw 'BROKER: Linux Docker engine identity required.'}
    $raw=& $Query $Executable @('ps','-aq','--no-trunc','--filter',"label=ollama-benchmark.functional-session=$Token")
    $ids=@()
    if($raw){
        if($raw -isnot [string]){throw 'BROKER: invalid Docker ownership listing.'}
        $ids=@($raw -split '\r?\n')
        if($ids.Count -gt 128 -or @($ids|Where-Object {$_ -cnotmatch '^[a-f0-9]{64}$'}).Count -or
            @($ids|Sort-Object -Unique).Count -ne $ids.Count){throw 'BROKER: invalid Docker container identity.'}
    }
    [ordered]@{Engine=$engine;Containers=$ids}
}
function Set-AdaptivePrivateFunctionalOwnership {
    param([string]$Directory,[string]$Campaign,[string]$Token,[string]$Engine,[string]$State)
    if($Campaign -cnotmatch '^[a-f0-9]{64}$' -or $Token -cnotmatch '^[a-f0-9]{32}$' -or
        $Engine -cnotmatch '^[A-Za-z0-9:_-]{6,128}\|linux$' -or $State -cnotin @('OWNED_INTENT','CLEARED')){throw 'BROKER: invalid functional ownership.'}
    $path=Assert-AdaptiveStagePath (Join-Path $Directory 'functional-ownership.json') -MayNotExist
    if([IO.File]::Exists($path)){
        $previous=Read-AdaptiveStageJson $path
        if($previous.Schema -ne 1 -or $previous.Campaign -cne $Campaign){throw 'BROKER: invalid functional ownership journal.'}
        if($State -ceq 'OWNED_INTENT' -and $previous.State -cne 'CLEARED'){throw 'BROKER: unresolved functional ownership.'}
        if($State -ceq 'CLEARED' -and ($previous.State -cne 'OWNED_INTENT' -or $previous.Token -cne $Token -or $previous.Engine -cne $Engine)){throw 'BROKER: functional ownership changed.'}
    }elseif($State -ceq 'CLEARED'){throw 'BROKER: functional ownership intent missing.'}
    $record=[ordered]@{Schema=1;Campaign=$Campaign;Token=$Token;Engine=$Engine;State=$State;Utc=[datetime]::UtcNow.ToString('o')}
    Write-AdaptiveAtomicBytes $path (Get-AdaptiveJsonBytes $record) -Replace
}
function Invoke-AdaptivePrivateFunctionalChild {
    param([string]$Python,[string]$RepositoryRoot,[string]$TaskBundle,$Plan,$Admission,$Candidate,$Probe,[datetime]$DeadlineUtc,
        [scriptblock]$Request,[scriptblock]$Admit,[scriptblock]$Journal,[scriptblock]$ProfileStart,[scriptblock]$ProfileVerify,
        [bool]$ThinkingSupported,[scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes})
    $remaining=($DeadlineUtc-[datetime]::UtcNow).TotalSeconds
    if ($remaining -lt 180){return @{Status='FUNCTIONAL_TIME_DEFERRED';Complete=$false}}
    if (!$TaskBundle -or ![IO.File]::Exists($TaskBundle)){return @{Status='FUNCTIONAL_TASK_BUNDLE_REQUIRED';Complete=$false}}
    $bundle=Assert-AdaptiveStagePath $TaskBundle
    $bundleHash=(Get-FileHash -LiteralPath $bundle -Algorithm SHA256).Hash.ToLowerInvariant()
    $sourceHash=Get-AdaptivePrivateEvaluatorSourceHash $RepositoryRoot
    $prior=Get-AdaptivePrivateFunctionalCompletion $Plan $Admission $Candidate $TaskBundle $RepositoryRoot
    if ($prior){return $prior}
    $exe=Get-Command $Python -CommandType Application -ErrorAction SilentlyContinue|Select-Object -First 1
    if (!$exe){return @{Status='FUNCTIONAL_PYTHON_REQUIRED';Complete=$false}}
    $exePath=Assert-AdaptiveStagePath $exe.Source
    $admissionPath=Assert-AdaptiveStagePath (Join-Path $Plan.Directory $Admission.File)
    if ((Get-FileHash -LiteralPath $admissionPath -Algorithm SHA256).Hash -ine $Admission.AdmissionSha256){throw 'BROKER: changed admission.'}
    $out=Assert-AdaptiveStagePath (Join-Path $Plan.Directory "private-functional/$($Admission.AdmissionSha256)") -MayNotExist
    $null=[IO.Directory]::CreateDirectory($out)
    $token=[guid]::NewGuid().ToString('N')
    $receiptPath=Join-Path $out ("invocation-"+$token+".json")
    $dockerExe=Get-Command docker -CommandType Application -ErrorAction SilentlyContinue|Select-Object -First 1
    if(!$dockerExe){return @{Status='FUNCTIONAL_DOCKER_REQUIRED';Complete=$false}}
    $dockerPath=Assert-AdaptiveStagePath $dockerExe.Source
    $engine=Get-AdaptivePrivateDockerOwnership $dockerPath $token
    if($engine.Containers.Count){throw 'BROKER: new functional token already has containers.'}
    $info=[Diagnostics.ProcessStartInfo]::new()
    $info.FileName=$exePath;$info.UseShellExecute=$false;$info.CreateNoWindow=$true
    $info.RedirectStandardInput=$true;$info.RedirectStandardOutput=$true
    # stderr inherited; stdout carries protocol frames only.
    $info.StandardInputEncoding=[Text.UTF8Encoding]::new($false)
    $info.StandardOutputEncoding=[Text.UTF8Encoding]::new($false,$true)
    $info.Environment['PYTHONUTF8']='1'
    foreach($key in @($info.Environment.Keys)){if($key -match '(?i)^OLLAMA_'){$null=$info.Environment.Remove($key)}}
    $hours=([math]::Min(12,($remaining-90)/3600)).ToString('R',[cultureinfo]::InvariantCulture)
    foreach($arg in @('-u',(Join-Path $RepositoryRoot 'quality/run.py'),'--model',$Candidate.Name,'--adaptive-admission',$admissionPath,
        '--private-broker','--private-result',$receiptPath,'--private-deadline-epoch',([DateTimeOffset]::new($DeadlineUtc.ToUniversalTime()).ToUnixTimeSeconds().ToString([cultureinfo]::InvariantCulture)),'--tasks',$bundle,'--output',$out,'--limit','15','--hours',$hours)){$info.ArgumentList.Add($arg)}
    Initialize-AdaptiveOwnedJob
    $job=[AdaptiveBenchmark.OwnedJob]::new();$process=$null;$assigned=$false
    $state=New-AdaptivePrivateBrokerState
    $guard={
        if ($DeadlineUtc -le [datetime]::UtcNow){throw 'BROKER: deadline.'}
        if ([long](& $FreeBytes) -lt (Get-AdaptivePolicy).EmergencyRamBytes){throw 'BROKER: emergency RAM while waiting for evaluator.'}
    }
    try {
        # Docker's daemon is outside the Windows process job. Persist
        # ownership before any possible create, and retain it if the
        # Python process is killed before proving container cleanup.
        Set-AdaptivePrivateFunctionalOwnership $Plan.Directory $Plan.Replay.Campaign $token $engine.Engine 'OWNED_INTENT'
        $process=[Diagnostics.Process]::Start($info)
        # Child issues /api/ps before any Docker operation; no reply until
        # assigned to its own kill-on-close job.
        $job.Assign($process);$assigned=$true
        while($true) {
            $frame=Read-AdaptivePrivateBrokerFrame $process.StandardOutput $DeadlineUtc $guard
            if ($null -eq $frame){break}
            $data=Invoke-AdaptivePrivateBrokerFrame $frame $state $Candidate $Probe $Plan.Replay.Cache $DeadlineUtc $Request $Admit $Journal $ProfileStart $ProfileVerify $ThinkingSupported -FreeBytes $FreeBytes
            $response=ConvertTo-Json -InputObject @{schema=1;id=$frame.id;ok=$true;data=$data} -Depth 32 -Compress
            if ([Text.Encoding]::UTF8.GetByteCount($response) -ge 8MB){throw 'BROKER: response too large.'}
            $write=$process.StandardInput.WriteLineAsync($response)
            while(!$write.IsCompleted){& $guard;Start-Sleep -Milliseconds 100}
            $write.GetAwaiter().GetResult()
            $flush=$process.StandardInput.FlushAsync()
            while(!$flush.IsCompleted){& $guard;Start-Sleep -Milliseconds 100}
            $flush.GetAwaiter().GetResult()
        }
        if (!$process.WaitForExit(5000) -or $state.Owned){throw 'BROKER: evaluator did not exit idle.'}
        $exitUntil=[datetime]::UtcNow.AddSeconds(5)
        while($job.ActiveCount() -gt 0 -and [datetime]::UtcNow -lt $exitUntil){Start-Sleep -Milliseconds 100}
        if ($job.ActiveCount() -ne 0){throw 'BROKER: evaluator descendants remain.'}
        $after=Get-AdaptivePrivateDockerOwnership $dockerPath $token
        if($after.Engine -cne $engine.Engine -or $after.Containers.Count){throw 'BROKER: Docker ownership not cleared; explicit review required.'}
        Set-AdaptivePrivateFunctionalOwnership $Plan.Directory $Plan.Replay.Campaign $token $engine.Engine 'CLEARED'
        $cleanupUntil=[datetime]::UtcNow.AddSeconds(10)
        if (Get-AdaptiveOwnedRunner (& $Request '/api/ps' $null 5 $cleanupUntil $null) $Candidate) {throw 'BROKER: unexpected runner after child exit.'}
        if ([long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes){throw 'BROKER: RAM recovery not confirmed after evaluator.'}
        $code=$process.ExitCode
        if ($code -notin @(0,2)) {return @{Status='FUNCTIONAL_INFRASTRUCTURE_STOP';Complete=$false;ExitCode=$code}}
        if ((Get-FileHash -LiteralPath $bundle -Algorithm SHA256).Hash -ine $bundleHash){throw 'BROKER: task bundle changed during execution.'}
        $result=Get-AdaptivePrivateFunctionalResult $out $receiptPath $Plan $Admission $Candidate $code
        if ((Get-AdaptivePrivateEvaluatorSourceHash $RepositoryRoot) -cne $sourceHash){throw 'BROKER: evaluator source changed during execution.'}
        if ($code -eq 0){
            $result.CompletionMarkerSha256=Write-AdaptivePrivateFunctionalCompletion $out $receiptPath $Plan $Admission $bundleHash $sourceHash
            $result.BundleFileSha256=$bundleHash
        }
        $result.GeneratedThisSession=$state.Generated;$result.BatchesThisSession=$state.Batches
        $result
    } finally {
        # No further inference after failure. Enclosing owner stops Ollama;
        # an unresolved runner intent intentionally requires explicit review.
        if ($process -and !$assigned -and !$process.HasExited){$process.Kill()}
        $job.Dispose()
        if ($process){$process.Dispose()}
        if ($state.Owned){
            $null=& $Journal 'REVIEW_REQUIRED' $Candidate $Probe
            throw 'BROKER: outstanding runner intent; enclosing server must stop and explicit review is required.'
        }
    }
}
 -or $_ -match '\.\.'}).Count -or @($files|Sort-Object -Unique).Count -ne $files.Count -or @('run.py','benchmark_policy.py','evaluator-sources.json'|Where-Object {$_ -cnotin $files}).Count){throw 'BROKER: invalid evaluator source inventory.'}
    $records=@(foreach($name in $files){
        $path=Assert-AdaptiveStagePath (Join-Path $RepositoryRoot "quality/$name")
        [ordered]@{Name=$name;Sha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()}
    })
    Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $records)
}
function Get-AdaptivePrivateFunctionalCompletion {
    param($Plan,$Admission,$Candidate,[string]$TaskBundle,[string]$RepositoryRoot)
    if (!$TaskBundle -or ![IO.File]::Exists($TaskBundle)){return}
    $bundle=Assert-AdaptiveStagePath $TaskBundle
    $bundleHash=(Get-FileHash -LiteralPath $bundle -Algorithm SHA256).Hash.ToLowerInvariant()
    $sourceHash=Get-AdaptivePrivateEvaluatorSourceHash $RepositoryRoot
    $out=Assert-AdaptiveStagePath (Join-Path $Plan.Directory "private-functional/$($Admission.AdmissionSha256)") -MayNotExist
    $key=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @($bundleHash,$sourceHash))
    $path=Assert-AdaptiveStagePath (Join-Path $out "completed-$key.json") -MayNotExist
    if (![IO.File]::Exists($path)){return}
    $marker=Read-AdaptiveStageJson $path
    if ($marker.Schema -ne 1 -or $marker.ReplaySha256 -cne $Plan.ReplaySha256 -or
        $marker.AdmissionSha256 -cne $Admission.AdmissionSha256 -or $marker.BundleFileSha256 -cne $bundleHash -or
        $marker.EvaluatorSourceSha256 -cne $sourceHash -or $marker.Receipt -cnotmatch '^invocation-[a-f0-9]{32}\.json$' -or
        $marker.ReceiptSha256 -cnotmatch '^[a-f0-9]{64}$') {throw 'BROKER: invalid completion marker.'}
    $receipt=Assert-AdaptiveStagePath (Join-Path $out $marker.Receipt)
    if ((Get-FileHash -LiteralPath $receipt -Algorithm SHA256).Hash -ine $marker.ReceiptSha256){throw 'BROKER: completed receipt changed.'}
    $result=Get-AdaptivePrivateFunctionalResult $out $receipt $Plan $Admission $Candidate 0
    if ($result.Status -cne 'FUNCTIONAL_POLICY_FINISHED'){throw 'BROKER: completion marker is not terminal.'}
    $result.CompletionMarkerSha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    $result.BundleFileSha256=$bundleHash
    $result.Reused=$true
    $result
}
function Write-AdaptivePrivateFunctionalCompletion {
    param([string]$OutputDirectory,[string]$ReceiptPath,$Plan,$Admission,[string]$BundleFileSha256,[string]$EvaluatorSourceSha256)
    $key=Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @($BundleFileSha256,$EvaluatorSourceSha256))
    $path=Assert-AdaptiveStagePath (Join-Path $OutputDirectory "completed-$key.json") -MayNotExist
    $bytes=Get-AdaptiveJsonBytes ([ordered]@{Schema=1;ReplaySha256=$Plan.ReplaySha256;AdmissionSha256=$Admission.AdmissionSha256
        BundleFileSha256=$BundleFileSha256;EvaluatorSourceSha256=$EvaluatorSourceSha256
        Receipt=[IO.Path]::GetFileName($ReceiptPath);ReceiptSha256=(Get-FileHash -LiteralPath $ReceiptPath -Algorithm SHA256).Hash.ToLowerInvariant()})
    if ([IO.File]::Exists($path)){throw 'BROKER: completion marker already exists; reuse before launching.'}
    Write-AdaptiveAtomicBytes $path $bytes
    (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
}
function Invoke-AdaptivePrivateDockerQuery {
    param([string]$Executable,[string[]]$Arguments)
    $info=[Diagnostics.ProcessStartInfo]::new()
    $info.FileName=$Executable;$info.UseShellExecute=$false;$info.CreateNoWindow=$true
    $info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
    foreach($arg in $Arguments){$info.ArgumentList.Add($arg)}
    $p=[Diagnostics.Process]::Start($info)
    try{
        $stdout=$p.StandardOutput.ReadToEndAsync();$stderr=$p.StandardError.ReadToEndAsync()
        if(!$p.WaitForExit(10000)){
            $p.Kill($true);$null=$p.WaitForExit(2000)
            throw 'BROKER: Docker ownership query timed out.'
        }
        if(!$stdout.Wait(1000) -or !$stderr.Wait(1000) -or $p.ExitCode -ne 0){throw 'BROKER: Docker ownership query failed.'}
        $value=$stdout.GetAwaiter().GetResult().Trim()
        if($value.Length -gt 64KB){throw 'BROKER: Docker ownership response exceeds budget.'}
        $value
    }finally{
        if(!$p.HasExited){$p.Kill($true)}
        $p.Dispose()
    }
}
function Get-AdaptivePrivateDockerOwnership {
    param([string]$Executable,[string]$Token,[scriptblock]$Query={param($exe,$arguments) Invoke-AdaptivePrivateDockerQuery $exe $arguments})
    if($Token -cnotmatch '^[a-f0-9]{32}$'){throw 'BROKER: invalid sandbox owner token.'}
    $engine=& $Query $Executable @('info','--format','{{.ID}}|{{.OSType}}')
    if($engine -isnot [string] -or $engine -cnotmatch '^[A-Za-z0-9:_-]{6,128}\|linux$'){throw 'BROKER: Linux Docker engine identity required.'}
    $raw=& $Query $Executable @('ps','-aq','--no-trunc','--filter',"label=ollama-benchmark.functional-session=$Token")
    $ids=@()
    if($raw){
        if($raw -isnot [string]){throw 'BROKER: invalid Docker ownership listing.'}
        $ids=@($raw -split '\r?\n')
        if($ids.Count -gt 128 -or @($ids|Where-Object {$_ -cnotmatch '^[a-f0-9]{64}$'}).Count -or
            @($ids|Sort-Object -Unique).Count -ne $ids.Count){throw 'BROKER: invalid Docker container identity.'}
    }
    [ordered]@{Engine=$engine;Containers=$ids}
}
function Set-AdaptivePrivateFunctionalOwnership {
    param([string]$Directory,[string]$Campaign,[string]$Token,[string]$Engine,[string]$State)
    if($Campaign -cnotmatch '^[a-f0-9]{64}$' -or $Token -cnotmatch '^[a-f0-9]{32}$' -or
        $Engine -cnotmatch '^[A-Za-z0-9:_-]{6,128}\|linux$' -or $State -cnotin @('OWNED_INTENT','CLEARED')){throw 'BROKER: invalid functional ownership.'}
    $path=Assert-AdaptiveStagePath (Join-Path $Directory 'functional-ownership.json') -MayNotExist
    if([IO.File]::Exists($path)){
        $previous=Read-AdaptiveStageJson $path
        if($previous.Schema -ne 1 -or $previous.Campaign -cne $Campaign){throw 'BROKER: invalid functional ownership journal.'}
        if($State -ceq 'OWNED_INTENT' -and $previous.State -cne 'CLEARED'){throw 'BROKER: unresolved functional ownership.'}
        if($State -ceq 'CLEARED' -and ($previous.State -cne 'OWNED_INTENT' -or $previous.Token -cne $Token -or $previous.Engine -cne $Engine)){throw 'BROKER: functional ownership changed.'}
    }elseif($State -ceq 'CLEARED'){throw 'BROKER: functional ownership intent missing.'}
    $record=[ordered]@{Schema=1;Campaign=$Campaign;Token=$Token;Engine=$Engine;State=$State;Utc=[datetime]::UtcNow.ToString('o')}
    Write-AdaptiveAtomicBytes $path (Get-AdaptiveJsonBytes $record) -Replace
}
function Invoke-AdaptivePrivateFunctionalChild {
    param([string]$Python,[string]$RepositoryRoot,[string]$TaskBundle,$Plan,$Admission,$Candidate,$Probe,[datetime]$DeadlineUtc,
        [scriptblock]$Request,[scriptblock]$Admit,[scriptblock]$Journal,[scriptblock]$ProfileStart,[scriptblock]$ProfileVerify,
        [bool]$ThinkingSupported,[scriptblock]$FreeBytes={Get-AdaptivePhysicalFreeBytes})
    $remaining=($DeadlineUtc-[datetime]::UtcNow).TotalSeconds
    if ($remaining -lt 180){return @{Status='FUNCTIONAL_TIME_DEFERRED';Complete=$false}}
    if (!$TaskBundle -or ![IO.File]::Exists($TaskBundle)){return @{Status='FUNCTIONAL_TASK_BUNDLE_REQUIRED';Complete=$false}}
    $bundle=Assert-AdaptiveStagePath $TaskBundle
    $bundleHash=(Get-FileHash -LiteralPath $bundle -Algorithm SHA256).Hash.ToLowerInvariant()
    $sourceHash=Get-AdaptivePrivateEvaluatorSourceHash $RepositoryRoot
    $prior=Get-AdaptivePrivateFunctionalCompletion $Plan $Admission $Candidate $TaskBundle $RepositoryRoot
    if ($prior){return $prior}
    $exe=Get-Command $Python -CommandType Application -ErrorAction SilentlyContinue|Select-Object -First 1
    if (!$exe){return @{Status='FUNCTIONAL_PYTHON_REQUIRED';Complete=$false}}
    $exePath=Assert-AdaptiveStagePath $exe.Source
    $admissionPath=Assert-AdaptiveStagePath (Join-Path $Plan.Directory $Admission.File)
    if ((Get-FileHash -LiteralPath $admissionPath -Algorithm SHA256).Hash -ine $Admission.AdmissionSha256){throw 'BROKER: changed admission.'}
    $out=Assert-AdaptiveStagePath (Join-Path $Plan.Directory "private-functional/$($Admission.AdmissionSha256)") -MayNotExist
    $null=[IO.Directory]::CreateDirectory($out)
    $token=[guid]::NewGuid().ToString('N')
    $receiptPath=Join-Path $out ("invocation-"+$token+".json")
    $dockerExe=Get-Command docker -CommandType Application -ErrorAction SilentlyContinue|Select-Object -First 1
    if(!$dockerExe){return @{Status='FUNCTIONAL_DOCKER_REQUIRED';Complete=$false}}
    $dockerPath=Assert-AdaptiveStagePath $dockerExe.Source
    $engine=Get-AdaptivePrivateDockerOwnership $dockerPath $token
    if($engine.Containers.Count){throw 'BROKER: new functional token already has containers.'}
    $info=[Diagnostics.ProcessStartInfo]::new()
    $info.FileName=$exePath;$info.UseShellExecute=$false;$info.CreateNoWindow=$true
    $info.RedirectStandardInput=$true;$info.RedirectStandardOutput=$true
    # stderr inherited; stdout carries protocol frames only.
    $info.StandardInputEncoding=[Text.UTF8Encoding]::new($false)
    $info.StandardOutputEncoding=[Text.UTF8Encoding]::new($false,$true)
    $info.Environment['PYTHONUTF8']='1'
    foreach($key in @($info.Environment.Keys)){if($key -match '(?i)^OLLAMA_'){$null=$info.Environment.Remove($key)}}
    $hours=([math]::Min(12,($remaining-90)/3600)).ToString('R',[cultureinfo]::InvariantCulture)
    foreach($arg in @('-u',(Join-Path $RepositoryRoot 'quality/run.py'),'--model',$Candidate.Name,'--adaptive-admission',$admissionPath,
        '--private-broker','--private-result',$receiptPath,'--private-deadline-epoch',([DateTimeOffset]::new($DeadlineUtc.ToUniversalTime()).ToUnixTimeSeconds().ToString([cultureinfo]::InvariantCulture)),'--tasks',$bundle,'--output',$out,'--limit','15','--hours',$hours)){$info.ArgumentList.Add($arg)}
    Initialize-AdaptiveOwnedJob
    $job=[AdaptiveBenchmark.OwnedJob]::new();$process=$null;$assigned=$false
    $state=New-AdaptivePrivateBrokerState
    $guard={
        if ($DeadlineUtc -le [datetime]::UtcNow){throw 'BROKER: deadline.'}
        if ([long](& $FreeBytes) -lt (Get-AdaptivePolicy).EmergencyRamBytes){throw 'BROKER: emergency RAM while waiting for evaluator.'}
    }
    try {
        # Docker's daemon is outside the Windows process job. Persist
        # ownership before any possible create, and retain it if the
        # Python process is killed before proving container cleanup.
        Set-AdaptivePrivateFunctionalOwnership $Plan.Directory $Plan.Replay.Campaign $token $engine.Engine 'OWNED_INTENT'
        $process=[Diagnostics.Process]::Start($info)
        # Child issues /api/ps before any Docker operation; no reply until
        # assigned to its own kill-on-close job.
        $job.Assign($process);$assigned=$true
        while($true) {
            $frame=Read-AdaptivePrivateBrokerFrame $process.StandardOutput $DeadlineUtc $guard
            if ($null -eq $frame){break}
            $data=Invoke-AdaptivePrivateBrokerFrame $frame $state $Candidate $Probe $Plan.Replay.Cache $DeadlineUtc $Request $Admit $Journal $ProfileStart $ProfileVerify $ThinkingSupported -FreeBytes $FreeBytes
            $response=ConvertTo-Json -InputObject @{schema=1;id=$frame.id;ok=$true;data=$data} -Depth 32 -Compress
            if ([Text.Encoding]::UTF8.GetByteCount($response) -ge 8MB){throw 'BROKER: response too large.'}
            $write=$process.StandardInput.WriteLineAsync($response)
            while(!$write.IsCompleted){& $guard;Start-Sleep -Milliseconds 100}
            $write.GetAwaiter().GetResult()
            $flush=$process.StandardInput.FlushAsync()
            while(!$flush.IsCompleted){& $guard;Start-Sleep -Milliseconds 100}
            $flush.GetAwaiter().GetResult()
        }
        if (!$process.WaitForExit(5000) -or $state.Owned){throw 'BROKER: evaluator did not exit idle.'}
        $exitUntil=[datetime]::UtcNow.AddSeconds(5)
        while($job.ActiveCount() -gt 0 -and [datetime]::UtcNow -lt $exitUntil){Start-Sleep -Milliseconds 100}
        if ($job.ActiveCount() -ne 0){throw 'BROKER: evaluator descendants remain.'}
        $after=Get-AdaptivePrivateDockerOwnership $dockerPath $token
        if($after.Engine -cne $engine.Engine -or $after.Containers.Count){throw 'BROKER: Docker ownership not cleared; explicit review required.'}
        Set-AdaptivePrivateFunctionalOwnership $Plan.Directory $Plan.Replay.Campaign $token $engine.Engine 'CLEARED'
        $cleanupUntil=[datetime]::UtcNow.AddSeconds(10)
        if (Get-AdaptiveOwnedRunner (& $Request '/api/ps' $null 5 $cleanupUntil $null) $Candidate) {throw 'BROKER: unexpected runner after child exit.'}
        if ([long](& $FreeBytes) -lt (Get-AdaptivePolicy).ReserveRamBytes){throw 'BROKER: RAM recovery not confirmed after evaluator.'}
        $code=$process.ExitCode
        if ($code -notin @(0,2)) {return @{Status='FUNCTIONAL_INFRASTRUCTURE_STOP';Complete=$false;ExitCode=$code}}
        if ((Get-FileHash -LiteralPath $bundle -Algorithm SHA256).Hash -ine $bundleHash){throw 'BROKER: task bundle changed during execution.'}
        $result=Get-AdaptivePrivateFunctionalResult $out $receiptPath $Plan $Admission $Candidate $code
        if ((Get-AdaptivePrivateEvaluatorSourceHash $RepositoryRoot) -cne $sourceHash){throw 'BROKER: evaluator source changed during execution.'}
        if ($code -eq 0){
            $result.CompletionMarkerSha256=Write-AdaptivePrivateFunctionalCompletion $out $receiptPath $Plan $Admission $bundleHash $sourceHash
            $result.BundleFileSha256=$bundleHash
        }
        $result.GeneratedThisSession=$state.Generated;$result.BatchesThisSession=$state.Batches
        $result
    } finally {
        # No further inference after failure. Enclosing owner stops Ollama;
        # an unresolved runner intent intentionally requires explicit review.
        if ($process -and !$assigned -and !$process.HasExited){$process.Kill()}
        $job.Dispose()
        if ($process){$process.Dispose()}
        if ($state.Owned){
            $null=& $Journal 'REVIEW_REQUIRED' $Candidate $Probe
            throw 'BROKER: outstanding runner intent; enclosing server must stop and explicit review is required.'
        }
    }
}
