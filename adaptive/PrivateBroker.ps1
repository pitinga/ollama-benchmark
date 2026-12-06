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
            Assert-AdaptiveRunnerProfile $allocation $Probe $State.Allocation
            $effective=& $ProfileVerify $Candidate $Probe $State.Cursor
            if ($effective.Status -cne 'VERIFIED' -or $effective.EffectiveKvCache -cne $Cache -or $effective.FlashAttention -ne $true -or
                ($null -ne $Probe.UseMMap -and ($effective.MMapEnabled -isnot [bool] -or $effective.MMapEnabled -ne $Probe.UseMMap))) {throw 'BROKER: effective runner changed.'}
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
            Assert-AdaptiveRunnerProfile $State.Allocation $Probe
        }
        & $runner
        & $reserve
        $result=(& $Request '/api/generate' $body $Frame.timeout $DeadlineUtc $guard).Data
        & $runner
        & $reserve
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
