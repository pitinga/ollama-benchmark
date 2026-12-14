#requires -Version 7.2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../adaptive/Policy.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Metadata.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Qualification.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Transport.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Runtime.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Checkpoint.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Heuristic.ps1')
$script:Checks=0
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected, got $Actual"};$script:Checks++}
$c=@{Name='example:2b';Digest=('a'*64);Installed=$true;Locality='LOCAL_VERIFIED';TextGeneration=$true}
$p=New-AdaptiveProbe 'probe' 0 8 4096
$script:loaded=$false;$script:events=[Collections.Generic.List[string]]::new();$script:fail=$false;$script:cancelGeneration=$false;$script:shortGeneration=$false;$script:performancePrompts=[Collections.Generic.List[string]]::new()
$request={
    param($path,$body,$timeout,$deadline,$guard,$wallBudget=0)
    if ($guard) {& $guard}
    switch ($path) {
        '/api/tags' {@{Data=@{models=@(@{name=$c.Name;digest=$c.Digest})}}}
        '/api/show' {@{Data=@{capabilities=@('completion','thinking')}}}
        '/api/ps' {@{Data=@{models=@(if($script:loaded){@{name=$c.Name;digest=$c.Digest;context_length=$p.Context;size=2GB;size_vram=0}})}}}
        '/api/generate' {
            if ($body.keep_alive -eq 0) {$script:loaded=$false;$script:events.Add('unload');return @{Data=@{done=$true}}}
            if (!$body.prompt) {$script:loaded=$true;$script:events.Add('load');return @{Data=@{done=$true};WallSec=1}}
            if ($script:fail) {throw 'mock transport failure'}
            $script:events.Add('generate')
            if ($script:cancelGeneration) {
                return @{Cancelled=$true;CancellationReason='GENERATION_WALL_BUDGET';FirstTextSec=1;WallSec=2+$wallBudget;GenerationWallBudgetSec=$wallBudget}
            }
            $answer='valid output';$output=$p.OutputTarget
            if ($p.Kind -ne 'HeuristicReview' -and $body.prompt -notmatch 'policyCode: POLICY-'){
                Assert-Equal $body.raw $true 'performance uses raw continuation'
                Assert-Equal $body.options.num_predict $p.OutputTarget 'production output target preserved'
                $script:performancePrompts.Add($body.prompt)
                if ($script:shortGeneration){$output=16}
            } else {
                Assert-Equal ([bool]$body.raw) $false 'retrieval and heuristic retain normal formatting'
            }
            if ($p.Kind -eq 'HeuristicReview') {$answer='{"issues":["one"],"patch":"Write-Host 1","tests":["verify"]}'}
            if ($body.prompt -match 'policyCode: (POLICY-[a-f0-9]+)') {
                $firstMarker=$Matches[1]
                if($body.prompt -notmatch 'lastCode: (LAST-[a-f0-9]+)'){throw 'missing last marker'}
                $answer="$firstMarker $($Matches[1])";$output=24
            }
            @{Data=@{done=$true;done_reason='stop';eval_count=$output;eval_duration=$output*1e9/12;prompt_eval_count=$p.InputTarget;prompt_eval_duration=$p.InputTarget*1e9/100};Answer=$answer;FirstTextSec=1.0;ThinkingObserved=$false;WallSec=2}
        }
    }
}
$journal={param($state,$candidate,$probe);$script:events.Add($state)}
$admit={param($candidate,$probe);@{Status='PENDING'}}
$free={3GB}
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free
Assert-Equal $d.Status 'OK' 'measurement'
Assert-Equal $d.Samples.Count 2 'repeat count'
Assert-Equal $d.RetrievalPassed $true 'retrieval'
Assert-Equal $d.Samples[0].Rate 12 'API token counter rate'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,generate,generate,generate,unload,CLEARED' 'ownership and reuse'
Assert-Equal (Get-AdaptiveContextDecision $p $d).ContextQualified $true 'runtime feeds ladder'
Assert-Equal $d.MinFreeRamBytes 3GB 'sampled memory'
Assert-Equal $d.MemoryObservation.BeforeLoadFreeBytes 3GB 'before load observation'
Assert-Equal $d.MemoryObservation.MinimumActiveFreeBytes 3GB 'active minimum observation'
Assert-Equal $d.MemoryObservation.AfterUnloadFreeBytes 3GB 'after unload observation'
Assert-Equal $d.MemoryObservation.ObservedSystemFreeRamDropBytes 0 'no inferred usage from constant system RAM'
Assert-Equal $d.MemoryObservation.RunnerAllocationBytes 2GB 'actual runner allocation kept separate'
Assert-Equal $d.MemoryObservation.RunnerGpuAllocationBytes 0 'CPU placement actual'
Assert-Equal $d.MemoryObservation.CalibrationStatus 'OBSERVED_NOT_CALIBRATED' 'not a calibrated prediction'
$script:events.Clear()
$largeRam={if($script:loaded){4GB}else{12GB}}
$largeObservation=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $largeRam
Assert-Equal $largeObservation.Status 'OK' 'large observed RAM delta does not overflow'
Assert-Equal $largeObservation.MemoryObservation.ObservedSystemFreeRamDropBytes 8GB '64-bit runtime RAM observation'
$script:events.Clear()
Assert-Equal $d.Samples[0].Workload 'RAW_CODE_CONTINUATION_V1' 'workload recorded'
Assert-Equal ($d.Samples[0].PromptSha256 -cne $d.Samples[1].PromptSha256) $true 'repeat identities distinct'
Assert-Equal $script:performancePrompts[0] (New-AdaptivePerformancePrompt $p.InputTarget 0) 'fixed prompt across equivalent settings'
Assert-Equal $script:performancePrompts[1] (New-AdaptivePerformancePrompt $p.InputTarget 1) 'second fixed prompt'
Assert-Equal ((New-AdaptivePerformancePrompt 512 0) -cne (New-AdaptivePerformancePrompt 512 1)) $true 'repeat prefixes differ'
Assert-Equal ((New-AdaptivePerformancePrompt 512 0).EndsWith('return value +')) $true 'code continuation boundary'
Assert-Equal $d.Samples[0].InvalidReasons.Count 0 'valid reason list empty'
$script:shortGeneration=$true;$script:events.Clear()
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free
Assert-Equal $d.Status 'INVALID_SAMPLE' 'premature stop remains invalid'
Assert-Equal $d.Samples.Count 2 'invalid attempts retained without retry or replacement'
Assert-Equal ($d.Samples[0].InvalidReasons -join ',') 'OUTPUT_TOO_SHORT' 'short output reason'
Assert-Equal $d.Samples[0].OutputTokens 16 'actual short output count preserved'
Assert-Equal (Get-AdaptiveContextDecision $p $d).RateEvidenceValid $false 'short output cannot qualify'
Assert-Equal (Get-AdaptiveContextDecision $p $d).Prune $false 'short output cannot prune'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,generate,generate,unload,CLEARED' 'short output safely unloads without retrieval'
$script:shortGeneration=$false
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) { @{Status='RAM_ADMISSION_DEFERRED'} } $journal -Request {throw 'must not request'} -FreeBytes $free -RamAdmissionDelay {}
Assert-Equal $d.Status 'RAM_ADMISSION_DEFERRED' 'preflight denial'
$script:ramRetryCount=0;$script:events.Clear()
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) {
    $script:ramRetryCount++
    if ($script:ramRetryCount -eq 1){return @{Status='RAM_ADMISSION_DEFERRED'}}
    @{Status='PENDING';RequiredRamBytes=2GB;DedicatedCreditBytes=0}
} $journal -Request $request -FreeBytes {if($script:loaded){2GB}else{3GB}} -RamAdmissionDelay {}
Assert-Equal $script:ramRetryCount 2 'temporary RAM denial retried before load'
Assert-Equal $d.Status 'OK' 'recovered RAM permits normal measurement'
Assert-Equal $d.MemoryObservation.EstimatedWorkloadRamBytes 2GB 'estimate recorded separately'
Assert-Equal $d.MemoryObservation.ObservedSystemFreeRamDropBytes 1GB 'sampled system-wide delta'
Assert-Equal $d.MemoryObservation.AfterUnloadFreeBytes 3GB 'recovery captured'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,generate,generate,generate,unload,CLEARED' 'exactly one load after admission retry'
$script:events.Clear();$script:fail=$true
$failed=$false
try {Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free|Out-Null}catch{$failed=$true}
Assert-Equal $failed $true 'transport failure stops session'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,unload,REVIEW_REQUIRED' 'failure cleanup and durable review'
$failed=$false
try {Get-AdaptiveOwnedRunner @{Data=@{models=@(@{name='other';digest=('b'*64)})}} $c|Out-Null}catch{$failed=$true}
Assert-Equal $failed $true 'foreign runner rejected'
Assert-Equal ((Get-AdaptivePhysicalFreeBytes) -gt 0) $true 'real host RAM API'
# Explicit Ollama error frame cannot score; malformed protocol stays fatal.
$typedError=$null
try {Assert-AdaptiveGenerationEvent ([ordered]@{error='context canceled';status=500})}catch{$typedError=$_.Exception.Message}
Assert-Equal ($typedError -cmatch '^GENERATION_EVENT_ERROR: CANCELLED status=500 sha256=[a-f0-9]{64}$') $true 'typed server error frame'
foreach($badEvent in @(@{response='incomplete'},@{error='failure';done=$true},@{error=@('bad')},@{error='bad';status=200})){
    $message=$null
    try {Assert-AdaptiveGenerationEvent $badEvent}catch{$message=$_.Exception.Message}
    Assert-Equal ($message -like 'HTTP_ERROR:*') $true 'malformed protocol stays fatal'
}
Assert-AdaptiveGenerationEvent @{done=$false;response='normal'}
Assert-AdaptiveGenerationEvent @{done=$true} -FinalLine
$script:fail=$false;$script:events.Clear()
$originalFixtureRequest=$request
$generationErrorRequest={param($path,$body,$timeout,$deadline,$guard,$wallBudget=0)
    if ($path -ceq '/api/generate' -and $body.prompt){throw $typedError}
    & $originalFixtureRequest $path $body $timeout $deadline $guard $wallBudget
}
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $generationErrorRequest -FreeBytes $free
Assert-Equal $d.Status 'GENERATION_ERROR_DEFERRED' 'typed server error deferred'
Assert-Equal $d.Samples.Count 0 'no invented sample'
Assert-Equal (Get-AdaptiveContextDecision $p $d).Prune $false 'error never prunes'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,unload,CLEARED' 'server error only deferred after cleanup'
$script:events.Clear()
$failed=$false
try {
    Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -FreeBytes $free -Request {
        param($path,$body,$timeout,$deadline,$guard,$wallBudget=0)
        if ($path -ceq '/api/generate' -and $body.keep_alive -eq 0){throw 'fixture unload failure'}
        & $generationErrorRequest $path $body $timeout $deadline $guard $wallBudget
    }|Out-Null
}catch{$failed=$true}
Assert-Equal $failed $true 'server error with failed cleanup stays fatal'
$script:loaded=$false;$script:events.Clear()
foreach($httpFailure in @('HTTP_ERROR: 400 from /api/generate','HTTP_ERROR: 503 from /api/generate','HTTP_TIMEOUT: bounded request timed out.')){
    $script:events.Clear()
    $httpFailureRequest={param($path,$body,$timeout,$deadline,$guard,$wallBudget=0)
        if ($path -ceq '/api/generate' -and $body.prompt){throw $httpFailure}
        & $originalFixtureRequest $path $body $timeout $deadline $guard $wallBudget
    }
    $d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $httpFailureRequest -FreeBytes $free
    Assert-Equal $d.Status 'GENERATION_ERROR_DEFERRED' 'HTTP generation error safely deferred'
    Assert-Equal $d.Samples.Count 0 'no incomplete performance score'
    Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,unload,CLEARED' 'HTTP failure cleanup verified'
}
$script:events.Clear()
$failed=$false
try {
    Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -FreeBytes $free -Request {
        param($path,$body,$timeout,$deadline,$guard,$wallBudget=0)
        if ($path -ceq '/api/generate' -and $body.prompt){throw 'HTTP_ERROR: 404 from /api/generate'}
        & $originalFixtureRequest $path $body $timeout $deadline $guard $wallBudget
    }|Out-Null
}catch{$failed=$true}
Assert-Equal $failed $true 'missing model remains a fatal identity risk'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,unload,REVIEW_REQUIRED' 'ambiguous HTTP failure is not cleared'
$script:loaded=$false;$script:events.Clear()
$p=New-AdaptiveProbe 'forced-hybrid' 12 8 4096
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free
Assert-Equal $d.Status 'PROFILE_UNVERIFIED' 'unsupported placement is isolated'
Assert-Equal $d.Reason 'PLACEMENT_NOT_HONORED' 'specific placement reason'
Assert-Equal $d.Samples.Count 0 'no fabricated GPU sample'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,unload,CLEARED' 'verified unload clears placement-only failure'
Assert-Equal (Get-AdaptiveContextDecision $p $d).Prune $false 'unsupported placement cannot prune'
$p=New-AdaptiveProbe 'probe' 0 8 4096
$script:events.Clear()
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free
Assert-Equal $d.Status 'OK' 'CPU still measures after incompatible hybrid'
$script:events.Clear()
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddSeconds(15)) $admit $journal -Request {throw 'must not request'} -FreeBytes $free
Assert-Equal $d.Status 'TIME_DEFERRED' 'deadline prevents new probe without fatal exception'
Assert-Equal $script:events.Count 0 'deadline opens no ownership intent'
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free -ProfileStart {return 'cursor'} -ProfileVerify {return @{Status='UNVERIFIED'}}
Assert-Equal $d.Status 'PROFILE_UNVERIFIED' 'unverified profile cannot qualify'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,unload,CLEARED' 'unverified profile unloads without inference'
$script:events.Clear()
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free -ProfileStart {return 'cursor'} -ProfileVerify {return @{Status='VERIFIED';EffectiveKvCache='q8_0';FlashAttention=$true}}
Assert-Equal $d.EffectiveProfile.EffectiveKvCache 'q8_0' 'verified profile recorded'
Assert-Equal $d.Status 'OK' 'verified profile measurement'
Assert-Equal (Get-AdaptiveGenerationWallBudget 64) 40.6 '64-token operational wall budget'
Assert-Equal (Get-AdaptiveGenerationWallBudget 192) 91.8 '192-token operational wall budget'
Assert-Equal (Test-AdaptiveGenerationWallBudgetExceeded $null 500 40.6 $false) $false 'no prefill cancellation from decode budget'
Assert-Equal (Test-AdaptiveGenerationWallBudgetExceeded 1 41 40.6 $false) $false 'before cap'
Assert-Equal (Test-AdaptiveGenerationWallBudgetExceeded 1 42 40.6 $false) $true 'over cap'
Assert-Equal (Test-AdaptiveGenerationWallBudgetExceeded 1 42 40.6 $true) $false 'completed stream not cancelled'
Assert-Equal (Test-AdaptiveGenerationWallBudgetExceeded 1 100 0 $false) $false 'disabled for other workloads'
$script:events.Clear();$script:cancelGeneration=$true
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free
Assert-Equal $d.Status 'EARLY_GENERATION_CANCELLED' 'operational cancellation'
Assert-Equal $d.Samples.Count 0 'no invented samples'
Assert-Equal (Get-AdaptiveContextDecision $p $d).Prune $false 'cancelled sample never prunes'
Assert-Equal (Get-AdaptiveContextDecision $p $d).QualityEligible $false 'cancelled sample never qualifies'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,generate,unload,CLEARED' 'owned runner cleaned before continuation'
$script:cancelGeneration=$false
$case=Get-AdaptiveReviewCases|Where-Object Id -eq 'powershell'
$p=New-AdaptiveProbe 'review-powershell' 0 8 16384
$p.Kind='HeuristicReview';$p.OutputTarget=$case.Output
$script:events.Clear()
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free -ReviewCase $case
Assert-Equal $d.Status 'OK' 'heuristic review valid'
Assert-Equal $d.CaseId 'powershell' 'review case identity'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,generate,unload,CLEARED' 'review runtime cleanup'
Write-Host "$script:Checks adaptive runtime assertions passed."

. (Join-Path $PSScriptRoot '../adaptive/Advanced.ps1')
$p=New-AdaptiveProbe 'draft-runtime' 0 8 2048 0 $null 4
$script:events.Clear()
$script:missingSecondDraft=$false
$testProfile={
    param($candidate,$probe,$cursor)
    $n=@($script:events|Where-Object {$_ -ceq 'generate'}).Count
    if ($script:missingSecondDraft -and $n -gt 1){$n=1}
    @{Status='VERIFIED';EffectiveKvCache='q8_0';FlashAttention=$true;SpecType='draft-mtp';DraftCache='q8_0';DraftTokens=4
        DraftState=if($n){'USED'}else{'INITIALIZED'};DraftObservations=$n;DraftGenerated=20*$n;DraftAccepted=10*$n}
}
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free -ProfileStart {'cursor'} -ProfileVerify $testProfile
Assert-Equal $d.Status 'OK' 'verified speculative runtime'
Assert-Equal $d.Samples[0].DraftGenerated 20 'first sample own generated count'
Assert-Equal $d.Samples[1].DraftGenerated 20 'second sample own generated count'
Assert-Equal (Get-AdaptiveContextDecision $p $d).ContextQualified $true 'verified draft qualifies'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,generate,generate,unload,CLEARED' 'speculative runner unloaded'
$script:events.Clear();$script:missingSecondDraft=$true
$d=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free -ProfileStart {'cursor'} -ProfileVerify $testProfile
Assert-Equal $d.Status 'PROFILE_UNVERIFIED' 'second response cannot reuse first draft observation'
Assert-Equal $d.Samples.Count 1 'unverified response not counted'
Assert-Equal (Get-AdaptiveContextDecision $p $d).ContextQualified $false 'missing evidence never qualifies'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,generate,generate,unload,CLEARED' 'missing observation safely unloaded'
Write-Host 'Speculative runtime controls passed.'

# Integration of fresh evidence into the actual runtime probe; raw API bytes
# are not discarded, and a wrong byte count cannot create a sample.
$p=New-AdaptiveProbe 'cpu-amx-fixture' 0 8 4096
$script:loaded=$false;$script:events.Clear()
$script:amxRaw=53802434
$amxRequest={param($path,$body,$timeout,$deadline,$guard,$wallBudget=0)
    $response=& $originalFixtureRequest $path $body $timeout $deadline $guard $wallBudget
    if($path -ceq '/api/ps' -and $script:loaded){$response.Data.models[0].size_vram=$script:amxRaw}
    $response
}
$amxLog=@'
time=x level=INFO msg="starting llama-server" cmd="llama-server -ngl 0 --cache-type-k q8_0 --cache-type-v q8_0 --flash-attn on"
load_tensors: CPU_Mapped model buffer size = 80.00 MiB
load_tensors: AMX model buffer size = 51.31 MiB
llama_kv_cache: CPU KV buffer size = 4.00 MiB
llama_context: CPU compute buffer size = 23.00 MiB
llama_kv_cache: type_k = 'q8_0', type_v = 'q8_0'
llama_context: flash_attn = 1
'@
$amxStart={param($candidate,$probe) 'fixture-cursor'}
$amxVerify={param($candidate,$probe,$cursor) Get-AdaptiveRunnerLaunchEvidence $amxLog q8_0 -Probe $probe}
$amxResult=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $amxRequest -FreeBytes $free -ProfileStart $amxStart -ProfileVerify $amxVerify
Assert-Equal $amxResult.Status 'OK' 'verified CPU AMX probe'
Assert-Equal $amxResult.RuntimeGpuBytes 0 'effective CPU allocation'
Assert-Equal $amxResult.RuntimeReportedGpuBytes 53802434 'raw API allocation retained'
Assert-Equal $amxResult.MemoryObservation.RunnerReportedGpuAllocationBytes 53802434 'raw memory telemetry retained'
Assert-Equal $amxResult.MemoryObservation.GpuAccounting 'CPU_AMX_RECONCILED' 'explicit accounting method'
$script:amxRaw++
$script:events.Clear()
$badAmx=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $amxRequest -FreeBytes $free -ProfileStart $amxStart -ProfileVerify $amxVerify
Assert-Equal $badAmx.Status 'PROFILE_UNVERIFIED' 'unexplained bytes rejected'
Assert-Equal $badAmx.Samples.Count 0 'no incorrect sample'
Assert-Equal ($script:events -join ',') 'OWNED_INTENT,load,unload,CLEARED' 'safe cleanup after unreconciled bytes'

# The auto-placement result cannot silently change from reconciled CPU to
# reported GPU when fresh accounting evidence disappears between checks.
$p=New-AdaptiveProbe 'auto-amx-fixture' -1 8 4096
$script:amxRaw=53802434
$script:events.Clear()
$script:amxVerifyCalls=0
$changingAmxVerify={param($candidate,$probe,$cursor)
    $script:amxVerifyCalls++
    if($script:amxVerifyCalls -eq 1){Get-AdaptiveRunnerLaunchEvidence $amxLog q8_0 -Probe $probe}
    else{@{Status='VERIFIED';EffectiveKvCache='q8_0';FlashAttention=$true}}
}
$accountingFailed=$false
try{Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $amxRequest -FreeBytes $free -ProfileStart $amxStart -ProfileVerify $changingAmxVerify|Out-Null}
catch{$accountingFailed=$_.Exception.Message -ceq 'PROFILE: GPU accounting changed within probe.'}
Assert-Equal $accountingFailed $true 'changed auto accounting fails closed'
Assert-Equal $script:loaded $false 'accounting failure unloads owned runner'
Write-Host 'CPU AMX reconciliation controls passed.'

# Reproduce the known deferral shape without claiming the missing raw
# Ollama message. The second measurement must be independent and exact.
$p=New-AdaptiveProbe 'context-4096' 0 4 4096
$first=@{Id=$p.Id;Context=4096;Status='GENERATION_ERROR_DEFERRED';Reason=('GENERATION_EVENT_ERROR: UNCLASSIFIED status=0 sha256='+('a'*64));GenerationDiagnostic=@{IdleVerified=$true;Phase='PERFORMANCE';EffectiveCache='q4_0'};Samples=@()}
$state=@{GenerationRetries=0}
$script:retryCalls=0;$script:idleCalls=0
$again={ $script:retryCalls++;@{Id=$p.Id;Context=4096;Status='OK';Samples=@(@{Status='OK';Rate=25})} }
$recovered=Invoke-AdaptiveGenerationRetry $first $state $c $p ([datetime]::UtcNow.AddMinutes(10)) {$script:idleCalls++} $again {8GB}
Assert-Equal $recovered.Status 'OK' 'recover exact deferred configuration'
Assert-Equal $recovered.GenerationRetry.Attempts 2 'bounded recovery receipt'
Assert-Equal $recovered.GenerationRetry.FirstReason $first.Reason 'preserve original diagnosis'
Assert-Equal $script:idleCalls 1 'must verify idle before retry'
Assert-Equal $script:retryCalls 1 'one retry only'
$null=Invoke-AdaptiveGenerationRetry $first $state $c $p ([datetime]::UtcNow.AddMinutes(10)) {} $again {8GB}
Assert-Equal $script:retryCalls 1 'retry budget exhausted'
$state.GenerationRetries=0
$first.GenerationDiagnostic.IdleVerified=$false
$null=Invoke-AdaptiveGenerationRetry $first $state $c $p ([datetime]::UtcNow.AddMinutes(10)) {throw 'must not retry unresolved ownership'} $again {8GB}
Assert-Equal $script:retryCalls 1 'no retry without proven idle'
$first.GenerationDiagnostic.IdleVerified=$true
$null=Invoke-AdaptiveGenerationRetry $first $state $c $p ([datetime]::UtcNow.AddSeconds(100)) {} $again {8GB}
Assert-Equal $script:retryCalls 1 'no retry near deadline'
$persist=Invoke-AdaptiveGenerationRetry $first $state $c $p ([datetime]::UtcNow.AddMinutes(10)) {} {$first} {8GB}
Assert-Equal $persist.Status 'GENERATION_ERROR_DEFERRED' 'persistent generation error stays deferred'
Assert-Equal $persist.GenerationRetry.FinalReason $first.Reason 'persistent failure retained'
try{Assert-AdaptiveGenerationEvent @{error='failed to decode batch'}}catch{$typed=$_.Exception.Message}
Assert-Equal ($typed -cmatch '^GENERATION_EVENT_ERROR: DECODE status=0 sha256=[a-f0-9]{64}$') $true 'safe decode classification'
try{Assert-AdaptiveGenerationEvent @{error='invalid kv cache type'}}catch{$typed=$_.Exception.Message}
Assert-Equal ($typed -cmatch '^GENERATION_EVENT_ERROR: CACHE status=0 sha256=[a-f0-9]{64}$') $true 'safe cache classification'
Write-Host 'Bounded generation recovery controls passed.'

# Current frontier retrieval tests: validate actual generated challenge,
# request wiring and exact scoring, not only a synthetic Boolean.
$fp=Get-AdaptiveFrontierPolicy
$p=New-AdaptiveProbe 'frontier-retrieval' 0 4 $fp.MinimumContext -Frontier
$challenge=New-AdaptiveFrontierRetrievalChallenge $p.InputTarget
Assert-Equal ($challenge.First.Substring(7) -cne $challenge.Last.Substring(5)) $true 'markers independent'
Assert-Equal ([regex]::Matches($challenge.Prompt,[regex]::Escape($challenge.First)).Count) 1 'first marker not repeated'
Assert-Equal ([regex]::Matches($challenge.Prompt,[regex]::Escape($challenge.Last)).Count) 1 'last marker not repeated'
Assert-Equal ($challenge.Prompt.IndexOf($challenge.First) -lt $challenge.Prompt.Length/4) $true 'first marker early'
Assert-Equal ($challenge.Prompt.IndexOf($challenge.Last) -gt $challenge.Prompt.Length*0.9) $true 'last marker late'
Assert-Equal ($challenge.Prompt -match 'Ignore this reference') $false 'no contradictory instruction'
$reply=@{Data=@{done=$true;done_reason='stop';prompt_eval_count=$p.InputTarget;eval_count=24};Answer="$($challenge.First) $($challenge.Last)";ThinkingObserved=$false}
Assert-Equal (Get-AdaptiveFrontierRetrievalDiagnostic $p $challenge $reply).Passed $true 'both independent markers required'
Assert-Equal (Get-AdaptiveFrontierRetrievalDiagnostic $p $challenge $reply).EvidenceValid $true 'valid retrieval measurement'
$reply.Answer="POLICY-$($challenge.Last.Substring(5)) $($challenge.Last)"
Assert-Equal (Get-AdaptiveFrontierRetrievalDiagnostic $p $challenge $reply).Passed $false 'cannot derive first from last'
Assert-Equal (Get-AdaptiveFrontierRetrievalDiagnostic $p $challenge $reply).EvidenceValid $true 'wrong answer is cognitive failure not technical deferral'
$reply.Answer="$($challenge.First) $($challenge.Last)"
$reply.Data.prompt_eval_count=1
Assert-Equal (Get-AdaptiveFrontierRetrievalDiagnostic $p $challenge $reply).Passed $false 'short context refused'
$reply.Data.prompt_eval_count=$p.Context
Assert-Equal (Get-AdaptiveFrontierRetrievalDiagnostic $p $challenge $reply).Passed $false 'overflow refused'
Assert-Equal (Get-AdaptiveFrontierRetrievalDiagnostic $p $challenge $reply).EvidenceValid $false 'overflow is not cognitive evidence'
$reply.Data.prompt_eval_count='5300'
Assert-Equal (Get-AdaptiveFrontierRetrievalDiagnostic $p $challenge $reply).EvidenceValid $false 'numeric string is not token evidence'
$reply.Data.prompt_eval_count=$p.InputTarget;$reply.ThinkingObserved=$true
Assert-Equal (Get-AdaptiveFrontierRetrievalDiagnostic $p $challenge $reply).Passed $false 'thinking refused'
$reply.ThinkingObserved=$false;$reply.Data.done_reason='length'
Assert-Equal (Get-AdaptiveFrontierRetrievalDiagnostic $p $challenge $reply).Passed $false 'truncated answer refused'
Write-Host 'Independent frontier retrieval evidence controls passed.'

$script:loaded=$false;$script:fail=$false;$script:cancelGeneration=$false;$script:shortGeneration=$false;$script:events.Clear()
$performanceOnly=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free
Assert-Equal $performanceOnly.RetrievalStatus 'DEFERRED_TO_QUALITY' 'A/B do not spend time on cognitive challenge'
Assert-Equal $performanceOnly.RetrievalPassed $false 'unmeasured retrieval not reported as pass'
Assert-Equal (Get-AdaptiveContextDecision $p $performanceOnly).ContextQualified $true 'performance independent of deferred retrieval'
$frontierRuntime=Invoke-AdaptiveRuntimeProbe $c $p ([datetime]::UtcNow.AddMinutes(10)) $admit $journal -Request $request -FreeBytes $free -EvaluateRetrieval
Assert-Equal $frontierRuntime.RetrievalPassed $true 'frontier runtime uses independent markers'
Assert-Equal $frontierRuntime.RetrievalDiagnostic.Method 'INDEPENDENT_CONTEXT_MARKERS_V2' 'runtime persists diagnostic'
Assert-Equal (Get-AdaptiveContextDecision $p $frontierRuntime).ContextQualified $true 'representative frontier mock qualifies'

# Real loopback transport: a final JSON event without a line delimiter must
# notify the observer exactly once, including when it contains the first text.
$listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$listener.Start()
$fixtureJob=$null
try {
    $fixturePort=$listener.LocalEndpoint.Port
    $fixtureJob=Start-ThreadJob -ArgumentList $listener -ScriptBlock {
        param($testListener)
        $socket=$testListener.AcceptTcpClient()
        try {
            $network=$socket.GetStream()
            $requestReader=[IO.StreamReader]::new($network)
            while (($header=$requestReader.ReadLine()) -ne '') {if($null -eq $header){throw 'missing request headers'}}
            $bodyBytes=[Text.Encoding]::UTF8.GetBytes('{"response":"final text","done":true}')
            $headerBytes=[Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: $($bodyBytes.Length)`r`nConnection: close`r`n`r`n")
            $network.Write($headerBytes,0,$headerBytes.Length)
            $network.Write($bodyBytes,0,$bodyBytes.Length)
            $network.Flush()
        } finally {$socket.Dispose()}
    }
    $script:observedText=0
    $reply=Invoke-AdaptiveLocalRequest '/api/generate' @{stream=$true} 15 ([datetime]::UtcNow.AddSeconds(20)) -Port $fixturePort -FirstTextObserver {$script:observedText++}
    Assert-Equal $reply.Answer 'final text' 'unterminated final line response'
    Assert-Equal $script:observedText 1 'unterminated final event notifies first text exactly once'
} finally {
    $listener.Stop()
    if($fixtureJob){$fixtureJob|Remove-Job -Force}
}

# Real stalled response: send first text, then never finish within timeout.
$listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$listener.Start()
$fixtureJob=$null
try {
    $fixturePort=$listener.LocalEndpoint.Port
    $fixtureJob=Start-ThreadJob -ArgumentList $listener -ScriptBlock {
        param($testListener)
        $socket=$testListener.AcceptTcpClient()
        try {
            $network=$socket.GetStream()
            $requestReader=[IO.StreamReader]::new($network)
            while (($header=$requestReader.ReadLine()) -ne '') {if($null -eq $header){throw 'missing request headers'}}
            $bodyBytes=[Text.Encoding]::UTF8.GetBytes('{"response":"first text","done":false}'+"`n")
            $headerBytes=[Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 1024`r`nConnection: close`r`n`r`n")
            $network.Write($headerBytes,0,$headerBytes.Length)
            $network.Write($bodyBytes,0,$bodyBytes.Length)
            $network.Flush()
            Start-Sleep -Seconds 12
        } finally {$socket.Dispose()}
    }
    $script:observedText=0
    $timeoutError=$null
    try {Invoke-AdaptiveLocalRequest '/api/generate' @{stream=$true} 5 ([datetime]::UtcNow.AddSeconds(30)) -Port $fixturePort -FirstTextObserver {$script:observedText++}|Out-Null}
    catch {$timeoutError=$_.Exception.Message}
    Assert-Equal $script:observedText 1 'stalled response observed first text'
    Assert-Equal $timeoutError 'HTTP_TIMEOUT: bounded request timed out.' 'stalled stream retains timeout classification'
} finally {
    $listener.Stop()
    if($fixtureJob){$fixtureJob|Remove-Job -Force}
}
