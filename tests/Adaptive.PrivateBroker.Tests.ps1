#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Qualification','Runtime','Advanced','PrivateBroker')){. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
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
Write-Host 'Private functional broker controls passed.'
