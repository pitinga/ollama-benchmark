#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Qualification','Runtime','Advanced','Checkpoint','Download','PrivateBroker')){. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$c=@{Name='benchmark-model:latest';Digest=('a'*64)}
$p=New-AdaptiveProbe 'functional-16k' 0 8 16384 256 $false
$script:loaded=$false;$script:events=[Collections.Generic.List[string]]::new()
$script:cache='q4_0'
$request={
    param($path,$body,$timeout,$until,$guard)
    if($guard){& $guard}
    switch($path){
        '/api/ps' {$rows=@();if($script:loaded){$rows=@(@{name=$c.Name;digest=$c.Digest;context_length=16384;size=4GB;size_vram=0})};return @{Data=@{models=$rows}}}
        '/api/tags' {return @{Data=@{models=@(@{name=$c.Name;digest=$c.Digest})}}}
        '/api/generate' {
            if($body.keep_alive -eq 0){$script:loaded=$false;$script:events.Add('unload');return @{Data=@{done=$true}}}
            if($body.prompt -ceq ''){$script:loaded=$true;$script:events.Add('load');return @{Data=@{done=$true}}}
            $script:events.Add('generate')
            return @{Data=@{done=$true;done_reason='stop';response='answer';prompt_eval_count=40;eval_count=20}}
        }
        default {throw "Unexpected $path"}
    }
}
$admit={param($candidate,$probe) @{Status='PENDING'}}
$journal={param($status,$candidate,$probe) $script:events.Add($status)}
$start={param($candidate,$probe) 'cursor'}
$verify={param($candidate,$probe,$cursor) @{Status='VERIFIED';EffectiveKvCache=$script:cache;FlashAttention=$true;MMapEnabled=$false}}
$deadline=[datetime]::UtcNow.AddMinutes(5)
$free={8GB}
function Frame([int]$Id,$Body,$Path='/api/generate'){@{schema=1;id=$Id;path=$Path;body=$Body;timeout=30}}
$body=@{model=$c.Name;prompt='task';options=(Get-AdaptiveRuntimeOptions $p 1024);raw=$false;stream=$false;keep_alive='5m';think=$false}
$state=New-AdaptivePrivateBrokerState
for($i=1;$i -le 5;$i++){
    $data=Invoke-AdaptivePrivateBrokerFrame (Frame $i $body) $state $c $p 'q4_0' $deadline $request $admit $journal $start $verify $true -FreeBytes $free
    Assert-Equal $data.response 'answer' 'generation returned'
}
Assert-Equal $state.Generated 5 'five responses'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,generate,generate,generate,generate,generate' 'one load per batch'
$null=Invoke-AdaptivePrivateBrokerFrame (Frame 6 @{model=$c.Name;keep_alive=0;stream=$false}) $state $c $p 'q4_0' $deadline $request $admit $journal $start $verify $true -FreeBytes $free
Assert-Equal $state.Owned $false 'runner unloaded before eval'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,generate,generate,generate,generate,generate,unload,CLEARED' 'journal cleanup'
$state=New-AdaptivePrivateBrokerState
$bad=@{};foreach($k in $body.Keys){$bad[$k]=$body[$k]}
$bad.options=@{};foreach($k in $body.options.Keys){$bad.options[$k]=$body.options[$k]};$bad.options.num_ctx=8192
Assert-Throws {Invoke-AdaptivePrivateBrokerFrame (Frame 1 $bad) $state $c $p 'q4_0' $deadline $request $admit $journal $start $verify $true -FreeBytes $free} 'changed settings'
Assert-Equal $state.Owned $false 'rejected before load'
$state=New-AdaptivePrivateBrokerState
$script:cache='q8_0'
Assert-Throws {Invoke-AdaptivePrivateBrokerFrame (Frame 1 $body) $state $c $p 'q4_0' $deadline $request $admit $journal $start $verify $true -FreeBytes $free} 'wrong effective cache'
Assert-Equal $state.Generated 0 'no generation before effective evidence'
Assert-Equal $state.Owned $true 'failure leaves intent for cleanup'
$script:loaded=$false;$script:cache='q4_0'
$state=New-AdaptivePrivateBrokerState
Assert-Throws {Invoke-AdaptivePrivateBrokerFrame (Frame 2 $null '/api/ps') $state $c $p 'q4_0' $deadline $request $admit $journal $start $verify $true -FreeBytes $free} 'out of sequence'
$stream=[IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes(('{"schema":1,"id":1}'+[char]10)))
$reader=[IO.StreamReader]::new($stream)
try{Assert-Equal (Read-AdaptivePrivateBrokerFrame $reader $deadline {}).id 1 'bounded frame read'}finally{$reader.Dispose()}
# Validate receipt and incomplete coverage, using synthetic results.
$root=Join-Path ([IO.Path]::GetTempPath()) ('private-broker-result-'+[guid]::NewGuid())
try{
    $runId='d'*64;$admission=@{AdmissionSha256=('b'*64)}
    $plan=@{ReplaySha256=('e'*64);Replay=@{Cache='q4_0';Probe=$p}}
    $dir=Join-Path $root $runId;$null=[IO.Directory]::CreateDirectory($dir)
    $selected=[Collections.Generic.List[object]]::new()
    $results=[ordered]@{}
    foreach($suite in @('aider-polyglot','evalplus','multipl-e')){
        foreach($i in 1..15){$selected.Add(@($suite,"task-$i"))}
        $results[$suite]=@{scheduled=15;attempted=5;passed=0;decision='SUSPENDED_ZERO_FIRST_BLOCK'}
    }
    $summary=@{manifest=@{protocol='functional-adaptive-v2';model=$c.Name;digest=$c.Digest;options=(Get-AdaptiveRuntimeOptions $p 1024)
        source=@{admission_sha256=$admission.AdmissionSha256;replay_sha256=$plan.ReplaySha256;transport='PRIVATE_PARENT_STDIO_V1';effective_kv_cache='q4_0';flash_attention=$true}
        selected=$selected.ToArray();bundle_sha256=('f'*64)};results=$results}
    $summaryPath=Join-Path $dir 'summary.json'
    Write-AdaptiveAtomicBytes $summaryPath (Get-AdaptiveJsonBytes $summary)
    $receiptPath=Join-Path $root 'receipt.json'
    $receipt=@{schema=1;admission_sha256=$admission.AdmissionSha256;run=$runId;summary_sha256=(Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash.ToLowerInvariant();exit_code=0;cohort_profile='initial'}
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt)
    $result=Get-AdaptivePrivateFunctionalResult $root $receiptPath $plan $admission $c 0
    Assert-Equal $result.Status 'FUNCTIONAL_POLICY_FINISHED' 'subset policy completed'
    Assert-Equal $result.Complete $false 'subset never full quality'
    Assert-Equal $result.Suites.Count 3 'three actual cohorts'
    Assert-Equal $result.Suites[0].Unexecuted 10 'unexecuted count'
    # Parent completion marker is scoped to exact raw bundle and evaluator.
    $bundle=Join-Path $root 'tasks.json';[IO.File]::WriteAllText($bundle,'fixture bundle')
    $bundleHash=(Get-FileHash -LiteralPath $bundle -Algorithm SHA256).Hash.ToLowerInvariant()
    $repo=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    $sourceHash=Get-AdaptivePrivateEvaluatorSourceHash $repo
    $sourceFixture=Join-Path $root 'source-fixture';$fixtureQuality=Join-Path $sourceFixture 'quality';$null=[IO.Directory]::CreateDirectory($fixtureQuality)
    $sourceManifest=Read-AdaptiveStageJson (Join-Path $repo 'quality/evaluator-sources.json')
    foreach($sourceName in $sourceManifest.files){Copy-Item -LiteralPath (Join-Path $repo "quality/$sourceName") -Destination $fixtureQuality}
    Assert-Equal (Get-AdaptivePrivateEvaluatorSourceHash $sourceFixture) $sourceHash 'identical evaluator inventory'
    [IO.File]::AppendAllText((Join-Path $fixtureQuality 'benchmark_policy.py'),"`n# validator revision fixture`n")
    Assert-Equal ((Get-AdaptivePrivateEvaluatorSourceHash $sourceFixture) -cne $sourceHash) $true 'validator change invalidates functional identity'
    $plan.Directory=Join-Path $root 'campaign'
    $out=Join-Path $plan.Directory "private-functional/$($admission.AdmissionSha256)"
    $null=[IO.Directory]::CreateDirectory($out)
    [IO.Directory]::Move($dir,(Join-Path $out $runId))
    $dir=Join-Path $out $runId;$summaryPath=Join-Path $dir 'summary.json'
    $receiptPath=Join-Path $out ('invocation-'+('1'*32)+'.json')
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt)
    $null=Write-AdaptivePrivateFunctionalCompletion $out $receiptPath $plan $admission $bundleHash $sourceHash
    $cached=Get-AdaptivePrivateFunctionalCompletion $plan $admission $c $bundle $repo
    Assert-Equal $cached.Reused $true 'terminal subset reused without server'
    Assert-Equal $cached.Complete $false 'subset still pending full corpus'
    [IO.File]::AppendAllText($bundle,'changed')
    Assert-Equal ($null -eq (Get-AdaptivePrivateFunctionalCompletion $plan $admission $c $bundle $repo)) $true 'changed bundle requires evaluation'
    [IO.File]::WriteAllText($bundle,'fixture bundle')
    $receipt.cohort_profile='expanded-v6'
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
    Assert-Throws {Get-AdaptivePrivateFunctionalResult $out $receiptPath $plan $admission $c 0} 'false full coverage rejected'
    Assert-Throws {Get-AdaptivePrivateFunctionalCompletion $plan $admission $c $bundle $repo} 'changed child receipt rejected by marker'
    $receipt.cohort_profile='initial'
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
    # A full-profile fixture uses exactly the known 22 cohort names.
    $cohorts=@('evalplus','aider-polyglot','multipl-e','evalplus-mbpp','multipl-e-java','multipl-e-typescript',
        'aider-java','aider-javascript','exercism-java','exercism-javascript','exercism-typescript','exercism-groovy',
        'godot-llm-bench','godot-mobile','gradle-testkit','swe-polybench-java','swe-polybench-javascript',
        'swe-polybench-typescript','swe-polybench-python','multi-swe-bench-java','multi-swe-bench-javascript','multi-swe-bench-typescript')
    $fullSelected=[Collections.Generic.List[object]]::new()
    $fullResults=[ordered]@{}
    foreach($suite in $cohorts){
        foreach($i in 1..15){$fullSelected.Add(@($suite,"task-$i"))}
        $fullResults[$suite]=@{scheduled=15;attempted=5;passed=0;decision='SUSPENDED_ZERO_FIRST_BLOCK'}
    }
    $summary.manifest.selected=$fullSelected.ToArray();$summary.results=$fullResults
    Write-AdaptiveAtomicBytes $summaryPath (Get-AdaptiveJsonBytes $summary) -Replace
    $receipt.cohort_profile='expanded-v6';$receipt.summary_sha256=(Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
    $full=Get-AdaptivePrivateFunctionalResult $out $receiptPath $plan $admission $c 0
    Assert-Equal $full.Complete $true 'all 22 terminal cohorts accepted'
    $receipt.cohort_profile='expanded-v5'
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
    Assert-Throws {Get-AdaptivePrivateFunctionalResult $out $receiptPath $plan $admission $c 0} '22 cohorts cannot masquerade as operational 15'
    $receipt.cohort_profile='expanded-v6'
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
    # Positive exact operational subset; never mark full quality complete.
    $summary.manifest.selected=@($fullSelected.ToArray()|Where-Object {$_[0] -notmatch '^(swe-polybench|multi-swe-bench)-'})
    $partialResults=[ordered]@{}
    foreach($name in $cohorts[0..14]){$partialResults[$name]=$fullResults[$name]}
    $summary.results=$partialResults
    Write-AdaptiveAtomicBytes $summaryPath (Get-AdaptiveJsonBytes $summary) -Replace
    $receipt.cohort_profile='expanded-v5';$receipt.summary_sha256=(Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
    $partial=Get-AdaptivePrivateFunctionalResult $out $receiptPath $plan $admission $c 0
    Assert-Equal $partial.OperationalSubsetComplete $true 'exact 15 cohort operational subset'
    Assert-Equal $partial.Complete $false 'operational subset never full quality'
    $summary.manifest.selected=$fullSelected.ToArray();$summary.results=$fullResults
    Write-AdaptiveAtomicBytes $summaryPath (Get-AdaptiveJsonBytes $summary) -Replace
    $receipt.cohort_profile='expanded-v6';$receipt.summary_sha256=(Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
    Assert-Equal $full.Suites.Count 22 'full cohort count'
    $summary.results['evalplus'].attempted=0
    Write-AdaptiveAtomicBytes $summaryPath (Get-AdaptiveJsonBytes $summary) -Replace
    $receipt.summary_sha256=(Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
    Assert-Throws {Get-AdaptivePrivateFunctionalResult $out $receiptPath $plan $admission $c 0} 'zero attempts cannot justify suspended cohort'
    $summary.results['evalplus'].attempted=5
    $summary.manifest.selected[1]=$summary.manifest.selected[0]
    Write-AdaptiveAtomicBytes $summaryPath (Get-AdaptiveJsonBytes $summary) -Replace
    $receipt.summary_sha256=(Get-FileHash -LiteralPath $summaryPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-AdaptiveAtomicBytes $receiptPath (Get-AdaptiveJsonBytes $receipt) -Replace
    Assert-Throws {Get-AdaptivePrivateFunctionalResult $out $receiptPath $plan $admission $c 0} 'duplicate selected task rejected even if receipt updated'
    [IO.File]::AppendAllText($summaryPath,' ')
    Assert-Throws {Get-AdaptivePrivateFunctionalResult $out $receiptPath $plan $admission $c 0} 'tampered receipt rejected'
}finally{if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
Write-Host 'Private functional broker controls passed.'


# A valid initialization does not prove that a particular answer used draft.
$script:loaded=$false;$script:events.Clear();$script:cache='q4_0'
$dp=New-AdaptiveProbe 'functional-draft' 0 8 16384 256 $false 4
$draftBody=@{model=$c.Name;prompt='task';options=(Get-AdaptiveRuntimeOptions $dp 1024);raw=$false;stream=$false;keep_alive='5m';think=$false}
$draftVerify={
    param($candidate,$probe,$cursor)
    $n=@($script:events|Where-Object {$_ -ceq 'generate'}).Count
    @{Status='VERIFIED';EffectiveKvCache='q4_0';FlashAttention=$true;MMapEnabled=$false;DraftTokens=4;SpecType='draft-mtp'
        DraftCache='q4_0';DraftState=if($n){'USED'}else{'INITIALIZED'};DraftObservations=$n;DraftGenerated=($n*20);DraftAccepted=($n*10)}
}
$state=New-AdaptivePrivateBrokerState
$data=Invoke-AdaptivePrivateBrokerFrame (Frame 1 $draftBody) $state $c $dp 'q4_0' $deadline $request $admit $journal $start $draftVerify $true -FreeBytes $free
Assert-Equal $data.response 'answer' 'fresh draft counter permits answer'
$stale={param($candidate,$probe,$cursor) @{Status='VERIFIED';EffectiveKvCache='q4_0';FlashAttention=$true;MMapEnabled=$false;DraftTokens=4
    SpecType='draft-mtp';DraftCache='q4_0';DraftState='USED';DraftObservations=1;DraftGenerated=20;DraftAccepted=10}}
Assert-Throws {Invoke-AdaptivePrivateBrokerFrame (Frame 2 $draftBody) $state $c $dp 'q4_0' $deadline $request $admit $journal $start $stale $true -FreeBytes $free} 'stale draft counters cannot score next answer'
Assert-Equal $state.Generated 1 'unverified generation not delivered'
Write-Host 'Speculative broker usage controls passed.'

$token='a'*32
$query={param($exe,$arguments)
    if($arguments[0] -ceq 'info'){return 'test-engine|linux'}
    Assert-Equal $arguments[-1] "label=ollama-benchmark.functional-session=$token" 'exact owner filter'
    return ('c'*64)
}
$owned=Get-AdaptivePrivateDockerOwnership 'fixture' $token $query
Assert-Equal $owned.Containers.Count 1 'owned sandbox detected'
Assert-Throws {Get-AdaptivePrivateDockerOwnership 'fixture' 'invalid' $query} 'invalid token rejected'
Assert-Throws {Get-AdaptivePrivateDockerOwnership 'fixture' $token {param($exe,$arguments) if($arguments[0] -ceq 'info'){'test-engine|linux'}else{'foreign'}}} 'invalid container id rejected'
Write-Host 'Functional Docker ownership diagnostics passed.'
