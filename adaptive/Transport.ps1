#requires -Version 7.2
function Test-AdaptiveGenerationWallBudgetExceeded {
    param($FirstTextSec,[double]$ElapsedSec,[double]$BudgetSec,[bool]$FinalReceived)
    if ($FinalReceived -or $BudgetSec -le 0 -or $null -eq $FirstTextSec -or $FirstTextSec -lt 0 -or $ElapsedSec -lt $FirstTextSec) {return $false}
    if (![double]::IsFinite([double]$FirstTextSec) -or ![double]::IsFinite($ElapsedSec) -or ![double]::IsFinite($BudgetSec)) {return $false}
    ($ElapsedSec-$FirstTextSec -gt $BudgetSec)
}
# Ollama sends explicit error objects (optionally with status) in NDJSON.
# Keep these distinct from malformed protocol. Never log raw server text.
function Assert-AdaptiveGenerationEvent {
    param([Alias('Event')]$GenerationEvent,[switch]$FinalLine)
    if ($GenerationEvent -isnot [Collections.IDictionary]){throw 'HTTP_ERROR: generation event not an object.'}
    if ($GenerationEvent.Contains('error')){
        if ($GenerationEvent.error -isnot [string] -or [string]::IsNullOrWhiteSpace($GenerationEvent.error) -or
            $GenerationEvent.error.Length -gt 16384 -or @($GenerationEvent.Keys|Where-Object {$_ -cnotin @('error','status')}).Count -or
            ($GenerationEvent.Contains('status') -and ($GenerationEvent.status -isnot [ValueType] -or $GenerationEvent.status -is [bool] -or
                $GenerationEvent.status -lt 400 -or $GenerationEvent.status -gt 599 -or [math]::Floor([double]$GenerationEvent.status) -ne $GenerationEvent.status))){
            throw 'HTTP_ERROR: malformed generation error event.'
        }
        $errorHash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($GenerationEvent.error))).ToLowerInvariant()
        $errorStatus=if($GenerationEvent.Contains('status')){[int]$GenerationEvent.status}else{0}
        $errorKind=switch -Regex ($GenerationEvent.error){
            '^(?:context canceled|context deadline exceeded)$' {'CANCELLED';break}
            '(?i)out of memory|not enough memory|insufficient memory' {'RESOURCE';break}
            '(?i)kv[ _-]?cache|cache slot|cache type' {'CACHE';break}
            '(?i)failed to decode|decode batch|decode error' {'DECODE';break}
            '(?i)runner.*(?:exit|terminated|crash)|unexpected EOF|connection reset' {'RUNNER';break}
            '(?i)context length|context window|prompt too long' {'CONTEXT';break}
            default {'UNCLASSIFIED'}
        }
        throw "GENERATION_EVENT_ERROR: $errorKind status=$errorStatus sha256=$errorHash"
    }
    if ($GenerationEvent.done -isnot [bool]){throw 'HTTP_ERROR: generation event missing Boolean done.'}
    if ($FinalLine -and !$GenerationEvent.done){throw 'HTTP_ERROR: incomplete stream.'}
}
# Bounded local-only transport, with no proxy or redirects.
function Wait-AdaptiveHttpTask {
    param([System.Threading.Tasks.Task]$Task,[System.Threading.CancellationTokenSource]$Cancellation,
        [Alias('Guard')][scriptblock]$HttpWaitGuard,[Alias('DuringWait')][scriptblock]$HttpWaitBudgetGuard)
    while (!$Task.IsCompleted) {
        $Cancellation.Token.ThrowIfCancellationRequested()
        if ($HttpWaitGuard) {& $HttpWaitGuard}
        if ($HttpWaitBudgetGuard) {& $HttpWaitBudgetGuard}
        Start-Sleep -Milliseconds 100
    }
    $Cancellation.Token.ThrowIfCancellationRequested()
    if ($HttpWaitGuard) {& $HttpWaitGuard}
    $Task.GetAwaiter().GetResult()
}
function Invoke-AdaptiveLocalRequest {
    param(
        [Parameter(Mandatory)][ValidateSet('/api/version','/api/tags','/api/show','/api/ps','/api/generate')][string]$Path,
        [hashtable]$Body,
        [Parameter(Mandatory)][int]$TimeoutSeconds,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,
        [Alias('Guard')][scriptblock]$HttpRequestGuard,
        [ValidateRange(0,1800)][double]$GenerationWallBudgetSec=0,
        [ValidateRange(11434,65535)][int]$Port=11434,
        [scriptblock]$FirstTextObserver
    )
    $seconds=[math]::Min($TimeoutSeconds,($DeadlineUtc-[datetime]::UtcNow).TotalSeconds)
    if ($seconds -le 0) {throw 'TIME_BUDGET: no request time remaining.'}
    $cts=[Threading.CancellationTokenSource]::new([timespan]::FromSeconds($seconds))
    $handler=[Net.Http.HttpClientHandler]::new()
    $handler.UseProxy=$false;$handler.AllowAutoRedirect=$false;$handler.UseCookies=$false
    $client=[Net.Http.HttpClient]::new($handler)
    $client.Timeout=[Threading.Timeout]::InfiniteTimeSpan
    $req=[Net.Http.HttpRequestMessage]::new($(if($null -eq $Body){[Net.Http.HttpMethod]::Get}else{[Net.Http.HttpMethod]::Post}),"http://127.0.0.1:$Port$Path")
    $resp=$null;$reader=$null;$stream=$null
    $watch=[Diagnostics.Stopwatch]::StartNew()
    $answer=[Text.StringBuilder]::new();$line=[Text.StringBuilder]::new()
    $first=$null;$thinking=$false;$final=$null;$total=0
    $streaming=($null -ne $Body -and $Body.stream -eq $true)
    if ($GenerationWallBudgetSec -gt 0 -and (!$streaming -or $Path -cne '/api/generate')) {
        $req.Dispose();$client.Dispose();$cts.Dispose()
        throw 'WALL_BUDGET: permitted only for streamed generation.'
    }
    $budgetGuard={
        if (Test-AdaptiveGenerationWallBudgetExceeded $first $watch.Elapsed.TotalSeconds $GenerationWallBudgetSec ($null -ne $final)) {
            throw [System.OperationCanceledException]::new('ADAPTIVE_GENERATION_WALL_BUDGET')
        }
    }
    try {
        if ($null -ne $Body) {$req.Content=[Net.Http.StringContent]::new((ConvertTo-Json -InputObject $Body -Depth 16 -Compress),[Text.Encoding]::UTF8,'application/json')}
        $resp=Wait-AdaptiveHttpTask ($client.SendAsync($req,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cts.Token)) $cts $HttpRequestGuard
        if (!$resp.IsSuccessStatusCode) {throw "HTTP_ERROR: $([int]$resp.StatusCode) from $Path"}
        $stream=Wait-AdaptiveHttpTask ($resp.Content.ReadAsStreamAsync($cts.Token)) $cts $HttpRequestGuard
        $reader=[IO.StreamReader]::new($stream,[Text.UTF8Encoding]::new($false,$true))
        $buffer=[char[]]::new(4096)
        while ($true) {
            $count=Wait-AdaptiveHttpTask ($reader.ReadAsync($buffer,0,$buffer.Length)) $cts $HttpRequestGuard $budgetGuard
            if (!$count) {break}
            $total+=$count
            if ($total -gt 4MB) {throw 'HTTP_ERROR: response exceeds character limit.'}
            $chunk=[string]::new($buffer,0,$count)
            if (!$streaming) {$null=$line.Append($chunk);continue}
            $parts=$chunk.Split([char]10)
            for ($i=0;$i -lt $parts.Length;$i++) {
                $null=$line.Append($parts[$i])
                if ($i -eq $parts.Length-1) {continue}
                $text=$line.ToString().Trim();$null=$line.Clear()
                if (!$text) {continue}
                if ($null -ne $final) {throw 'HTTP_ERROR: unexpected data after final event.'}
                $part=ConvertFrom-Json -InputObject $text -AsHashtable -ErrorAction Stop
                Assert-AdaptiveGenerationEvent $part
                if ($part.thinking) {$thinking=$true}
                if ($part.response) {
                    if ($null -eq $first) {
                        $first=$watch.Elapsed.TotalSeconds
                        if ($FirstTextObserver){$null=& $FirstTextObserver; if ($HttpRequestGuard){& $HttpRequestGuard}}
                    }
                    $null=$answer.Append([string]$part.response)
                }
                if ($part.done) {$final=$part}
            }
            & $budgetGuard
        }
        if (!$streaming) {
            $final=ConvertFrom-Json -InputObject $line.ToString() -AsHashtable -ErrorAction Stop
            if ($final -isnot [System.Collections.IDictionary]) {throw 'HTTP_ERROR: invalid response.'}
            if($Path -ceq '/api/generate' -and $final.Contains('error')){Assert-AdaptiveGenerationEvent $final}
            if($final.error){throw 'HTTP_ERROR: invalid response.'}
        } elseif ($line.ToString().Trim()) {
            if ($null -ne $final) {throw 'HTTP_ERROR: unexpected trailing data.'}
            $part=ConvertFrom-Json -InputObject $line.ToString() -AsHashtable -ErrorAction Stop
            Assert-AdaptiveGenerationEvent $part -FinalLine
            if ($part.thinking) {$thinking=$true}
            if ($part.response) {if ($null -eq $first) {$first=$watch.Elapsed.TotalSeconds};$null=$answer.Append([string]$part.response)}
            $final=$part
        }
        if ($null -eq $final -or ($streaming -and $final.done -ne $true)) {throw 'HTTP_ERROR: missing final metrics.'}
        [pscustomobject]@{Data=$final;Answer=$answer.ToString();ThinkingObserved=$thinking;FirstTextSec=$first;WallSec=$watch.Elapsed.TotalSeconds}
    } catch {
        if ($_.Exception -is [System.OperationCanceledException] -and $_.Exception.Message -ceq 'ADAPTIVE_GENERATION_WALL_BUDGET') {
            # No partial token count, speed or answer is returned as evidence.
            return [pscustomobject]@{Cancelled=$true;CancellationReason='GENERATION_WALL_BUDGET';FirstTextSec=$first
                WallSec=$watch.Elapsed.TotalSeconds;GenerationWallBudgetSec=$GenerationWallBudgetSec}
        }
        # Only actual cancellation of this bounded request is classified as
        # timeout. Guard/identity/protocol failures retain their original error.
        $cancelError=$_.Exception
        while ($cancelError -and $cancelError -isnot [OperationCanceledException]){$cancelError=$cancelError.InnerException}
        if ($cancelError -and $cts.IsCancellationRequested){
            if ([datetime]::UtcNow -ge $DeadlineUtc){throw 'TIME_BUDGET: campaign deadline reached.'}
            throw 'HTTP_TIMEOUT: bounded request timed out.'
        }
        throw
    } finally {
        $cts.Cancel()
        if ($reader) {$reader.Dispose()} elseif ($stream) {$stream.Dispose()}
        if ($resp) {$resp.Dispose()}
        $req.Dispose();$client.Dispose();$cts.Dispose()
    }
}
function Get-AdaptivePhysicalFreeBytes {
    if ($IsWindows) {
        if (!('OllamaBenchmark.NativeMemory' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace OllamaBenchmark {
    public static class NativeMemory {
        [StructLayout(LayoutKind.Sequential)]
        private struct Status {
            public uint Length, Load;
            public ulong Total, Available, TotalPage, AvailablePage, TotalVirtual, AvailableVirtual, Extended;
        }
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool GlobalMemoryStatusEx(ref Status s);
        public static long AvailableBytes() {
            var s = new Status(); s.Length = (uint)Marshal.SizeOf<Status>();
            if (!GlobalMemoryStatusEx(ref s)) throw new InvalidOperationException("GlobalMemoryStatusEx failed.");
            return checked((long)s.Available);
        }
    }
}
'@
        }
        return [OllamaBenchmark.NativeMemory]::AvailableBytes()
    }
    if ($IsLinux) {
        foreach ($line in [IO.File]::ReadLines('/proc/meminfo')) {
            if ($line -match '^MemAvailable:\s+(\d+)\s+kB') {return [long]$Matches[1]*1KB}
        }
    }
    throw 'RAM_MONITOR: unavailable physical memory probe.'
}
