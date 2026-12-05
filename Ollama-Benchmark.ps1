#requires -Version 7.2
<#
Ollama Overnight Benchmark 3.3 — Windows / PowerShell 7
Run with no arguments. Local synthetic repository fixtures only. Generated code is never executed.
Default: 12-hour active wall-clock budget per invocation, 2 GiB RAM reserve, 1.5 GiB emergency floor.
Resume the same unfinished campaign simply by running this script again. No model deletion.
#>
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'Continue'
$script:Version = '3.3'
$script:Deadline = [datetime]::UtcNow.AddHours(12)
$TimeoutSeconds = 420
$MinFreeRamGiB = 2.0
$AbortFreeRamGiB = 1.5
$ReserveDiskGiB = 15.0
$DownloadBudgetGiB = 43.0
$base = 'http://127.0.0.1:11434'
$OutputDirectory = Join-Path $PSScriptRoot 'ollama-benchmark-overnight'
$lock = $null
$client = [System.Net.Http.HttpClient]::new()
$client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
$script:ownsModel = $false
$script:peakPressure = $false
$script:minimumRam = [double]::PositiveInfinity
$script:lastRamCheck = [datetime]::MinValue
$script:thinkSupported = $false
$script:thinkingMode = $false
$script:batch = 0
$script:Model = ''
$script:awake = $false
$script:state = $null
$script:root = $null
$script:records = [System.Collections.Generic.List[object]]::new()
$script:recordKeys = @{}
$script:models = [ordered]@{
    'qwen3.5:4b' = 4.0
    'qwen2.5-coder:3b' = 2.0
    'granite4.2:3b' = 2.3
    'ministral-3:3b' = 3.2
    'qwen3:4b-instruct-2507-q4_K_M' = 2.7
    'qwen3.5:2b' = 3.1
    'qwen2.5-coder:7b' = 4.8
    'granite4.2:8b' = 5.4
    'ministral-3:8b' = 6.1
    'qwen3.5:9b-q4_K_M' = 6.7
    'mimo-v2.6:9b-q4_K_M' = 6.7
}
$script:metadata = @{}
$script:modelNotes = @{}
$script:threads = @(0,2,4,6,8,10,12)
$script:cpuSamples = [System.Collections.Generic.List[double]]::new()
$script:pageSamples = [System.Collections.Generic.List[double]]::new()
$script:lastPerfCheck = [datetime]::MinValue
$script:lastReport = [datetime]::MinValue
$script:RetryDelaySeconds = 3
$ModelsDirectory = $env:OLLAMA_MODELS
if (!$ModelsDirectory) { $ModelsDirectory = [Environment]::GetEnvironmentVariable('OLLAMA_MODELS','User') }
if (!$ModelsDirectory) { $ModelsDirectory = [Environment]::GetEnvironmentVariable('OLLAMA_MODELS','Machine') }
if (!$ModelsDirectory) { $ModelsDirectory = Join-Path $HOME '.ollama\models' }
$ModelsDirectory = [Environment]::ExpandEnvironmentVariables($ModelsDirectory)
function Log([string]$Text,[string]$Color='White') {
    $line = '[{0:yyyy-MM-dd HH:mm:ss}] {1}' -f (Get-Date),$Text
    Write-Host $line -ForegroundColor $Color
    if ($script:root) { try { Add-Content -LiteralPath (Join-Path $script:root 'run.log') -Value $line -Encoding utf8 } catch { Write-Warning "Log write failed: $($_.Exception.Message)" } }
}
function Save-Json($Value,[string]$Path) {
    $tmp = "$Path.tmp"
    ConvertTo-Json -InputObject $Value -Depth 30 | Set-Content -LiteralPath $tmp -Encoding utf8
    [IO.File]::Move($tmp,$Path,$true)
}
function Assert-Time {
    if ([datetime]::UtcNow -ge $script:Deadline) { throw 'TIME_BUDGET: invocation time limit reached; resume by running the same script.' }
}
function Get-DiskFreeGiB([string]$Path) {
    $driveRoot = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path))
    ([IO.DriveInfo]::new($driveRoot)).AvailableFreeSpace / 1GB
}
# The measured high-water mark is a conservative proxy for disk consumption on
# the model volume, not an exact per-blob attribution. Concurrent writes can be
# charged too; released space never refunds the budget.
function Update-DownloadUsage([switch]$Guard) {
    if ($null -ne $script:state.PendingDownload) {
        $p=$script:state.PendingDownload
        $used=[math]::Max(0.0,[double]$p.StartFreeGiB-(Get-DiskFreeGiB $ModelsDirectory))
        $delta=[math]::Max(0.0,$used-[double]$p.ChargedGiB)
        if ($delta -gt 0) {
            $p.ChargedGiB=[double]$p.ChargedGiB+$delta
            $script:state.DownloadBudgetUsed=[double]$script:state.DownloadBudgetUsed+$delta
            Save-Json $script:state (Join-Path $script:root 'state.json')
        }
    }
    if ($Guard) {
        if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) {throw 'DISK_LIMIT: model volume below reserve.'}
        if ((Get-DiskFreeGiB $script:root) -lt 5) {throw 'DISK_LIMIT: report volume below reserve.'}
        if ([double]$script:state.DownloadBudgetUsed -ge $DownloadBudgetGiB) {throw 'DOWNLOAD_BUDGET: measured download budget exhausted.'}
        if ((Get-FreeRamGiB) -lt $AbortFreeRamGiB) {$script:peakPressure=$true;throw 'RAM_HARD: insufficient RAM during download.'}
    }
}
function Complete-DownloadAccounting {
    if ($null -ne $script:state.PendingDownload) {
        Update-DownloadUsage
        $script:state.PendingDownload=$null
        Save-Json $script:state (Join-Path $script:root 'state.json')
    }
}
function Get-FreeRamGiB {
    try {
        $os=Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 5 -ErrorAction Stop
        if ($null -eq $os.FreePhysicalMemory) {throw 'FreePhysicalMemory missing.'}
        [math]::Round($os.FreePhysicalMemory / 1MB, 3)
    } catch {$script:peakPressure=$true;throw "RAM_HARD: cannot measure physical memory: $($_.Exception.Message)"}
}
function Measure-Ram([switch]$Force,[switch]$Guard) {
    if (!$Force -and ([datetime]::UtcNow - $script:lastRamCheck).TotalSeconds -lt 2) { return }
    $script:lastRamCheck = [datetime]::UtcNow
    $ramNow = Get-FreeRamGiB
    $script:minimumRam = [math]::Min($script:minimumRam,$ramNow)
    if ($Guard -and $ramNow -lt $AbortFreeRamGiB) { $script:peakPressure = $true; throw "RAM_HARD: $ramNow GiB free; floor $AbortFreeRamGiB GiB." }
    if (([datetime]::UtcNow - $script:lastPerfCheck).TotalSeconds -ge 5) {
        $script:lastPerfCheck = [datetime]::UtcNow
        try {
            $cpu = Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -OperationTimeoutSec 5 -ErrorAction Stop
            if ($null -ne $cpu.PercentProcessorTime) { $script:cpuSamples.Add([double]$cpu.PercentProcessorTime) }
            $mem = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory -OperationTimeoutSec 5 -ErrorAction Stop
            if ($null -ne $mem.PagesInputPersec) { $script:pageSamples.Add([double]$mem.PagesInputPersec) }
        } catch { } # Optional system-wide counters; unavailable counters remain blank.
    }
}
function Invoke-Api {
    param([string]$Path,[hashtable]$Body,[int]$Timeout=30)
    $p = @{Uri="$base$Path";TimeoutSec=$Timeout;ErrorAction='Stop'}
    if ($script:Deadline -gt [datetime]::UtcNow) { $p.TimeoutSec=[math]::Max(1,[math]::Min($Timeout,[int][math]::Ceiling(($script:Deadline-[datetime]::UtcNow).TotalSeconds))) }
    if ($null -ne $Body) { $p.Method='Post';$p.ContentType='application/json';$p.Body=($Body|ConvertTo-Json -Depth 15 -Compress) }
    else { $p.Method='Get' }
    Invoke-RestMethod @p
}
function Get-Running { @((Invoke-Api '/api/ps').models | Where-Object { $null -ne $_ }) }
function Clear-Model {
    $running = @(Get-Running)
    if (@($running | Where-Object name -ne $script:Model).Count) { throw 'CONCURRENT: another model is loaded; close other Ollama chats.' }
    if (@($running | Where-Object name -eq $script:Model).Count) {
        $null = Invoke-Api '/api/generate' @{model=$script:Model;prompt='';keep_alive=0;stream=$false} 60
        $until = [datetime]::UtcNow.AddSeconds(30)
        do { if (@(Get-Running).Count -eq 0) { return };Start-Sleep -Milliseconds 300 } while ([datetime]::UtcNow -lt $until)
        throw 'CLEANUP: model did not unload.'
    }
}
function Get-Options([int]$Gpu,[int]$Thread,[int]$Ctx,[int]$OutputTokens) {
    # Omit num_thread for Auto; explicit GPU -1 is automatic runtime placement.
    $o = @{num_gpu=$Gpu;num_ctx=$Ctx;num_predict=$OutputTokens;temperature=0;seed=42}
    if ($Thread -gt 0) { $o.num_thread=$Thread }
    if ($script:batch -gt 0) { $o.num_batch=$script:batch }
    $o
}
function Get-Rate([double]$Count,[double]$Ns) { if ($Count -gt 0 -and $Ns -gt 0) { return $Count*1e9/$Ns }; 0.0 }
function Get-Median($Values) {
    $s=@($Values|Where-Object {$null -ne $_}|Sort-Object)
    if (!$s.Count) { return $null }
    $mid=[int][math]::Floor($s.Count/2)
    if ($s.Count%2) { return [double]$s[$mid] }
    ([double]$s[$mid-1]+[double]$s[$mid])/2
}
function Get-Hash([string]$Text) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
}
function Get-JobHash([object[]]$Jobs) {
    $data=@(foreach ($j in $Jobs) {
        [ordered]@{Id=$j.Id;Kind=$j.Kind;Target=$j.Target;Output=$j.Output;Case=$j.Case}
    })
    Get-Hash (ConvertTo-Json -InputObject $data -Depth 20 -Compress)
}
function Get-RecordKey([string]$Phase,[string]$Name,[string]$Digest,[int]$Gpu,[int]$Thread,[int]$Ctx,[string]$Variant,[bool]$Think,[int]$Batch,[string]$JobHash) {
    Get-Hash (ConvertTo-Json -InputObject @($script:Version,$Phase,$Name,$Digest,$Gpu,$Thread,$Ctx,$Variant,$Think,$Batch,$JobHash) -Compress)
}
function Move-CorruptRecord([string]$Path,[string]$Reason) {
    $dir=Join-Path (Join-Path $script:root 'in-progress') 'quarantine'
    $null=New-Item -ItemType Directory -Path $dir -Force
    $dest=Join-Path $dir ((Split-Path $Path -Leaf)+'.'+[guid]::NewGuid().ToString('N')+'.bad')
    Move-Item -LiteralPath $Path -Destination $dest -ErrorAction Stop
    Log "Quarantined $(Split-Path $Path -Leaf): $Reason" Yellow
}
function Import-Records {
    foreach ($f in Get-ChildItem -LiteralPath (Join-Path $script:root 'records') -Filter '*.json' -File) {
        try {
            $r=Get-Content -LiteralPath $f.FullName -Raw|ConvertFrom-Json -ErrorAction Stop
            if ($r.Version -ne $script:Version -or $r.Key -notmatch '^[a-f0-9]{64}
function Save-Record($Row) {
    Save-Json $Row (Join-Path (Join-Path $script:root 'records') "$($Row.Key).json")
    $script:recordKeys[$Row.Key]=$Row
    $script:records.Add($Row)
    # Remove obsolete partial files only after the final record has been atomically persisted.
    foreach ($suffix in @('.json','-result.json')) {
        $partial=Join-Path (Join-Path $script:root 'in-progress') ($Row.Key+$suffix)
        if (Test-Path -LiteralPath $partial) {Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue}
    }
}
function Pull-Model([string]$Name) {
    # API streams progress. Cancel if disk falls below reserve; downloaded blobs are not deleted.
    $cts=[Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds([math]::Max(1,[math]::Min(3600,($script:Deadline-[datetime]::UtcNow).TotalSeconds))))
    $req=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post,"$base/api/pull")
    $req.Content=[Net.Http.StringContent]::new((@{model=$Name;stream=$true}|ConvertTo-Json -Compress),[Text.Encoding]::UTF8,'application/json')
    $response=$null;$reader=$null;$done=$false;$lastCheck=[datetime]::MinValue
    try {
        $task=$client.SendAsync($req,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cts.Token)
        while (!$task.IsCompleted) { $cts.Token.ThrowIfCancellationRequested();Assert-Time;if (([datetime]::UtcNow-$lastCheck).TotalSeconds -ge 2) {$lastCheck=[datetime]::UtcNow;Update-DownloadUsage -Guard};Start-Sleep -Milliseconds 250 }
        $response=$task.GetAwaiter().GetResult();$null=$response.EnsureSuccessStatusCode()
        Update-DownloadUsage -Guard
        $reader=[IO.StreamReader]::new($response.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult())
        while ($true) {
            $task=$reader.ReadLineAsync($cts.Token).AsTask()
            while (!$task.IsCompleted) {
                $cts.Token.ThrowIfCancellationRequested();Assert-Time
                if (([datetime]::UtcNow-$lastCheck).TotalSeconds -ge 2) {
                    $lastCheck=[datetime]::UtcNow
                    Update-DownloadUsage -Guard
                }
                Start-Sleep -Milliseconds 250
            }
            $line=$task.GetAwaiter().GetResult();if ($null -eq $line) { break };if (!$line.Trim()) { $cts.Token.ThrowIfCancellationRequested();Assert-Time;Update-DownloadUsage -Guard;continue }
            $part=$line|ConvertFrom-Json
            if ($part.error) { throw [string]$part.error }
            if (([datetime]::UtcNow-$lastCheck).TotalSeconds -ge 2) {
                $lastCheck=[datetime]::UtcNow
                Update-DownloadUsage -Guard
            }
            $pct=if ($part.total -gt 0) {[math]::Min(100,[int](100*$part.completed/$part.total))} else {-1}
            Write-Progress -Id 3 -Activity "Downloading $Name" -Status ([string]$part.status) -PercentComplete $pct
            if ($part.status -eq 'success') {$done=$true;break}
        }
        if (!$done) {throw 'Download stream ended without success.'}
        Update-DownloadUsage -Guard
    } finally {
        Write-Progress -Id 3 -Activity "Downloading $Name" -Completed
        $cts.Cancel();if ($reader) {$reader.Dispose()};if ($response) {$response.Dispose()};$req.Dispose();$cts.Dispose()
    }
}

function Invoke-Stream([string]$Prompt, [hashtable]$Options, [string]$Label) {
    $payload = @{ model = $script:Model; prompt = $Prompt; stream = [bool]$Prompt; keep_alive = '5m'; options = $Options }
    if ($script:thinkSupported) { $payload.think = $script:thinkingMode }
    $body = $payload | ConvertTo-Json -Depth 10 -Compress
    $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds([math]::Max(1,[math]::Min($TimeoutSeconds,($script:Deadline - [datetime]::UtcNow).TotalSeconds))))
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "$base/api/generate")
    $req.Content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
    $resp = $null; $reader = $null; $last = $null; $first = $null; $firstText = $null
    $answer = [System.Text.StringBuilder]::new(); $chunks = 0; $thinking = $false; $chars = 0; $lastUpdate = -10.0
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        Write-Host "    $Label - waiting for first token..." -ForegroundColor DarkCyan
        $headerTask = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token)
        while (!$headerTask.IsCompleted) {
            $cts.Token.ThrowIfCancellationRequested(); Measure-Ram -Guard; Assert-Time
            if ($watch.Elapsed.TotalSeconds - $lastUpdate -ge 2) {
                Write-Progress -Id 2 -Activity $Label -Status ('{0:N1}s | waiting for server response' -f $watch.Elapsed.TotalSeconds)
                $lastUpdate = $watch.Elapsed.TotalSeconds
            }
            Start-Sleep -Milliseconds 100
        }
        $resp = $headerTask.GetAwaiter().GetResult()
        if (!$resp.IsSuccessStatusCode) {
            $message = $resp.Content.ReadAsStringAsync($cts.Token).GetAwaiter().GetResult()
            throw "HTTP $([int]$resp.StatusCode): $message"
        }
        $reader = [System.IO.StreamReader]::new($resp.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult())
        while ($true) {
            # .NET 6+ cancellation-aware line reads.
            $task = $reader.ReadLineAsync($cts.Token).AsTask()
            while (!$task.IsCompleted) {
                $cts.Token.ThrowIfCancellationRequested(); Measure-Ram -Guard; Assert-Time
                if ($watch.Elapsed.TotalSeconds - $lastUpdate -ge 2) {
                    Write-Progress -Id 2 -Activity $Label -Status ('{0:N1}s | {1} text chunks received' -f $watch.Elapsed.TotalSeconds, $chunks)
                    $lastUpdate = $watch.Elapsed.TotalSeconds
                }
                Start-Sleep -Milliseconds 100
            }
            $line = $task.GetAwaiter().GetResult()
            if ($null -eq $line) { break }
            if ([string]::IsNullOrWhiteSpace($line)) { $cts.Token.ThrowIfCancellationRequested();Measure-Ram -Guard;Assert-Time;continue }
            $part = $line | ConvertFrom-Json
            if ($part.error) { throw [string]$part.error }
            if ($part.thinking) { $thinking = $true; if ($null -eq $first) { $first = $watch.Elapsed.TotalSeconds } }
            if ($part.response) {
                if ($null -eq $first) { $first = $watch.Elapsed.TotalSeconds }
                if ($null -eq $firstText) { $firstText = $watch.Elapsed.TotalSeconds }
                $chunks++; $chars += ([string]$part.response).Length; $null = $answer.Append([string]$part.response)
            }
            if ($watch.Elapsed.TotalSeconds - $lastUpdate -ge 1) {
                Write-Progress -Id 2 -Activity $Label -Status ('{0:N1}s | {1} text chunks received' -f $watch.Elapsed.TotalSeconds, $chunks)
                $lastUpdate = $watch.Elapsed.TotalSeconds
            }
            if ($part.done -eq $true) { $last = $part; break }
            $cts.Token.ThrowIfCancellationRequested(); Measure-Ram -Guard; Assert-Time
        }
        $watch.Stop()
        Measure-Ram -Force -Guard; Assert-Time
        if ($null -eq $last) { throw 'Stream ended without final metrics.' }
        [pscustomobject]@{ Metrics = $last; WallSec = $watch.Elapsed.TotalSeconds; FirstSec = $first; FirstTextSec = $firstText; Thinking = $thinking; TextChars = $chars; Answer = $answer.ToString() }
    }
    finally {
        Write-Progress -Id 2 -Activity $Label -Completed
        $cts.Cancel()
        if ($reader) { $reader.Dispose() }
        if ($resp) { $resp.Dispose() }
        $req.Dispose(); $cts.Dispose()
    }
}

# Synthetic, versioned fixtures: none of the user's actual files are read.
# The rubric is intentionally transparent: matching terms is not proof of correctness.
$script:cases = @(
    [pscustomobject]@{Id='java-concurrency';Technology='Java';Prompt=@'
Review and minimally fix this file for Java 25. Preserve input order, propagate task failures, and ensure executor shutdown, including on exception. Return a corrected method and tests.
--- src/main/java/example/Batch.java ---
import java.util.*;
import java.util.concurrent.*;
class Batch {
  List<String> fetch(List<Callable<String>> jobs) throws Exception {
    var pool = Executors.newVirtualThreadPerTaskExecutor();
    var values = new ArrayList<String>();
    for (var job : jobs) pool.submit(() -> { values.add(job.call()); return null; });
    return values;
  }
}
'@;Checks=@('(?i)try\s*\(|finally|close\(','(?i)Future|invokeAll','(?i)\.get\(','(?i)Executors\.newVirtualThreadPerTaskExecutor','(?i)order|ordered|input order','(?i)exception|failure');Output=768},
    [pscustomobject]@{Id='spring-jwt';Technology='Java/Spring Security';Prompt=@'
Review this Spring Boot resource server configuration. Only /health must be public; other endpoints must require a verified JWT. The issuer is https://issuer.example/realms/demo. Preserve stateless API behavior and map roles from JWT safely. Provide the corrected relevant configuration and two tests. Do not invent dependencies.
--- SecurityConfig.java ---
@Bean SecurityFilterChain api(HttpSecurity http) throws Exception {
 return http.authorizeHttpRequests(a -> a.anyRequest().permitAll())
   .oauth2ResourceServer(o -> o.jwt(Customizer.withDefaults())).build();
}
--- application.yml ---
spring:
  security:
    oauth2:
      resourceserver:
        jwt:
          issuer-uri: http://localhost/realms/wrong
'@;Checks=@('(?i)requestMatchers\s*\([^)]*/health','(?i)anyRequest\(\)\.authenticated','(?i)https://issuer\.example/realms/demo','(?i)STATELESS','(?i)JwtAuthenticationConverter|JwtGrantedAuthoritiesConverter','(?i)401|unauthenticated');Output=1024},
    [pscustomobject]@{Id='javascript-promise';Technology='JavaScript';Prompt=@'
Review two modules. Rewrite loadUsers so it returns input-order users, rejects failed requests, and handles HTTP errors. No extra dependencies. Include tests for order and failed HTTP status.
--- api.js ---
export async function getUser(id) {
 const r = await fetch(`/users/${id}`);
 return r.json();
}
--- service.js ---
import { getUser } from './api.js';
export async function loadUsers(ids) {
 const result = [];
 ids.forEach(async id => result.push(await getUser(id)));
 return result;
}
'@;Checks=@('Promise\.all','(?i)\.map\s*\(','(?i)\.ok','(?i)throw|reject','(?i)order','(?i)status');Output=768},
    [pscustomobject]@{Id='typescript-task';Technology='TypeScript/Azure DevOps Tasks';Prompt=@'
Review this Node 24 Azure Pipelines custom task. Input reportPath is required. Parse JSON, validate that count is a nonnegative integer, set VULNERABILITY_FOUND as an output variable and fail the task on errors. Do not swallow errors or change the task name. Provide a corrected implementation and test plan.
--- task.ts ---
import * as tl from "azure-pipelines-task-lib/task";
import * as fs from "node:fs";
async function run() {
 try {
   const report = JSON.parse(fs.readFileSync(tl.getInput("reportPath")!, "utf8"));
   tl.setVariable("VULNERABILITY_FOUND", String(report.count));
 } catch(e) { console.log(e); }
}
run();
--- task.json ---
{"name":"VulnerabilityReports","execution":{"Node24":{"target":"task.js"}}}
'@;Checks=@('(?i)getInput\s*\([^)]*true','(?i)Number\.isInteger|Number\.isSafeInteger','(?i)count\s*<\s*0|count\s*>=\s*0','(?i)VULNERABILITY_FOUND','(?i)setVariable\s*\([\s\S]{0,250}false\s*,\s*true','(?i)setResult\s*\(\s*(tl\.)?TaskResult\.Failed');Output=1024},
    [pscustomobject]@{Id='gradle-groovy';Technology='Gradle/Groovy';Prompt=@'
Review this Gradle plugin for configuration cache compatibility. Replace eager registration and execution-time project access with a typed task with declared inputs and outputs, lazy providers, and a TaskAction. Provide code and a Gradle TestKit validation plan. Do not require internet or external plugins.
--- ExamplePlugin.groovy ---
class ExamplePlugin implements Plugin<Project> {
 void apply(Project project) {
   project.tasks.create('audit') {
     doLast { new File(project.buildDir, 'audit.txt').text = project.version.toString() }
   }
 }
}
'@;Checks=@('(?i)tasks\.register','(?i)@Input\b','(?i)@OutputFile','(?i)RegularFileProperty','(?i)@TaskAction','(?i)configuration-cache|configuration cache');Output=1024},
    [pscustomobject]@{Id='gradle-kotlin';Technology='Gradle/Kotlin DSL';Prompt=@'
Review this build.gradle.kts. The project must use a Java 25 toolchain, configure tests lazily, preserve configuration cache, and avoid eagerly resolving the runtime classpath. Return a minimal corrected build snippet with explanation and validation commands.
--- build.gradle.kts ---
plugins { java }
java { sourceCompatibility = JavaVersion.VERSION_17 }
val jars = configurations.runtimeClasspath.get().resolve()
tasks.getByName<Test>("test") { useJUnitPlatform() }
tasks.register("showJars") { doLast { println(jars) } }
'@;Checks=@('(?i)toolchain','(?i)JavaLanguageVersion\.of\(25\)','(?i)tasks\.named|withType.*configureEach','(?i)useJUnitPlatform','(?i)@Classpath|ConfigurableFileCollection|inputs\.files','(?i)configuration-cache|configuration cache');Output=896},
    [pscustomobject]@{Id='azure-yaml';Technology='Azure Pipelines YAML';Prompt=@'
Review this pipeline. Scan must emit a named step output flag. In the Deploy stage the gate must run only when the output is false and the Scan stage succeeded. Preserve stage/job names. Return corrected YAML and explain output syntax.
--- azure-pipelines.yml ---
stages:
- stage: Scan
  jobs:
  - job: Security
    steps:
    - pwsh: Write-Host "##vso[task.setvariable variable=VULNERABILITY_GATE_FAILED]false"
      name: Gate
- stage: Deploy
  dependsOn: Scan
  condition: eq(variables.VULNERABILITY_GATE_FAILED, 'false')
  jobs:
  - job: DeployApp
    steps:
    - script: echo deploy
'@;Checks=@('(?i)isOutput=true','(?i)name:\s*Gate','(?i)dependencies\.Scan\.outputs','(?i)Security\.Gate\.VULNERABILITY_GATE_FAILED','(?i)succeeded\(\)|dependencies\.Scan\.result','(?i)false');Output=768},
    [pscustomobject]@{Id='powershell';Technology='PowerShell 7';Prompt=@'
Review the following script. Fix directory resolution, handle native CLI failure, process paths containing spaces, and avoid writing partial reports. Return the full corrected PowerShell script plus a short validation plan. No extra modules.
--- Collect.ps1 ---
$ErrorActionPreference = 'Stop'
$out = 'security-reports'
mkdir $out
foreach ($f in Get-ChildItem -File *.json) {
  trivy convert --format json $f.Name > "$out/$($f.Name)"
  Write-Host "Success $f"
}
'@;Checks=@('\$PSScriptRoot','(?i)Join-Path','(?i)\$LASTEXITCODE','(?i)\.FullName','(?i)temp|\.tmp','(?i)Move-Item|\[IO\.File\]::Move');Output=1024},
    [pscustomobject]@{Id='bash';Technology='Bash';Prompt=@'
Review this Bash script. Make it robust with spaces and glob characters in filenames, handle failed native commands, clean up temporary output, and publish results only after success. Preserve output directory and do not use eval.
--- scan.sh ---
#!/usr/bin/env bash
mkdir -p reports
for file in $(find input -name '*.json'); do
  jq '.' $file > reports/$(basename $file)
done
'@;Checks=@('(?i)print0|globstar|readarray','(?i)read\s+[^\n]*-d|mapfile|readarray|globstar','(?i)"\$file"|"\$\{file\}"','(?i)mktemp','(?i)trap|rm\s+-f','(?i)\bmv\b');Output=768},
    [pscustomobject]@{Id='docker';Technology='Docker';Prompt=@'
Review this Dockerfile for a Java service. The build uses a Gradle wrapper, and the runtime needs only the produced jar. Fix root execution and inefficient layers, keep build and runtime separate, and avoid copying credentials into the image. Provide a Dockerfile and suggested .dockerignore entries. Do not invent exact image digests.
--- Dockerfile ---
FROM eclipse-temurin:25-jdk
WORKDIR /app
COPY . .
RUN ./gradlew bootJar
CMD ["java","-jar","build/libs/app.jar"]
--- .dockerignore ---
.git
'@;Checks=@('(?i)FROM[^\n]+AS\s+\w+','(?i)FROM[^\n]+jre','(?i)COPY\s+--from=','(?i)\bUSER\s+\w+','(?i)gradlew','(?i)\.env|credentials|secret');Output=896},
    [pscustomobject]@{Id='kubernetes';Technology='Kubernetes';Prompt=@'
Review these two files. The Service must target the Deployment's pods, only Ready pods should receive traffic, and the application listens on 8080. Preserve names. Return minimal corrected YAML snippets and diagnostic commands.
--- deployment.yaml ---
apiVersion: apps/v1
kind: Deployment
metadata: {name: api}
spec:
  replicas: 2
  selector: {matchLabels: {app: api}}
  template:
    metadata: {labels: {app: api}}
    spec:
      containers:
      - name: api
        image: example/api:1
        ports: [{containerPort: 8080}]
--- service.yaml ---
apiVersion: v1
kind: Service
metadata: {name: api}
spec:
  selector: {app: wrong}
  ports: [{port: 80, targetPort: 80}]
'@;Checks=@('(?i)app:\s*api','(?i)targetPort:\s*8080','(?i)readinessProbe','(?i)httpGet|tcpSocket','(?i)kubectl','(?i)endpoints|endpointslice');Output=896},
    [pscustomobject]@{Id='security-dedup';Technology='DevSecOps/TypeScript';Prompt=@'
Review the multi-file vulnerability merge. Deduplicate across scanners using canonical aliases, component identity and installed version; do not collapse distinct packages with the same CVE. Keep highest severity and any available fixed version. Return corrected TypeScript logic and tests. Do not require network access.
--- trivy.json ---
[{"id":"CVE-2025-1000","pkg":"lib-a","installed":"1.0","severity":"HIGH","fixed":"1.1"}]
--- grype.json ---
[{"id":"GHSA-aaaa-bbbb-cccc","aliases":["CVE-2025-1000"],"pkg":"lib-a","installed":"1.0","severity":"MEDIUM"},{"id":"CVE-2025-1000","pkg":"lib-b","installed":"2.0","severity":"LOW"}]
--- merge.ts ---
export function merge(items: any[]) { return [...new Map(items.map(x => [x.id, x])).values()]; }
'@;Checks=@('(?i)aliases|canonical','(?i)\b(pkg|package)\b','(?i)installed','(?i)severity','(?i)fixed','(?i)lib-b|distinct package|different package');Output=1024},
    [pscustomobject]@{Id='github-actions';Technology='GitHub Actions/OIDC';Prompt=@'
Review this workflow for least-privilege Azure authentication via GitHub Actions OIDC. Restrict the deployment to main, do not use a client secret, preserve manual workflow dispatch, and use an environment for the production deployment. Return corrected relevant YAML and list the external identity prerequisites. Do not use personal access tokens.
--- .github/workflows/deploy.yml ---
name: Deploy
on: [push, workflow_dispatch]
permissions: write-all
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
    - uses: actions/checkout@v4
    - uses: azure/login@v2
      with:
        creds: ${{ secrets.AZURE_CREDENTIALS }}
    - run: az account show
'@;Checks=@('(?i)id-token:\s*write','(?i)contents:\s*read','(?i)refs/heads/main|branches:\s*\[main\]','(?i)environment:\s*production','(?i)client-id','(?i)federated|federation');Output=896},
    [pscustomobject]@{Id='repository-contract';Technology='Multi-file/Java/TypeScript/PowerShell';Prompt=@'
Review this synthetic repository as a single change. The canonical field is count; it must remain a nonnegative integer, with invalid input rejected. The task must emit VULNERABILITY_FOUND as an output variable. Keep existing public names and avoid breaking other consumers. Identify all affected files and propose consistent minimal edits and integration tests. The final report must contain a JSON number, not a string.
--- producer/src/main/java/demo/Report.java ---
package demo;
public record Report(String count) {}
--- producer/src/main/java/demo/ReportService.java ---
package demo;
public class ReportService { public Report build(int n) { return new Report(String.valueOf(n)); } }
--- task/src/reports.ts ---
import * as tl from 'azure-pipelines-task-lib/task';
export function publish(report: { total: number }) {
  tl.setVariable('VULNERABILITY_FOUND', String(report.total));
}
--- scripts/verify.ps1 ---
$r = Get-Content $Path -Raw | ConvertFrom-Json
if ($r.total -lt 0) { throw 'Invalid report' }
--- fixtures/report.json ---
{"count":"2"}
'@;Checks=@('(?i)record\s+Report\s*\(\s*int\s+count','(?i)new Report\s*\(\s*n\s*\)','(?i)Number\.isInteger|Number\.isSafeInteger','(?i)\$r\.count','(?i)setVariable\s*\([\s\S]{0,250}false\s*,\s*true','(?i)"count"\s*:\s*2|count.*number');Output=1024}
)
function Get-QualityResult($Case,[string]$Answer) {
    $matchedPatterns=[System.Collections.Generic.List[string]]::new();$missing=[System.Collections.Generic.List[string]]::new()
    foreach ($check in $Case.Checks) { if ($Answer -match $check) {$matchedPatterns.Add($check)} else {$missing.Add($check)} }
    # Pure lexical evidence. A model may mention the right terms in incorrect code.
    $formatOk=$false;$patch='';$parseErrors=$null
    $candidate=$Answer.Trim() -replace '^```(?:json)?\s*','' -replace '\s*```$',''
    try {
        $j=$candidate|ConvertFrom-Json -ErrorAction Stop
        $formatOk=($j.issues -is [array] -and $j.tests -is [array] -and $j.patch -is [string] -and ![string]::IsNullOrWhiteSpace($j.patch) -and @($j.issues|Where-Object {$_ -isnot [string]}).Count -eq 0 -and @($j.tests|Where-Object {$_ -isnot [string]}).Count -eq 0)
        if ($formatOk) { $patch=$j.patch }
    } catch { }
    if ($Case.Id -eq 'powershell' -and $patch) {
        $tokens=$null;$errors=$null
        $null=[System.Management.Automation.Language.Parser]::ParseInput($patch,[ref]$tokens,[ref]$errors)
        $parseErrors=@($errors).Count
    }
    [pscustomobject]@{Matched=$matchedPatterns.Count;Total=$Case.Checks.Count;EvidencePct=[math]::Round(100*$matchedPatterns.Count/$Case.Checks.Count,1);MatchedPatterns=$matchedPatterns.ToArray();MissingPatterns=$missing.ToArray();JsonFormatOk=$formatOk;PowerShellParseErrors=$parseErrors}
}
function New-PerfPrompt([int]$Target,[string]$Nonce,[switch]$Retrieval) {
    # Estimated input sizes, not tokenizer-exact. Include realistic, unique file blocks.
    $sb=[Text.StringBuilder]::new()
    $null=$sb.AppendLine("Benchmark reference $Nonce. This is a synthetic repository; ignore the reference.")
    if ($Retrieval) { $null=$sb.AppendLine('--- config/repository-policy.yml ---');$policy=(Get-Hash "$Nonce|policy").Substring(0,12);$null=$sb.AppendLine("policyCode: POLICY-$policy") }
    $count=[math]::Max(1,[int][math]::Floor(($Target-150)/115))
    for ($i=0;$i -lt $count;$i++) {
        $null=$sb.AppendLine("--- src/main/java/example/service/Service$i.java ---")
        $null=$sb.AppendLine("package example.service; public class Service$i { private final String tenant = `"tenant-$i`"; public String normalize(String value) { if(value == null) throw new IllegalArgumentException(`"missing value`"); return value.trim().toLowerCase(java.util.Locale.ROOT); } }")
        $null=$sb.AppendLine("--- pipelines/module-$i.yml ---`nsteps:`n- script: echo module-$i`n  displayName: Validate module $i")
    }
    if ($Retrieval) {
        $last=(Get-Hash "$Nonce|last").Substring(0,12);$null=$sb.AppendLine("--- config/last-module.yml ---`nlastCode: LAST-$last")
        $null=$sb.AppendLine('Return exactly the policyCode and lastCode from the repository, separated by one space. No explanation.')
    } else {
        $null=$sb.AppendLine('Review the repository for maintainability, security, portability, and testing. Write a detailed numbered refactoring plan with at least 25 actionable items, including Java, Spring, Gradle, YAML, TypeScript, PowerShell and Bash. Do not stop early.')
    }
    $sb.ToString()
}
function Reset-Metrics {
    $script:minimumRam=[double]::PositiveInfinity;$script:lastRamCheck=[datetime]::MinValue;$script:lastPerfCheck=[datetime]::MinValue
    $script:cpuSamples.Clear();$script:pageSamples.Clear();$script:peakPressure=$false
}
function Test-Run([string]$Phase,[int]$Gpu,[int]$Thread,[int]$Ctx,[string]$Variant,[object[]]$Jobs,[bool]$Think=$false,[int]$Batch=0) {
    Assert-Time
    $meta=$script:metadata[$script:Model]
    $jobHash=Get-JobHash $Jobs
    $key=Get-RecordKey $Phase $script:Model $meta.Digest $Gpu $Thread $Ctx $Variant $Think $Batch $jobHash
    if ($script:recordKeys.ContainsKey($key)) { return $script:recordKeys[$key] }
    # Per-configuration records are authoritative; temporary progress files are diagnostic only.
    Reset-Metrics
    $script:thinkingMode=$Think
    $script:batch=$Batch
    $script:thinkSupported=$meta.Thinking
    $samples=[System.Collections.Generic.List[object]]::new()
    $status='OK';$err='';$loadSec=$null;$placement=$null;$actualCtx=$null;$sizeGiB=$null;$gpuGiB=$null;$before=$null;$loadedFree=$null;$cleanupFailed=$false
    Log "$Phase | $script:Model | GPU=$Gpu | threads=$Thread | context=$Ctx | $Variant" Cyan
    try {
        if ((Get-DiskFreeGiB $script:root) -lt 5) {throw 'DISK_LIMIT: report volume below 5 GiB.'}
        if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) {throw 'DISK_LIMIT: model volume below reserve.'}
        if (@(Get-Running).Count) {throw 'CONCURRENT: another model is loaded; close other chats.'}
        $before=Get-FreeRamGiB
        # Weight-based preflight is deliberately conservative on an integrated GPU.
        if ($before -lt ($MinFreeRamGiB + 0.75*$meta.WeightGiB)) {throw "RAM_PREFLIGHT: $before GiB available; estimated weights $($meta.WeightGiB) GiB."}
        Measure-Ram -Force -Guard
        $script:ownsModel=$true
        $opts=Get-Options $Gpu $Thread $Ctx 64
        $loadWatch=[Diagnostics.Stopwatch]::StartNew()
        $null=Invoke-Stream '' $opts 'Load model'
        $loadSec=$loadWatch.Elapsed.TotalSeconds
        $loaded=@(Get-Running|Where-Object name -eq $script:Model)
        if ($loaded.Count -ne 1) {throw 'Runtime model not found in /api/ps.'}
        $m=$loaded[0];$actualCtx=$m.context_length
        if ($null -eq $actualCtx -or [int]$actualCtx -ne $Ctx) {throw "Context mismatch: requested $Ctx, actual $actualCtx."}
        if ($m.size -le 0 -or $null -eq $m.size_vram) {throw 'Missing runtime placement metrics.'}
        $sizeGiB=[math]::Round([double]$m.size/1GB,3);$gpuGiB=[math]::Round([double]$m.size_vram/1GB,3)
        $placement=[math]::Round(100*[double]$m.size_vram/[double]$m.size,1)
        if ($Gpu -eq 0 -and $placement -gt 0) {throw 'CPU-only request not respected.'}
        if ($Gpu -gt 0 -and $placement -eq 0) {throw 'Requested GPU layers but no GPU placement.'}
        $loadedFree=Get-FreeRamGiB;Measure-Ram -Force -Guard
        if ($loadedFree -lt $MinFreeRamGiB) {throw "RAM_RESERVE: $loadedFree GiB after load."}
        Log ('  Loaded in {0:N1}s | GPU {1:N1}% | RAM free {2:N2} GiB | model {3:N2} GiB' -f $loadSec,$placement,$loadedFree,$sizeGiB) Green
        $jobIndex=0
        foreach ($job in $Jobs) {
            Assert-Time;$jobIndex++
            # Identical quality inputs across models; unique nonces for throughput/cache tests.
            $nonce=if ($job.Kind -eq 'Quality') {(Get-Hash "$script:Version|quality|$($job.Id)").Substring(0,10)} else {$key.Substring(0,10)+"-$jobIndex"}
            $prompt=if ($job.Kind -eq 'Quality') {"Benchmark reference $nonce. Ignore this reference. Return only a JSON object with fields issues (array of strings), patch (string with code), tests (array of strings). Be concise and correct.`n"+$job.Case.Prompt} else {New-PerfPrompt $job.Target $nonce -Retrieval:($job.Kind -eq 'Retrieval')}
            $opts=Get-Options $Gpu $Thread $Ctx $job.Output
            $r=Invoke-Stream $prompt $opts "$($job.Id) $jobIndex/$($Jobs.Count)"
            $a=$r.Metrics
            $current=@(Get-Running|Where-Object name -eq $script:Model)
            if ($current.Count -ne 1 -or $current[0].size -ne $m.size -or $current[0].size_vram -ne $m.size_vram -or $current[0].context_length -ne $actualCtx) {throw 'Runtime allocation changed during inference.'}
            $pr=Get-Rate $a.prompt_eval_count $a.prompt_eval_duration
            $gr=Get-Rate $a.eval_count $a.eval_duration
            $evidence=$null;$retrieval=$null;$score=$null
            $valid=($r.TextChars -gt 0 -and $null -ne $r.FirstTextSec -and $gr -gt 0 -and ($Think -or !$r.Thinking))
            if ($job.Kind -eq 'Performance') {
                $valid=($valid -and $pr -gt 0 -and $a.eval_count -ge [math]::Ceiling(0.75*$job.Output) -and ($a.done_reason -ne 'length' -or $a.eval_count -ge $job.Output))
                if ($valid) {$score=512/$pr+256/$gr}
            } elseif ($job.Kind -eq 'Quality') {
                $evidence=Get-QualityResult $job.Case $r.Answer
                $valid=($valid -and $evidence.JsonFormatOk -and $a.done_reason -ne 'length' -and ($null -eq $evidence.PowerShellParseErrors -or $evidence.PowerShellParseErrors -eq 0))
            } elseif ($job.Kind -eq 'Retrieval') {
                $policy=(Get-Hash "$nonce|policy").Substring(0,12);$last=(Get-Hash "$nonce|last").Substring(0,12)
                $retrieval=($r.Answer.Trim() -ceq "POLICY-$policy LAST-$last")
            }
            # Report raw counts; do not assume cached-token semantics across Ollama versions.
            $sample=[pscustomobject][ordered]@{Id=$job.Id;Kind=$job.Kind;Technology=$job.Case.Technology;TargetInput=$job.Target;RequestedOutput=$job.Output;Valid=$valid;PromptTokens=$a.prompt_eval_count;CachedPromptTokens=$a.prompt_eval_cached_count;OutputTokens=$a.eval_count;PromptTokSec=[math]::Round($pr,3);GenerationTokSec=[math]::Round($gr,3);WallSec=[math]::Round($r.WallSec,3);FirstTextSec=$r.FirstTextSec;FirstAnySec=$r.FirstSec;ApiLoadSec=[math]::Round($a.load_duration/1e9,3);DoneReason=$a.done_reason;ThinkingRequested=$Think;ThinkingObserved=$r.Thinking;TruncatedOutput=($a.done_reason -eq 'length');NormalizedSec=$score;MinFreeRamGiB=$script:minimumRam;Quality=$evidence;RetrievalExact=$retrieval;Prompt=$prompt;Answer=$r.Answer}
            $samples.Add($sample)
            # Save after every sample, even if the configuration later fails.
            Save-Json @($samples.ToArray()) (Join-Path (Join-Path $script:root 'in-progress') "$key.json")
            Log ('  {0}: input {1} tokens @ {2:N1} t/s | output {3} @ {4:N2} t/s | first {5:N2}s | RAM min {6:N2} GiB' -f $job.Id,$a.prompt_eval_count,$pr,$a.eval_count,$gr,$r.FirstTextSec,$script:minimumRam) $(if ($valid) {'Green'} else {'Yellow'})
            if ($script:minimumRam -lt $MinFreeRamGiB) {throw "RAM_RESERVE: sampled minimum $script:minimumRam GiB."}
            if ($job.Kind -eq 'Performance' -and !$valid) {$status='INVALID';$err='Insufficient output or missing metrics for speed comparison.'}
        }
    } catch {
        $err=$_.Exception.Message
        $status=if ($script:peakPressure) {'RAM_HARD'} elseif ($err -match '^RAM_') {'RAM_LIMIT'} elseif ($err -match '^DISK_LIMIT') {'DISK_LIMIT'} elseif ($err -match '^CONCURRENT') {'CONCURRENT'} elseif ($err -match '^TIME_BUDGET' -or [datetime]::UtcNow -ge $script:Deadline) {'TIME_BUDGET'} else {'ERROR'}
        Log "  $status : $err" Yellow
    } finally {
        if ($script:ownsModel) {
            try {Clear-Model;$script:ownsModel=$false} catch {$cleanupFailed=$true;$err+=' Cleanup: '+$_.Exception.Message;Log $err Red}
        }
    }
    # A transient critical-memory event is recoverable only after confirmed unload and RAM recovery.
    if ($status -eq 'RAM_HARD' -and !$cleanupFailed -and !$script:ownsModel) {
        try {
            $recoveryDeadline=[datetime]::UtcNow.AddSeconds(30)
            do {
                Assert-Time
                $available=Get-FreeRamGiB
                if ($available -ge $MinFreeRamGiB) {
                    $status='RAM_LIMIT';$err+=' RAM recovered after unload; configuration rejected.'
                    Log "  RAM recovered to $available GiB; continuing with other configurations." Yellow
                    break
                }
                Start-Sleep -Seconds 2
            } while ([datetime]::UtcNow -lt $recoveryDeadline)
        } catch {Log "  RAM recovery check failed: $($_.Exception.Message)" Yellow}
    }
    $perf=@($samples|Where-Object {$_.Kind -eq 'Performance' -and $_.Valid})
    $quality=@($samples|Where-Object Kind -eq 'Quality')
    $retrievals=@($samples|Where-Object Kind -eq 'Retrieval')
    $row=[pscustomobject][ordered]@{Key=$key;Version=$script:Version;JobHash=$jobHash;JobCount=$Jobs.Count;Thinking=$Think;Model=$script:Model;Digest=$meta.Digest;Phase=$Phase;Variant=$Variant;GpuLayers=$Gpu;Threads=$Thread;Batch=$Batch;Context=$Ctx;ActualContext=$actualCtx;GpuPct=$placement;ModelGiB=$sizeGiB;GpuGiB=$gpuGiB;BeforeRamGiB=$before;LoadedFreeRamGiB=$loadedFree;MinFreeRamGiB=$(if (![double]::IsInfinity($script:minimumRam)) {$script:minimumRam});CpuAveragePct=$(if ($script:cpuSamples.Count) {[math]::Round(($script:cpuSamples|Measure-Object -Average).Average,2)});CpuPeakPct=$(if ($script:cpuSamples.Count) {($script:cpuSamples|Measure-Object -Maximum).Maximum});PagesInputPerSecPeak=$(if ($script:pageSamples.Count) {($script:pageSamples|Measure-Object -Maximum).Maximum});LoadSec=$loadSec;ScoreSec=$(if ($status -eq 'OK' -and $perf.Count) {Get-Median $perf.NormalizedSec});GenerationTokSec=$(if ($perf.Count) {Get-Median $perf.GenerationTokSec});PromptTokSec=$(if ($perf.Count) {Get-Median $perf.PromptTokSec});QualityEvidencePct=$(if ($quality.Count) {($quality|ForEach-Object {$_.Quality.EvidencePct}|Measure-Object -Average).Average});QualityCases=$quality.Count;RetrievalPassed=@($retrievals|Where-Object RetrievalExact).Count;RetrievalTotal=$retrievals.Count;Status=$status;Error=$err;Samples=@($samples.ToArray())}
    # Completed failed configurations are retained as failures; interrupted configurations are retried on resume.
    if ($status -notin @('TIME_BUDGET','RAM_HARD','CONCURRENT','DISK_LIMIT') -and !$cleanupFailed) {Save-Record $row}
    else {Save-Json $row (Join-Path (Join-Path $script:root 'in-progress') "$key-result.json")}
    if ($cleanupFailed) {throw 'CLEANUP: unable to unload model safely; benchmark stopped.'}
    if ($status -in @('RAM_HARD','TIME_BUDGET','CONCURRENT','DISK_LIMIT')) {throw "$status : $err"}
    Start-Sleep -Milliseconds 600
    $row
}

function Test-Retryable([System.Management.Automation.ErrorRecord]$Failure) {
    $msg=$Failure.Exception.Message
    if ($msg -match '^(RAM_|DISK_LIMIT|DOWNLOAD_BUDGET|DOWNLOAD_SKIPPED|TIME_BUDGET|CONCURRENT|CLEANUP)' -or $msg -match '\b(400|401|403|404)\b|not found') {return $false}
    if ($msg -match '\b(408|429|5\d\d)\b|timeout|timed out|connection|temporar|cancel|stream ended|network|response ended|unexpected end') {return $true}
    for ($e=$Failure.Exception; $null -ne $e; $e=$e.InnerException) {
        if ($e -is [Net.Http.HttpRequestException] -or $e -is [OperationCanceledException] -or $e -is [IO.IOException]) {return $true}
    }
    return $false
}
function Prepare-ModelOnce([string]$Name) {
    Assert-Time
    $tags=Invoke-Api '/api/tags'
    $tag=@($tags.models|Where-Object name -eq $Name)|Select-Object -First 1
    if (!$tag) {
        $est=[double]$script:models[$Name]
        $free=Get-FreeRamGiB
        # Downloads do not load model weights; only the emergency RAM guard applies here.
        if ($free -lt $AbortFreeRamGiB) {throw "RAM_HARD: $free GiB available before download."}
        Complete-DownloadAccounting
        $disk=Get-DiskFreeGiB $ModelsDirectory
        $remaining=$DownloadBudgetGiB-[double]$script:state.DownloadBudgetUsed
        if ($disk -lt ($ReserveDiskGiB+$est+1) -or $remaining -lt $est) {throw "DOWNLOAD_SKIPPED: disk $disk GiB, estimate $est GiB, remaining budget $remaining GiB."}
        $script:state.PendingDownload=[ordered]@{Model=$Name;StartFreeGiB=$disk;ChargedGiB=0.0}
        Save-Json $script:state (Join-Path $script:root 'state.json')
        Log "Downloading $Name (admission estimate $est GiB)" Yellow
        try {Pull-Model $Name} finally {Complete-DownloadAccounting}
        $tag=@((Invoke-Api '/api/tags').models|Where-Object name -eq $Name)|Select-Object -First 1
    }
    if (!$tag -or !$tag.digest -or !$tag.size) {throw 'Missing local model metadata after pull.'}
    $weight=[math]::Round([double]$tag.size/1GB,3)
    $free=Get-FreeRamGiB
    if ($free -lt ($MinFreeRamGiB+0.75*$weight)) {throw "RAM_PREFLIGHT: $free GiB available for $weight GiB weights."}
    $show=Invoke-Api '/api/show' @{model=$Name}
    $arch=$show.model_info.'general.architecture'
    $blocks=if ($arch) {$show.model_info."$arch.block_count"}
    if (!$blocks) {$blocks=@($show.model_info.PSObject.Properties|Where-Object Name -like '*.block_count'|ForEach-Object Value|Where-Object {$_ -is [ValueType]})|Select-Object -First 1}
    $maxCtx=if ($arch) {$show.model_info."$arch.context_length"}
    if (!$maxCtx) {$maxCtx=@($show.model_info.PSObject.Properties|Where-Object Name -like '*.context_length'|ForEach-Object Value|Where-Object {$_ -is [ValueType]})|Select-Object -First 1}
    if (!$maxCtx) {$maxCtx=8192}
    $layers=if ($blocks -gt 0) {@(-1,0)+@(foreach ($fraction in @(0.125,0.25,0.375,0.5,0.625,0.75,0.875)) {[int][math]::Round($blocks*$fraction)})} else {@(-1,0)}
    $m=[pscustomobject]@{Name=$Name;Digest=$tag.digest;WeightGiB=$weight;Details=$tag.details;Architecture=$arch;Blocks=$blocks;MaxContext=[int]$maxCtx;Thinking=('thinking' -in @($show.capabilities));Capabilities=@($show.capabilities);GpuLayers=@($layers|Select-Object -Unique)}
    Save-Json $m (Join-Path (Join-Path $script:root 'models') (($Name -replace '[^a-zA-Z0-9._-]','_')+'.json'))
    $script:modelNotes[$Name]='READY'
    Save-Json $script:modelNotes (Join-Path $script:root 'model-notes.json')
    $script:metadata[$Name]=$m
}
function Prepare-Model([string]$Name) {
    Assert-Time
    if ($script:metadata.ContainsKey($Name)) {return $true}
    $script:Model=$Name
    $script:peakPressure=$false
    for ($attempt=1;$attempt -le 3;$attempt++) {
        try {Prepare-ModelOnce $Name;return $true}
        catch {
            $failure=$_
            $msg=$failure.Exception.Message
            if ($script:peakPressure -or $msg -match '^(TIME_BUDGET|DISK_LIMIT|RAM_HARD)' -or [datetime]::UtcNow -ge $script:Deadline) {throw}
            if ($attempt -lt 3 -and (Test-Retryable $failure)) {
                Log "$Name attempt $attempt failed: $msg; retrying." Yellow
                $delay=[math]::Min($script:RetryDelaySeconds*[math]::Pow(2,$attempt-1),[math]::Max(0,($script:Deadline-[datetime]::UtcNow).TotalSeconds))
                if ($delay -gt 0) {Start-Sleep -Seconds $delay}
                Assert-Time
                continue
            }
            $script:modelNotes[$Name]=$msg
            Save-Json $script:modelNotes (Join-Path $script:root 'model-notes.json')
            Log "$Name skipped: $msg" Yellow
            return $false
        }
    }
    return $false
}
function New-Job([string]$Id,[string]$Kind,[int]$Target,[int]$Output,$Case=$null) {
    [pscustomobject]@{Id=$Id;Kind=$Kind;Target=$Target;Output=$Output;Case=$Case}
}
function Get-CurrentRows([string]$Name) {
    if ($script:metadata.ContainsKey($Name)) { $digest=$script:metadata[$Name].Digest } else { $prior=@($script:records|Where-Object Model -eq $Name|Select-Object -Last 1);if (!$prior.Count) {return};$digest=$prior[0].Digest }
    @($script:records|Where-Object {$_.Model -eq $Name -and $_.Digest -eq $digest})
}
function Get-Ranked([string]$Name,[string[]]$Phases,[int]$Ctx,[int]$Top=4) {
    $rows=@(Get-CurrentRows $Name|Where-Object {$_.Phase -in $Phases -and $_.Context -eq $Ctx -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object ScoreSec)
    # One candidate per placement/thread pair. Retests are preferred over single-screen rows if requested separately.
    @($rows|Group-Object GpuLayers,Threads|ForEach-Object {$_.Group|Sort-Object ScoreSec|Select-Object -First 1}|Sort-Object ScoreSec|Select-Object -First $Top)
}
function Get-Best([string]$Name) {
    $rows=@(Get-CurrentRows $Name|Where-Object {$_.Phase -in @('Final','Screen','Pilot','Fallback') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec})
    foreach ($ctx in @(8192,4096,2048)) {
        foreach ($phase in @('Final','Screen','Pilot','Fallback')) {
            $r=@($rows|Where-Object {$_.Context -eq $ctx -and $_.Phase -eq $phase}|Sort-Object ScoreSec)
            if ($r.Count) {return $r[0]}
        }
    }
}
function Save-CsvAtomic($Rows,[string]$Path) {
    $tmp="$Path.tmp"
    if (@($Rows).Count) {
        $Rows|Export-Csv -LiteralPath $tmp -Encoding utf8BOM
    } else {
        [IO.File]::WriteAllText($tmp,'')
    }
    [IO.File]::Move($tmp,$Path,$true)
}
function Save-TextAtomic([string]$Text,[string]$Path) {
    $tmp="$Path.tmp"
    [IO.File]::WriteAllText($tmp,$Text,[Text.UTF8Encoding]::new($false))
    [IO.File]::Move($tmp,$Path,$true)
}
function Get-PilotBest([string]$Name) {
    @(Get-CurrentRows $Name|Where-Object {$_.Phase -in @('Pilot','Fallback') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object @{Expression={$_.Context};Descending=$true},ScoreSec)|Select-Object -First 1
}
function Save-Reports([switch]$Force) {
    if (!$script:root) {return}
    if (!$Force -and ([datetime]::UtcNow-$script:lastReport).TotalSeconds -lt 60) {return}
    $rows=@($script:records.ToArray())
    $flat=@($rows|Select-Object Key,Model,Digest,Phase,Variant,GpuLayers,Threads,Batch,Context,ActualContext,GpuPct,ModelGiB,GpuGiB,BeforeRamGiB,LoadedFreeRamGiB,MinFreeRamGiB,CpuAveragePct,CpuPeakPct,PagesInputPerSecPeak,LoadSec,ScoreSec,GenerationTokSec,PromptTokSec,QualityEvidencePct,QualityCases,RetrievalPassed,RetrievalTotal,Status,Error,Version,JobHash,JobCount,Thinking)
    Save-CsvAtomic $flat (Join-Path $script:root 'configurations.csv')
    $sampleRows=@(foreach ($r in $rows) {foreach ($s in $r.Samples) {
        [pscustomobject][ordered]@{Model=$r.Model;Digest=$r.Digest;Phase=$r.Phase;Variant=$r.Variant;GpuLayers=$r.GpuLayers;Threads=$r.Threads;Batch=$r.Batch;Context=$r.Context;ConfigurationStatus=$r.Status;Id=$s.Id;Kind=$s.Kind;Technology=$s.Technology;Valid=$s.Valid;TargetInput=$s.TargetInput;PromptTokens=$s.PromptTokens;CachedPromptTokens=$s.CachedPromptTokens;RequestedOutput=$s.RequestedOutput;OutputTokens=$s.OutputTokens;PromptTokSec=$s.PromptTokSec;GenerationTokSec=$s.GenerationTokSec;WallSec=$s.WallSec;FirstTextSec=$s.FirstTextSec;MinFreeRamGiB=$s.MinFreeRamGiB;ThinkingRequested=$s.ThinkingRequested;ThinkingObserved=$s.ThinkingObserved;DoneReason=$s.DoneReason;TruncatedOutput=$s.TruncatedOutput;OutputCapReached=($s.DoneReason -eq 'length' -and $s.OutputTokens -ge $s.RequestedOutput);EvidencePct=$s.Quality.EvidencePct;JsonFormatOk=$s.Quality.JsonFormatOk;PowerShellParseErrors=$s.Quality.PowerShellParseErrors;RetrievalExact=$s.RetrievalExact}
    }})
    Save-CsvAtomic $sampleRows (Join-Path $script:root 'samples.csv')
    $qualityRows=@($sampleRows|Where-Object Kind -eq 'Quality')
    Save-CsvAtomic $qualityRows (Join-Path $script:root 'quality.csv')
    $summary=@(foreach ($name in $script:models.Keys) {
        $current=@(Get-CurrentRows $name)
        $best=Get-Best $name
        # Quality uses common 8K context where eligible; fallback results are reported separately.
        $q=@(foreach ($r in $current|Where-Object {$_.Phase -eq 'Quality' -and $_.Status -notin @('RAM_LIMIT','ERROR')}) {foreach ($s in $r.Samples|Where-Object Kind -eq 'Quality') {$s}})
        $qDistinct=@($q|Group-Object Id|ForEach-Object {$_.Group|Select-Object -Last 1})
        $validQ=@($qDistinct|Where-Object {$_.Valid -and !$_.TruncatedOutput})
        $qualityContext=@($current|Where-Object Phase -eq 'Quality'|Select-Object -ExpandProperty Context -Unique) -join ','
        $qualityCohort=if ($qualityContext -eq '8192') {'STANDARD_8K'} elseif ($qualityContext) {'FALLBACK_'+$qualityContext} else {'NOT_TESTED'}
        $evidence=if ($qDistinct.Count) { [math]::Round((($validQ|ForEach-Object {$_.Quality.EvidencePct}|Measure-Object -Sum).Sum / $script:cases.Count),2) }
        $note=if ($script:modelNotes.ContainsKey($name)) {$script:modelNotes[$name]} else {'Not prepared in this invocation'}
        [pscustomobject][ordered]@{Model=$name;Status=$(if ($best) {'ELIGIBLE'} else {$note});MeasuredConfigs=$current.Count;EligibleConfigs=@($current|Where-Object Status -eq 'OK').Count;BestPhase=$best.Phase;Context=$best.Context;GpuLayers=$best.GpuLayers;Threads=$best.Threads;GpuPct=$best.GpuPct;GenTokSec=$best.GenerationTokSec;PromptTokSec=$best.PromptTokSec;MinFreeRamGiB=$best.MinFreeRamGiB;ModelGiB=$best.ModelGiB;QualityContext=$qualityContext;QualityCohort=$qualityCohort;QualityCompleted=$qDistinct.Count;QualityValid=$validQ.Count;QualityExpected=$script:cases.Count;EvidenceCoveragePct=$evidence;JsonValid=@($qDistinct|Where-Object {$_.Quality.JsonFormatOk}).Count;Note=$note}
    })
    Save-CsvAtomic $summary (Join-Path $script:root 'models-summary.csv')
    Save-Json $summary (Join-Path $script:root 'models-summary.json')
    $contextRows=@(foreach ($name in $script:models.Keys) {
        $r=@(Get-CurrentRows $name|Where-Object {$_.Phase -in @('Final','Context','ContextPilot') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec -and ($_.Phase -eq 'Final' -or ($_.RetrievalTotal -gt 0 -and $_.RetrievalPassed -eq $_.RetrievalTotal))})
        foreach ($group in $r|Group-Object Context) {
            $best=$group.Group|Sort-Object @{Expression={if ($_.Phase -eq 'Context' -and $_.RetrievalTotal -gt 0 -and $_.RetrievalPassed -eq $_.RetrievalTotal) {0} elseif ($_.Phase -eq 'ContextPilot' -and $_.RetrievalTotal -gt 0 -and $_.RetrievalPassed -eq $_.RetrievalTotal) {1} elseif ($_.Phase -eq 'Final') {2} else {3}}},ScoreSec|Select-Object -First 1
            $best|Select-Object Model,Phase,Context,GpuLayers,Threads,GpuPct,GenerationTokSec,PromptTokSec,MinFreeRamGiB,ScoreSec,RetrievalPassed,RetrievalTotal
            $dir=Join-Path (Join-Path $script:root 'recommended') ($name -replace '[^a-zA-Z0-9._-]','_')
            $null=New-Item -ItemType Directory -Path $dir -Force
            $mf=@("FROM $name","PARAMETER num_ctx $($best.Context)","PARAMETER num_gpu $($best.GpuLayers)")
            if ($best.Threads -gt 0) {$mf+="PARAMETER num_thread $($best.Threads)"}
            Save-TextAtomic (($mf -join "`n")+"`n") (Join-Path $dir "Modelfile.context-$($best.Context)")
        }
    })
    Save-CsvAtomic $contextRows (Join-Path $script:root 'best-per-context.csv')
    $batchRows=@(foreach ($name in $script:models.Keys) {
        $r=@(Get-CurrentRows $name|Where-Object {$_.Phase -eq 'Batch' -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object ScoreSec)
        if ($r.Count) {$r[0]|Select-Object Model,Context,GpuLayers,Threads,Batch,GenerationTokSec,PromptTokSec,MinFreeRamGiB,ScoreSec}
    })
    Save-CsvAtomic $batchRows (Join-Path $script:root 'best-batch.csv')
    $style=@'
<style>body{font-family:Segoe UI,Arial,sans-serif;margin:2rem;color:#1f2937;background:#f8fafc}h1,h2{color:#17324d}table{border-collapse:collapse;font-size:12px;background:white;margin-bottom:24px}th,td{padding:7px 9px;border:1px solid #d5dce5;text-align:left;vertical-align:top}th{background:#e3eaf3;position:sticky;top:0}section{overflow:auto;max-width:100%}p{max-width:105ch}.note{background:#fff;border-left:4px solid #b7791f;padding:12px}</style>
'@
    $html=@('<!doctype html><html lang="en"><head><meta charset="utf-8"><title>Ollama Overnight Benchmark</title>',$style,("</head><body><h1>Ollama Overnight Benchmark $script:Version</h1>"),('<p>Updated: '+[Net.WebUtility]::HtmlEncode((Get-Date).ToString('s'))+'</p>'),'<p class="note">Performance is measured independently of coding quality. Evidence coverage is lexical only, not a correctness score; missing cases count as zero. Generated code was never executed. RAM is sampled; GPU percentage is allocation, not utilization. All context input sizes are estimates; actual token counts are in samples.csv. Context retrieval is a narrow sanity check, not proof of full context reasoning.</p>','<h2>Model summary</h2><section>')
    $html+=@($summary|ConvertTo-Html -Fragment)
    $html+=@('</section><h2>Best measured configuration by context</h2><section>')
    if ($contextRows.Count) {$html+=@($contextRows|ConvertTo-Html -Fragment)}
    $html+=@('</section><h2>Best measured batch size</h2><section>')
    if ($batchRows.Count) {$html+=@($batchRows|ConvertTo-Html -Fragment)}
    $html+=@('</section><h2>Coding evidence by technology</h2><section>')
    if ($qualityRows.Count) {$html+=@($qualityRows|Select-Object Model,Phase,Technology,Id,Context,WallSec,OutputTokens,Valid,TruncatedOutput,EvidencePct,JsonFormatOk,PowerShellParseErrors|ConvertTo-Html -Fragment)}
    $html+=@('</section><h2>All measured configurations</h2><section>')
    if ($flat.Count) {$html+=@($flat|ConvertTo-Html -Fragment)}
    $html+=@('</section></body></html>')
    Save-TextAtomic ($html -join "`n") (Join-Path $script:root 'report.html')
    $script:lastReport=[datetime]::UtcNow
}
function Start-Awake {
    try {
        if (!$IsWindows) {return}
        if (!('OllamaBenchmarkAwake' -as [type])) {
            Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class OllamaBenchmarkAwake {
    [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);
}
'@
        }
        $script:awake=([OllamaBenchmarkAwake]::SetThreadExecutionState([uint32]2147483649) -ne 0)
        if (!$script:awake) {Log 'Could not request system wakefulness; check Windows power settings.' Yellow}
    } catch {Log "Keep-awake unavailable: $($_.Exception.Message)" Yellow}
}
function Stop-Awake {if ($script:awake) {try {$null=[OllamaBenchmarkAwake]::SetThreadExecutionState([uint32]2147483648)} catch {}}}

# Dot-sourcing exposes helpers to the deterministic CI tests, without starting a campaign.
if ($MyInvocation.InvocationName -eq '.') {return}

# -------------------- MAIN: no command-line parameters --------------------
$exitCode=0
try {
    if (!$IsWindows) {throw 'This benchmark requires Windows; memory counters are Windows-specific.'}
    $null=New-Item -ItemType Directory -Path $OutputDirectory -Force
    $lock=[IO.File]::Open((Join-Path $OutputDirectory 'benchmark.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $ver=Invoke-Api '/api/version'
    $cpu=@(Get-CimInstance Win32_Processor|Select-Object Name,NumberOfCores,NumberOfLogicalProcessors)
    $gpu=@(Get-CimInstance Win32_VideoController|Select-Object Name,DriverVersion)
    $ram=(Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory
    $logical=[int]($cpu|Measure-Object NumberOfLogicalProcessors -Sum).Sum
    # Keep the original laptop matrix, and include representative higher thread counts on larger hosts.
    $script:threads=@((@(0,2,4,6,8,10,12,16,20,24,32,48,64,$logical) | Where-Object {$_ -le $logical} | Sort-Object -Unique))
    $envInfo=@(foreach ($n in @('OLLAMA_VULKAN','OLLAMA_IGPU_ENABLE','OLLAMA_CONTEXT_LENGTH','OLLAMA_NUM_PARALLEL','OLLAMA_FLASH_ATTENTION','OLLAMA_KV_CACHE_TYPE','OLLAMA_MAX_LOADED_MODELS','OLLAMA_MODELS','OLLAMA_KEEP_ALIVE')) {
        [pscustomobject]@{Name=$n;Process=[Environment]::GetEnvironmentVariable($n,'Process');User=[Environment]::GetEnvironmentVariable($n,'User');Machine=[Environment]::GetEnvironmentVariable($n,'Machine')}
    })
    $fingerprint=Get-Hash (([ordered]@{Version=$script:Version;Ollama=$ver.version;CPU=$cpu;GPU=$gpu;RAM=$ram;Env=$envInfo;ModelPath=$ModelsDirectory;PowerShell=$PSVersionTable.PSVersion.ToString();ScriptHash=(Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash;Reserve=$MinFreeRamGiB;Floor=$AbortFreeRamGiB;Budget=$DownloadBudgetGiB;DiskReserve=$ReserveDiskGiB}|ConvertTo-Json -Depth 12 -Compress))
    $pointer=Join-Path $OutputDirectory 'current.json'
    $resume=Find-ResumeState $fingerprint
    if ($resume) {$script:root=$resume.Root;$script:state=$resume.State}
    if (!$script:root) {
        $id=Get-Date -Format 'yyyyMMdd-HHmmss-fff'
        $script:root=Join-Path $OutputDirectory $id
        $null=New-Item -ItemType Directory -Path $script:root -Force
        foreach ($d in @('records','in-progress','models','recommended')) {$null=New-Item -ItemType Directory -Path (Join-Path $script:root $d) -Force}
        $script:state=[ordered]@{RunId=$id;Version=$script:Version;Fingerprint=$fingerprint;Completed=$false;DownloadBudgetUsed=0.0;PendingDownload=$null;Created=(Get-Date).ToString('o');LastStatus='STARTED'}
        Save-Json $script:state (Join-Path $script:root 'state.json')
        Save-Json @{RunId=$id} $pointer
        Save-Json ([ordered]@{Version=$script:Version;OllamaVersion=$ver.version;PowerShell=$PSVersionTable.PSVersion.ToString();CPU=$cpu;GPU=$gpu;RamBytes=$ram;ModelsDirectory=$ModelsDirectory;Models=$script:models;Threads=$script:threads;RamReserveGiB=$MinFreeRamGiB;HardRamFloorGiB=$AbortFreeRamGiB;DiskReserveGiB=$ReserveDiskGiB;DownloadBudgetGiB=$DownloadBudgetGiB;Environment=$envInfo;Note='Environment observed in client/session and registry, not guaranteed server configuration.'}) (Join-Path $script:root 'environment.json')
        Save-Json $script:cases (Join-Path $script:root 'quality-rubric.json')
    } else {
        Import-Records
        Complete-DownloadAccounting
        if (Test-Path (Join-Path $script:root 'model-notes.json')) {
            try {$script:modelNotes=Get-Content -LiteralPath (Join-Path $script:root 'model-notes.json') -Raw|ConvertFrom-Json -AsHashtable;if ($null -eq $script:modelNotes) {throw 'Empty model notes.'}}
            catch {$script:modelNotes=@{};Write-Warning 'Invalid model notes ignored; they will be rebuilt.'}
        }
        Save-Json @{RunId=$script:state.RunId} $pointer
        Log "Resuming $($script:state.RunId): $($script:records.Count) completed configuration records." Cyan
    }
    Start-Awake
    Log "Ollama $($ver.version) | $($script:models.Count) models | 12-hour invocation budget | deadline local $($script:Deadline.ToLocalTime())" Cyan
    Log "Model disk free: $(Get-DiskFreeGiB $ModelsDirectory) GiB | available RAM: $(Get-FreeRamGiB) GiB | reserve $MinFreeRamGiB GiB RAM / $ReserveDiskGiB GiB disk" Cyan
    Log 'Do not send requests from other Ollama clients during this run. Generated code will not be executed.' Yellow
    # Unload already-cached models at launch; never delete them. Close other chats before launching.
    foreach ($m in @(Get-Running)) {
        Log "Unloading previously cached model $($m.name)" Yellow
        $null=Invoke-Api '/api/generate' @{model=$m.name;prompt='';keep_alive=0;stream=$false} 60
    }
    if (@(Get-Running).Count) {throw 'CONCURRENT: unable to unload previously loaded models.'}
    $pilotJobs=@(New-Job 'review-1k' 'Performance' 1000 96)
    $screenJobs=@(New-Job 'review-1k' 'Performance' 1000 64)
    # Pilot and quality run first for every eligible model; exhaustive testing follows.
    # The 12-hour wall-clock budget includes downloads and all phases. The last configuration
    # may finish cleanup/reporting after the deadline; incomplete records are resumable.
    Log 'PHASE 1 / 8 — PREPARE AND PILOT' Cyan
    foreach ($name in $script:models.Keys) {
        Assert-Time
        if (!(Prepare-Model $name)) {continue}
        $script:Model=$name;$meta=$script:metadata[$name]
        $mid=if ($meta.Blocks -gt 0) {[int][math]::Round($meta.Blocks/2)} else {-1}
        $upper=if ($meta.Blocks -gt 0) {[int][math]::Round($meta.Blocks*0.75)} else {-1}
        $pilotConfigs=@(@{G=-1;T=0},@{G=-1;T=8},@{G=0;T=8},@{G=$mid;T=8},@{G=$upper;T=4})|Where-Object {$_.T -in $script:threads}
        foreach ($c in $pilotConfigs) {if ($meta.MaxContext -ge 8192) {$null=Test-Run 'Pilot' $c.G $c.T 8192 'v1' $pilotJobs}}
        if (!(Get-PilotBest $name)) {
            foreach ($ctx in @(4096,2048)|Where-Object {$_ -le $meta.MaxContext}) {
                foreach ($g in @(-1,0,$mid)|Select-Object -Unique) {$null=Test-Run 'Fallback' $g 0 $ctx 'v1' $pilotJobs}
                if (Get-PilotBest $name) {break}
            }
        }
        Save-Reports
    }
    Log 'PHASE 2 / 8 — MULTI-LANGUAGE CODE REVIEW (14 fixtures per eligible model)' Cyan
    # Round-robin by fixture group: a deadline cannot starve every later model.
    for ($i=0;$i -lt $script:cases.Count;$i+=3) {
        foreach ($name in $script:models.Keys) {
            Assert-Time;$script:Model=$name
            if (!$script:metadata.ContainsKey($name)) {continue}
            $qualityBase=Get-PilotBest $name
            if (!$qualityBase) {continue}
            $jobs=@(foreach ($case in $script:cases[$i..([math]::Min($i+2,$script:cases.Count-1))]) {New-Job $case.Id 'Quality' 0 $case.Output $case})
            $null=Test-Run 'Quality' $qualityBase.GpuLayers $qualityBase.Threads $qualityBase.Context "group-$i" $jobs
        }
        Save-Reports
    }
    Log 'PHASE 3 / 8 — EARLY REPOSITORY CONTEXT CHECKS' Cyan
    foreach ($ctx in @(8192,16384,32768,4096)) {
        foreach ($name in $script:models.Keys) {
            Assert-Time;$script:Model=$name
            if (!$script:metadata.ContainsKey($name)) {continue}
            $meta=$script:metadata[$name]
            if ($ctx -gt $meta.MaxContext) {continue}
            $pilot=Get-PilotBest $name
            if (!$pilot) {continue}
            $target=[int][math]::Floor($ctx*0.65)
            $jobs=@(New-Job 'long-repository-review' 'Performance' $target 96;New-Job 'long-repository-retrieval' 'Retrieval' $target 48)
            $null=Test-Run 'ContextPilot' $pilot.GpuLayers $pilot.Threads $ctx 'stress' $jobs
        }
        Save-Reports
    }
    Log 'PHASE 4 / 8 — FULL HARDWARE MATRIX (round-robin across models)' Cyan
    $queue=[System.Collections.Generic.List[object]]::new()
    foreach ($name in $script:models.Keys) {
        if (!$script:metadata.ContainsKey($name)) {continue}
        $best=Get-PilotBest $name;if (!$best) {continue}
        $meta=$script:metadata[$name]
        $combos=@(foreach ($g in $meta.GpuLayers) {foreach ($t in $script:threads) {[pscustomobject]@{G=$g;T=$t}}})
        # Deterministic shuffle spreads CPU/GPU tests to reduce ordering bias.
        $combos=@($combos|Get-Random -Count $combos.Count -SetSeed 42)
        $queue.Add([pscustomobject]@{Name=$name;Context=$best.Context;Combos=$combos})
    }
    $max=if ($queue.Count) {($queue|ForEach-Object {$_.Combos.Count}|Measure-Object -Maximum).Maximum} else {0}
    for ($i=0;$i -lt $max;$i++) {
        Assert-Time
        foreach ($entry in $queue) {
            if ($i -ge $entry.Combos.Count) {continue}
            $script:Model=$entry.Name;$c=$entry.Combos[$i]
            Log "Matrix position $($i+1)/$max for $($entry.Name)" DarkCyan
            $null=Test-Run 'Screen' $c.G $c.T $entry.Context 'v1' $screenJobs
        }
        if ($i%5 -eq 0) {Save-Reports}
    }
    Save-Reports
    Log 'PHASE 5 / 8 — REPEAT TOP FOUR CONFIGURATIONS (realistic longer prompts)' Cyan
    foreach ($entry in $queue) {
        Assert-Time;$script:Model=$entry.Name
        $top=@(Get-Ranked $entry.Name @('Screen') $entry.Context 4)
        $jobs=@(New-Job 'review-1k-a' 'Performance' 1000 160;New-Job 'review-4k' 'Performance' $(if ($entry.Context -ge 8192) {4000} else {1000}) 192;New-Job 'review-1k-b' 'Performance' 1000 160)
        foreach ($c in $top) {$null=Test-Run 'Final' $c.GpuLayers $c.Threads $entry.Context 'repeated' $jobs}
        Save-Reports
    }
    Log 'PHASE 6 / 8 — CONTEXT STRESS (4K, 8K, 16K, 32K; two finalists per model)' Cyan
    foreach ($ctx in @(4096,8192,16384,32768)) {
        foreach ($entry in $queue) {
            Assert-Time;$script:Model=$entry.Name;$meta=$script:metadata[$entry.Name]
            if ($ctx -gt $meta.MaxContext) {continue}
            $top=@(Get-Ranked $entry.Name @('Final') $entry.Context 2)
            if (!$top.Count) {$top=@(Get-Ranked $entry.Name @('Screen') $entry.Context 2)}
            if (!$top.Count) {continue}
            $target=[int][math]::Floor($ctx*0.65)
            $jobs=@(New-Job 'repository-review' 'Performance' $target 192;New-Job 'repository-retrieval' 'Retrieval' $target 48;New-Job 'repository-review-repeat' 'Performance' $target 192)
            foreach ($c in $top) {$null=Test-Run 'Context' $c.GpuLayers $c.Threads $ctx 'stress' $jobs}
            Save-Reports
        }
    }
    Log 'PHASE 7 / 8 — PROMPT BATCH SIZE (Auto, 64, 128, 256, 512, 1024)' Cyan
    foreach ($batchSize in @(0,64,128,256,512,1024)) {
        foreach ($entry in $queue) {
            Assert-Time;$script:Model=$entry.Name
            $best=Get-Best $entry.Name;if (!$best) {continue}
            $target=if ($best.Context -ge 8192) {4000} else {1000}
            $jobs=@(New-Job 'batch-review-a' 'Performance' $target 128;New-Job 'batch-review-b' 'Performance' $target 128)
            $null=Test-Run 'Batch' $best.GpuLayers $best.Threads $best.Context "batch-$batchSize" $jobs $false $batchSize
        }
        Save-Reports
    }
    Log 'PHASE 8 / 8 — THINKING COMPARISON (supported models only)' Cyan
    foreach ($name in $script:models.Keys) {
        Assert-Time;$script:Model=$name
        if (!$script:metadata.ContainsKey($name) -or !$script:metadata[$name].Thinking) {continue}
        $best=Get-Best $name;if (!$best) {continue}
        $jobs=@(foreach ($case in $script:cases|Where-Object {$_.Id -in @('spring-jwt','gradle-groovy','security-dedup')}) {New-Job $case.Id 'Quality' 0 1536 $case})
        $null=Test-Run 'Thinking' $best.GpuLayers $best.Threads $best.Context 'on' $jobs $true
        Save-Reports
    }
    $script:state.Completed=$true;$script:state.LastStatus='COMPLETE_WITH_ELIGIBILITY_LIMITS'
    Log 'All scheduled phases finished for eligible models. Review skipped/invalid configurations in the reports.' Green
} catch {
    $exitCode=if ($_.Exception.Message -match 'TIME_BUDGET') {0} else {1}
    if ($script:state) {$script:state.LastStatus=$_.Exception.Message}
    Log "Stopped: $($_.Exception.Message)" Yellow
    if ($script:root) {Log 'Completed records are preserved. Run the same script to resume an unfinished campaign.' Yellow}
} finally {
    if ($script:ownsModel) {try {Clear-Model;$script:ownsModel=$false} catch {$exitCode=1;Log "Final cleanup failed: $($_.Exception.Message)" Red}}
    Stop-Awake
    if ($script:root -and $script:state) {
        try {$script:state.Updated=(Get-Date).ToString('o');Save-Json $script:state (Join-Path $script:root 'state.json');Save-Reports -Force} catch {Write-Warning "Report generation failed: $_";$exitCode=1}
        Write-Host "`nReports: $script:root" -ForegroundColor Green
        Write-Host 'Send the entire run directory as ZIP; in-progress records help diagnose interruptions.' -ForegroundColor White
    }
    $client.Dispose();if ($lock) {$lock.Dispose()}
}
exit $exitCode
 -or $r.Key -cne $f.BaseName -or
                !$r.Model -or !$r.Digest -or !$r.Phase -or $r.JobHash -notmatch '^[a-f0-9]{64}
function Save-Record($Row) {
    Save-Json $Row (Join-Path (Join-Path $script:root 'records') "$($Row.Key).json")
    $script:recordKeys[$Row.Key]=$Row
    $script:records.Add($Row)
    # Remove obsolete partial files only after the final record has been atomically persisted.
    foreach ($suffix in @('.json','-result.json')) {
        $partial=Join-Path (Join-Path $script:root 'in-progress') ($Row.Key+$suffix)
        if (Test-Path -LiteralPath $partial) {Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue}
    }
}
function Pull-Model([string]$Name) {
    # API streams progress. Cancel if disk falls below reserve; downloaded blobs are not deleted.
    $cts=[Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds([math]::Max(1,[math]::Min(3600,($script:Deadline-[datetime]::UtcNow).TotalSeconds))))
    $req=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post,"$base/api/pull")
    $req.Content=[Net.Http.StringContent]::new((@{model=$Name;stream=$true}|ConvertTo-Json -Compress),[Text.Encoding]::UTF8,'application/json')
    $response=$null;$reader=$null;$done=$false;$lastCheck=[datetime]::MinValue
    try {
        $task=$client.SendAsync($req,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cts.Token)
        while (!$task.IsCompleted) { $cts.Token.ThrowIfCancellationRequested();Assert-Time;Start-Sleep -Milliseconds 250 }
        $response=$task.GetAwaiter().GetResult();$null=$response.EnsureSuccessStatusCode()
        $reader=[IO.StreamReader]::new($response.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult())
        while ($true) {
            $task=$reader.ReadLineAsync($cts.Token).AsTask()
            while (!$task.IsCompleted) {
                $cts.Token.ThrowIfCancellationRequested();Assert-Time
                if (([datetime]::UtcNow-$lastCheck).TotalSeconds -ge 2) {
                    $lastCheck=[datetime]::UtcNow
                    if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) { throw 'DISK_LIMIT: download interrupted at disk reserve.' }
                    if ((Get-FreeRamGiB) -lt $AbortFreeRamGiB) { $script:peakPressure=$true;throw 'RAM_HARD: insufficient RAM during download.' }
                }
                Start-Sleep -Milliseconds 250
            }
            $line=$task.GetAwaiter().GetResult();if ($null -eq $line) { break };if (!$line.Trim()) { continue }
            $part=$line|ConvertFrom-Json
            if ($part.error) { throw [string]$part.error }
            if (([datetime]::UtcNow-$lastCheck).TotalSeconds -ge 2) {
                $lastCheck=[datetime]::UtcNow
                if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) { throw 'DISK_LIMIT: download interrupted at disk reserve.' }
                if ((Get-FreeRamGiB) -lt $AbortFreeRamGiB) { $script:peakPressure=$true;throw 'RAM_HARD: insufficient RAM during download.' }
            }
            $pct=if ($part.total -gt 0) {[math]::Min(100,[int](100*$part.completed/$part.total))} else {-1}
            Write-Progress -Id 3 -Activity "Downloading $Name" -Status ([string]$part.status) -PercentComplete $pct
            if ($part.status -eq 'success') {$done=$true;break}
        }
        if (!$done) {throw 'Download stream ended without success.'}
        if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) {throw 'DISK_LIMIT: disk reserve reached after download.'}
    } finally {
        Write-Progress -Id 3 -Activity "Downloading $Name" -Completed
        $cts.Cancel();if ($reader) {$reader.Dispose()};if ($response) {$response.Dispose()};$req.Dispose();$cts.Dispose()
    }
}

function Invoke-Stream([string]$Prompt, [hashtable]$Options, [string]$Label) {
    $payload = @{ model = $script:Model; prompt = $Prompt; stream = [bool]$Prompt; keep_alive = '5m'; options = $Options }
    if ($script:thinkSupported) { $payload.think = $script:thinkingMode }
    $body = $payload | ConvertTo-Json -Depth 10 -Compress
    $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds([math]::Max(1,[math]::Min($TimeoutSeconds,($script:Deadline - [datetime]::UtcNow).TotalSeconds))))
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "$base/api/generate")
    $req.Content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
    $resp = $null; $reader = $null; $last = $null; $first = $null; $firstText = $null
    $answer = [System.Text.StringBuilder]::new(); $chunks = 0; $thinking = $false; $chars = 0; $lastUpdate = -10.0
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        Write-Host "    $Label - waiting for first token..." -ForegroundColor DarkCyan
        $headerTask = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token)
        while (!$headerTask.IsCompleted) {
            $cts.Token.ThrowIfCancellationRequested(); Measure-Ram -Guard; Assert-Time
            if ($watch.Elapsed.TotalSeconds - $lastUpdate -ge 2) {
                Write-Progress -Id 2 -Activity $Label -Status ('{0:N1}s | waiting for server response' -f $watch.Elapsed.TotalSeconds)
                $lastUpdate = $watch.Elapsed.TotalSeconds
            }
            Start-Sleep -Milliseconds 100
        }
        $resp = $headerTask.GetAwaiter().GetResult()
        if (!$resp.IsSuccessStatusCode) {
            $message = $resp.Content.ReadAsStringAsync($cts.Token).GetAwaiter().GetResult()
            throw "HTTP $([int]$resp.StatusCode): $message"
        }
        $reader = [System.IO.StreamReader]::new($resp.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult())
        while ($true) {
            # PowerShell 7.0/.NET Core 3.1 compatibility: use the parameterless
            # ReadLineAsync and poll, so the timeout also covers silent streams.
            $task = $reader.ReadLineAsync($cts.Token).AsTask()
            while (!$task.IsCompleted) {
                $cts.Token.ThrowIfCancellationRequested(); Measure-Ram -Guard; Assert-Time
                if ($watch.Elapsed.TotalSeconds - $lastUpdate -ge 2) {
                    Write-Progress -Id 2 -Activity $Label -Status ('{0:N1}s | {1} text chunks received' -f $watch.Elapsed.TotalSeconds, $chunks)
                    $lastUpdate = $watch.Elapsed.TotalSeconds
                }
                Start-Sleep -Milliseconds 100
            }
            $line = $task.GetAwaiter().GetResult()
            if ($null -eq $line) { break }
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $part = $line | ConvertFrom-Json
            if ($part.error) { throw [string]$part.error }
            if ($part.thinking) { $thinking = $true; if ($null -eq $first) { $first = $watch.Elapsed.TotalSeconds } }
            if ($part.response) {
                if ($null -eq $first) { $first = $watch.Elapsed.TotalSeconds }
                if ($null -eq $firstText) { $firstText = $watch.Elapsed.TotalSeconds }
                $chunks++; $chars += ([string]$part.response).Length; $null = $answer.Append([string]$part.response)
            }
            if ($watch.Elapsed.TotalSeconds - $lastUpdate -ge 1) {
                Write-Progress -Id 2 -Activity $Label -Status ('{0:N1}s | {1} text chunks received' -f $watch.Elapsed.TotalSeconds, $chunks)
                $lastUpdate = $watch.Elapsed.TotalSeconds
            }
            if ($part.done -eq $true) { $last = $part; break }
            $cts.Token.ThrowIfCancellationRequested(); Measure-Ram -Guard; Assert-Time
        }
        $watch.Stop()
        Measure-Ram -Force -Guard; Assert-Time
        if ($null -eq $last) { throw 'Stream ended without final metrics.' }
        [pscustomobject]@{ Metrics = $last; WallSec = $watch.Elapsed.TotalSeconds; FirstSec = $first; FirstTextSec = $firstText; Thinking = $thinking; TextChars = $chars; Answer = $answer.ToString() }
    }
    finally {
        Write-Progress -Id 2 -Activity $Label -Completed
        $cts.Cancel()
        if ($reader) { $reader.Dispose() }
        if ($resp) { $resp.Dispose() }
        $req.Dispose(); $cts.Dispose()
    }
}

# Synthetic, versioned fixtures: none of the user's actual files are read.
# The rubric is intentionally transparent: matching terms is not proof of correctness.
$script:cases = @(
    [pscustomobject]@{Id='java-concurrency';Technology='Java';Prompt=@'
Review and minimally fix this file for Java 25. Preserve input order, propagate task failures, and ensure executor shutdown, including on exception. Return a corrected method and tests.
--- src/main/java/example/Batch.java ---
import java.util.*;
import java.util.concurrent.*;
class Batch {
  List<String> fetch(List<Callable<String>> jobs) throws Exception {
    var pool = Executors.newVirtualThreadPerTaskExecutor();
    var values = new ArrayList<String>();
    for (var job : jobs) pool.submit(() -> { values.add(job.call()); return null; });
    return values;
  }
}
'@;Checks=@('(?i)try\s*\(|finally|close\(','(?i)Future|invokeAll','(?i)\.get\(','(?i)Executors\.newVirtualThreadPerTaskExecutor','(?i)order|ordered|input order','(?i)exception|failure');Output=768},
    [pscustomobject]@{Id='spring-jwt';Technology='Java/Spring Security';Prompt=@'
Review this Spring Boot resource server configuration. Only /health must be public; other endpoints must require a verified JWT. The issuer is https://issuer.example/realms/demo. Preserve stateless API behavior and map roles from JWT safely. Provide the corrected relevant configuration and two tests. Do not invent dependencies.
--- SecurityConfig.java ---
@Bean SecurityFilterChain api(HttpSecurity http) throws Exception {
 return http.authorizeHttpRequests(a -> a.anyRequest().permitAll())
   .oauth2ResourceServer(o -> o.jwt(Customizer.withDefaults())).build();
}
--- application.yml ---
spring:
  security:
    oauth2:
      resourceserver:
        jwt:
          issuer-uri: http://localhost/realms/wrong
'@;Checks=@('(?i)requestMatchers\s*\([^)]*/health','(?i)anyRequest\(\)\.authenticated','(?i)https://issuer\.example/realms/demo','(?i)STATELESS','(?i)JwtAuthenticationConverter|JwtGrantedAuthoritiesConverter','(?i)401|unauthenticated');Output=1024},
    [pscustomobject]@{Id='javascript-promise';Technology='JavaScript';Prompt=@'
Review two modules. Rewrite loadUsers so it returns input-order users, rejects failed requests, and handles HTTP errors. No extra dependencies. Include tests for order and failed HTTP status.
--- api.js ---
export async function getUser(id) {
 const r = await fetch(`/users/${id}`);
 return r.json();
}
--- service.js ---
import { getUser } from './api.js';
export async function loadUsers(ids) {
 const result = [];
 ids.forEach(async id => result.push(await getUser(id)));
 return result;
}
'@;Checks=@('Promise\.all','(?i)\.map\s*\(','(?i)\.ok','(?i)throw|reject','(?i)order','(?i)status');Output=768},
    [pscustomobject]@{Id='typescript-task';Technology='TypeScript/Azure DevOps Tasks';Prompt=@'
Review this Node 24 Azure Pipelines custom task. Input reportPath is required. Parse JSON, validate that count is a nonnegative integer, set VULNERABILITY_FOUND as an output variable and fail the task on errors. Do not swallow errors or change the task name. Provide a corrected implementation and test plan.
--- task.ts ---
import * as tl from "azure-pipelines-task-lib/task";
import * as fs from "node:fs";
async function run() {
 try {
   const report = JSON.parse(fs.readFileSync(tl.getInput("reportPath")!, "utf8"));
   tl.setVariable("VULNERABILITY_FOUND", String(report.count));
 } catch(e) { console.log(e); }
}
run();
--- task.json ---
{"name":"VulnerabilityReports","execution":{"Node24":{"target":"task.js"}}}
'@;Checks=@('(?i)getInput\s*\([^)]*true','(?i)Number\.isInteger|Number\.isSafeInteger','(?i)count\s*<\s*0|count\s*>=\s*0','(?i)VULNERABILITY_FOUND','(?i)setVariable\s*\([\s\S]{0,250}false\s*,\s*true','(?i)setResult\s*\(\s*(tl\.)?TaskResult\.Failed');Output=1024},
    [pscustomobject]@{Id='gradle-groovy';Technology='Gradle/Groovy';Prompt=@'
Review this Gradle plugin for configuration cache compatibility. Replace eager registration and execution-time project access with a typed task with declared inputs and outputs, lazy providers, and a TaskAction. Provide code and a Gradle TestKit validation plan. Do not require internet or external plugins.
--- ExamplePlugin.groovy ---
class ExamplePlugin implements Plugin<Project> {
 void apply(Project project) {
   project.tasks.create('audit') {
     doLast { new File(project.buildDir, 'audit.txt').text = project.version.toString() }
   }
 }
}
'@;Checks=@('(?i)tasks\.register','(?i)@Input\b','(?i)@OutputFile','(?i)RegularFileProperty','(?i)@TaskAction','(?i)configuration-cache|configuration cache');Output=1024},
    [pscustomobject]@{Id='gradle-kotlin';Technology='Gradle/Kotlin DSL';Prompt=@'
Review this build.gradle.kts. The project must use a Java 25 toolchain, configure tests lazily, preserve configuration cache, and avoid eagerly resolving the runtime classpath. Return a minimal corrected build snippet with explanation and validation commands.
--- build.gradle.kts ---
plugins { java }
java { sourceCompatibility = JavaVersion.VERSION_17 }
val jars = configurations.runtimeClasspath.get().resolve()
tasks.getByName<Test>("test") { useJUnitPlatform() }
tasks.register("showJars") { doLast { println(jars) } }
'@;Checks=@('(?i)toolchain','(?i)JavaLanguageVersion\.of\(25\)','(?i)tasks\.named|withType.*configureEach','(?i)useJUnitPlatform','(?i)@Classpath|ConfigurableFileCollection|inputs\.files','(?i)configuration-cache|configuration cache');Output=896},
    [pscustomobject]@{Id='azure-yaml';Technology='Azure Pipelines YAML';Prompt=@'
Review this pipeline. Scan must emit a named step output flag. In the Deploy stage the gate must run only when the output is false and the Scan stage succeeded. Preserve stage/job names. Return corrected YAML and explain output syntax.
--- azure-pipelines.yml ---
stages:
- stage: Scan
  jobs:
  - job: Security
    steps:
    - pwsh: Write-Host "##vso[task.setvariable variable=VULNERABILITY_GATE_FAILED]false"
      name: Gate
- stage: Deploy
  dependsOn: Scan
  condition: eq(variables.VULNERABILITY_GATE_FAILED, 'false')
  jobs:
  - job: DeployApp
    steps:
    - script: echo deploy
'@;Checks=@('(?i)isOutput=true','(?i)name:\s*Gate','(?i)dependencies\.Scan\.outputs','(?i)Security\.Gate\.VULNERABILITY_GATE_FAILED','(?i)succeeded\(\)|dependencies\.Scan\.result','(?i)false');Output=768},
    [pscustomobject]@{Id='powershell';Technology='PowerShell 7';Prompt=@'
Review the following script. Fix directory resolution, handle native CLI failure, process paths containing spaces, and avoid writing partial reports. Return the full corrected PowerShell script plus a short validation plan. No extra modules.
--- Collect.ps1 ---
$ErrorActionPreference = 'Stop'
$out = 'security-reports'
mkdir $out
foreach ($f in Get-ChildItem -File *.json) {
  trivy convert --format json $f.Name > "$out/$($f.Name)"
  Write-Host "Success $f"
}
'@;Checks=@('\$PSScriptRoot','(?i)Join-Path','(?i)\$LASTEXITCODE','(?i)\.FullName','(?i)temp|\.tmp','(?i)Move-Item|\[IO\.File\]::Move');Output=1024},
    [pscustomobject]@{Id='bash';Technology='Bash';Prompt=@'
Review this Bash script. Make it robust with spaces and glob characters in filenames, handle failed native commands, clean up temporary output, and publish results only after success. Preserve output directory and do not use eval.
--- scan.sh ---
#!/usr/bin/env bash
mkdir -p reports
for file in $(find input -name '*.json'); do
  jq '.' $file > reports/$(basename $file)
done
'@;Checks=@('(?i)print0|globstar|readarray','(?i)read\s+[^\n]*-d|mapfile|readarray|globstar','(?i)"\$file"|"\$\{file\}"','(?i)mktemp','(?i)trap|rm\s+-f','(?i)\bmv\b');Output=768},
    [pscustomobject]@{Id='docker';Technology='Docker';Prompt=@'
Review this Dockerfile for a Java service. The build uses a Gradle wrapper, and the runtime needs only the produced jar. Fix root execution and inefficient layers, keep build and runtime separate, and avoid copying credentials into the image. Provide a Dockerfile and suggested .dockerignore entries. Do not invent exact image digests.
--- Dockerfile ---
FROM eclipse-temurin:25-jdk
WORKDIR /app
COPY . .
RUN ./gradlew bootJar
CMD ["java","-jar","build/libs/app.jar"]
--- .dockerignore ---
.git
'@;Checks=@('(?i)FROM[^\n]+AS\s+\w+','(?i)FROM[^\n]+jre','(?i)COPY\s+--from=','(?i)\bUSER\s+\w+','(?i)gradlew','(?i)\.env|credentials|secret');Output=896},
    [pscustomobject]@{Id='kubernetes';Technology='Kubernetes';Prompt=@'
Review these two files. The Service must target the Deployment's pods, only Ready pods should receive traffic, and the application listens on 8080. Preserve names. Return minimal corrected YAML snippets and diagnostic commands.
--- deployment.yaml ---
apiVersion: apps/v1
kind: Deployment
metadata: {name: api}
spec:
  replicas: 2
  selector: {matchLabels: {app: api}}
  template:
    metadata: {labels: {app: api}}
    spec:
      containers:
      - name: api
        image: example/api:1
        ports: [{containerPort: 8080}]
--- service.yaml ---
apiVersion: v1
kind: Service
metadata: {name: api}
spec:
  selector: {app: wrong}
  ports: [{port: 80, targetPort: 80}]
'@;Checks=@('(?i)app:\s*api','(?i)targetPort:\s*8080','(?i)readinessProbe','(?i)httpGet|tcpSocket','(?i)kubectl','(?i)endpoints|endpointslice');Output=896},
    [pscustomobject]@{Id='security-dedup';Technology='DevSecOps/TypeScript';Prompt=@'
Review the multi-file vulnerability merge. Deduplicate across scanners using canonical aliases, component identity and installed version; do not collapse distinct packages with the same CVE. Keep highest severity and any available fixed version. Return corrected TypeScript logic and tests. Do not require network access.
--- trivy.json ---
[{"id":"CVE-2025-1000","pkg":"lib-a","installed":"1.0","severity":"HIGH","fixed":"1.1"}]
--- grype.json ---
[{"id":"GHSA-aaaa-bbbb-cccc","aliases":["CVE-2025-1000"],"pkg":"lib-a","installed":"1.0","severity":"MEDIUM"},{"id":"CVE-2025-1000","pkg":"lib-b","installed":"2.0","severity":"LOW"}]
--- merge.ts ---
export function merge(items: any[]) { return [...new Map(items.map(x => [x.id, x])).values()]; }
'@;Checks=@('(?i)aliases|canonical','(?i)\b(pkg|package)\b','(?i)installed','(?i)severity','(?i)fixed','(?i)lib-b|distinct package|different package');Output=1024},
    [pscustomobject]@{Id='github-actions';Technology='GitHub Actions/OIDC';Prompt=@'
Review this workflow for least-privilege Azure authentication via GitHub Actions OIDC. Restrict the deployment to main, do not use a client secret, preserve manual workflow dispatch, and use an environment for the production deployment. Return corrected relevant YAML and list the external identity prerequisites. Do not use personal access tokens.
--- .github/workflows/deploy.yml ---
name: Deploy
on: [push, workflow_dispatch]
permissions: write-all
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
    - uses: actions/checkout@v4
    - uses: azure/login@v2
      with:
        creds: ${{ secrets.AZURE_CREDENTIALS }}
    - run: az account show
'@;Checks=@('(?i)id-token:\s*write','(?i)contents:\s*read','(?i)refs/heads/main|branches:\s*\[main\]','(?i)environment:\s*production','(?i)client-id','(?i)federated|federation');Output=896},
    [pscustomobject]@{Id='repository-contract';Technology='Multi-file/Java/TypeScript/PowerShell';Prompt=@'
Review this synthetic repository as a single change. The canonical field is count; it must remain a nonnegative integer, with invalid input rejected. The task must emit VULNERABILITY_FOUND as an output variable. Keep existing public names and avoid breaking other consumers. Identify all affected files and propose consistent minimal edits and integration tests. The final report must contain a JSON number, not a string.
--- producer/src/main/java/demo/Report.java ---
package demo;
public record Report(String count) {}
--- producer/src/main/java/demo/ReportService.java ---
package demo;
public class ReportService { public Report build(int n) { return new Report(String.valueOf(n)); } }
--- task/src/reports.ts ---
import * as tl from 'azure-pipelines-task-lib/task';
export function publish(report: { total: number }) {
  tl.setVariable('VULNERABILITY_FOUND', String(report.total));
}
--- scripts/verify.ps1 ---
$r = Get-Content $Path -Raw | ConvertFrom-Json
if ($r.total -lt 0) { throw 'Invalid report' }
--- fixtures/report.json ---
{"count":"2"}
'@;Checks=@('(?i)record\s+Report\s*\(\s*int\s+count','(?i)new Report\s*\(\s*n\s*\)','(?i)Number\.isInteger|Number\.isSafeInteger','(?i)\$r\.count','(?i)setVariable\s*\([\s\S]{0,250}false\s*,\s*true','(?i)"count"\s*:\s*2|count.*number');Output=1024}
)
function Get-QualityResult($Case,[string]$Answer) {
    $matchedPatterns=[System.Collections.Generic.List[string]]::new();$missing=[System.Collections.Generic.List[string]]::new()
    foreach ($check in $Case.Checks) { if ($Answer -match $check) {$matchedPatterns.Add($check)} else {$missing.Add($check)} }
    # Pure lexical evidence. A model may mention the right terms in incorrect code.
    $formatOk=$false;$patch='';$parseErrors=$null
    $candidate=$Answer.Trim() -replace '^```(?:json)?\s*','' -replace '\s*```$',''
    try {
        $j=$candidate|ConvertFrom-Json -ErrorAction Stop
        $formatOk=($null -ne $j.issues -and $j.patch -is [string] -and $j.patch.Length -gt 0 -and $null -ne $j.tests)
        if ($formatOk) { $patch=$j.patch }
    } catch { }
    if ($Case.Id -eq 'powershell' -and $patch) {
        $tokens=$null;$errors=$null
        $null=[System.Management.Automation.Language.Parser]::ParseInput($patch,[ref]$tokens,[ref]$errors)
        $parseErrors=@($errors).Count
    }
    [pscustomobject]@{Matched=$matchedPatterns.Count;Total=$Case.Checks.Count;EvidencePct=[math]::Round(100*$matchedPatterns.Count/$Case.Checks.Count,1);MatchedPatterns=$matchedPatterns.ToArray();MissingPatterns=$missing.ToArray();JsonFormatOk=$formatOk;PowerShellParseErrors=$parseErrors}
}
function New-PerfPrompt([int]$Target,[string]$Nonce,[switch]$Retrieval) {
    # Estimated input sizes, not tokenizer-exact. Include realistic, unique file blocks.
    $sb=[Text.StringBuilder]::new()
    $null=$sb.AppendLine("Benchmark reference $Nonce. This is a synthetic repository; ignore the reference.")
    if ($Retrieval) { $null=$sb.AppendLine('--- config/repository-policy.yml ---');$policy=(Get-Hash "$Nonce|policy").Substring(0,12);$null=$sb.AppendLine("policyCode: POLICY-$policy") }
    $count=[math]::Max(1,[int][math]::Floor(($Target-150)/115))
    for ($i=0;$i -lt $count;$i++) {
        $null=$sb.AppendLine("--- src/main/java/example/service/Service$i.java ---")
        $null=$sb.AppendLine("package example.service; public class Service$i { private final String tenant = `"tenant-$i`"; public String normalize(String value) { if(value == null) throw new IllegalArgumentException(`"missing value`"); return value.trim().toLowerCase(java.util.Locale.ROOT); } }")
        $null=$sb.AppendLine("--- pipelines/module-$i.yml ---`nsteps:`n- script: echo module-$i`n  displayName: Validate module $i")
    }
    if ($Retrieval) {
        $last=(Get-Hash "$Nonce|last").Substring(0,12);$null=$sb.AppendLine("--- config/last-module.yml ---`nlastCode: LAST-$last")
        $null=$sb.AppendLine('Return exactly the policyCode and lastCode from the repository, separated by one space. No explanation.')
    } else {
        $null=$sb.AppendLine('Review the repository for maintainability, security, portability, and testing. Write a detailed numbered refactoring plan with at least 25 actionable items, including Java, Spring, Gradle, YAML, TypeScript, PowerShell and Bash. Do not stop early.')
    }
    $sb.ToString()
}
function Reset-Metrics {
    $script:minimumRam=[double]::PositiveInfinity;$script:lastRamCheck=[datetime]::MinValue;$script:lastPerfCheck=[datetime]::MinValue
    $script:cpuSamples.Clear();$script:pageSamples.Clear();$script:peakPressure=$false
}
function Test-Run([string]$Phase,[int]$Gpu,[int]$Thread,[int]$Ctx,[string]$Variant,[object[]]$Jobs,[bool]$Think=$false,[int]$Batch=0) {
    Assert-Time
    $meta=$script:metadata[$script:Model]
    $key=Get-RecordKey $Phase $script:Model $meta.Digest $Gpu $Thread $Ctx $Variant
    if ($script:recordKeys.ContainsKey($key)) { return $script:recordKeys[$key] }
    # Per-configuration records are authoritative; temporary progress files are diagnostic only.
    Reset-Metrics
    $script:thinkingMode=$Think
    $script:batch=$Batch
    $script:thinkSupported=$meta.Thinking
    $samples=[System.Collections.Generic.List[object]]::new()
    $status='OK';$err='';$loadSec=$null;$placement=$null;$actualCtx=$null;$sizeGiB=$null;$gpuGiB=$null;$before=$null;$loadedFree=$null;$cleanupFailed=$false
    Log "$Phase | $script:Model | GPU=$Gpu | threads=$Thread | context=$Ctx | $Variant" Cyan
    try {
        if ((Get-DiskFreeGiB $script:root) -lt 5) {throw 'DISK_LIMIT: report volume below 5 GiB.'}
        if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) {throw 'DISK_LIMIT: model volume below reserve.'}
        if (@(Get-Running).Count) {throw 'CONCURRENT: another model is loaded; close other chats.'}
        $before=Get-FreeRamGiB
        # Weight-based preflight is deliberately conservative on an integrated GPU.
        if ($before -lt ($MinFreeRamGiB + 0.75*$meta.WeightGiB)) {throw "RAM_PREFLIGHT: $before GiB available; estimated weights $($meta.WeightGiB) GiB."}
        Measure-Ram -Force -Guard
        $script:ownsModel=$true
        $opts=Get-Options $Gpu $Thread $Ctx 64
        $loadWatch=[Diagnostics.Stopwatch]::StartNew()
        $null=Invoke-Stream '' $opts 'Load model'
        $loadSec=$loadWatch.Elapsed.TotalSeconds
        $loaded=@(Get-Running|Where-Object name -eq $script:Model)
        if ($loaded.Count -ne 1) {throw 'Runtime model not found in /api/ps.'}
        $m=$loaded[0];$actualCtx=$m.context_length
        if ($null -eq $actualCtx -or [int]$actualCtx -ne $Ctx) {throw "Context mismatch: requested $Ctx, actual $actualCtx."}
        if ($m.size -le 0 -or $null -eq $m.size_vram) {throw 'Missing runtime placement metrics.'}
        $sizeGiB=[math]::Round([double]$m.size/1GB,3);$gpuGiB=[math]::Round([double]$m.size_vram/1GB,3)
        $placement=[math]::Round(100*[double]$m.size_vram/[double]$m.size,1)
        if ($Gpu -eq 0 -and $placement -gt 0) {throw 'CPU-only request not respected.'}
        if ($Gpu -gt 0 -and $placement -eq 0) {throw 'Requested GPU layers but no GPU placement.'}
        $loadedFree=Get-FreeRamGiB;Measure-Ram -Force -Guard
        if ($loadedFree -lt $MinFreeRamGiB) {throw "RAM_RESERVE: $loadedFree GiB after load."}
        Log ('  Loaded in {0:N1}s | GPU {1:N1}% | RAM free {2:N2} GiB | model {3:N2} GiB' -f $loadSec,$placement,$loadedFree,$sizeGiB) Green
        $jobIndex=0
        foreach ($job in $Jobs) {
            Assert-Time;$jobIndex++
            $nonce=$key.Substring(0,10)+"-$jobIndex"
            $prompt=if ($job.Kind -eq 'Quality') {"Benchmark reference $nonce. Ignore this reference. Return only a JSON object with fields issues (array of strings), patch (string with code), tests (array of strings). Be concise and correct.`n"+$job.Case.Prompt} else {New-PerfPrompt $job.Target $nonce -Retrieval:($job.Kind -eq 'Retrieval')}
            $opts=Get-Options $Gpu $Thread $Ctx $job.Output
            $r=Invoke-Stream $prompt $opts "$($job.Id) $jobIndex/$($Jobs.Count)"
            $a=$r.Metrics
            $current=@(Get-Running|Where-Object name -eq $script:Model)
            if ($current.Count -ne 1 -or $current[0].size -ne $m.size -or $current[0].size_vram -ne $m.size_vram -or $current[0].context_length -ne $actualCtx) {throw 'Runtime allocation changed during inference.'}
            $pr=Get-Rate $a.prompt_eval_count $a.prompt_eval_duration
            $gr=Get-Rate $a.eval_count $a.eval_duration
            $evidence=$null;$retrieval=$null;$score=$null
            $valid=($r.TextChars -gt 0 -and $null -ne $r.FirstTextSec -and $gr -gt 0 -and ($Think -or !$r.Thinking))
            if ($job.Kind -eq 'Performance') {
                $valid=($valid -and $pr -gt 0 -and $a.eval_count -ge [math]::Ceiling(0.75*$job.Output))
                if ($valid) {$score=512/$pr+256/$gr}
            } elseif ($job.Kind -eq 'Quality') {
                $evidence=Get-QualityResult $job.Case $r.Answer
            } elseif ($job.Kind -eq 'Retrieval') {
                $policy=(Get-Hash "$nonce|policy").Substring(0,12);$last=(Get-Hash "$nonce|last").Substring(0,12)
                $retrieval=($r.Answer.Trim() -ceq "POLICY-$policy LAST-$last")
            }
            # Report raw counts; do not assume cached-token semantics across Ollama versions.
            $sample=[pscustomobject][ordered]@{Id=$job.Id;Kind=$job.Kind;Technology=$job.Case.Technology;TargetInput=$job.Target;RequestedOutput=$job.Output;Valid=$valid;PromptTokens=$a.prompt_eval_count;CachedPromptTokens=$a.prompt_eval_cached_count;OutputTokens=$a.eval_count;PromptTokSec=[math]::Round($pr,3);GenerationTokSec=[math]::Round($gr,3);WallSec=[math]::Round($r.WallSec,3);FirstTextSec=$r.FirstTextSec;FirstAnySec=$r.FirstSec;ApiLoadSec=[math]::Round($a.load_duration/1e9,3);DoneReason=$a.done_reason;ThinkingRequested=$Think;ThinkingObserved=$r.Thinking;TruncatedOutput=($a.done_reason -eq 'length');NormalizedSec=$score;MinFreeRamGiB=$script:minimumRam;Quality=$evidence;RetrievalExact=$retrieval;Prompt=$prompt;Answer=$r.Answer}
            $samples.Add($sample)
            # Save after every sample, even if the configuration later fails.
            Save-Json @($samples.ToArray()) (Join-Path (Join-Path $script:root 'in-progress') "$key.json")
            Log ('  {0}: input {1} tokens @ {2:N1} t/s | output {3} @ {4:N2} t/s | first {5:N2}s | RAM min {6:N2} GiB' -f $job.Id,$a.prompt_eval_count,$pr,$a.eval_count,$gr,$r.FirstTextSec,$script:minimumRam) $(if ($valid) {'Green'} else {'Yellow'})
            if ($script:minimumRam -lt $MinFreeRamGiB) {throw "RAM_RESERVE: sampled minimum $script:minimumRam GiB."}
            if ($job.Kind -eq 'Performance' -and !$valid) {$status='INVALID';$err='Insufficient output or missing metrics for speed comparison.'}
        }
    } catch {
        $err=$_.Exception.Message
        $status=if ($script:peakPressure) {'RAM_HARD'} elseif ($err -match '^RAM_') {'RAM_LIMIT'} elseif ($err -match '^DISK_LIMIT') {'DISK_LIMIT'} elseif ($err -match '^CONCURRENT') {'CONCURRENT'} elseif ($err -match '^TIME_BUDGET' -or [datetime]::UtcNow -ge $script:Deadline) {'TIME_BUDGET'} else {'ERROR'}
        Log "  $status : $err" Yellow
    } finally {
        if ($script:ownsModel) {
            try {Clear-Model;$script:ownsModel=$false} catch {$cleanupFailed=$true;$err+=' Cleanup: '+$_.Exception.Message;Log $err Red}
        }
    }
    # A transient critical-memory event is recoverable only after confirmed unload and RAM recovery.
    if ($status -eq 'RAM_HARD' -and !$cleanupFailed -and !$script:ownsModel) {
        try {
            $recoveryDeadline=[datetime]::UtcNow.AddSeconds(30)
            do {
                Assert-Time
                $available=Get-FreeRamGiB
                if ($available -ge $MinFreeRamGiB) {
                    $status='RAM_LIMIT';$err+=' RAM recovered after unload; configuration rejected.'
                    Log "  RAM recovered to $available GiB; continuing with other configurations." Yellow
                    break
                }
                Start-Sleep -Seconds 2
            } while ([datetime]::UtcNow -lt $recoveryDeadline)
        } catch {Log "  RAM recovery check failed: $($_.Exception.Message)" Yellow}
    }
    $perf=@($samples|Where-Object {$_.Kind -eq 'Performance' -and $_.Valid})
    $quality=@($samples|Where-Object Kind -eq 'Quality')
    $retrievals=@($samples|Where-Object Kind -eq 'Retrieval')
    $row=[pscustomobject][ordered]@{Key=$key;Model=$script:Model;Digest=$meta.Digest;Phase=$Phase;Variant=$Variant;GpuLayers=$Gpu;Threads=$Thread;Batch=$Batch;Context=$Ctx;ActualContext=$actualCtx;GpuPct=$placement;ModelGiB=$sizeGiB;GpuGiB=$gpuGiB;BeforeRamGiB=$before;LoadedFreeRamGiB=$loadedFree;MinFreeRamGiB=$(if (![double]::IsInfinity($script:minimumRam)) {$script:minimumRam});CpuAveragePct=$(if ($script:cpuSamples.Count) {[math]::Round(($script:cpuSamples|Measure-Object -Average).Average,2)});CpuPeakPct=$(if ($script:cpuSamples.Count) {($script:cpuSamples|Measure-Object -Maximum).Maximum});PagesInputPerSecPeak=$(if ($script:pageSamples.Count) {($script:pageSamples|Measure-Object -Maximum).Maximum});LoadSec=$loadSec;ScoreSec=$(if ($status -eq 'OK' -and $perf.Count) {Get-Median $perf.NormalizedSec});GenerationTokSec=$(if ($perf.Count) {Get-Median $perf.GenerationTokSec});PromptTokSec=$(if ($perf.Count) {Get-Median $perf.PromptTokSec});QualityEvidencePct=$(if ($quality.Count) {($quality|ForEach-Object {$_.Quality.EvidencePct}|Measure-Object -Average).Average});QualityCases=$quality.Count;RetrievalPassed=@($retrievals|Where-Object RetrievalExact).Count;RetrievalTotal=$retrievals.Count;Status=$status;Error=$err;Samples=@($samples.ToArray())}
    # Completed failed configurations are retained as failures; interrupted configurations are retried on resume.
    if ($status -notin @('TIME_BUDGET','RAM_HARD','CONCURRENT','DISK_LIMIT') -and !$cleanupFailed) {Save-Record $row}
    else {Save-Json $row (Join-Path (Join-Path $script:root 'in-progress') "$key-result.json")}
    if ($cleanupFailed) {throw 'CLEANUP: unable to unload model safely; benchmark stopped.'}
    if ($status -in @('RAM_HARD','TIME_BUDGET','CONCURRENT','DISK_LIMIT')) {throw "$status : $err"}
    Start-Sleep -Milliseconds 600
    $row
}

function Prepare-Model([string]$Name) {
    Assert-Time
    if ($script:metadata.ContainsKey($Name)) {return $true}
    $script:Model=$Name
    $script:peakPressure=$false
    try {
        $tags=Invoke-Api '/api/tags'
        $tag=@($tags.models|Where-Object name -eq $Name)|Select-Object -First 1
        if (!$tag) {
            $est=[double]$script:models[$Name]
            $free=Get-FreeRamGiB
            if ($free -lt ($MinFreeRamGiB+0.75*$est)) {throw "RAM_PREFLIGHT: $free GiB free; estimated download $est GiB. Model not downloaded."}
            $disk=Get-DiskFreeGiB $ModelsDirectory
            if ($disk -lt ($ReserveDiskGiB+$est+1) -or ($Name -notin @($script:state.ChargedDownloads) -and ([double]$script:state.DownloadBudgetUsed+$est) -gt $DownloadBudgetGiB)) {throw "DOWNLOAD_SKIPPED: disk $disk GiB, estimate $est GiB, budget used $($script:state.DownloadBudgetUsed) GiB."}
            # Charge the estimate once per candidate; failed or interrupted downloads may retain blobs.
            if ($Name -notin @($script:state.ChargedDownloads)) {
                $script:state.DownloadBudgetUsed=[double]$script:state.DownloadBudgetUsed+$est
                $script:state.ChargedDownloads=@($script:state.ChargedDownloads)+$Name
                Save-Json $script:state (Join-Path $script:root 'state.json')
            }
            Log "Downloading $Name (conservative estimate $est GiB)" Yellow
            Pull-Model $Name
            $tag=@((Invoke-Api '/api/tags').models|Where-Object name -eq $Name)|Select-Object -First 1
        }
        if (!$tag -or !$tag.digest -or !$tag.size) {throw 'Missing local model metadata after pull.'}
        $weight=[math]::Round([double]$tag.size/1GB,3)
        $free=Get-FreeRamGiB
        if ($free -lt ($MinFreeRamGiB+0.75*$weight)) {throw "RAM_PREFLIGHT: $free GiB available for $weight GiB weights."}
        $show=Invoke-Api '/api/show' @{model=$Name}
        $arch=$show.model_info.'general.architecture'
        $blocks=if ($arch) {$show.model_info."$arch.block_count"}
        if (!$blocks) {$blocks=@($show.model_info.PSObject.Properties|Where-Object Name -like '*.block_count'|ForEach-Object Value|Where-Object {$_ -is [ValueType]})|Select-Object -First 1}
        $maxCtx=if ($arch) {$show.model_info."$arch.context_length"}
        if (!$maxCtx) {$maxCtx=@($show.model_info.PSObject.Properties|Where-Object Name -like '*.context_length'|ForEach-Object Value|Where-Object {$_ -is [ValueType]})|Select-Object -First 1}
        if (!$maxCtx) {$maxCtx=8192}
        $layers=if ($blocks -gt 0) {@(-1,0)+@(foreach ($fraction in @(0.125,0.25,0.375,0.5,0.625,0.75,0.875)) {[int][math]::Round($blocks*$fraction)})} else {@(-1,0)}
        $m=[pscustomobject]@{Name=$Name;Digest=$tag.digest;WeightGiB=$weight;Details=$tag.details;Architecture=$arch;Blocks=$blocks;MaxContext=[int]$maxCtx;Thinking=('thinking' -in @($show.capabilities));Capabilities=@($show.capabilities);GpuLayers=@($layers|Select-Object -Unique)}
        $script:metadata[$Name]=$m
        Save-Json $m (Join-Path (Join-Path $script:root 'models') (($Name -replace '[^a-zA-Z0-9._-]','_')+'.json'))
        $script:modelNotes[$Name]='READY'
        Save-Json $script:modelNotes (Join-Path $script:root 'model-notes.json')
        return $true
    } catch {
        $msg=$_.Exception.Message
        $script:modelNotes[$Name]=$msg
        Save-Json $script:modelNotes (Join-Path $script:root 'model-notes.json')
        Log "$Name skipped: $msg" Yellow
        if ($script:peakPressure -or $msg -match '^TIME_BUDGET|^DISK_LIMIT|^RAM_HARD' -or [datetime]::UtcNow -ge $script:Deadline) {throw}
        return $false
    }
}
function New-Job([string]$Id,[string]$Kind,[int]$Target,[int]$Output,$Case=$null) {
    [pscustomobject]@{Id=$Id;Kind=$Kind;Target=$Target;Output=$Output;Case=$Case}
}
function Get-CurrentRows([string]$Name) {
    if ($script:metadata.ContainsKey($Name)) { $digest=$script:metadata[$Name].Digest } else { $prior=@($script:records|Where-Object Model -eq $Name|Select-Object -Last 1);if (!$prior.Count) {return};$digest=$prior[0].Digest }
    @($script:records|Where-Object {$_.Model -eq $Name -and $_.Digest -eq $digest})
}
function Get-Ranked([string]$Name,[string[]]$Phases,[int]$Ctx,[int]$Top=4) {
    $rows=@(Get-CurrentRows $Name|Where-Object {$_.Phase -in $Phases -and $_.Context -eq $Ctx -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object ScoreSec)
    # One candidate per placement/thread pair. Retests are preferred over single-screen rows if requested separately.
    @($rows|Group-Object GpuLayers,Threads|ForEach-Object {$_.Group|Sort-Object ScoreSec|Select-Object -First 1}|Sort-Object ScoreSec|Select-Object -First $Top)
}
function Get-Best([string]$Name) {
    $rows=@(Get-CurrentRows $Name|Where-Object {$_.Phase -in @('Final','Screen','Pilot','Fallback') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec})
    foreach ($ctx in @(8192,4096,2048)) {
        foreach ($phase in @('Final','Screen','Pilot','Fallback')) {
            $r=@($rows|Where-Object {$_.Context -eq $ctx -and $_.Phase -eq $phase}|Sort-Object ScoreSec)
            if ($r.Count) {return $r[0]}
        }
    }
}
function Save-Reports([switch]$Force) {
    if (!$script:root) {return}
    if (!$Force -and ([datetime]::UtcNow-$script:lastReport).TotalSeconds -lt 60) {return}
    $script:lastReport=[datetime]::UtcNow
    $rows=@($script:records.ToArray())
    $flat=@($rows|Select-Object Key,Model,Digest,Phase,Variant,GpuLayers,Threads,Batch,Context,ActualContext,GpuPct,ModelGiB,GpuGiB,BeforeRamGiB,LoadedFreeRamGiB,MinFreeRamGiB,CpuAveragePct,CpuPeakPct,PagesInputPerSecPeak,LoadSec,ScoreSec,GenerationTokSec,PromptTokSec,QualityEvidencePct,QualityCases,RetrievalPassed,RetrievalTotal,Status,Error)
    if ($flat.Count) {$flat|Export-Csv (Join-Path $script:root 'configurations.csv') -Encoding utf8BOM}
    $sampleRows=@(foreach ($r in $rows) {foreach ($s in $r.Samples) {
        [pscustomobject][ordered]@{Model=$r.Model;Digest=$r.Digest;Phase=$r.Phase;Variant=$r.Variant;GpuLayers=$r.GpuLayers;Threads=$r.Threads;Batch=$r.Batch;Context=$r.Context;ConfigurationStatus=$r.Status;Id=$s.Id;Kind=$s.Kind;Technology=$s.Technology;Valid=$s.Valid;TargetInput=$s.TargetInput;PromptTokens=$s.PromptTokens;CachedPromptTokens=$s.CachedPromptTokens;RequestedOutput=$s.RequestedOutput;OutputTokens=$s.OutputTokens;PromptTokSec=$s.PromptTokSec;GenerationTokSec=$s.GenerationTokSec;WallSec=$s.WallSec;FirstTextSec=$s.FirstTextSec;MinFreeRamGiB=$s.MinFreeRamGiB;ThinkingRequested=$s.ThinkingRequested;ThinkingObserved=$s.ThinkingObserved;DoneReason=$s.DoneReason;TruncatedOutput=$s.TruncatedOutput;EvidencePct=$s.Quality.EvidencePct;JsonFormatOk=$s.Quality.JsonFormatOk;PowerShellParseErrors=$s.Quality.PowerShellParseErrors;RetrievalExact=$s.RetrievalExact}
    }})
    if ($sampleRows.Count) {$sampleRows|Export-Csv (Join-Path $script:root 'samples.csv') -Encoding utf8BOM}
    $qualityRows=@($sampleRows|Where-Object Kind -eq 'Quality')
    if ($qualityRows.Count) {$qualityRows|Export-Csv (Join-Path $script:root 'quality.csv') -Encoding utf8BOM}
    $summary=@(foreach ($name in $script:models.Keys) {
        $current=@(Get-CurrentRows $name)
        $best=Get-Best $name
        # Only the standardized, non-thinking quality phase, not exploratory reasoning.
        $q=@(foreach ($r in $current|Where-Object {$_.Phase -eq 'Quality'}) {foreach ($s in $r.Samples|Where-Object Kind -eq 'Quality') {$s}})
        $qDistinct=@($q|Group-Object Id|ForEach-Object {$_.Group|Select-Object -Last 1})
        $validQ=@($qDistinct|Where-Object {$_.Valid -and !$_.TruncatedOutput})
        $evidence=if ($qDistinct.Count) { [math]::Round((($validQ|ForEach-Object {$_.Quality.EvidencePct}|Measure-Object -Sum).Sum / $script:cases.Count),2) }
        $note=if ($script:modelNotes.ContainsKey($name)) {$script:modelNotes[$name]} else {'Not prepared in this invocation'}
        [pscustomobject][ordered]@{Model=$name;Status=$(if ($best) {'ELIGIBLE'} else {$note});MeasuredConfigs=$current.Count;EligibleConfigs=@($current|Where-Object Status -eq 'OK').Count;BestPhase=$best.Phase;Context=$best.Context;GpuLayers=$best.GpuLayers;Threads=$best.Threads;GpuPct=$best.GpuPct;GenTokSec=$best.GenerationTokSec;PromptTokSec=$best.PromptTokSec;MinFreeRamGiB=$best.MinFreeRamGiB;ModelGiB=$best.ModelGiB;QualityCompleted=$qDistinct.Count;QualityValid=$validQ.Count;QualityExpected=$script:cases.Count;EvidenceCoveragePct=$evidence;JsonValid=@($qDistinct|Where-Object {$_.Quality.JsonFormatOk}).Count;Note=$note}
    })
    $summary|Export-Csv (Join-Path $script:root 'models-summary.csv') -Encoding utf8BOM
    Save-Json $summary (Join-Path $script:root 'models-summary.json')
    $contextRows=@(foreach ($name in $script:models.Keys) {
        $r=@(Get-CurrentRows $name|Where-Object {$_.Phase -in @('Final','Context','ContextPilot') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec -and ($_.Phase -eq 'Final' -or ($_.RetrievalTotal -gt 0 -and $_.RetrievalPassed -eq $_.RetrievalTotal))})
        foreach ($group in $r|Group-Object Context) {
            $best=$group.Group|Sort-Object @{Expression={if ($_.Phase -eq 'Context' -and $_.RetrievalTotal -gt 0 -and $_.RetrievalPassed -eq $_.RetrievalTotal) {0} elseif ($_.Phase -eq 'ContextPilot' -and $_.RetrievalTotal -gt 0 -and $_.RetrievalPassed -eq $_.RetrievalTotal) {1} elseif ($_.Phase -eq 'Final') {2} else {3}}},ScoreSec|Select-Object -First 1
            $best|Select-Object Model,Phase,Context,GpuLayers,Threads,GpuPct,GenerationTokSec,PromptTokSec,MinFreeRamGiB,ScoreSec,RetrievalPassed,RetrievalTotal
            $dir=Join-Path (Join-Path $script:root 'recommended') ($name -replace '[^a-zA-Z0-9._-]','_')
            $null=New-Item -ItemType Directory -Path $dir -Force
            $mf=@("FROM $name","PARAMETER num_ctx $($best.Context)","PARAMETER num_gpu $($best.GpuLayers)")
            if ($best.Threads -gt 0) {$mf+="PARAMETER num_thread $($best.Threads)"}
            $mf|Set-Content -LiteralPath (Join-Path $dir "Modelfile.context-$($best.Context)") -Encoding utf8
        }
    })
    if ($contextRows.Count) {$contextRows|Export-Csv (Join-Path $script:root 'best-per-context.csv') -Encoding utf8BOM}
    $batchRows=@(foreach ($name in $script:models.Keys) {
        $r=@(Get-CurrentRows $name|Where-Object {$_.Phase -eq 'Batch' -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object ScoreSec)
        if ($r.Count) {$r[0]|Select-Object Model,Context,GpuLayers,Threads,Batch,GenerationTokSec,PromptTokSec,MinFreeRamGiB,ScoreSec}
    })
    if ($batchRows.Count) {$batchRows|Export-Csv (Join-Path $script:root 'best-batch.csv') -Encoding utf8BOM}
    $style=@'
<style>body{font-family:Segoe UI,Arial,sans-serif;margin:2rem;color:#1f2937;background:#f8fafc}h1,h2{color:#17324d}table{border-collapse:collapse;font-size:12px;background:white;margin-bottom:24px}th,td{padding:7px 9px;border:1px solid #d5dce5;text-align:left;vertical-align:top}th{background:#e3eaf3;position:sticky;top:0}section{overflow:auto;max-width:100%}p{max-width:105ch}.note{background:#fff;border-left:4px solid #b7791f;padding:12px}</style>
'@
    $html=@('<!doctype html><html lang="en"><head><meta charset="utf-8"><title>Ollama Overnight Benchmark</title>',$style,'</head><body><h1>Ollama Overnight Benchmark 3.1</h1>',('<p>Updated: '+[Net.WebUtility]::HtmlEncode((Get-Date).ToString('s'))+'</p>'),'<p class="note">Performance is measured independently of coding quality. Evidence coverage is lexical only, not a correctness score; missing cases count as zero. Generated code was never executed. RAM is sampled; GPU percentage is allocation, not utilization. All context input sizes are estimates; actual token counts are in samples.csv. Context retrieval is a narrow sanity check, not proof of full context reasoning.</p>','<h2>Model summary</h2><section>')
    $html+=@($summary|ConvertTo-Html -Fragment)
    $html+=@('</section><h2>Best measured configuration by context</h2><section>')
    if ($contextRows.Count) {$html+=@($contextRows|ConvertTo-Html -Fragment)}
    $html+=@('</section><h2>Best measured batch size</h2><section>')
    if ($batchRows.Count) {$html+=@($batchRows|ConvertTo-Html -Fragment)}
    $html+=@('</section><h2>Coding evidence by technology</h2><section>')
    if ($qualityRows.Count) {$html+=@($qualityRows|Select-Object Model,Phase,Technology,Id,Context,WallSec,OutputTokens,Valid,TruncatedOutput,EvidencePct,JsonFormatOk,PowerShellParseErrors|ConvertTo-Html -Fragment)}
    $html+=@('</section><h2>All measured configurations</h2><section>')
    if ($flat.Count) {$html+=@($flat|ConvertTo-Html -Fragment)}
    $html+=@('</section></body></html>')
    $html -join "`n"|Set-Content -LiteralPath (Join-Path $script:root 'report.html') -Encoding utf8
}
function Start-Awake {
    try {
        if (!$IsWindows) {return}
        if (!('OllamaBenchmarkAwake' -as [type])) {
            Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class OllamaBenchmarkAwake {
    [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);
}
'@
        }
        $script:awake=([OllamaBenchmarkAwake]::SetThreadExecutionState([uint32]2147483649) -ne 0)
        if (!$script:awake) {Log 'Could not request system wakefulness; check Windows power settings.' Yellow}
    } catch {Log "Keep-awake unavailable: $($_.Exception.Message)" Yellow}
}
function Stop-Awake {if ($script:awake) {try {$null=[OllamaBenchmarkAwake]::SetThreadExecutionState([uint32]2147483648)} catch {}}}

# Dot-sourcing exposes helpers to the deterministic CI tests, without starting a campaign.
if ($MyInvocation.InvocationName -eq '.') {return}

# -------------------- MAIN: no command-line parameters --------------------
$exitCode=0
try {
    if (!$IsWindows) {throw 'This benchmark requires Windows; memory counters are Windows-specific.'}
    $null=New-Item -ItemType Directory -Path $OutputDirectory -Force
    $lock=[IO.File]::Open((Join-Path $OutputDirectory 'benchmark.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $ver=Invoke-Api '/api/version'
    $cpu=@(Get-CimInstance Win32_Processor|Select-Object Name,NumberOfCores,NumberOfLogicalProcessors)
    $gpu=@(Get-CimInstance Win32_VideoController|Select-Object Name,DriverVersion)
    $ram=(Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory
    $logical=[int]($cpu|Measure-Object NumberOfLogicalProcessors -Sum).Sum
    # Keep the original laptop matrix, and include representative higher thread counts on larger hosts.
    $script:threads=@((@(0,2,4,6,8,10,12,16,20,24,32,48,64,$logical) | Where-Object {$_ -le $logical} | Sort-Object -Unique))
    $envInfo=@(foreach ($n in @('OLLAMA_VULKAN','OLLAMA_IGPU_ENABLE','OLLAMA_CONTEXT_LENGTH','OLLAMA_NUM_PARALLEL','OLLAMA_FLASH_ATTENTION','OLLAMA_KV_CACHE_TYPE','OLLAMA_MAX_LOADED_MODELS','OLLAMA_MODELS','OLLAMA_KEEP_ALIVE')) {
        [pscustomobject]@{Name=$n;Process=[Environment]::GetEnvironmentVariable($n,'Process');User=[Environment]::GetEnvironmentVariable($n,'User');Machine=[Environment]::GetEnvironmentVariable($n,'Machine')}
    })
    $fingerprint=Get-Hash (([ordered]@{Version=$script:Version;Ollama=$ver.version;CPU=$cpu;GPU=$gpu;RAM=$ram;Env=$envInfo;ModelPath=$ModelsDirectory}|ConvertTo-Json -Depth 12 -Compress))
    $pointer=Join-Path $OutputDirectory 'current.json'
    if (Test-Path $pointer) {
        $old=Get-Content -LiteralPath $pointer -Raw|ConvertFrom-Json
        $oldRoot=Join-Path $OutputDirectory $old.RunId
        $oldState=Join-Path $oldRoot 'state.json'
        if ((Test-Path $oldState)) {
            $s=Get-Content -LiteralPath $oldState -Raw|ConvertFrom-Json -AsHashtable
            if (!$s.Completed -and $s.Fingerprint -eq $fingerprint) {$script:root=$oldRoot;$script:state=$s}
        }
    }
    if (!$script:root) {
        $id=Get-Date -Format 'yyyyMMdd-HHmmss-fff'
        $script:root=Join-Path $OutputDirectory $id
        $null=New-Item -ItemType Directory -Path $script:root -Force
        foreach ($d in @('records','in-progress','models','recommended')) {$null=New-Item -ItemType Directory -Path (Join-Path $script:root $d) -Force}
        $script:state=[ordered]@{RunId=$id;Version=$script:Version;Fingerprint=$fingerprint;Completed=$false;DownloadBudgetUsed=0.0;ChargedDownloads=@();Created=(Get-Date).ToString('o');LastStatus='STARTED'}
        Save-Json $script:state (Join-Path $script:root 'state.json')
        Save-Json @{RunId=$id} $pointer
        Save-Json ([ordered]@{Version=$script:Version;OllamaVersion=$ver.version;PowerShell=$PSVersionTable.PSVersion.ToString();CPU=$cpu;GPU=$gpu;RamBytes=$ram;ModelsDirectory=$ModelsDirectory;Models=$script:models;Threads=$script:threads;RamReserveGiB=$MinFreeRamGiB;HardRamFloorGiB=$AbortFreeRamGiB;DiskReserveGiB=$ReserveDiskGiB;DownloadBudgetGiB=$DownloadBudgetGiB;Environment=$envInfo;Note='Environment observed in client/session and registry, not guaranteed server configuration.'}) (Join-Path $script:root 'environment.json')
        Save-Json $script:cases (Join-Path $script:root 'quality-rubric.json')
    } else {
        foreach ($f in Get-ChildItem -LiteralPath (Join-Path $script:root 'records') -Filter '*.json' -File) {
            $r=Get-Content -LiteralPath $f.FullName -Raw|ConvertFrom-Json
            if (!$script:recordKeys.ContainsKey($r.Key)) {$script:recordKeys[$r.Key]=$r;$script:records.Add($r)}
        }
        if (Test-Path (Join-Path $script:root 'model-notes.json')) { $script:modelNotes=Get-Content -LiteralPath (Join-Path $script:root 'model-notes.json') -Raw|ConvertFrom-Json -AsHashtable }
        Log "Resuming $($script:state.RunId): $($script:records.Count) completed configuration records." Cyan
    }
    Start-Awake
    Log "Ollama $($ver.version) | $($script:models.Count) models | 12-hour invocation budget | deadline local $($script:Deadline.ToLocalTime())" Cyan
    Log "Model disk free: $(Get-DiskFreeGiB $ModelsDirectory) GiB | available RAM: $(Get-FreeRamGiB) GiB | reserve $MinFreeRamGiB GiB RAM / $ReserveDiskGiB GiB disk" Cyan
    Log 'Do not send requests from other Ollama clients during this run. Generated code will not be executed.' Yellow
    # Unload already-cached models at launch; never delete them. Close other chats before launching.
    foreach ($m in @(Get-Running)) {
        Log "Unloading previously cached model $($m.name)" Yellow
        $null=Invoke-Api '/api/generate' @{model=$m.name;prompt='';keep_alive=0;stream=$false} 60
    }
    if (@(Get-Running).Count) {throw 'CONCURRENT: unable to unload previously loaded models.'}
    $pilotJobs=@(New-Job 'review-1k' 'Performance' 1000 96)
    $screenJobs=@(New-Job 'review-1k' 'Performance' 1000 64)
    # Pilot and quality run first for every eligible model; exhaustive testing follows.
    # The 12-hour wall-clock budget includes downloads and all phases. The last configuration
    # may finish cleanup/reporting after the deadline; incomplete records are resumable.
    Log 'PHASE 1 / 8 — PREPARE AND PILOT' Cyan
    foreach ($name in $script:models.Keys) {
        Assert-Time
        if (!(Prepare-Model $name)) {continue}
        $script:Model=$name;$meta=$script:metadata[$name]
        $mid=if ($meta.Blocks -gt 0) {[int][math]::Round($meta.Blocks/2)} else {-1}
        $upper=if ($meta.Blocks -gt 0) {[int][math]::Round($meta.Blocks*0.75)} else {-1}
        $pilotConfigs=@(@{G=-1;T=0},@{G=-1;T=8},@{G=0;T=8},@{G=$mid;T=8},@{G=$upper;T=4})|Where-Object {$_.T -in $script:threads}
        foreach ($c in $pilotConfigs) {if ($meta.MaxContext -ge 8192) {$null=Test-Run 'Pilot' $c.G $c.T 8192 'v1' $pilotJobs}}
        if (!(Get-Best $name)) {
            foreach ($ctx in @(4096,2048)|Where-Object {$_ -le $meta.MaxContext}) {
                foreach ($g in @(-1,0,$mid)|Select-Object -Unique) {$null=Test-Run 'Fallback' $g 0 $ctx 'v1' $pilotJobs}
                if (Get-Best $name) {break}
            }
        }
        Save-Reports
    }
    Log 'PHASE 2 / 8 — MULTI-LANGUAGE CODE REVIEW (14 fixtures per eligible model)' Cyan
    foreach ($name in $script:models.Keys) {
        Assert-Time;$script:Model=$name
        if (!$script:metadata.ContainsKey($name)) {continue}
        $best=Get-Best $name;if (!$best) {continue}
        # Keep identical pilot placement for all quality groups, even when resuming after later phases.
        $qualityBase=@(Get-CurrentRows $name|Where-Object {$_.Phase -in @('Pilot','Fallback') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object @{Expression={$_.Context};Descending=$true},ScoreSec)|Select-Object -First 1
        if (!$qualityBase) {continue}
        for ($i=0;$i -lt $script:cases.Count;$i+=3) {
            $jobs=@(foreach ($case in $script:cases[$i..([math]::Min($i+2,$script:cases.Count-1))]) {New-Job $case.Id 'Quality' 0 $case.Output $case})
            $null=Test-Run 'Quality' $qualityBase.GpuLayers $qualityBase.Threads $qualityBase.Context "group-$i" $jobs
        }
        Save-Reports
    }
    Log 'PHASE 3 / 8 — EARLY REPOSITORY CONTEXT CHECKS' Cyan
    foreach ($ctx in @(8192,16384,32768,4096)) {
        foreach ($name in $script:models.Keys) {
            Assert-Time;$script:Model=$name
            if (!$script:metadata.ContainsKey($name)) {continue}
            $meta=$script:metadata[$name]
            if ($ctx -gt $meta.MaxContext) {continue}
            $pilot=@(Get-CurrentRows $name|Where-Object {$_.Phase -in @('Pilot','Fallback') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object @{Expression={$_.Context};Descending=$true},ScoreSec)|Select-Object -First 1
            if (!$pilot) {continue}
            $target=[int][math]::Floor($ctx*0.65)
            $jobs=@(New-Job 'long-repository-review' 'Performance' $target 96;New-Job 'long-repository-retrieval' 'Retrieval' $target 48)
            $null=Test-Run 'ContextPilot' $pilot.GpuLayers $pilot.Threads $ctx 'stress' $jobs
        }
        Save-Reports
    }
    Log 'PHASE 4 / 8 — FULL HARDWARE MATRIX (round-robin across models)' Cyan
    $queue=[System.Collections.Generic.List[object]]::new()
    foreach ($name in $script:models.Keys) {
        if (!$script:metadata.ContainsKey($name)) {continue}
        $best=Get-Best $name;if (!$best) {continue}
        $meta=$script:metadata[$name]
        $combos=@(foreach ($g in $meta.GpuLayers) {foreach ($t in $script:threads) {[pscustomobject]@{G=$g;T=$t}}})
        # Deterministic shuffle spreads CPU/GPU tests to reduce ordering bias.
        $combos=@($combos|Get-Random -Count $combos.Count -SetSeed 42)
        $queue.Add([pscustomobject]@{Name=$name;Context=$best.Context;Combos=$combos})
    }
    $max=if ($queue.Count) {($queue|ForEach-Object {$_.Combos.Count}|Measure-Object -Maximum).Maximum} else {0}
    for ($i=0;$i -lt $max;$i++) {
        Assert-Time
        foreach ($entry in $queue) {
            if ($i -ge $entry.Combos.Count) {continue}
            $script:Model=$entry.Name;$c=$entry.Combos[$i]
            Log "Matrix position $($i+1)/$max for $($entry.Name)" DarkCyan
            $null=Test-Run 'Screen' $c.G $c.T $entry.Context 'v1' $screenJobs
        }
        if ($i%5 -eq 0) {Save-Reports}
    }
    Save-Reports
    Log 'PHASE 5 / 8 — REPEAT TOP FOUR CONFIGURATIONS (realistic longer prompts)' Cyan
    foreach ($entry in $queue) {
        Assert-Time;$script:Model=$entry.Name
        $top=@(Get-Ranked $entry.Name @('Screen') $entry.Context 4)
        $jobs=@(New-Job 'review-1k-a' 'Performance' 1000 160;New-Job 'review-4k' 'Performance' $(if ($entry.Context -ge 8192) {4000} else {1000}) 192;New-Job 'review-1k-b' 'Performance' 1000 160)
        foreach ($c in $top) {$null=Test-Run 'Final' $c.GpuLayers $c.Threads $entry.Context 'repeated' $jobs}
        Save-Reports
    }
    Log 'PHASE 6 / 8 — CONTEXT STRESS (4K, 8K, 16K, 32K; two finalists per model)' Cyan
    foreach ($ctx in @(4096,8192,16384,32768)) {
        foreach ($entry in $queue) {
            Assert-Time;$script:Model=$entry.Name;$meta=$script:metadata[$entry.Name]
            if ($ctx -gt $meta.MaxContext) {continue}
            $top=@(Get-Ranked $entry.Name @('Final') $entry.Context 2)
            if (!$top.Count) {$top=@(Get-Ranked $entry.Name @('Screen') $entry.Context 2)}
            if (!$top.Count) {continue}
            $target=[int][math]::Floor($ctx*0.65)
            $jobs=@(New-Job 'repository-review' 'Performance' $target 192;New-Job 'repository-retrieval' 'Retrieval' $target 48;New-Job 'repository-review-repeat' 'Performance' $target 192)
            foreach ($c in $top) {$null=Test-Run 'Context' $c.GpuLayers $c.Threads $ctx 'stress' $jobs}
            Save-Reports
        }
    }
    Log 'PHASE 7 / 8 — PROMPT BATCH SIZE (Auto, 64, 128, 256, 512, 1024)' Cyan
    foreach ($batchSize in @(0,64,128,256,512,1024)) {
        foreach ($entry in $queue) {
            Assert-Time;$script:Model=$entry.Name
            $best=Get-Best $entry.Name;if (!$best) {continue}
            $target=if ($best.Context -ge 8192) {4000} else {1000}
            $jobs=@(New-Job 'batch-review-a' 'Performance' $target 128;New-Job 'batch-review-b' 'Performance' $target 128)
            $null=Test-Run 'Batch' $best.GpuLayers $best.Threads $best.Context "batch-$batchSize" $jobs $false $batchSize
        }
        Save-Reports
    }
    Log 'PHASE 8 / 8 — THINKING COMPARISON (supported models only)' Cyan
    foreach ($name in $script:models.Keys) {
        Assert-Time;$script:Model=$name
        if (!$script:metadata.ContainsKey($name) -or !$script:metadata[$name].Thinking) {continue}
        $best=Get-Best $name;if (!$best) {continue}
        $jobs=@(foreach ($case in $script:cases|Where-Object {$_.Id -in @('spring-jwt','gradle-groovy','security-dedup')}) {New-Job $case.Id 'Quality' 0 1536 $case})
        $null=Test-Run 'Thinking' $best.GpuLayers $best.Threads $best.Context 'on' $jobs $true
        Save-Reports
    }
    $script:state.Completed=$true;$script:state.LastStatus='COMPLETE_WITH_ELIGIBILITY_LIMITS'
    Log 'All scheduled phases finished for eligible models. Review skipped/invalid configurations in the reports.' Green
} catch {
    $exitCode=if ($_.Exception.Message -match 'TIME_BUDGET' -or [datetime]::UtcNow -ge $script:Deadline) {0} else {1}
    if ($script:state) {$script:state.LastStatus=$_.Exception.Message}
    Log "Stopped: $($_.Exception.Message)" Yellow
    if ($script:root) {Log 'Completed records are preserved. Run the same script to resume an unfinished campaign.' Yellow}
} finally {
    if ($script:ownsModel) {try {Clear-Model;$script:ownsModel=$false} catch {Log "Final cleanup failed: $($_.Exception.Message)" Red}}
    Stop-Awake
    if ($script:root -and $script:state) {
        try {Save-Reports -Force;$script:state.Updated=(Get-Date).ToString('o');Save-Json $script:state (Join-Path $script:root 'state.json')} catch {Write-Warning "Report generation failed: $_";$exitCode=1}
        Write-Host "`nReports: $script:root" -ForegroundColor Green
        Write-Host 'Send the entire run directory as ZIP; in-progress records help diagnose interruptions.' -ForegroundColor White
    }
    $client.Dispose();if ($lock) {$lock.Dispose()}
}
exit $exitCode
 -or
                $r.Thinking -isnot [bool] -or $r.Samples -isnot [array] -or
                $r.Status -notin @('OK','INVALID','ERROR','RAM_LIMIT') -or
                $r.JobCount -lt 1 -or $r.Samples.Count -gt $r.JobCount -or
                ($r.Status -eq 'OK' -and $r.Samples.Count -ne $r.JobCount)) {throw 'Invalid checkpoint schema.'}
            $expected=Get-RecordKey $r.Phase $r.Model $r.Digest $r.GpuLayers $r.Threads $r.Context $r.Variant $r.Thinking $r.Batch $r.JobHash
            if ($expected -cne $r.Key) {throw 'Checkpoint identity mismatch.'}
            foreach ($sample in $r.Samples) {
                if (!$sample.Id -or $sample.Kind -notin @('Performance','Quality','Retrieval') -or $sample.Valid -isnot [bool]) {throw 'Invalid sample schema.'}
            }
            if (!$script:recordKeys.ContainsKey($r.Key)) {$script:recordKeys[$r.Key]=$r;$script:records.Add($r)}
        } catch {Move-CorruptRecord $f.FullName $_.Exception.Message}
    }
}
function Find-ResumeState([string]$Fingerprint) {
    # A broken pointer is recoverable by finding the newest matching run.
    # A broken state file is preserved, never guessed/reconstructed from records.
    foreach ($dir in @(Get-ChildItem -LiteralPath $OutputDirectory -Directory | Where-Object Name -match '^\d{8}-\d{6}-\d{3}
function Save-Record($Row) {
    Save-Json $Row (Join-Path (Join-Path $script:root 'records') "$($Row.Key).json")
    $script:recordKeys[$Row.Key]=$Row
    $script:records.Add($Row)
    # Remove obsolete partial files only after the final record has been atomically persisted.
    foreach ($suffix in @('.json','-result.json')) {
        $partial=Join-Path (Join-Path $script:root 'in-progress') ($Row.Key+$suffix)
        if (Test-Path -LiteralPath $partial) {Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue}
    }
}
function Pull-Model([string]$Name) {
    # API streams progress. Cancel if disk falls below reserve; downloaded blobs are not deleted.
    $cts=[Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds([math]::Max(1,[math]::Min(3600,($script:Deadline-[datetime]::UtcNow).TotalSeconds))))
    $req=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post,"$base/api/pull")
    $req.Content=[Net.Http.StringContent]::new((@{model=$Name;stream=$true}|ConvertTo-Json -Compress),[Text.Encoding]::UTF8,'application/json')
    $response=$null;$reader=$null;$done=$false;$lastCheck=[datetime]::MinValue
    try {
        $task=$client.SendAsync($req,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cts.Token)
        while (!$task.IsCompleted) { $cts.Token.ThrowIfCancellationRequested();Assert-Time;Start-Sleep -Milliseconds 250 }
        $response=$task.GetAwaiter().GetResult();$null=$response.EnsureSuccessStatusCode()
        $reader=[IO.StreamReader]::new($response.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult())
        while ($true) {
            $task=$reader.ReadLineAsync($cts.Token).AsTask()
            while (!$task.IsCompleted) {
                $cts.Token.ThrowIfCancellationRequested();Assert-Time
                if (([datetime]::UtcNow-$lastCheck).TotalSeconds -ge 2) {
                    $lastCheck=[datetime]::UtcNow
                    if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) { throw 'DISK_LIMIT: download interrupted at disk reserve.' }
                    if ((Get-FreeRamGiB) -lt $AbortFreeRamGiB) { $script:peakPressure=$true;throw 'RAM_HARD: insufficient RAM during download.' }
                }
                Start-Sleep -Milliseconds 250
            }
            $line=$task.GetAwaiter().GetResult();if ($null -eq $line) { break };if (!$line.Trim()) { continue }
            $part=$line|ConvertFrom-Json
            if ($part.error) { throw [string]$part.error }
            if (([datetime]::UtcNow-$lastCheck).TotalSeconds -ge 2) {
                $lastCheck=[datetime]::UtcNow
                if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) { throw 'DISK_LIMIT: download interrupted at disk reserve.' }
                if ((Get-FreeRamGiB) -lt $AbortFreeRamGiB) { $script:peakPressure=$true;throw 'RAM_HARD: insufficient RAM during download.' }
            }
            $pct=if ($part.total -gt 0) {[math]::Min(100,[int](100*$part.completed/$part.total))} else {-1}
            Write-Progress -Id 3 -Activity "Downloading $Name" -Status ([string]$part.status) -PercentComplete $pct
            if ($part.status -eq 'success') {$done=$true;break}
        }
        if (!$done) {throw 'Download stream ended without success.'}
        if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) {throw 'DISK_LIMIT: disk reserve reached after download.'}
    } finally {
        Write-Progress -Id 3 -Activity "Downloading $Name" -Completed
        $cts.Cancel();if ($reader) {$reader.Dispose()};if ($response) {$response.Dispose()};$req.Dispose();$cts.Dispose()
    }
}

function Invoke-Stream([string]$Prompt, [hashtable]$Options, [string]$Label) {
    $payload = @{ model = $script:Model; prompt = $Prompt; stream = [bool]$Prompt; keep_alive = '5m'; options = $Options }
    if ($script:thinkSupported) { $payload.think = $script:thinkingMode }
    $body = $payload | ConvertTo-Json -Depth 10 -Compress
    $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds([math]::Max(1,[math]::Min($TimeoutSeconds,($script:Deadline - [datetime]::UtcNow).TotalSeconds))))
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "$base/api/generate")
    $req.Content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
    $resp = $null; $reader = $null; $last = $null; $first = $null; $firstText = $null
    $answer = [System.Text.StringBuilder]::new(); $chunks = 0; $thinking = $false; $chars = 0; $lastUpdate = -10.0
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        Write-Host "    $Label - waiting for first token..." -ForegroundColor DarkCyan
        $headerTask = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token)
        while (!$headerTask.IsCompleted) {
            $cts.Token.ThrowIfCancellationRequested(); Measure-Ram -Guard; Assert-Time
            if ($watch.Elapsed.TotalSeconds - $lastUpdate -ge 2) {
                Write-Progress -Id 2 -Activity $Label -Status ('{0:N1}s | waiting for server response' -f $watch.Elapsed.TotalSeconds)
                $lastUpdate = $watch.Elapsed.TotalSeconds
            }
            Start-Sleep -Milliseconds 100
        }
        $resp = $headerTask.GetAwaiter().GetResult()
        if (!$resp.IsSuccessStatusCode) {
            $message = $resp.Content.ReadAsStringAsync($cts.Token).GetAwaiter().GetResult()
            throw "HTTP $([int]$resp.StatusCode): $message"
        }
        $reader = [System.IO.StreamReader]::new($resp.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult())
        while ($true) {
            # PowerShell 7.0/.NET Core 3.1 compatibility: use the parameterless
            # ReadLineAsync and poll, so the timeout also covers silent streams.
            $task = $reader.ReadLineAsync($cts.Token).AsTask()
            while (!$task.IsCompleted) {
                $cts.Token.ThrowIfCancellationRequested(); Measure-Ram -Guard; Assert-Time
                if ($watch.Elapsed.TotalSeconds - $lastUpdate -ge 2) {
                    Write-Progress -Id 2 -Activity $Label -Status ('{0:N1}s | {1} text chunks received' -f $watch.Elapsed.TotalSeconds, $chunks)
                    $lastUpdate = $watch.Elapsed.TotalSeconds
                }
                Start-Sleep -Milliseconds 100
            }
            $line = $task.GetAwaiter().GetResult()
            if ($null -eq $line) { break }
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $part = $line | ConvertFrom-Json
            if ($part.error) { throw [string]$part.error }
            if ($part.thinking) { $thinking = $true; if ($null -eq $first) { $first = $watch.Elapsed.TotalSeconds } }
            if ($part.response) {
                if ($null -eq $first) { $first = $watch.Elapsed.TotalSeconds }
                if ($null -eq $firstText) { $firstText = $watch.Elapsed.TotalSeconds }
                $chunks++; $chars += ([string]$part.response).Length; $null = $answer.Append([string]$part.response)
            }
            if ($watch.Elapsed.TotalSeconds - $lastUpdate -ge 1) {
                Write-Progress -Id 2 -Activity $Label -Status ('{0:N1}s | {1} text chunks received' -f $watch.Elapsed.TotalSeconds, $chunks)
                $lastUpdate = $watch.Elapsed.TotalSeconds
            }
            if ($part.done -eq $true) { $last = $part; break }
            $cts.Token.ThrowIfCancellationRequested(); Measure-Ram -Guard; Assert-Time
        }
        $watch.Stop()
        Measure-Ram -Force -Guard; Assert-Time
        if ($null -eq $last) { throw 'Stream ended without final metrics.' }
        [pscustomobject]@{ Metrics = $last; WallSec = $watch.Elapsed.TotalSeconds; FirstSec = $first; FirstTextSec = $firstText; Thinking = $thinking; TextChars = $chars; Answer = $answer.ToString() }
    }
    finally {
        Write-Progress -Id 2 -Activity $Label -Completed
        $cts.Cancel()
        if ($reader) { $reader.Dispose() }
        if ($resp) { $resp.Dispose() }
        $req.Dispose(); $cts.Dispose()
    }
}

# Synthetic, versioned fixtures: none of the user's actual files are read.
# The rubric is intentionally transparent: matching terms is not proof of correctness.
$script:cases = @(
    [pscustomobject]@{Id='java-concurrency';Technology='Java';Prompt=@'
Review and minimally fix this file for Java 25. Preserve input order, propagate task failures, and ensure executor shutdown, including on exception. Return a corrected method and tests.
--- src/main/java/example/Batch.java ---
import java.util.*;
import java.util.concurrent.*;
class Batch {
  List<String> fetch(List<Callable<String>> jobs) throws Exception {
    var pool = Executors.newVirtualThreadPerTaskExecutor();
    var values = new ArrayList<String>();
    for (var job : jobs) pool.submit(() -> { values.add(job.call()); return null; });
    return values;
  }
}
'@;Checks=@('(?i)try\s*\(|finally|close\(','(?i)Future|invokeAll','(?i)\.get\(','(?i)Executors\.newVirtualThreadPerTaskExecutor','(?i)order|ordered|input order','(?i)exception|failure');Output=768},
    [pscustomobject]@{Id='spring-jwt';Technology='Java/Spring Security';Prompt=@'
Review this Spring Boot resource server configuration. Only /health must be public; other endpoints must require a verified JWT. The issuer is https://issuer.example/realms/demo. Preserve stateless API behavior and map roles from JWT safely. Provide the corrected relevant configuration and two tests. Do not invent dependencies.
--- SecurityConfig.java ---
@Bean SecurityFilterChain api(HttpSecurity http) throws Exception {
 return http.authorizeHttpRequests(a -> a.anyRequest().permitAll())
   .oauth2ResourceServer(o -> o.jwt(Customizer.withDefaults())).build();
}
--- application.yml ---
spring:
  security:
    oauth2:
      resourceserver:
        jwt:
          issuer-uri: http://localhost/realms/wrong
'@;Checks=@('(?i)requestMatchers\s*\([^)]*/health','(?i)anyRequest\(\)\.authenticated','(?i)https://issuer\.example/realms/demo','(?i)STATELESS','(?i)JwtAuthenticationConverter|JwtGrantedAuthoritiesConverter','(?i)401|unauthenticated');Output=1024},
    [pscustomobject]@{Id='javascript-promise';Technology='JavaScript';Prompt=@'
Review two modules. Rewrite loadUsers so it returns input-order users, rejects failed requests, and handles HTTP errors. No extra dependencies. Include tests for order and failed HTTP status.
--- api.js ---
export async function getUser(id) {
 const r = await fetch(`/users/${id}`);
 return r.json();
}
--- service.js ---
import { getUser } from './api.js';
export async function loadUsers(ids) {
 const result = [];
 ids.forEach(async id => result.push(await getUser(id)));
 return result;
}
'@;Checks=@('Promise\.all','(?i)\.map\s*\(','(?i)\.ok','(?i)throw|reject','(?i)order','(?i)status');Output=768},
    [pscustomobject]@{Id='typescript-task';Technology='TypeScript/Azure DevOps Tasks';Prompt=@'
Review this Node 24 Azure Pipelines custom task. Input reportPath is required. Parse JSON, validate that count is a nonnegative integer, set VULNERABILITY_FOUND as an output variable and fail the task on errors. Do not swallow errors or change the task name. Provide a corrected implementation and test plan.
--- task.ts ---
import * as tl from "azure-pipelines-task-lib/task";
import * as fs from "node:fs";
async function run() {
 try {
   const report = JSON.parse(fs.readFileSync(tl.getInput("reportPath")!, "utf8"));
   tl.setVariable("VULNERABILITY_FOUND", String(report.count));
 } catch(e) { console.log(e); }
}
run();
--- task.json ---
{"name":"VulnerabilityReports","execution":{"Node24":{"target":"task.js"}}}
'@;Checks=@('(?i)getInput\s*\([^)]*true','(?i)Number\.isInteger|Number\.isSafeInteger','(?i)count\s*<\s*0|count\s*>=\s*0','(?i)VULNERABILITY_FOUND','(?i)setVariable\s*\([\s\S]{0,250}false\s*,\s*true','(?i)setResult\s*\(\s*(tl\.)?TaskResult\.Failed');Output=1024},
    [pscustomobject]@{Id='gradle-groovy';Technology='Gradle/Groovy';Prompt=@'
Review this Gradle plugin for configuration cache compatibility. Replace eager registration and execution-time project access with a typed task with declared inputs and outputs, lazy providers, and a TaskAction. Provide code and a Gradle TestKit validation plan. Do not require internet or external plugins.
--- ExamplePlugin.groovy ---
class ExamplePlugin implements Plugin<Project> {
 void apply(Project project) {
   project.tasks.create('audit') {
     doLast { new File(project.buildDir, 'audit.txt').text = project.version.toString() }
   }
 }
}
'@;Checks=@('(?i)tasks\.register','(?i)@Input\b','(?i)@OutputFile','(?i)RegularFileProperty','(?i)@TaskAction','(?i)configuration-cache|configuration cache');Output=1024},
    [pscustomobject]@{Id='gradle-kotlin';Technology='Gradle/Kotlin DSL';Prompt=@'
Review this build.gradle.kts. The project must use a Java 25 toolchain, configure tests lazily, preserve configuration cache, and avoid eagerly resolving the runtime classpath. Return a minimal corrected build snippet with explanation and validation commands.
--- build.gradle.kts ---
plugins { java }
java { sourceCompatibility = JavaVersion.VERSION_17 }
val jars = configurations.runtimeClasspath.get().resolve()
tasks.getByName<Test>("test") { useJUnitPlatform() }
tasks.register("showJars") { doLast { println(jars) } }
'@;Checks=@('(?i)toolchain','(?i)JavaLanguageVersion\.of\(25\)','(?i)tasks\.named|withType.*configureEach','(?i)useJUnitPlatform','(?i)@Classpath|ConfigurableFileCollection|inputs\.files','(?i)configuration-cache|configuration cache');Output=896},
    [pscustomobject]@{Id='azure-yaml';Technology='Azure Pipelines YAML';Prompt=@'
Review this pipeline. Scan must emit a named step output flag. In the Deploy stage the gate must run only when the output is false and the Scan stage succeeded. Preserve stage/job names. Return corrected YAML and explain output syntax.
--- azure-pipelines.yml ---
stages:
- stage: Scan
  jobs:
  - job: Security
    steps:
    - pwsh: Write-Host "##vso[task.setvariable variable=VULNERABILITY_GATE_FAILED]false"
      name: Gate
- stage: Deploy
  dependsOn: Scan
  condition: eq(variables.VULNERABILITY_GATE_FAILED, 'false')
  jobs:
  - job: DeployApp
    steps:
    - script: echo deploy
'@;Checks=@('(?i)isOutput=true','(?i)name:\s*Gate','(?i)dependencies\.Scan\.outputs','(?i)Security\.Gate\.VULNERABILITY_GATE_FAILED','(?i)succeeded\(\)|dependencies\.Scan\.result','(?i)false');Output=768},
    [pscustomobject]@{Id='powershell';Technology='PowerShell 7';Prompt=@'
Review the following script. Fix directory resolution, handle native CLI failure, process paths containing spaces, and avoid writing partial reports. Return the full corrected PowerShell script plus a short validation plan. No extra modules.
--- Collect.ps1 ---
$ErrorActionPreference = 'Stop'
$out = 'security-reports'
mkdir $out
foreach ($f in Get-ChildItem -File *.json) {
  trivy convert --format json $f.Name > "$out/$($f.Name)"
  Write-Host "Success $f"
}
'@;Checks=@('\$PSScriptRoot','(?i)Join-Path','(?i)\$LASTEXITCODE','(?i)\.FullName','(?i)temp|\.tmp','(?i)Move-Item|\[IO\.File\]::Move');Output=1024},
    [pscustomobject]@{Id='bash';Technology='Bash';Prompt=@'
Review this Bash script. Make it robust with spaces and glob characters in filenames, handle failed native commands, clean up temporary output, and publish results only after success. Preserve output directory and do not use eval.
--- scan.sh ---
#!/usr/bin/env bash
mkdir -p reports
for file in $(find input -name '*.json'); do
  jq '.' $file > reports/$(basename $file)
done
'@;Checks=@('(?i)print0|globstar|readarray','(?i)read\s+[^\n]*-d|mapfile|readarray|globstar','(?i)"\$file"|"\$\{file\}"','(?i)mktemp','(?i)trap|rm\s+-f','(?i)\bmv\b');Output=768},
    [pscustomobject]@{Id='docker';Technology='Docker';Prompt=@'
Review this Dockerfile for a Java service. The build uses a Gradle wrapper, and the runtime needs only the produced jar. Fix root execution and inefficient layers, keep build and runtime separate, and avoid copying credentials into the image. Provide a Dockerfile and suggested .dockerignore entries. Do not invent exact image digests.
--- Dockerfile ---
FROM eclipse-temurin:25-jdk
WORKDIR /app
COPY . .
RUN ./gradlew bootJar
CMD ["java","-jar","build/libs/app.jar"]
--- .dockerignore ---
.git
'@;Checks=@('(?i)FROM[^\n]+AS\s+\w+','(?i)FROM[^\n]+jre','(?i)COPY\s+--from=','(?i)\bUSER\s+\w+','(?i)gradlew','(?i)\.env|credentials|secret');Output=896},
    [pscustomobject]@{Id='kubernetes';Technology='Kubernetes';Prompt=@'
Review these two files. The Service must target the Deployment's pods, only Ready pods should receive traffic, and the application listens on 8080. Preserve names. Return minimal corrected YAML snippets and diagnostic commands.
--- deployment.yaml ---
apiVersion: apps/v1
kind: Deployment
metadata: {name: api}
spec:
  replicas: 2
  selector: {matchLabels: {app: api}}
  template:
    metadata: {labels: {app: api}}
    spec:
      containers:
      - name: api
        image: example/api:1
        ports: [{containerPort: 8080}]
--- service.yaml ---
apiVersion: v1
kind: Service
metadata: {name: api}
spec:
  selector: {app: wrong}
  ports: [{port: 80, targetPort: 80}]
'@;Checks=@('(?i)app:\s*api','(?i)targetPort:\s*8080','(?i)readinessProbe','(?i)httpGet|tcpSocket','(?i)kubectl','(?i)endpoints|endpointslice');Output=896},
    [pscustomobject]@{Id='security-dedup';Technology='DevSecOps/TypeScript';Prompt=@'
Review the multi-file vulnerability merge. Deduplicate across scanners using canonical aliases, component identity and installed version; do not collapse distinct packages with the same CVE. Keep highest severity and any available fixed version. Return corrected TypeScript logic and tests. Do not require network access.
--- trivy.json ---
[{"id":"CVE-2025-1000","pkg":"lib-a","installed":"1.0","severity":"HIGH","fixed":"1.1"}]
--- grype.json ---
[{"id":"GHSA-aaaa-bbbb-cccc","aliases":["CVE-2025-1000"],"pkg":"lib-a","installed":"1.0","severity":"MEDIUM"},{"id":"CVE-2025-1000","pkg":"lib-b","installed":"2.0","severity":"LOW"}]
--- merge.ts ---
export function merge(items: any[]) { return [...new Map(items.map(x => [x.id, x])).values()]; }
'@;Checks=@('(?i)aliases|canonical','(?i)\b(pkg|package)\b','(?i)installed','(?i)severity','(?i)fixed','(?i)lib-b|distinct package|different package');Output=1024},
    [pscustomobject]@{Id='github-actions';Technology='GitHub Actions/OIDC';Prompt=@'
Review this workflow for least-privilege Azure authentication via GitHub Actions OIDC. Restrict the deployment to main, do not use a client secret, preserve manual workflow dispatch, and use an environment for the production deployment. Return corrected relevant YAML and list the external identity prerequisites. Do not use personal access tokens.
--- .github/workflows/deploy.yml ---
name: Deploy
on: [push, workflow_dispatch]
permissions: write-all
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
    - uses: actions/checkout@v4
    - uses: azure/login@v2
      with:
        creds: ${{ secrets.AZURE_CREDENTIALS }}
    - run: az account show
'@;Checks=@('(?i)id-token:\s*write','(?i)contents:\s*read','(?i)refs/heads/main|branches:\s*\[main\]','(?i)environment:\s*production','(?i)client-id','(?i)federated|federation');Output=896},
    [pscustomobject]@{Id='repository-contract';Technology='Multi-file/Java/TypeScript/PowerShell';Prompt=@'
Review this synthetic repository as a single change. The canonical field is count; it must remain a nonnegative integer, with invalid input rejected. The task must emit VULNERABILITY_FOUND as an output variable. Keep existing public names and avoid breaking other consumers. Identify all affected files and propose consistent minimal edits and integration tests. The final report must contain a JSON number, not a string.
--- producer/src/main/java/demo/Report.java ---
package demo;
public record Report(String count) {}
--- producer/src/main/java/demo/ReportService.java ---
package demo;
public class ReportService { public Report build(int n) { return new Report(String.valueOf(n)); } }
--- task/src/reports.ts ---
import * as tl from 'azure-pipelines-task-lib/task';
export function publish(report: { total: number }) {
  tl.setVariable('VULNERABILITY_FOUND', String(report.total));
}
--- scripts/verify.ps1 ---
$r = Get-Content $Path -Raw | ConvertFrom-Json
if ($r.total -lt 0) { throw 'Invalid report' }
--- fixtures/report.json ---
{"count":"2"}
'@;Checks=@('(?i)record\s+Report\s*\(\s*int\s+count','(?i)new Report\s*\(\s*n\s*\)','(?i)Number\.isInteger|Number\.isSafeInteger','(?i)\$r\.count','(?i)setVariable\s*\([\s\S]{0,250}false\s*,\s*true','(?i)"count"\s*:\s*2|count.*number');Output=1024}
)
function Get-QualityResult($Case,[string]$Answer) {
    $matchedPatterns=[System.Collections.Generic.List[string]]::new();$missing=[System.Collections.Generic.List[string]]::new()
    foreach ($check in $Case.Checks) { if ($Answer -match $check) {$matchedPatterns.Add($check)} else {$missing.Add($check)} }
    # Pure lexical evidence. A model may mention the right terms in incorrect code.
    $formatOk=$false;$patch='';$parseErrors=$null
    $candidate=$Answer.Trim() -replace '^```(?:json)?\s*','' -replace '\s*```$',''
    try {
        $j=$candidate|ConvertFrom-Json -ErrorAction Stop
        $formatOk=($null -ne $j.issues -and $j.patch -is [string] -and $j.patch.Length -gt 0 -and $null -ne $j.tests)
        if ($formatOk) { $patch=$j.patch }
    } catch { }
    if ($Case.Id -eq 'powershell' -and $patch) {
        $tokens=$null;$errors=$null
        $null=[System.Management.Automation.Language.Parser]::ParseInput($patch,[ref]$tokens,[ref]$errors)
        $parseErrors=@($errors).Count
    }
    [pscustomobject]@{Matched=$matchedPatterns.Count;Total=$Case.Checks.Count;EvidencePct=[math]::Round(100*$matchedPatterns.Count/$Case.Checks.Count,1);MatchedPatterns=$matchedPatterns.ToArray();MissingPatterns=$missing.ToArray();JsonFormatOk=$formatOk;PowerShellParseErrors=$parseErrors}
}
function New-PerfPrompt([int]$Target,[string]$Nonce,[switch]$Retrieval) {
    # Estimated input sizes, not tokenizer-exact. Include realistic, unique file blocks.
    $sb=[Text.StringBuilder]::new()
    $null=$sb.AppendLine("Benchmark reference $Nonce. This is a synthetic repository; ignore the reference.")
    if ($Retrieval) { $null=$sb.AppendLine('--- config/repository-policy.yml ---');$policy=(Get-Hash "$Nonce|policy").Substring(0,12);$null=$sb.AppendLine("policyCode: POLICY-$policy") }
    $count=[math]::Max(1,[int][math]::Floor(($Target-150)/115))
    for ($i=0;$i -lt $count;$i++) {
        $null=$sb.AppendLine("--- src/main/java/example/service/Service$i.java ---")
        $null=$sb.AppendLine("package example.service; public class Service$i { private final String tenant = `"tenant-$i`"; public String normalize(String value) { if(value == null) throw new IllegalArgumentException(`"missing value`"); return value.trim().toLowerCase(java.util.Locale.ROOT); } }")
        $null=$sb.AppendLine("--- pipelines/module-$i.yml ---`nsteps:`n- script: echo module-$i`n  displayName: Validate module $i")
    }
    if ($Retrieval) {
        $last=(Get-Hash "$Nonce|last").Substring(0,12);$null=$sb.AppendLine("--- config/last-module.yml ---`nlastCode: LAST-$last")
        $null=$sb.AppendLine('Return exactly the policyCode and lastCode from the repository, separated by one space. No explanation.')
    } else {
        $null=$sb.AppendLine('Review the repository for maintainability, security, portability, and testing. Write a detailed numbered refactoring plan with at least 25 actionable items, including Java, Spring, Gradle, YAML, TypeScript, PowerShell and Bash. Do not stop early.')
    }
    $sb.ToString()
}
function Reset-Metrics {
    $script:minimumRam=[double]::PositiveInfinity;$script:lastRamCheck=[datetime]::MinValue;$script:lastPerfCheck=[datetime]::MinValue
    $script:cpuSamples.Clear();$script:pageSamples.Clear();$script:peakPressure=$false
}
function Test-Run([string]$Phase,[int]$Gpu,[int]$Thread,[int]$Ctx,[string]$Variant,[object[]]$Jobs,[bool]$Think=$false,[int]$Batch=0) {
    Assert-Time
    $meta=$script:metadata[$script:Model]
    $key=Get-RecordKey $Phase $script:Model $meta.Digest $Gpu $Thread $Ctx $Variant
    if ($script:recordKeys.ContainsKey($key)) { return $script:recordKeys[$key] }
    # Per-configuration records are authoritative; temporary progress files are diagnostic only.
    Reset-Metrics
    $script:thinkingMode=$Think
    $script:batch=$Batch
    $script:thinkSupported=$meta.Thinking
    $samples=[System.Collections.Generic.List[object]]::new()
    $status='OK';$err='';$loadSec=$null;$placement=$null;$actualCtx=$null;$sizeGiB=$null;$gpuGiB=$null;$before=$null;$loadedFree=$null;$cleanupFailed=$false
    Log "$Phase | $script:Model | GPU=$Gpu | threads=$Thread | context=$Ctx | $Variant" Cyan
    try {
        if ((Get-DiskFreeGiB $script:root) -lt 5) {throw 'DISK_LIMIT: report volume below 5 GiB.'}
        if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) {throw 'DISK_LIMIT: model volume below reserve.'}
        if (@(Get-Running).Count) {throw 'CONCURRENT: another model is loaded; close other chats.'}
        $before=Get-FreeRamGiB
        # Weight-based preflight is deliberately conservative on an integrated GPU.
        if ($before -lt ($MinFreeRamGiB + 0.75*$meta.WeightGiB)) {throw "RAM_PREFLIGHT: $before GiB available; estimated weights $($meta.WeightGiB) GiB."}
        Measure-Ram -Force -Guard
        $script:ownsModel=$true
        $opts=Get-Options $Gpu $Thread $Ctx 64
        $loadWatch=[Diagnostics.Stopwatch]::StartNew()
        $null=Invoke-Stream '' $opts 'Load model'
        $loadSec=$loadWatch.Elapsed.TotalSeconds
        $loaded=@(Get-Running|Where-Object name -eq $script:Model)
        if ($loaded.Count -ne 1) {throw 'Runtime model not found in /api/ps.'}
        $m=$loaded[0];$actualCtx=$m.context_length
        if ($null -eq $actualCtx -or [int]$actualCtx -ne $Ctx) {throw "Context mismatch: requested $Ctx, actual $actualCtx."}
        if ($m.size -le 0 -or $null -eq $m.size_vram) {throw 'Missing runtime placement metrics.'}
        $sizeGiB=[math]::Round([double]$m.size/1GB,3);$gpuGiB=[math]::Round([double]$m.size_vram/1GB,3)
        $placement=[math]::Round(100*[double]$m.size_vram/[double]$m.size,1)
        if ($Gpu -eq 0 -and $placement -gt 0) {throw 'CPU-only request not respected.'}
        if ($Gpu -gt 0 -and $placement -eq 0) {throw 'Requested GPU layers but no GPU placement.'}
        $loadedFree=Get-FreeRamGiB;Measure-Ram -Force -Guard
        if ($loadedFree -lt $MinFreeRamGiB) {throw "RAM_RESERVE: $loadedFree GiB after load."}
        Log ('  Loaded in {0:N1}s | GPU {1:N1}% | RAM free {2:N2} GiB | model {3:N2} GiB' -f $loadSec,$placement,$loadedFree,$sizeGiB) Green
        $jobIndex=0
        foreach ($job in $Jobs) {
            Assert-Time;$jobIndex++
            $nonce=$key.Substring(0,10)+"-$jobIndex"
            $prompt=if ($job.Kind -eq 'Quality') {"Benchmark reference $nonce. Ignore this reference. Return only a JSON object with fields issues (array of strings), patch (string with code), tests (array of strings). Be concise and correct.`n"+$job.Case.Prompt} else {New-PerfPrompt $job.Target $nonce -Retrieval:($job.Kind -eq 'Retrieval')}
            $opts=Get-Options $Gpu $Thread $Ctx $job.Output
            $r=Invoke-Stream $prompt $opts "$($job.Id) $jobIndex/$($Jobs.Count)"
            $a=$r.Metrics
            $current=@(Get-Running|Where-Object name -eq $script:Model)
            if ($current.Count -ne 1 -or $current[0].size -ne $m.size -or $current[0].size_vram -ne $m.size_vram -or $current[0].context_length -ne $actualCtx) {throw 'Runtime allocation changed during inference.'}
            $pr=Get-Rate $a.prompt_eval_count $a.prompt_eval_duration
            $gr=Get-Rate $a.eval_count $a.eval_duration
            $evidence=$null;$retrieval=$null;$score=$null
            $valid=($r.TextChars -gt 0 -and $null -ne $r.FirstTextSec -and $gr -gt 0 -and ($Think -or !$r.Thinking))
            if ($job.Kind -eq 'Performance') {
                $valid=($valid -and $pr -gt 0 -and $a.eval_count -ge [math]::Ceiling(0.75*$job.Output))
                if ($valid) {$score=512/$pr+256/$gr}
            } elseif ($job.Kind -eq 'Quality') {
                $evidence=Get-QualityResult $job.Case $r.Answer
            } elseif ($job.Kind -eq 'Retrieval') {
                $policy=(Get-Hash "$nonce|policy").Substring(0,12);$last=(Get-Hash "$nonce|last").Substring(0,12)
                $retrieval=($r.Answer.Trim() -ceq "POLICY-$policy LAST-$last")
            }
            # Report raw counts; do not assume cached-token semantics across Ollama versions.
            $sample=[pscustomobject][ordered]@{Id=$job.Id;Kind=$job.Kind;Technology=$job.Case.Technology;TargetInput=$job.Target;RequestedOutput=$job.Output;Valid=$valid;PromptTokens=$a.prompt_eval_count;CachedPromptTokens=$a.prompt_eval_cached_count;OutputTokens=$a.eval_count;PromptTokSec=[math]::Round($pr,3);GenerationTokSec=[math]::Round($gr,3);WallSec=[math]::Round($r.WallSec,3);FirstTextSec=$r.FirstTextSec;FirstAnySec=$r.FirstSec;ApiLoadSec=[math]::Round($a.load_duration/1e9,3);DoneReason=$a.done_reason;ThinkingRequested=$Think;ThinkingObserved=$r.Thinking;TruncatedOutput=($a.done_reason -eq 'length');NormalizedSec=$score;MinFreeRamGiB=$script:minimumRam;Quality=$evidence;RetrievalExact=$retrieval;Prompt=$prompt;Answer=$r.Answer}
            $samples.Add($sample)
            # Save after every sample, even if the configuration later fails.
            Save-Json @($samples.ToArray()) (Join-Path (Join-Path $script:root 'in-progress') "$key.json")
            Log ('  {0}: input {1} tokens @ {2:N1} t/s | output {3} @ {4:N2} t/s | first {5:N2}s | RAM min {6:N2} GiB' -f $job.Id,$a.prompt_eval_count,$pr,$a.eval_count,$gr,$r.FirstTextSec,$script:minimumRam) $(if ($valid) {'Green'} else {'Yellow'})
            if ($script:minimumRam -lt $MinFreeRamGiB) {throw "RAM_RESERVE: sampled minimum $script:minimumRam GiB."}
            if ($job.Kind -eq 'Performance' -and !$valid) {$status='INVALID';$err='Insufficient output or missing metrics for speed comparison.'}
        }
    } catch {
        $err=$_.Exception.Message
        $status=if ($script:peakPressure) {'RAM_HARD'} elseif ($err -match '^RAM_') {'RAM_LIMIT'} elseif ($err -match '^DISK_LIMIT') {'DISK_LIMIT'} elseif ($err -match '^CONCURRENT') {'CONCURRENT'} elseif ($err -match '^TIME_BUDGET' -or [datetime]::UtcNow -ge $script:Deadline) {'TIME_BUDGET'} else {'ERROR'}
        Log "  $status : $err" Yellow
    } finally {
        if ($script:ownsModel) {
            try {Clear-Model;$script:ownsModel=$false} catch {$cleanupFailed=$true;$err+=' Cleanup: '+$_.Exception.Message;Log $err Red}
        }
    }
    # A transient critical-memory event is recoverable only after confirmed unload and RAM recovery.
    if ($status -eq 'RAM_HARD' -and !$cleanupFailed -and !$script:ownsModel) {
        try {
            $recoveryDeadline=[datetime]::UtcNow.AddSeconds(30)
            do {
                Assert-Time
                $available=Get-FreeRamGiB
                if ($available -ge $MinFreeRamGiB) {
                    $status='RAM_LIMIT';$err+=' RAM recovered after unload; configuration rejected.'
                    Log "  RAM recovered to $available GiB; continuing with other configurations." Yellow
                    break
                }
                Start-Sleep -Seconds 2
            } while ([datetime]::UtcNow -lt $recoveryDeadline)
        } catch {Log "  RAM recovery check failed: $($_.Exception.Message)" Yellow}
    }
    $perf=@($samples|Where-Object {$_.Kind -eq 'Performance' -and $_.Valid})
    $quality=@($samples|Where-Object Kind -eq 'Quality')
    $retrievals=@($samples|Where-Object Kind -eq 'Retrieval')
    $row=[pscustomobject][ordered]@{Key=$key;Model=$script:Model;Digest=$meta.Digest;Phase=$Phase;Variant=$Variant;GpuLayers=$Gpu;Threads=$Thread;Batch=$Batch;Context=$Ctx;ActualContext=$actualCtx;GpuPct=$placement;ModelGiB=$sizeGiB;GpuGiB=$gpuGiB;BeforeRamGiB=$before;LoadedFreeRamGiB=$loadedFree;MinFreeRamGiB=$(if (![double]::IsInfinity($script:minimumRam)) {$script:minimumRam});CpuAveragePct=$(if ($script:cpuSamples.Count) {[math]::Round(($script:cpuSamples|Measure-Object -Average).Average,2)});CpuPeakPct=$(if ($script:cpuSamples.Count) {($script:cpuSamples|Measure-Object -Maximum).Maximum});PagesInputPerSecPeak=$(if ($script:pageSamples.Count) {($script:pageSamples|Measure-Object -Maximum).Maximum});LoadSec=$loadSec;ScoreSec=$(if ($status -eq 'OK' -and $perf.Count) {Get-Median $perf.NormalizedSec});GenerationTokSec=$(if ($perf.Count) {Get-Median $perf.GenerationTokSec});PromptTokSec=$(if ($perf.Count) {Get-Median $perf.PromptTokSec});QualityEvidencePct=$(if ($quality.Count) {($quality|ForEach-Object {$_.Quality.EvidencePct}|Measure-Object -Average).Average});QualityCases=$quality.Count;RetrievalPassed=@($retrievals|Where-Object RetrievalExact).Count;RetrievalTotal=$retrievals.Count;Status=$status;Error=$err;Samples=@($samples.ToArray())}
    # Completed failed configurations are retained as failures; interrupted configurations are retried on resume.
    if ($status -notin @('TIME_BUDGET','RAM_HARD','CONCURRENT','DISK_LIMIT') -and !$cleanupFailed) {Save-Record $row}
    else {Save-Json $row (Join-Path (Join-Path $script:root 'in-progress') "$key-result.json")}
    if ($cleanupFailed) {throw 'CLEANUP: unable to unload model safely; benchmark stopped.'}
    if ($status -in @('RAM_HARD','TIME_BUDGET','CONCURRENT','DISK_LIMIT')) {throw "$status : $err"}
    Start-Sleep -Milliseconds 600
    $row
}

function Prepare-Model([string]$Name) {
    Assert-Time
    if ($script:metadata.ContainsKey($Name)) {return $true}
    $script:Model=$Name
    $script:peakPressure=$false
    try {
        $tags=Invoke-Api '/api/tags'
        $tag=@($tags.models|Where-Object name -eq $Name)|Select-Object -First 1
        if (!$tag) {
            $est=[double]$script:models[$Name]
            $free=Get-FreeRamGiB
            if ($free -lt ($MinFreeRamGiB+0.75*$est)) {throw "RAM_PREFLIGHT: $free GiB free; estimated download $est GiB. Model not downloaded."}
            $disk=Get-DiskFreeGiB $ModelsDirectory
            if ($disk -lt ($ReserveDiskGiB+$est+1) -or ($Name -notin @($script:state.ChargedDownloads) -and ([double]$script:state.DownloadBudgetUsed+$est) -gt $DownloadBudgetGiB)) {throw "DOWNLOAD_SKIPPED: disk $disk GiB, estimate $est GiB, budget used $($script:state.DownloadBudgetUsed) GiB."}
            # Charge the estimate once per candidate; failed or interrupted downloads may retain blobs.
            if ($Name -notin @($script:state.ChargedDownloads)) {
                $script:state.DownloadBudgetUsed=[double]$script:state.DownloadBudgetUsed+$est
                $script:state.ChargedDownloads=@($script:state.ChargedDownloads)+$Name
                Save-Json $script:state (Join-Path $script:root 'state.json')
            }
            Log "Downloading $Name (conservative estimate $est GiB)" Yellow
            Pull-Model $Name
            $tag=@((Invoke-Api '/api/tags').models|Where-Object name -eq $Name)|Select-Object -First 1
        }
        if (!$tag -or !$tag.digest -or !$tag.size) {throw 'Missing local model metadata after pull.'}
        $weight=[math]::Round([double]$tag.size/1GB,3)
        $free=Get-FreeRamGiB
        if ($free -lt ($MinFreeRamGiB+0.75*$weight)) {throw "RAM_PREFLIGHT: $free GiB available for $weight GiB weights."}
        $show=Invoke-Api '/api/show' @{model=$Name}
        $arch=$show.model_info.'general.architecture'
        $blocks=if ($arch) {$show.model_info."$arch.block_count"}
        if (!$blocks) {$blocks=@($show.model_info.PSObject.Properties|Where-Object Name -like '*.block_count'|ForEach-Object Value|Where-Object {$_ -is [ValueType]})|Select-Object -First 1}
        $maxCtx=if ($arch) {$show.model_info."$arch.context_length"}
        if (!$maxCtx) {$maxCtx=@($show.model_info.PSObject.Properties|Where-Object Name -like '*.context_length'|ForEach-Object Value|Where-Object {$_ -is [ValueType]})|Select-Object -First 1}
        if (!$maxCtx) {$maxCtx=8192}
        $layers=if ($blocks -gt 0) {@(-1,0)+@(foreach ($fraction in @(0.125,0.25,0.375,0.5,0.625,0.75,0.875)) {[int][math]::Round($blocks*$fraction)})} else {@(-1,0)}
        $m=[pscustomobject]@{Name=$Name;Digest=$tag.digest;WeightGiB=$weight;Details=$tag.details;Architecture=$arch;Blocks=$blocks;MaxContext=[int]$maxCtx;Thinking=('thinking' -in @($show.capabilities));Capabilities=@($show.capabilities);GpuLayers=@($layers|Select-Object -Unique)}
        $script:metadata[$Name]=$m
        Save-Json $m (Join-Path (Join-Path $script:root 'models') (($Name -replace '[^a-zA-Z0-9._-]','_')+'.json'))
        $script:modelNotes[$Name]='READY'
        Save-Json $script:modelNotes (Join-Path $script:root 'model-notes.json')
        return $true
    } catch {
        $msg=$_.Exception.Message
        $script:modelNotes[$Name]=$msg
        Save-Json $script:modelNotes (Join-Path $script:root 'model-notes.json')
        Log "$Name skipped: $msg" Yellow
        if ($script:peakPressure -or $msg -match '^TIME_BUDGET|^DISK_LIMIT|^RAM_HARD' -or [datetime]::UtcNow -ge $script:Deadline) {throw}
        return $false
    }
}
function New-Job([string]$Id,[string]$Kind,[int]$Target,[int]$Output,$Case=$null) {
    [pscustomobject]@{Id=$Id;Kind=$Kind;Target=$Target;Output=$Output;Case=$Case}
}
function Get-CurrentRows([string]$Name) {
    if ($script:metadata.ContainsKey($Name)) { $digest=$script:metadata[$Name].Digest } else { $prior=@($script:records|Where-Object Model -eq $Name|Select-Object -Last 1);if (!$prior.Count) {return};$digest=$prior[0].Digest }
    @($script:records|Where-Object {$_.Model -eq $Name -and $_.Digest -eq $digest})
}
function Get-Ranked([string]$Name,[string[]]$Phases,[int]$Ctx,[int]$Top=4) {
    $rows=@(Get-CurrentRows $Name|Where-Object {$_.Phase -in $Phases -and $_.Context -eq $Ctx -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object ScoreSec)
    # One candidate per placement/thread pair. Retests are preferred over single-screen rows if requested separately.
    @($rows|Group-Object GpuLayers,Threads|ForEach-Object {$_.Group|Sort-Object ScoreSec|Select-Object -First 1}|Sort-Object ScoreSec|Select-Object -First $Top)
}
function Get-Best([string]$Name) {
    $rows=@(Get-CurrentRows $Name|Where-Object {$_.Phase -in @('Final','Screen','Pilot','Fallback') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec})
    foreach ($ctx in @(8192,4096,2048)) {
        foreach ($phase in @('Final','Screen','Pilot','Fallback')) {
            $r=@($rows|Where-Object {$_.Context -eq $ctx -and $_.Phase -eq $phase}|Sort-Object ScoreSec)
            if ($r.Count) {return $r[0]}
        }
    }
}
function Save-Reports([switch]$Force) {
    if (!$script:root) {return}
    if (!$Force -and ([datetime]::UtcNow-$script:lastReport).TotalSeconds -lt 60) {return}
    $script:lastReport=[datetime]::UtcNow
    $rows=@($script:records.ToArray())
    $flat=@($rows|Select-Object Key,Model,Digest,Phase,Variant,GpuLayers,Threads,Batch,Context,ActualContext,GpuPct,ModelGiB,GpuGiB,BeforeRamGiB,LoadedFreeRamGiB,MinFreeRamGiB,CpuAveragePct,CpuPeakPct,PagesInputPerSecPeak,LoadSec,ScoreSec,GenerationTokSec,PromptTokSec,QualityEvidencePct,QualityCases,RetrievalPassed,RetrievalTotal,Status,Error)
    if ($flat.Count) {$flat|Export-Csv (Join-Path $script:root 'configurations.csv') -Encoding utf8BOM}
    $sampleRows=@(foreach ($r in $rows) {foreach ($s in $r.Samples) {
        [pscustomobject][ordered]@{Model=$r.Model;Digest=$r.Digest;Phase=$r.Phase;Variant=$r.Variant;GpuLayers=$r.GpuLayers;Threads=$r.Threads;Batch=$r.Batch;Context=$r.Context;ConfigurationStatus=$r.Status;Id=$s.Id;Kind=$s.Kind;Technology=$s.Technology;Valid=$s.Valid;TargetInput=$s.TargetInput;PromptTokens=$s.PromptTokens;CachedPromptTokens=$s.CachedPromptTokens;RequestedOutput=$s.RequestedOutput;OutputTokens=$s.OutputTokens;PromptTokSec=$s.PromptTokSec;GenerationTokSec=$s.GenerationTokSec;WallSec=$s.WallSec;FirstTextSec=$s.FirstTextSec;MinFreeRamGiB=$s.MinFreeRamGiB;ThinkingRequested=$s.ThinkingRequested;ThinkingObserved=$s.ThinkingObserved;DoneReason=$s.DoneReason;TruncatedOutput=$s.TruncatedOutput;EvidencePct=$s.Quality.EvidencePct;JsonFormatOk=$s.Quality.JsonFormatOk;PowerShellParseErrors=$s.Quality.PowerShellParseErrors;RetrievalExact=$s.RetrievalExact}
    }})
    if ($sampleRows.Count) {$sampleRows|Export-Csv (Join-Path $script:root 'samples.csv') -Encoding utf8BOM}
    $qualityRows=@($sampleRows|Where-Object Kind -eq 'Quality')
    if ($qualityRows.Count) {$qualityRows|Export-Csv (Join-Path $script:root 'quality.csv') -Encoding utf8BOM}
    $summary=@(foreach ($name in $script:models.Keys) {
        $current=@(Get-CurrentRows $name)
        $best=Get-Best $name
        # Only the standardized, non-thinking quality phase, not exploratory reasoning.
        $q=@(foreach ($r in $current|Where-Object {$_.Phase -eq 'Quality'}) {foreach ($s in $r.Samples|Where-Object Kind -eq 'Quality') {$s}})
        $qDistinct=@($q|Group-Object Id|ForEach-Object {$_.Group|Select-Object -Last 1})
        $validQ=@($qDistinct|Where-Object {$_.Valid -and !$_.TruncatedOutput})
        $evidence=if ($qDistinct.Count) { [math]::Round((($validQ|ForEach-Object {$_.Quality.EvidencePct}|Measure-Object -Sum).Sum / $script:cases.Count),2) }
        $note=if ($script:modelNotes.ContainsKey($name)) {$script:modelNotes[$name]} else {'Not prepared in this invocation'}
        [pscustomobject][ordered]@{Model=$name;Status=$(if ($best) {'ELIGIBLE'} else {$note});MeasuredConfigs=$current.Count;EligibleConfigs=@($current|Where-Object Status -eq 'OK').Count;BestPhase=$best.Phase;Context=$best.Context;GpuLayers=$best.GpuLayers;Threads=$best.Threads;GpuPct=$best.GpuPct;GenTokSec=$best.GenerationTokSec;PromptTokSec=$best.PromptTokSec;MinFreeRamGiB=$best.MinFreeRamGiB;ModelGiB=$best.ModelGiB;QualityCompleted=$qDistinct.Count;QualityValid=$validQ.Count;QualityExpected=$script:cases.Count;EvidenceCoveragePct=$evidence;JsonValid=@($qDistinct|Where-Object {$_.Quality.JsonFormatOk}).Count;Note=$note}
    })
    $summary|Export-Csv (Join-Path $script:root 'models-summary.csv') -Encoding utf8BOM
    Save-Json $summary (Join-Path $script:root 'models-summary.json')
    $contextRows=@(foreach ($name in $script:models.Keys) {
        $r=@(Get-CurrentRows $name|Where-Object {$_.Phase -in @('Final','Context','ContextPilot') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec -and ($_.Phase -eq 'Final' -or ($_.RetrievalTotal -gt 0 -and $_.RetrievalPassed -eq $_.RetrievalTotal))})
        foreach ($group in $r|Group-Object Context) {
            $best=$group.Group|Sort-Object @{Expression={if ($_.Phase -eq 'Context' -and $_.RetrievalTotal -gt 0 -and $_.RetrievalPassed -eq $_.RetrievalTotal) {0} elseif ($_.Phase -eq 'ContextPilot' -and $_.RetrievalTotal -gt 0 -and $_.RetrievalPassed -eq $_.RetrievalTotal) {1} elseif ($_.Phase -eq 'Final') {2} else {3}}},ScoreSec|Select-Object -First 1
            $best|Select-Object Model,Phase,Context,GpuLayers,Threads,GpuPct,GenerationTokSec,PromptTokSec,MinFreeRamGiB,ScoreSec,RetrievalPassed,RetrievalTotal
            $dir=Join-Path (Join-Path $script:root 'recommended') ($name -replace '[^a-zA-Z0-9._-]','_')
            $null=New-Item -ItemType Directory -Path $dir -Force
            $mf=@("FROM $name","PARAMETER num_ctx $($best.Context)","PARAMETER num_gpu $($best.GpuLayers)")
            if ($best.Threads -gt 0) {$mf+="PARAMETER num_thread $($best.Threads)"}
            $mf|Set-Content -LiteralPath (Join-Path $dir "Modelfile.context-$($best.Context)") -Encoding utf8
        }
    })
    if ($contextRows.Count) {$contextRows|Export-Csv (Join-Path $script:root 'best-per-context.csv') -Encoding utf8BOM}
    $batchRows=@(foreach ($name in $script:models.Keys) {
        $r=@(Get-CurrentRows $name|Where-Object {$_.Phase -eq 'Batch' -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object ScoreSec)
        if ($r.Count) {$r[0]|Select-Object Model,Context,GpuLayers,Threads,Batch,GenerationTokSec,PromptTokSec,MinFreeRamGiB,ScoreSec}
    })
    if ($batchRows.Count) {$batchRows|Export-Csv (Join-Path $script:root 'best-batch.csv') -Encoding utf8BOM}
    $style=@'
<style>body{font-family:Segoe UI,Arial,sans-serif;margin:2rem;color:#1f2937;background:#f8fafc}h1,h2{color:#17324d}table{border-collapse:collapse;font-size:12px;background:white;margin-bottom:24px}th,td{padding:7px 9px;border:1px solid #d5dce5;text-align:left;vertical-align:top}th{background:#e3eaf3;position:sticky;top:0}section{overflow:auto;max-width:100%}p{max-width:105ch}.note{background:#fff;border-left:4px solid #b7791f;padding:12px}</style>
'@
    $html=@('<!doctype html><html lang="en"><head><meta charset="utf-8"><title>Ollama Overnight Benchmark</title>',$style,'</head><body><h1>Ollama Overnight Benchmark 3.1</h1>',('<p>Updated: '+[Net.WebUtility]::HtmlEncode((Get-Date).ToString('s'))+'</p>'),'<p class="note">Performance is measured independently of coding quality. Evidence coverage is lexical only, not a correctness score; missing cases count as zero. Generated code was never executed. RAM is sampled; GPU percentage is allocation, not utilization. All context input sizes are estimates; actual token counts are in samples.csv. Context retrieval is a narrow sanity check, not proof of full context reasoning.</p>','<h2>Model summary</h2><section>')
    $html+=@($summary|ConvertTo-Html -Fragment)
    $html+=@('</section><h2>Best measured configuration by context</h2><section>')
    if ($contextRows.Count) {$html+=@($contextRows|ConvertTo-Html -Fragment)}
    $html+=@('</section><h2>Best measured batch size</h2><section>')
    if ($batchRows.Count) {$html+=@($batchRows|ConvertTo-Html -Fragment)}
    $html+=@('</section><h2>Coding evidence by technology</h2><section>')
    if ($qualityRows.Count) {$html+=@($qualityRows|Select-Object Model,Phase,Technology,Id,Context,WallSec,OutputTokens,Valid,TruncatedOutput,EvidencePct,JsonFormatOk,PowerShellParseErrors|ConvertTo-Html -Fragment)}
    $html+=@('</section><h2>All measured configurations</h2><section>')
    if ($flat.Count) {$html+=@($flat|ConvertTo-Html -Fragment)}
    $html+=@('</section></body></html>')
    $html -join "`n"|Set-Content -LiteralPath (Join-Path $script:root 'report.html') -Encoding utf8
}
function Start-Awake {
    try {
        if (!$IsWindows) {return}
        if (!('OllamaBenchmarkAwake' -as [type])) {
            Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class OllamaBenchmarkAwake {
    [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);
}
'@
        }
        $script:awake=([OllamaBenchmarkAwake]::SetThreadExecutionState([uint32]2147483649) -ne 0)
        if (!$script:awake) {Log 'Could not request system wakefulness; check Windows power settings.' Yellow}
    } catch {Log "Keep-awake unavailable: $($_.Exception.Message)" Yellow}
}
function Stop-Awake {if ($script:awake) {try {$null=[OllamaBenchmarkAwake]::SetThreadExecutionState([uint32]2147483648)} catch {}}}

# Dot-sourcing exposes helpers to the deterministic CI tests, without starting a campaign.
if ($MyInvocation.InvocationName -eq '.') {return}

# -------------------- MAIN: no command-line parameters --------------------
$exitCode=0
try {
    if (!$IsWindows) {throw 'This benchmark requires Windows; memory counters are Windows-specific.'}
    $null=New-Item -ItemType Directory -Path $OutputDirectory -Force
    $lock=[IO.File]::Open((Join-Path $OutputDirectory 'benchmark.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $ver=Invoke-Api '/api/version'
    $cpu=@(Get-CimInstance Win32_Processor|Select-Object Name,NumberOfCores,NumberOfLogicalProcessors)
    $gpu=@(Get-CimInstance Win32_VideoController|Select-Object Name,DriverVersion)
    $ram=(Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory
    $logical=[int]($cpu|Measure-Object NumberOfLogicalProcessors -Sum).Sum
    # Keep the original laptop matrix, and include representative higher thread counts on larger hosts.
    $script:threads=@((@(0,2,4,6,8,10,12,16,20,24,32,48,64,$logical) | Where-Object {$_ -le $logical} | Sort-Object -Unique))
    $envInfo=@(foreach ($n in @('OLLAMA_VULKAN','OLLAMA_IGPU_ENABLE','OLLAMA_CONTEXT_LENGTH','OLLAMA_NUM_PARALLEL','OLLAMA_FLASH_ATTENTION','OLLAMA_KV_CACHE_TYPE','OLLAMA_MAX_LOADED_MODELS','OLLAMA_MODELS','OLLAMA_KEEP_ALIVE')) {
        [pscustomobject]@{Name=$n;Process=[Environment]::GetEnvironmentVariable($n,'Process');User=[Environment]::GetEnvironmentVariable($n,'User');Machine=[Environment]::GetEnvironmentVariable($n,'Machine')}
    })
    $fingerprint=Get-Hash (([ordered]@{Version=$script:Version;Ollama=$ver.version;CPU=$cpu;GPU=$gpu;RAM=$ram;Env=$envInfo;ModelPath=$ModelsDirectory}|ConvertTo-Json -Depth 12 -Compress))
    $pointer=Join-Path $OutputDirectory 'current.json'
    if (Test-Path $pointer) {
        $old=Get-Content -LiteralPath $pointer -Raw|ConvertFrom-Json
        $oldRoot=Join-Path $OutputDirectory $old.RunId
        $oldState=Join-Path $oldRoot 'state.json'
        if ((Test-Path $oldState)) {
            $s=Get-Content -LiteralPath $oldState -Raw|ConvertFrom-Json -AsHashtable
            if (!$s.Completed -and $s.Fingerprint -eq $fingerprint) {$script:root=$oldRoot;$script:state=$s}
        }
    }
    if (!$script:root) {
        $id=Get-Date -Format 'yyyyMMdd-HHmmss-fff'
        $script:root=Join-Path $OutputDirectory $id
        $null=New-Item -ItemType Directory -Path $script:root -Force
        foreach ($d in @('records','in-progress','models','recommended')) {$null=New-Item -ItemType Directory -Path (Join-Path $script:root $d) -Force}
        $script:state=[ordered]@{RunId=$id;Version=$script:Version;Fingerprint=$fingerprint;Completed=$false;DownloadBudgetUsed=0.0;ChargedDownloads=@();Created=(Get-Date).ToString('o');LastStatus='STARTED'}
        Save-Json $script:state (Join-Path $script:root 'state.json')
        Save-Json @{RunId=$id} $pointer
        Save-Json ([ordered]@{Version=$script:Version;OllamaVersion=$ver.version;PowerShell=$PSVersionTable.PSVersion.ToString();CPU=$cpu;GPU=$gpu;RamBytes=$ram;ModelsDirectory=$ModelsDirectory;Models=$script:models;Threads=$script:threads;RamReserveGiB=$MinFreeRamGiB;HardRamFloorGiB=$AbortFreeRamGiB;DiskReserveGiB=$ReserveDiskGiB;DownloadBudgetGiB=$DownloadBudgetGiB;Environment=$envInfo;Note='Environment observed in client/session and registry, not guaranteed server configuration.'}) (Join-Path $script:root 'environment.json')
        Save-Json $script:cases (Join-Path $script:root 'quality-rubric.json')
    } else {
        foreach ($f in Get-ChildItem -LiteralPath (Join-Path $script:root 'records') -Filter '*.json' -File) {
            $r=Get-Content -LiteralPath $f.FullName -Raw|ConvertFrom-Json
            if (!$script:recordKeys.ContainsKey($r.Key)) {$script:recordKeys[$r.Key]=$r;$script:records.Add($r)}
        }
        if (Test-Path (Join-Path $script:root 'model-notes.json')) { $script:modelNotes=Get-Content -LiteralPath (Join-Path $script:root 'model-notes.json') -Raw|ConvertFrom-Json -AsHashtable }
        Log "Resuming $($script:state.RunId): $($script:records.Count) completed configuration records." Cyan
    }
    Start-Awake
    Log "Ollama $($ver.version) | $($script:models.Count) models | 12-hour invocation budget | deadline local $($script:Deadline.ToLocalTime())" Cyan
    Log "Model disk free: $(Get-DiskFreeGiB $ModelsDirectory) GiB | available RAM: $(Get-FreeRamGiB) GiB | reserve $MinFreeRamGiB GiB RAM / $ReserveDiskGiB GiB disk" Cyan
    Log 'Do not send requests from other Ollama clients during this run. Generated code will not be executed.' Yellow
    # Unload already-cached models at launch; never delete them. Close other chats before launching.
    foreach ($m in @(Get-Running)) {
        Log "Unloading previously cached model $($m.name)" Yellow
        $null=Invoke-Api '/api/generate' @{model=$m.name;prompt='';keep_alive=0;stream=$false} 60
    }
    if (@(Get-Running).Count) {throw 'CONCURRENT: unable to unload previously loaded models.'}
    $pilotJobs=@(New-Job 'review-1k' 'Performance' 1000 96)
    $screenJobs=@(New-Job 'review-1k' 'Performance' 1000 64)
    # Pilot and quality run first for every eligible model; exhaustive testing follows.
    # The 12-hour wall-clock budget includes downloads and all phases. The last configuration
    # may finish cleanup/reporting after the deadline; incomplete records are resumable.
    Log 'PHASE 1 / 8 — PREPARE AND PILOT' Cyan
    foreach ($name in $script:models.Keys) {
        Assert-Time
        if (!(Prepare-Model $name)) {continue}
        $script:Model=$name;$meta=$script:metadata[$name]
        $mid=if ($meta.Blocks -gt 0) {[int][math]::Round($meta.Blocks/2)} else {-1}
        $upper=if ($meta.Blocks -gt 0) {[int][math]::Round($meta.Blocks*0.75)} else {-1}
        $pilotConfigs=@(@{G=-1;T=0},@{G=-1;T=8},@{G=0;T=8},@{G=$mid;T=8},@{G=$upper;T=4})|Where-Object {$_.T -in $script:threads}
        foreach ($c in $pilotConfigs) {if ($meta.MaxContext -ge 8192) {$null=Test-Run 'Pilot' $c.G $c.T 8192 'v1' $pilotJobs}}
        if (!(Get-Best $name)) {
            foreach ($ctx in @(4096,2048)|Where-Object {$_ -le $meta.MaxContext}) {
                foreach ($g in @(-1,0,$mid)|Select-Object -Unique) {$null=Test-Run 'Fallback' $g 0 $ctx 'v1' $pilotJobs}
                if (Get-Best $name) {break}
            }
        }
        Save-Reports
    }
    Log 'PHASE 2 / 8 — MULTI-LANGUAGE CODE REVIEW (14 fixtures per eligible model)' Cyan
    foreach ($name in $script:models.Keys) {
        Assert-Time;$script:Model=$name
        if (!$script:metadata.ContainsKey($name)) {continue}
        $best=Get-Best $name;if (!$best) {continue}
        # Keep identical pilot placement for all quality groups, even when resuming after later phases.
        $qualityBase=@(Get-CurrentRows $name|Where-Object {$_.Phase -in @('Pilot','Fallback') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object @{Expression={$_.Context};Descending=$true},ScoreSec)|Select-Object -First 1
        if (!$qualityBase) {continue}
        for ($i=0;$i -lt $script:cases.Count;$i+=3) {
            $jobs=@(foreach ($case in $script:cases[$i..([math]::Min($i+2,$script:cases.Count-1))]) {New-Job $case.Id 'Quality' 0 $case.Output $case})
            $null=Test-Run 'Quality' $qualityBase.GpuLayers $qualityBase.Threads $qualityBase.Context "group-$i" $jobs
        }
        Save-Reports
    }
    Log 'PHASE 3 / 8 — EARLY REPOSITORY CONTEXT CHECKS' Cyan
    foreach ($ctx in @(8192,16384,32768,4096)) {
        foreach ($name in $script:models.Keys) {
            Assert-Time;$script:Model=$name
            if (!$script:metadata.ContainsKey($name)) {continue}
            $meta=$script:metadata[$name]
            if ($ctx -gt $meta.MaxContext) {continue}
            $pilot=@(Get-CurrentRows $name|Where-Object {$_.Phase -in @('Pilot','Fallback') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object @{Expression={$_.Context};Descending=$true},ScoreSec)|Select-Object -First 1
            if (!$pilot) {continue}
            $target=[int][math]::Floor($ctx*0.65)
            $jobs=@(New-Job 'long-repository-review' 'Performance' $target 96;New-Job 'long-repository-retrieval' 'Retrieval' $target 48)
            $null=Test-Run 'ContextPilot' $pilot.GpuLayers $pilot.Threads $ctx 'stress' $jobs
        }
        Save-Reports
    }
    Log 'PHASE 4 / 8 — FULL HARDWARE MATRIX (round-robin across models)' Cyan
    $queue=[System.Collections.Generic.List[object]]::new()
    foreach ($name in $script:models.Keys) {
        if (!$script:metadata.ContainsKey($name)) {continue}
        $best=Get-Best $name;if (!$best) {continue}
        $meta=$script:metadata[$name]
        $combos=@(foreach ($g in $meta.GpuLayers) {foreach ($t in $script:threads) {[pscustomobject]@{G=$g;T=$t}}})
        # Deterministic shuffle spreads CPU/GPU tests to reduce ordering bias.
        $combos=@($combos|Get-Random -Count $combos.Count -SetSeed 42)
        $queue.Add([pscustomobject]@{Name=$name;Context=$best.Context;Combos=$combos})
    }
    $max=if ($queue.Count) {($queue|ForEach-Object {$_.Combos.Count}|Measure-Object -Maximum).Maximum} else {0}
    for ($i=0;$i -lt $max;$i++) {
        Assert-Time
        foreach ($entry in $queue) {
            if ($i -ge $entry.Combos.Count) {continue}
            $script:Model=$entry.Name;$c=$entry.Combos[$i]
            Log "Matrix position $($i+1)/$max for $($entry.Name)" DarkCyan
            $null=Test-Run 'Screen' $c.G $c.T $entry.Context 'v1' $screenJobs
        }
        if ($i%5 -eq 0) {Save-Reports}
    }
    Save-Reports
    Log 'PHASE 5 / 8 — REPEAT TOP FOUR CONFIGURATIONS (realistic longer prompts)' Cyan
    foreach ($entry in $queue) {
        Assert-Time;$script:Model=$entry.Name
        $top=@(Get-Ranked $entry.Name @('Screen') $entry.Context 4)
        $jobs=@(New-Job 'review-1k-a' 'Performance' 1000 160;New-Job 'review-4k' 'Performance' $(if ($entry.Context -ge 8192) {4000} else {1000}) 192;New-Job 'review-1k-b' 'Performance' 1000 160)
        foreach ($c in $top) {$null=Test-Run 'Final' $c.GpuLayers $c.Threads $entry.Context 'repeated' $jobs}
        Save-Reports
    }
    Log 'PHASE 6 / 8 — CONTEXT STRESS (4K, 8K, 16K, 32K; two finalists per model)' Cyan
    foreach ($ctx in @(4096,8192,16384,32768)) {
        foreach ($entry in $queue) {
            Assert-Time;$script:Model=$entry.Name;$meta=$script:metadata[$entry.Name]
            if ($ctx -gt $meta.MaxContext) {continue}
            $top=@(Get-Ranked $entry.Name @('Final') $entry.Context 2)
            if (!$top.Count) {$top=@(Get-Ranked $entry.Name @('Screen') $entry.Context 2)}
            if (!$top.Count) {continue}
            $target=[int][math]::Floor($ctx*0.65)
            $jobs=@(New-Job 'repository-review' 'Performance' $target 192;New-Job 'repository-retrieval' 'Retrieval' $target 48;New-Job 'repository-review-repeat' 'Performance' $target 192)
            foreach ($c in $top) {$null=Test-Run 'Context' $c.GpuLayers $c.Threads $ctx 'stress' $jobs}
            Save-Reports
        }
    }
    Log 'PHASE 7 / 8 — PROMPT BATCH SIZE (Auto, 64, 128, 256, 512, 1024)' Cyan
    foreach ($batchSize in @(0,64,128,256,512,1024)) {
        foreach ($entry in $queue) {
            Assert-Time;$script:Model=$entry.Name
            $best=Get-Best $entry.Name;if (!$best) {continue}
            $target=if ($best.Context -ge 8192) {4000} else {1000}
            $jobs=@(New-Job 'batch-review-a' 'Performance' $target 128;New-Job 'batch-review-b' 'Performance' $target 128)
            $null=Test-Run 'Batch' $best.GpuLayers $best.Threads $best.Context "batch-$batchSize" $jobs $false $batchSize
        }
        Save-Reports
    }
    Log 'PHASE 8 / 8 — THINKING COMPARISON (supported models only)' Cyan
    foreach ($name in $script:models.Keys) {
        Assert-Time;$script:Model=$name
        if (!$script:metadata.ContainsKey($name) -or !$script:metadata[$name].Thinking) {continue}
        $best=Get-Best $name;if (!$best) {continue}
        $jobs=@(foreach ($case in $script:cases|Where-Object {$_.Id -in @('spring-jwt','gradle-groovy','security-dedup')}) {New-Job $case.Id 'Quality' 0 1536 $case})
        $null=Test-Run 'Thinking' $best.GpuLayers $best.Threads $best.Context 'on' $jobs $true
        Save-Reports
    }
    $script:state.Completed=$true;$script:state.LastStatus='COMPLETE_WITH_ELIGIBILITY_LIMITS'
    Log 'All scheduled phases finished for eligible models. Review skipped/invalid configurations in the reports.' Green
} catch {
    $exitCode=if ($_.Exception.Message -match 'TIME_BUDGET' -or [datetime]::UtcNow -ge $script:Deadline) {0} else {1}
    if ($script:state) {$script:state.LastStatus=$_.Exception.Message}
    Log "Stopped: $($_.Exception.Message)" Yellow
    if ($script:root) {Log 'Completed records are preserved. Run the same script to resume an unfinished campaign.' Yellow}
} finally {
    if ($script:ownsModel) {try {Clear-Model;$script:ownsModel=$false} catch {Log "Final cleanup failed: $($_.Exception.Message)" Red}}
    Stop-Awake
    if ($script:root -and $script:state) {
        try {Save-Reports -Force;$script:state.Updated=(Get-Date).ToString('o');Save-Json $script:state (Join-Path $script:root 'state.json')} catch {Write-Warning "Report generation failed: $_";$exitCode=1}
        Write-Host "`nReports: $script:root" -ForegroundColor Green
        Write-Host 'Send the entire run directory as ZIP; in-progress records help diagnose interruptions.' -ForegroundColor White
    }
    $client.Dispose();if ($lock) {$lock.Dispose()}
}
exit $exitCode
 | Sort-Object Name -Descending)) {
        $path=Join-Path $dir.FullName 'state.json'
        if (!(Test-Path -LiteralPath $path)) {continue}
        try {
            $st=Get-Content -LiteralPath $path -Raw|ConvertFrom-Json -AsHashtable -ErrorAction Stop
            if ($st.RunId -cne $dir.Name -or $st.Completed -isnot [bool] -or !$st.Fingerprint) {throw 'Invalid state identity.'}
            if ($st.Fingerprint -ne $Fingerprint) {continue}
            if ($st.Completed) {return $null}
            if ($null -eq $st.DownloadBudgetUsed -or [double]$st.DownloadBudgetUsed -lt 0 -or !$st.Contains('PendingDownload')) {throw 'Invalid download accounting.'}
            if ($null -ne $st.PendingDownload -and ($null -eq $st.PendingDownload.StartFreeGiB -or $null -eq $st.PendingDownload.ChargedGiB -or [double]$st.PendingDownload.ChargedGiB -lt 0)) {throw 'Invalid pending download accounting.'}
            if (!(Test-Path -LiteralPath (Join-Path $dir.FullName 'records') -PathType Container)) {throw 'Records directory is missing.'}
            return [pscustomobject]@{Root=$dir.FullName;State=$st}
        } catch {Write-Warning "Cannot resume $($dir.Name): $($_.Exception.Message). Preserving files and starting a fresh campaign.";return $null}
    }
    return $null
}
function Save-Record($Row) {
    Save-Json $Row (Join-Path (Join-Path $script:root 'records') "$($Row.Key).json")
    $script:recordKeys[$Row.Key]=$Row
    $script:records.Add($Row)
    # Remove obsolete partial files only after the final record has been atomically persisted.
    foreach ($suffix in @('.json','-result.json')) {
        $partial=Join-Path (Join-Path $script:root 'in-progress') ($Row.Key+$suffix)
        if (Test-Path -LiteralPath $partial) {Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue}
    }
}
function Pull-Model([string]$Name) {
    # API streams progress. Cancel if disk falls below reserve; downloaded blobs are not deleted.
    $cts=[Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds([math]::Max(1,[math]::Min(3600,($script:Deadline-[datetime]::UtcNow).TotalSeconds))))
    $req=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post,"$base/api/pull")
    $req.Content=[Net.Http.StringContent]::new((@{model=$Name;stream=$true}|ConvertTo-Json -Compress),[Text.Encoding]::UTF8,'application/json')
    $response=$null;$reader=$null;$done=$false;$lastCheck=[datetime]::MinValue
    try {
        $task=$client.SendAsync($req,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$cts.Token)
        while (!$task.IsCompleted) { $cts.Token.ThrowIfCancellationRequested();Assert-Time;Start-Sleep -Milliseconds 250 }
        $response=$task.GetAwaiter().GetResult();$null=$response.EnsureSuccessStatusCode()
        $reader=[IO.StreamReader]::new($response.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult())
        while ($true) {
            $task=$reader.ReadLineAsync($cts.Token).AsTask()
            while (!$task.IsCompleted) {
                $cts.Token.ThrowIfCancellationRequested();Assert-Time
                if (([datetime]::UtcNow-$lastCheck).TotalSeconds -ge 2) {
                    $lastCheck=[datetime]::UtcNow
                    if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) { throw 'DISK_LIMIT: download interrupted at disk reserve.' }
                    if ((Get-FreeRamGiB) -lt $AbortFreeRamGiB) { $script:peakPressure=$true;throw 'RAM_HARD: insufficient RAM during download.' }
                }
                Start-Sleep -Milliseconds 250
            }
            $line=$task.GetAwaiter().GetResult();if ($null -eq $line) { break };if (!$line.Trim()) { continue }
            $part=$line|ConvertFrom-Json
            if ($part.error) { throw [string]$part.error }
            if (([datetime]::UtcNow-$lastCheck).TotalSeconds -ge 2) {
                $lastCheck=[datetime]::UtcNow
                if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) { throw 'DISK_LIMIT: download interrupted at disk reserve.' }
                if ((Get-FreeRamGiB) -lt $AbortFreeRamGiB) { $script:peakPressure=$true;throw 'RAM_HARD: insufficient RAM during download.' }
            }
            $pct=if ($part.total -gt 0) {[math]::Min(100,[int](100*$part.completed/$part.total))} else {-1}
            Write-Progress -Id 3 -Activity "Downloading $Name" -Status ([string]$part.status) -PercentComplete $pct
            if ($part.status -eq 'success') {$done=$true;break}
        }
        if (!$done) {throw 'Download stream ended without success.'}
        if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) {throw 'DISK_LIMIT: disk reserve reached after download.'}
    } finally {
        Write-Progress -Id 3 -Activity "Downloading $Name" -Completed
        $cts.Cancel();if ($reader) {$reader.Dispose()};if ($response) {$response.Dispose()};$req.Dispose();$cts.Dispose()
    }
}

function Invoke-Stream([string]$Prompt, [hashtable]$Options, [string]$Label) {
    $payload = @{ model = $script:Model; prompt = $Prompt; stream = [bool]$Prompt; keep_alive = '5m'; options = $Options }
    if ($script:thinkSupported) { $payload.think = $script:thinkingMode }
    $body = $payload | ConvertTo-Json -Depth 10 -Compress
    $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds([math]::Max(1,[math]::Min($TimeoutSeconds,($script:Deadline - [datetime]::UtcNow).TotalSeconds))))
    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "$base/api/generate")
    $req.Content = [System.Net.Http.StringContent]::new($body, [System.Text.Encoding]::UTF8, 'application/json')
    $resp = $null; $reader = $null; $last = $null; $first = $null; $firstText = $null
    $answer = [System.Text.StringBuilder]::new(); $chunks = 0; $thinking = $false; $chars = 0; $lastUpdate = -10.0
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        Write-Host "    $Label - waiting for first token..." -ForegroundColor DarkCyan
        $headerTask = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token)
        while (!$headerTask.IsCompleted) {
            $cts.Token.ThrowIfCancellationRequested(); Measure-Ram -Guard; Assert-Time
            if ($watch.Elapsed.TotalSeconds - $lastUpdate -ge 2) {
                Write-Progress -Id 2 -Activity $Label -Status ('{0:N1}s | waiting for server response' -f $watch.Elapsed.TotalSeconds)
                $lastUpdate = $watch.Elapsed.TotalSeconds
            }
            Start-Sleep -Milliseconds 100
        }
        $resp = $headerTask.GetAwaiter().GetResult()
        if (!$resp.IsSuccessStatusCode) {
            $message = $resp.Content.ReadAsStringAsync($cts.Token).GetAwaiter().GetResult()
            throw "HTTP $([int]$resp.StatusCode): $message"
        }
        $reader = [System.IO.StreamReader]::new($resp.Content.ReadAsStreamAsync($cts.Token).GetAwaiter().GetResult())
        while ($true) {
            # PowerShell 7.0/.NET Core 3.1 compatibility: use the parameterless
            # ReadLineAsync and poll, so the timeout also covers silent streams.
            $task = $reader.ReadLineAsync($cts.Token).AsTask()
            while (!$task.IsCompleted) {
                $cts.Token.ThrowIfCancellationRequested(); Measure-Ram -Guard; Assert-Time
                if ($watch.Elapsed.TotalSeconds - $lastUpdate -ge 2) {
                    Write-Progress -Id 2 -Activity $Label -Status ('{0:N1}s | {1} text chunks received' -f $watch.Elapsed.TotalSeconds, $chunks)
                    $lastUpdate = $watch.Elapsed.TotalSeconds
                }
                Start-Sleep -Milliseconds 100
            }
            $line = $task.GetAwaiter().GetResult()
            if ($null -eq $line) { break }
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $part = $line | ConvertFrom-Json
            if ($part.error) { throw [string]$part.error }
            if ($part.thinking) { $thinking = $true; if ($null -eq $first) { $first = $watch.Elapsed.TotalSeconds } }
            if ($part.response) {
                if ($null -eq $first) { $first = $watch.Elapsed.TotalSeconds }
                if ($null -eq $firstText) { $firstText = $watch.Elapsed.TotalSeconds }
                $chunks++; $chars += ([string]$part.response).Length; $null = $answer.Append([string]$part.response)
            }
            if ($watch.Elapsed.TotalSeconds - $lastUpdate -ge 1) {
                Write-Progress -Id 2 -Activity $Label -Status ('{0:N1}s | {1} text chunks received' -f $watch.Elapsed.TotalSeconds, $chunks)
                $lastUpdate = $watch.Elapsed.TotalSeconds
            }
            if ($part.done -eq $true) { $last = $part; break }
            $cts.Token.ThrowIfCancellationRequested(); Measure-Ram -Guard; Assert-Time
        }
        $watch.Stop()
        Measure-Ram -Force -Guard; Assert-Time
        if ($null -eq $last) { throw 'Stream ended without final metrics.' }
        [pscustomobject]@{ Metrics = $last; WallSec = $watch.Elapsed.TotalSeconds; FirstSec = $first; FirstTextSec = $firstText; Thinking = $thinking; TextChars = $chars; Answer = $answer.ToString() }
    }
    finally {
        Write-Progress -Id 2 -Activity $Label -Completed
        $cts.Cancel()
        if ($reader) { $reader.Dispose() }
        if ($resp) { $resp.Dispose() }
        $req.Dispose(); $cts.Dispose()
    }
}

# Synthetic, versioned fixtures: none of the user's actual files are read.
# The rubric is intentionally transparent: matching terms is not proof of correctness.
$script:cases = @(
    [pscustomobject]@{Id='java-concurrency';Technology='Java';Prompt=@'
Review and minimally fix this file for Java 25. Preserve input order, propagate task failures, and ensure executor shutdown, including on exception. Return a corrected method and tests.
--- src/main/java/example/Batch.java ---
import java.util.*;
import java.util.concurrent.*;
class Batch {
  List<String> fetch(List<Callable<String>> jobs) throws Exception {
    var pool = Executors.newVirtualThreadPerTaskExecutor();
    var values = new ArrayList<String>();
    for (var job : jobs) pool.submit(() -> { values.add(job.call()); return null; });
    return values;
  }
}
'@;Checks=@('(?i)try\s*\(|finally|close\(','(?i)Future|invokeAll','(?i)\.get\(','(?i)Executors\.newVirtualThreadPerTaskExecutor','(?i)order|ordered|input order','(?i)exception|failure');Output=768},
    [pscustomobject]@{Id='spring-jwt';Technology='Java/Spring Security';Prompt=@'
Review this Spring Boot resource server configuration. Only /health must be public; other endpoints must require a verified JWT. The issuer is https://issuer.example/realms/demo. Preserve stateless API behavior and map roles from JWT safely. Provide the corrected relevant configuration and two tests. Do not invent dependencies.
--- SecurityConfig.java ---
@Bean SecurityFilterChain api(HttpSecurity http) throws Exception {
 return http.authorizeHttpRequests(a -> a.anyRequest().permitAll())
   .oauth2ResourceServer(o -> o.jwt(Customizer.withDefaults())).build();
}
--- application.yml ---
spring:
  security:
    oauth2:
      resourceserver:
        jwt:
          issuer-uri: http://localhost/realms/wrong
'@;Checks=@('(?i)requestMatchers\s*\([^)]*/health','(?i)anyRequest\(\)\.authenticated','(?i)https://issuer\.example/realms/demo','(?i)STATELESS','(?i)JwtAuthenticationConverter|JwtGrantedAuthoritiesConverter','(?i)401|unauthenticated');Output=1024},
    [pscustomobject]@{Id='javascript-promise';Technology='JavaScript';Prompt=@'
Review two modules. Rewrite loadUsers so it returns input-order users, rejects failed requests, and handles HTTP errors. No extra dependencies. Include tests for order and failed HTTP status.
--- api.js ---
export async function getUser(id) {
 const r = await fetch(`/users/${id}`);
 return r.json();
}
--- service.js ---
import { getUser } from './api.js';
export async function loadUsers(ids) {
 const result = [];
 ids.forEach(async id => result.push(await getUser(id)));
 return result;
}
'@;Checks=@('Promise\.all','(?i)\.map\s*\(','(?i)\.ok','(?i)throw|reject','(?i)order','(?i)status');Output=768},
    [pscustomobject]@{Id='typescript-task';Technology='TypeScript/Azure DevOps Tasks';Prompt=@'
Review this Node 24 Azure Pipelines custom task. Input reportPath is required. Parse JSON, validate that count is a nonnegative integer, set VULNERABILITY_FOUND as an output variable and fail the task on errors. Do not swallow errors or change the task name. Provide a corrected implementation and test plan.
--- task.ts ---
import * as tl from "azure-pipelines-task-lib/task";
import * as fs from "node:fs";
async function run() {
 try {
   const report = JSON.parse(fs.readFileSync(tl.getInput("reportPath")!, "utf8"));
   tl.setVariable("VULNERABILITY_FOUND", String(report.count));
 } catch(e) { console.log(e); }
}
run();
--- task.json ---
{"name":"VulnerabilityReports","execution":{"Node24":{"target":"task.js"}}}
'@;Checks=@('(?i)getInput\s*\([^)]*true','(?i)Number\.isInteger|Number\.isSafeInteger','(?i)count\s*<\s*0|count\s*>=\s*0','(?i)VULNERABILITY_FOUND','(?i)setVariable\s*\([\s\S]{0,250}false\s*,\s*true','(?i)setResult\s*\(\s*(tl\.)?TaskResult\.Failed');Output=1024},
    [pscustomobject]@{Id='gradle-groovy';Technology='Gradle/Groovy';Prompt=@'
Review this Gradle plugin for configuration cache compatibility. Replace eager registration and execution-time project access with a typed task with declared inputs and outputs, lazy providers, and a TaskAction. Provide code and a Gradle TestKit validation plan. Do not require internet or external plugins.
--- ExamplePlugin.groovy ---
class ExamplePlugin implements Plugin<Project> {
 void apply(Project project) {
   project.tasks.create('audit') {
     doLast { new File(project.buildDir, 'audit.txt').text = project.version.toString() }
   }
 }
}
'@;Checks=@('(?i)tasks\.register','(?i)@Input\b','(?i)@OutputFile','(?i)RegularFileProperty','(?i)@TaskAction','(?i)configuration-cache|configuration cache');Output=1024},
    [pscustomobject]@{Id='gradle-kotlin';Technology='Gradle/Kotlin DSL';Prompt=@'
Review this build.gradle.kts. The project must use a Java 25 toolchain, configure tests lazily, preserve configuration cache, and avoid eagerly resolving the runtime classpath. Return a minimal corrected build snippet with explanation and validation commands.
--- build.gradle.kts ---
plugins { java }
java { sourceCompatibility = JavaVersion.VERSION_17 }
val jars = configurations.runtimeClasspath.get().resolve()
tasks.getByName<Test>("test") { useJUnitPlatform() }
tasks.register("showJars") { doLast { println(jars) } }
'@;Checks=@('(?i)toolchain','(?i)JavaLanguageVersion\.of\(25\)','(?i)tasks\.named|withType.*configureEach','(?i)useJUnitPlatform','(?i)@Classpath|ConfigurableFileCollection|inputs\.files','(?i)configuration-cache|configuration cache');Output=896},
    [pscustomobject]@{Id='azure-yaml';Technology='Azure Pipelines YAML';Prompt=@'
Review this pipeline. Scan must emit a named step output flag. In the Deploy stage the gate must run only when the output is false and the Scan stage succeeded. Preserve stage/job names. Return corrected YAML and explain output syntax.
--- azure-pipelines.yml ---
stages:
- stage: Scan
  jobs:
  - job: Security
    steps:
    - pwsh: Write-Host "##vso[task.setvariable variable=VULNERABILITY_GATE_FAILED]false"
      name: Gate
- stage: Deploy
  dependsOn: Scan
  condition: eq(variables.VULNERABILITY_GATE_FAILED, 'false')
  jobs:
  - job: DeployApp
    steps:
    - script: echo deploy
'@;Checks=@('(?i)isOutput=true','(?i)name:\s*Gate','(?i)dependencies\.Scan\.outputs','(?i)Security\.Gate\.VULNERABILITY_GATE_FAILED','(?i)succeeded\(\)|dependencies\.Scan\.result','(?i)false');Output=768},
    [pscustomobject]@{Id='powershell';Technology='PowerShell 7';Prompt=@'
Review the following script. Fix directory resolution, handle native CLI failure, process paths containing spaces, and avoid writing partial reports. Return the full corrected PowerShell script plus a short validation plan. No extra modules.
--- Collect.ps1 ---
$ErrorActionPreference = 'Stop'
$out = 'security-reports'
mkdir $out
foreach ($f in Get-ChildItem -File *.json) {
  trivy convert --format json $f.Name > "$out/$($f.Name)"
  Write-Host "Success $f"
}
'@;Checks=@('\$PSScriptRoot','(?i)Join-Path','(?i)\$LASTEXITCODE','(?i)\.FullName','(?i)temp|\.tmp','(?i)Move-Item|\[IO\.File\]::Move');Output=1024},
    [pscustomobject]@{Id='bash';Technology='Bash';Prompt=@'
Review this Bash script. Make it robust with spaces and glob characters in filenames, handle failed native commands, clean up temporary output, and publish results only after success. Preserve output directory and do not use eval.
--- scan.sh ---
#!/usr/bin/env bash
mkdir -p reports
for file in $(find input -name '*.json'); do
  jq '.' $file > reports/$(basename $file)
done
'@;Checks=@('(?i)print0|globstar|readarray','(?i)read\s+[^\n]*-d|mapfile|readarray|globstar','(?i)"\$file"|"\$\{file\}"','(?i)mktemp','(?i)trap|rm\s+-f','(?i)\bmv\b');Output=768},
    [pscustomobject]@{Id='docker';Technology='Docker';Prompt=@'
Review this Dockerfile for a Java service. The build uses a Gradle wrapper, and the runtime needs only the produced jar. Fix root execution and inefficient layers, keep build and runtime separate, and avoid copying credentials into the image. Provide a Dockerfile and suggested .dockerignore entries. Do not invent exact image digests.
--- Dockerfile ---
FROM eclipse-temurin:25-jdk
WORKDIR /app
COPY . .
RUN ./gradlew bootJar
CMD ["java","-jar","build/libs/app.jar"]
--- .dockerignore ---
.git
'@;Checks=@('(?i)FROM[^\n]+AS\s+\w+','(?i)FROM[^\n]+jre','(?i)COPY\s+--from=','(?i)\bUSER\s+\w+','(?i)gradlew','(?i)\.env|credentials|secret');Output=896},
    [pscustomobject]@{Id='kubernetes';Technology='Kubernetes';Prompt=@'
Review these two files. The Service must target the Deployment's pods, only Ready pods should receive traffic, and the application listens on 8080. Preserve names. Return minimal corrected YAML snippets and diagnostic commands.
--- deployment.yaml ---
apiVersion: apps/v1
kind: Deployment
metadata: {name: api}
spec:
  replicas: 2
  selector: {matchLabels: {app: api}}
  template:
    metadata: {labels: {app: api}}
    spec:
      containers:
      - name: api
        image: example/api:1
        ports: [{containerPort: 8080}]
--- service.yaml ---
apiVersion: v1
kind: Service
metadata: {name: api}
spec:
  selector: {app: wrong}
  ports: [{port: 80, targetPort: 80}]
'@;Checks=@('(?i)app:\s*api','(?i)targetPort:\s*8080','(?i)readinessProbe','(?i)httpGet|tcpSocket','(?i)kubectl','(?i)endpoints|endpointslice');Output=896},
    [pscustomobject]@{Id='security-dedup';Technology='DevSecOps/TypeScript';Prompt=@'
Review the multi-file vulnerability merge. Deduplicate across scanners using canonical aliases, component identity and installed version; do not collapse distinct packages with the same CVE. Keep highest severity and any available fixed version. Return corrected TypeScript logic and tests. Do not require network access.
--- trivy.json ---
[{"id":"CVE-2025-1000","pkg":"lib-a","installed":"1.0","severity":"HIGH","fixed":"1.1"}]
--- grype.json ---
[{"id":"GHSA-aaaa-bbbb-cccc","aliases":["CVE-2025-1000"],"pkg":"lib-a","installed":"1.0","severity":"MEDIUM"},{"id":"CVE-2025-1000","pkg":"lib-b","installed":"2.0","severity":"LOW"}]
--- merge.ts ---
export function merge(items: any[]) { return [...new Map(items.map(x => [x.id, x])).values()]; }
'@;Checks=@('(?i)aliases|canonical','(?i)\b(pkg|package)\b','(?i)installed','(?i)severity','(?i)fixed','(?i)lib-b|distinct package|different package');Output=1024},
    [pscustomobject]@{Id='github-actions';Technology='GitHub Actions/OIDC';Prompt=@'
Review this workflow for least-privilege Azure authentication via GitHub Actions OIDC. Restrict the deployment to main, do not use a client secret, preserve manual workflow dispatch, and use an environment for the production deployment. Return corrected relevant YAML and list the external identity prerequisites. Do not use personal access tokens.
--- .github/workflows/deploy.yml ---
name: Deploy
on: [push, workflow_dispatch]
permissions: write-all
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
    - uses: actions/checkout@v4
    - uses: azure/login@v2
      with:
        creds: ${{ secrets.AZURE_CREDENTIALS }}
    - run: az account show
'@;Checks=@('(?i)id-token:\s*write','(?i)contents:\s*read','(?i)refs/heads/main|branches:\s*\[main\]','(?i)environment:\s*production','(?i)client-id','(?i)federated|federation');Output=896},
    [pscustomobject]@{Id='repository-contract';Technology='Multi-file/Java/TypeScript/PowerShell';Prompt=@'
Review this synthetic repository as a single change. The canonical field is count; it must remain a nonnegative integer, with invalid input rejected. The task must emit VULNERABILITY_FOUND as an output variable. Keep existing public names and avoid breaking other consumers. Identify all affected files and propose consistent minimal edits and integration tests. The final report must contain a JSON number, not a string.
--- producer/src/main/java/demo/Report.java ---
package demo;
public record Report(String count) {}
--- producer/src/main/java/demo/ReportService.java ---
package demo;
public class ReportService { public Report build(int n) { return new Report(String.valueOf(n)); } }
--- task/src/reports.ts ---
import * as tl from 'azure-pipelines-task-lib/task';
export function publish(report: { total: number }) {
  tl.setVariable('VULNERABILITY_FOUND', String(report.total));
}
--- scripts/verify.ps1 ---
$r = Get-Content $Path -Raw | ConvertFrom-Json
if ($r.total -lt 0) { throw 'Invalid report' }
--- fixtures/report.json ---
{"count":"2"}
'@;Checks=@('(?i)record\s+Report\s*\(\s*int\s+count','(?i)new Report\s*\(\s*n\s*\)','(?i)Number\.isInteger|Number\.isSafeInteger','(?i)\$r\.count','(?i)setVariable\s*\([\s\S]{0,250}false\s*,\s*true','(?i)"count"\s*:\s*2|count.*number');Output=1024}
)
function Get-QualityResult($Case,[string]$Answer) {
    $matchedPatterns=[System.Collections.Generic.List[string]]::new();$missing=[System.Collections.Generic.List[string]]::new()
    foreach ($check in $Case.Checks) { if ($Answer -match $check) {$matchedPatterns.Add($check)} else {$missing.Add($check)} }
    # Pure lexical evidence. A model may mention the right terms in incorrect code.
    $formatOk=$false;$patch='';$parseErrors=$null
    $candidate=$Answer.Trim() -replace '^```(?:json)?\s*','' -replace '\s*```$',''
    try {
        $j=$candidate|ConvertFrom-Json -ErrorAction Stop
        $formatOk=($null -ne $j.issues -and $j.patch -is [string] -and $j.patch.Length -gt 0 -and $null -ne $j.tests)
        if ($formatOk) { $patch=$j.patch }
    } catch { }
    if ($Case.Id -eq 'powershell' -and $patch) {
        $tokens=$null;$errors=$null
        $null=[System.Management.Automation.Language.Parser]::ParseInput($patch,[ref]$tokens,[ref]$errors)
        $parseErrors=@($errors).Count
    }
    [pscustomobject]@{Matched=$matchedPatterns.Count;Total=$Case.Checks.Count;EvidencePct=[math]::Round(100*$matchedPatterns.Count/$Case.Checks.Count,1);MatchedPatterns=$matchedPatterns.ToArray();MissingPatterns=$missing.ToArray();JsonFormatOk=$formatOk;PowerShellParseErrors=$parseErrors}
}
function New-PerfPrompt([int]$Target,[string]$Nonce,[switch]$Retrieval) {
    # Estimated input sizes, not tokenizer-exact. Include realistic, unique file blocks.
    $sb=[Text.StringBuilder]::new()
    $null=$sb.AppendLine("Benchmark reference $Nonce. This is a synthetic repository; ignore the reference.")
    if ($Retrieval) { $null=$sb.AppendLine('--- config/repository-policy.yml ---');$policy=(Get-Hash "$Nonce|policy").Substring(0,12);$null=$sb.AppendLine("policyCode: POLICY-$policy") }
    $count=[math]::Max(1,[int][math]::Floor(($Target-150)/115))
    for ($i=0;$i -lt $count;$i++) {
        $null=$sb.AppendLine("--- src/main/java/example/service/Service$i.java ---")
        $null=$sb.AppendLine("package example.service; public class Service$i { private final String tenant = `"tenant-$i`"; public String normalize(String value) { if(value == null) throw new IllegalArgumentException(`"missing value`"); return value.trim().toLowerCase(java.util.Locale.ROOT); } }")
        $null=$sb.AppendLine("--- pipelines/module-$i.yml ---`nsteps:`n- script: echo module-$i`n  displayName: Validate module $i")
    }
    if ($Retrieval) {
        $last=(Get-Hash "$Nonce|last").Substring(0,12);$null=$sb.AppendLine("--- config/last-module.yml ---`nlastCode: LAST-$last")
        $null=$sb.AppendLine('Return exactly the policyCode and lastCode from the repository, separated by one space. No explanation.')
    } else {
        $null=$sb.AppendLine('Review the repository for maintainability, security, portability, and testing. Write a detailed numbered refactoring plan with at least 25 actionable items, including Java, Spring, Gradle, YAML, TypeScript, PowerShell and Bash. Do not stop early.')
    }
    $sb.ToString()
}
function Reset-Metrics {
    $script:minimumRam=[double]::PositiveInfinity;$script:lastRamCheck=[datetime]::MinValue;$script:lastPerfCheck=[datetime]::MinValue
    $script:cpuSamples.Clear();$script:pageSamples.Clear();$script:peakPressure=$false
}
function Test-Run([string]$Phase,[int]$Gpu,[int]$Thread,[int]$Ctx,[string]$Variant,[object[]]$Jobs,[bool]$Think=$false,[int]$Batch=0) {
    Assert-Time
    $meta=$script:metadata[$script:Model]
    $key=Get-RecordKey $Phase $script:Model $meta.Digest $Gpu $Thread $Ctx $Variant
    if ($script:recordKeys.ContainsKey($key)) { return $script:recordKeys[$key] }
    # Per-configuration records are authoritative; temporary progress files are diagnostic only.
    Reset-Metrics
    $script:thinkingMode=$Think
    $script:batch=$Batch
    $script:thinkSupported=$meta.Thinking
    $samples=[System.Collections.Generic.List[object]]::new()
    $status='OK';$err='';$loadSec=$null;$placement=$null;$actualCtx=$null;$sizeGiB=$null;$gpuGiB=$null;$before=$null;$loadedFree=$null;$cleanupFailed=$false
    Log "$Phase | $script:Model | GPU=$Gpu | threads=$Thread | context=$Ctx | $Variant" Cyan
    try {
        if ((Get-DiskFreeGiB $script:root) -lt 5) {throw 'DISK_LIMIT: report volume below 5 GiB.'}
        if ((Get-DiskFreeGiB $ModelsDirectory) -lt $ReserveDiskGiB) {throw 'DISK_LIMIT: model volume below reserve.'}
        if (@(Get-Running).Count) {throw 'CONCURRENT: another model is loaded; close other chats.'}
        $before=Get-FreeRamGiB
        # Weight-based preflight is deliberately conservative on an integrated GPU.
        if ($before -lt ($MinFreeRamGiB + 0.75*$meta.WeightGiB)) {throw "RAM_PREFLIGHT: $before GiB available; estimated weights $($meta.WeightGiB) GiB."}
        Measure-Ram -Force -Guard
        $script:ownsModel=$true
        $opts=Get-Options $Gpu $Thread $Ctx 64
        $loadWatch=[Diagnostics.Stopwatch]::StartNew()
        $null=Invoke-Stream '' $opts 'Load model'
        $loadSec=$loadWatch.Elapsed.TotalSeconds
        $loaded=@(Get-Running|Where-Object name -eq $script:Model)
        if ($loaded.Count -ne 1) {throw 'Runtime model not found in /api/ps.'}
        $m=$loaded[0];$actualCtx=$m.context_length
        if ($null -eq $actualCtx -or [int]$actualCtx -ne $Ctx) {throw "Context mismatch: requested $Ctx, actual $actualCtx."}
        if ($m.size -le 0 -or $null -eq $m.size_vram) {throw 'Missing runtime placement metrics.'}
        $sizeGiB=[math]::Round([double]$m.size/1GB,3);$gpuGiB=[math]::Round([double]$m.size_vram/1GB,3)
        $placement=[math]::Round(100*[double]$m.size_vram/[double]$m.size,1)
        if ($Gpu -eq 0 -and $placement -gt 0) {throw 'CPU-only request not respected.'}
        if ($Gpu -gt 0 -and $placement -eq 0) {throw 'Requested GPU layers but no GPU placement.'}
        $loadedFree=Get-FreeRamGiB;Measure-Ram -Force -Guard
        if ($loadedFree -lt $MinFreeRamGiB) {throw "RAM_RESERVE: $loadedFree GiB after load."}
        Log ('  Loaded in {0:N1}s | GPU {1:N1}% | RAM free {2:N2} GiB | model {3:N2} GiB' -f $loadSec,$placement,$loadedFree,$sizeGiB) Green
        $jobIndex=0
        foreach ($job in $Jobs) {
            Assert-Time;$jobIndex++
            $nonce=$key.Substring(0,10)+"-$jobIndex"
            $prompt=if ($job.Kind -eq 'Quality') {"Benchmark reference $nonce. Ignore this reference. Return only a JSON object with fields issues (array of strings), patch (string with code), tests (array of strings). Be concise and correct.`n"+$job.Case.Prompt} else {New-PerfPrompt $job.Target $nonce -Retrieval:($job.Kind -eq 'Retrieval')}
            $opts=Get-Options $Gpu $Thread $Ctx $job.Output
            $r=Invoke-Stream $prompt $opts "$($job.Id) $jobIndex/$($Jobs.Count)"
            $a=$r.Metrics
            $current=@(Get-Running|Where-Object name -eq $script:Model)
            if ($current.Count -ne 1 -or $current[0].size -ne $m.size -or $current[0].size_vram -ne $m.size_vram -or $current[0].context_length -ne $actualCtx) {throw 'Runtime allocation changed during inference.'}
            $pr=Get-Rate $a.prompt_eval_count $a.prompt_eval_duration
            $gr=Get-Rate $a.eval_count $a.eval_duration
            $evidence=$null;$retrieval=$null;$score=$null
            $valid=($r.TextChars -gt 0 -and $null -ne $r.FirstTextSec -and $gr -gt 0 -and ($Think -or !$r.Thinking))
            if ($job.Kind -eq 'Performance') {
                $valid=($valid -and $pr -gt 0 -and $a.eval_count -ge [math]::Ceiling(0.75*$job.Output))
                if ($valid) {$score=512/$pr+256/$gr}
            } elseif ($job.Kind -eq 'Quality') {
                $evidence=Get-QualityResult $job.Case $r.Answer
            } elseif ($job.Kind -eq 'Retrieval') {
                $policy=(Get-Hash "$nonce|policy").Substring(0,12);$last=(Get-Hash "$nonce|last").Substring(0,12)
                $retrieval=($r.Answer.Trim() -ceq "POLICY-$policy LAST-$last")
            }
            # Report raw counts; do not assume cached-token semantics across Ollama versions.
            $sample=[pscustomobject][ordered]@{Id=$job.Id;Kind=$job.Kind;Technology=$job.Case.Technology;TargetInput=$job.Target;RequestedOutput=$job.Output;Valid=$valid;PromptTokens=$a.prompt_eval_count;CachedPromptTokens=$a.prompt_eval_cached_count;OutputTokens=$a.eval_count;PromptTokSec=[math]::Round($pr,3);GenerationTokSec=[math]::Round($gr,3);WallSec=[math]::Round($r.WallSec,3);FirstTextSec=$r.FirstTextSec;FirstAnySec=$r.FirstSec;ApiLoadSec=[math]::Round($a.load_duration/1e9,3);DoneReason=$a.done_reason;ThinkingRequested=$Think;ThinkingObserved=$r.Thinking;TruncatedOutput=($a.done_reason -eq 'length');NormalizedSec=$score;MinFreeRamGiB=$script:minimumRam;Quality=$evidence;RetrievalExact=$retrieval;Prompt=$prompt;Answer=$r.Answer}
            $samples.Add($sample)
            # Save after every sample, even if the configuration later fails.
            Save-Json @($samples.ToArray()) (Join-Path (Join-Path $script:root 'in-progress') "$key.json")
            Log ('  {0}: input {1} tokens @ {2:N1} t/s | output {3} @ {4:N2} t/s | first {5:N2}s | RAM min {6:N2} GiB' -f $job.Id,$a.prompt_eval_count,$pr,$a.eval_count,$gr,$r.FirstTextSec,$script:minimumRam) $(if ($valid) {'Green'} else {'Yellow'})
            if ($script:minimumRam -lt $MinFreeRamGiB) {throw "RAM_RESERVE: sampled minimum $script:minimumRam GiB."}
            if ($job.Kind -eq 'Performance' -and !$valid) {$status='INVALID';$err='Insufficient output or missing metrics for speed comparison.'}
        }
    } catch {
        $err=$_.Exception.Message
        $status=if ($script:peakPressure) {'RAM_HARD'} elseif ($err -match '^RAM_') {'RAM_LIMIT'} elseif ($err -match '^DISK_LIMIT') {'DISK_LIMIT'} elseif ($err -match '^CONCURRENT') {'CONCURRENT'} elseif ($err -match '^TIME_BUDGET' -or [datetime]::UtcNow -ge $script:Deadline) {'TIME_BUDGET'} else {'ERROR'}
        Log "  $status : $err" Yellow
    } finally {
        if ($script:ownsModel) {
            try {Clear-Model;$script:ownsModel=$false} catch {$cleanupFailed=$true;$err+=' Cleanup: '+$_.Exception.Message;Log $err Red}
        }
    }
    # A transient critical-memory event is recoverable only after confirmed unload and RAM recovery.
    if ($status -eq 'RAM_HARD' -and !$cleanupFailed -and !$script:ownsModel) {
        try {
            $recoveryDeadline=[datetime]::UtcNow.AddSeconds(30)
            do {
                Assert-Time
                $available=Get-FreeRamGiB
                if ($available -ge $MinFreeRamGiB) {
                    $status='RAM_LIMIT';$err+=' RAM recovered after unload; configuration rejected.'
                    Log "  RAM recovered to $available GiB; continuing with other configurations." Yellow
                    break
                }
                Start-Sleep -Seconds 2
            } while ([datetime]::UtcNow -lt $recoveryDeadline)
        } catch {Log "  RAM recovery check failed: $($_.Exception.Message)" Yellow}
    }
    $perf=@($samples|Where-Object {$_.Kind -eq 'Performance' -and $_.Valid})
    $quality=@($samples|Where-Object Kind -eq 'Quality')
    $retrievals=@($samples|Where-Object Kind -eq 'Retrieval')
    $row=[pscustomobject][ordered]@{Key=$key;Model=$script:Model;Digest=$meta.Digest;Phase=$Phase;Variant=$Variant;GpuLayers=$Gpu;Threads=$Thread;Batch=$Batch;Context=$Ctx;ActualContext=$actualCtx;GpuPct=$placement;ModelGiB=$sizeGiB;GpuGiB=$gpuGiB;BeforeRamGiB=$before;LoadedFreeRamGiB=$loadedFree;MinFreeRamGiB=$(if (![double]::IsInfinity($script:minimumRam)) {$script:minimumRam});CpuAveragePct=$(if ($script:cpuSamples.Count) {[math]::Round(($script:cpuSamples|Measure-Object -Average).Average,2)});CpuPeakPct=$(if ($script:cpuSamples.Count) {($script:cpuSamples|Measure-Object -Maximum).Maximum});PagesInputPerSecPeak=$(if ($script:pageSamples.Count) {($script:pageSamples|Measure-Object -Maximum).Maximum});LoadSec=$loadSec;ScoreSec=$(if ($status -eq 'OK' -and $perf.Count) {Get-Median $perf.NormalizedSec});GenerationTokSec=$(if ($perf.Count) {Get-Median $perf.GenerationTokSec});PromptTokSec=$(if ($perf.Count) {Get-Median $perf.PromptTokSec});QualityEvidencePct=$(if ($quality.Count) {($quality|ForEach-Object {$_.Quality.EvidencePct}|Measure-Object -Average).Average});QualityCases=$quality.Count;RetrievalPassed=@($retrievals|Where-Object RetrievalExact).Count;RetrievalTotal=$retrievals.Count;Status=$status;Error=$err;Samples=@($samples.ToArray())}
    # Completed failed configurations are retained as failures; interrupted configurations are retried on resume.
    if ($status -notin @('TIME_BUDGET','RAM_HARD','CONCURRENT','DISK_LIMIT') -and !$cleanupFailed) {Save-Record $row}
    else {Save-Json $row (Join-Path (Join-Path $script:root 'in-progress') "$key-result.json")}
    if ($cleanupFailed) {throw 'CLEANUP: unable to unload model safely; benchmark stopped.'}
    if ($status -in @('RAM_HARD','TIME_BUDGET','CONCURRENT','DISK_LIMIT')) {throw "$status : $err"}
    Start-Sleep -Milliseconds 600
    $row
}

function Prepare-Model([string]$Name) {
    Assert-Time
    if ($script:metadata.ContainsKey($Name)) {return $true}
    $script:Model=$Name
    $script:peakPressure=$false
    try {
        $tags=Invoke-Api '/api/tags'
        $tag=@($tags.models|Where-Object name -eq $Name)|Select-Object -First 1
        if (!$tag) {
            $est=[double]$script:models[$Name]
            $free=Get-FreeRamGiB
            if ($free -lt ($MinFreeRamGiB+0.75*$est)) {throw "RAM_PREFLIGHT: $free GiB free; estimated download $est GiB. Model not downloaded."}
            $disk=Get-DiskFreeGiB $ModelsDirectory
            if ($disk -lt ($ReserveDiskGiB+$est+1) -or ($Name -notin @($script:state.ChargedDownloads) -and ([double]$script:state.DownloadBudgetUsed+$est) -gt $DownloadBudgetGiB)) {throw "DOWNLOAD_SKIPPED: disk $disk GiB, estimate $est GiB, budget used $($script:state.DownloadBudgetUsed) GiB."}
            # Charge the estimate once per candidate; failed or interrupted downloads may retain blobs.
            if ($Name -notin @($script:state.ChargedDownloads)) {
                $script:state.DownloadBudgetUsed=[double]$script:state.DownloadBudgetUsed+$est
                $script:state.ChargedDownloads=@($script:state.ChargedDownloads)+$Name
                Save-Json $script:state (Join-Path $script:root 'state.json')
            }
            Log "Downloading $Name (conservative estimate $est GiB)" Yellow
            Pull-Model $Name
            $tag=@((Invoke-Api '/api/tags').models|Where-Object name -eq $Name)|Select-Object -First 1
        }
        if (!$tag -or !$tag.digest -or !$tag.size) {throw 'Missing local model metadata after pull.'}
        $weight=[math]::Round([double]$tag.size/1GB,3)
        $free=Get-FreeRamGiB
        if ($free -lt ($MinFreeRamGiB+0.75*$weight)) {throw "RAM_PREFLIGHT: $free GiB available for $weight GiB weights."}
        $show=Invoke-Api '/api/show' @{model=$Name}
        $arch=$show.model_info.'general.architecture'
        $blocks=if ($arch) {$show.model_info."$arch.block_count"}
        if (!$blocks) {$blocks=@($show.model_info.PSObject.Properties|Where-Object Name -like '*.block_count'|ForEach-Object Value|Where-Object {$_ -is [ValueType]})|Select-Object -First 1}
        $maxCtx=if ($arch) {$show.model_info."$arch.context_length"}
        if (!$maxCtx) {$maxCtx=@($show.model_info.PSObject.Properties|Where-Object Name -like '*.context_length'|ForEach-Object Value|Where-Object {$_ -is [ValueType]})|Select-Object -First 1}
        if (!$maxCtx) {$maxCtx=8192}
        $layers=if ($blocks -gt 0) {@(-1,0)+@(foreach ($fraction in @(0.125,0.25,0.375,0.5,0.625,0.75,0.875)) {[int][math]::Round($blocks*$fraction)})} else {@(-1,0)}
        $m=[pscustomobject]@{Name=$Name;Digest=$tag.digest;WeightGiB=$weight;Details=$tag.details;Architecture=$arch;Blocks=$blocks;MaxContext=[int]$maxCtx;Thinking=('thinking' -in @($show.capabilities));Capabilities=@($show.capabilities);GpuLayers=@($layers|Select-Object -Unique)}
        $script:metadata[$Name]=$m
        Save-Json $m (Join-Path (Join-Path $script:root 'models') (($Name -replace '[^a-zA-Z0-9._-]','_')+'.json'))
        $script:modelNotes[$Name]='READY'
        Save-Json $script:modelNotes (Join-Path $script:root 'model-notes.json')
        return $true
    } catch {
        $msg=$_.Exception.Message
        $script:modelNotes[$Name]=$msg
        Save-Json $script:modelNotes (Join-Path $script:root 'model-notes.json')
        Log "$Name skipped: $msg" Yellow
        if ($script:peakPressure -or $msg -match '^TIME_BUDGET|^DISK_LIMIT|^RAM_HARD' -or [datetime]::UtcNow -ge $script:Deadline) {throw}
        return $false
    }
}
function New-Job([string]$Id,[string]$Kind,[int]$Target,[int]$Output,$Case=$null) {
    [pscustomobject]@{Id=$Id;Kind=$Kind;Target=$Target;Output=$Output;Case=$Case}
}
function Get-CurrentRows([string]$Name) {
    if ($script:metadata.ContainsKey($Name)) { $digest=$script:metadata[$Name].Digest } else { $prior=@($script:records|Where-Object Model -eq $Name|Select-Object -Last 1);if (!$prior.Count) {return};$digest=$prior[0].Digest }
    @($script:records|Where-Object {$_.Model -eq $Name -and $_.Digest -eq $digest})
}
function Get-Ranked([string]$Name,[string[]]$Phases,[int]$Ctx,[int]$Top=4) {
    $rows=@(Get-CurrentRows $Name|Where-Object {$_.Phase -in $Phases -and $_.Context -eq $Ctx -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object ScoreSec)
    # One candidate per placement/thread pair. Retests are preferred over single-screen rows if requested separately.
    @($rows|Group-Object GpuLayers,Threads|ForEach-Object {$_.Group|Sort-Object ScoreSec|Select-Object -First 1}|Sort-Object ScoreSec|Select-Object -First $Top)
}
function Get-Best([string]$Name) {
    $rows=@(Get-CurrentRows $Name|Where-Object {$_.Phase -in @('Final','Screen','Pilot','Fallback') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec})
    foreach ($ctx in @(8192,4096,2048)) {
        foreach ($phase in @('Final','Screen','Pilot','Fallback')) {
            $r=@($rows|Where-Object {$_.Context -eq $ctx -and $_.Phase -eq $phase}|Sort-Object ScoreSec)
            if ($r.Count) {return $r[0]}
        }
    }
}
function Save-Reports([switch]$Force) {
    if (!$script:root) {return}
    if (!$Force -and ([datetime]::UtcNow-$script:lastReport).TotalSeconds -lt 60) {return}
    $script:lastReport=[datetime]::UtcNow
    $rows=@($script:records.ToArray())
    $flat=@($rows|Select-Object Key,Model,Digest,Phase,Variant,GpuLayers,Threads,Batch,Context,ActualContext,GpuPct,ModelGiB,GpuGiB,BeforeRamGiB,LoadedFreeRamGiB,MinFreeRamGiB,CpuAveragePct,CpuPeakPct,PagesInputPerSecPeak,LoadSec,ScoreSec,GenerationTokSec,PromptTokSec,QualityEvidencePct,QualityCases,RetrievalPassed,RetrievalTotal,Status,Error)
    if ($flat.Count) {$flat|Export-Csv (Join-Path $script:root 'configurations.csv') -Encoding utf8BOM}
    $sampleRows=@(foreach ($r in $rows) {foreach ($s in $r.Samples) {
        [pscustomobject][ordered]@{Model=$r.Model;Digest=$r.Digest;Phase=$r.Phase;Variant=$r.Variant;GpuLayers=$r.GpuLayers;Threads=$r.Threads;Batch=$r.Batch;Context=$r.Context;ConfigurationStatus=$r.Status;Id=$s.Id;Kind=$s.Kind;Technology=$s.Technology;Valid=$s.Valid;TargetInput=$s.TargetInput;PromptTokens=$s.PromptTokens;CachedPromptTokens=$s.CachedPromptTokens;RequestedOutput=$s.RequestedOutput;OutputTokens=$s.OutputTokens;PromptTokSec=$s.PromptTokSec;GenerationTokSec=$s.GenerationTokSec;WallSec=$s.WallSec;FirstTextSec=$s.FirstTextSec;MinFreeRamGiB=$s.MinFreeRamGiB;ThinkingRequested=$s.ThinkingRequested;ThinkingObserved=$s.ThinkingObserved;DoneReason=$s.DoneReason;TruncatedOutput=$s.TruncatedOutput;EvidencePct=$s.Quality.EvidencePct;JsonFormatOk=$s.Quality.JsonFormatOk;PowerShellParseErrors=$s.Quality.PowerShellParseErrors;RetrievalExact=$s.RetrievalExact}
    }})
    if ($sampleRows.Count) {$sampleRows|Export-Csv (Join-Path $script:root 'samples.csv') -Encoding utf8BOM}
    $qualityRows=@($sampleRows|Where-Object Kind -eq 'Quality')
    if ($qualityRows.Count) {$qualityRows|Export-Csv (Join-Path $script:root 'quality.csv') -Encoding utf8BOM}
    $summary=@(foreach ($name in $script:models.Keys) {
        $current=@(Get-CurrentRows $name)
        $best=Get-Best $name
        # Only the standardized, non-thinking quality phase, not exploratory reasoning.
        $q=@(foreach ($r in $current|Where-Object {$_.Phase -eq 'Quality'}) {foreach ($s in $r.Samples|Where-Object Kind -eq 'Quality') {$s}})
        $qDistinct=@($q|Group-Object Id|ForEach-Object {$_.Group|Select-Object -Last 1})
        $validQ=@($qDistinct|Where-Object {$_.Valid -and !$_.TruncatedOutput})
        $evidence=if ($qDistinct.Count) { [math]::Round((($validQ|ForEach-Object {$_.Quality.EvidencePct}|Measure-Object -Sum).Sum / $script:cases.Count),2) }
        $note=if ($script:modelNotes.ContainsKey($name)) {$script:modelNotes[$name]} else {'Not prepared in this invocation'}
        [pscustomobject][ordered]@{Model=$name;Status=$(if ($best) {'ELIGIBLE'} else {$note});MeasuredConfigs=$current.Count;EligibleConfigs=@($current|Where-Object Status -eq 'OK').Count;BestPhase=$best.Phase;Context=$best.Context;GpuLayers=$best.GpuLayers;Threads=$best.Threads;GpuPct=$best.GpuPct;GenTokSec=$best.GenerationTokSec;PromptTokSec=$best.PromptTokSec;MinFreeRamGiB=$best.MinFreeRamGiB;ModelGiB=$best.ModelGiB;QualityCompleted=$qDistinct.Count;QualityValid=$validQ.Count;QualityExpected=$script:cases.Count;EvidenceCoveragePct=$evidence;JsonValid=@($qDistinct|Where-Object {$_.Quality.JsonFormatOk}).Count;Note=$note}
    })
    $summary|Export-Csv (Join-Path $script:root 'models-summary.csv') -Encoding utf8BOM
    Save-Json $summary (Join-Path $script:root 'models-summary.json')
    $contextRows=@(foreach ($name in $script:models.Keys) {
        $r=@(Get-CurrentRows $name|Where-Object {$_.Phase -in @('Final','Context','ContextPilot') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec -and ($_.Phase -eq 'Final' -or ($_.RetrievalTotal -gt 0 -and $_.RetrievalPassed -eq $_.RetrievalTotal))})
        foreach ($group in $r|Group-Object Context) {
            $best=$group.Group|Sort-Object @{Expression={if ($_.Phase -eq 'Context' -and $_.RetrievalTotal -gt 0 -and $_.RetrievalPassed -eq $_.RetrievalTotal) {0} elseif ($_.Phase -eq 'ContextPilot' -and $_.RetrievalTotal -gt 0 -and $_.RetrievalPassed -eq $_.RetrievalTotal) {1} elseif ($_.Phase -eq 'Final') {2} else {3}}},ScoreSec|Select-Object -First 1
            $best|Select-Object Model,Phase,Context,GpuLayers,Threads,GpuPct,GenerationTokSec,PromptTokSec,MinFreeRamGiB,ScoreSec,RetrievalPassed,RetrievalTotal
            $dir=Join-Path (Join-Path $script:root 'recommended') ($name -replace '[^a-zA-Z0-9._-]','_')
            $null=New-Item -ItemType Directory -Path $dir -Force
            $mf=@("FROM $name","PARAMETER num_ctx $($best.Context)","PARAMETER num_gpu $($best.GpuLayers)")
            if ($best.Threads -gt 0) {$mf+="PARAMETER num_thread $($best.Threads)"}
            $mf|Set-Content -LiteralPath (Join-Path $dir "Modelfile.context-$($best.Context)") -Encoding utf8
        }
    })
    if ($contextRows.Count) {$contextRows|Export-Csv (Join-Path $script:root 'best-per-context.csv') -Encoding utf8BOM}
    $batchRows=@(foreach ($name in $script:models.Keys) {
        $r=@(Get-CurrentRows $name|Where-Object {$_.Phase -eq 'Batch' -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object ScoreSec)
        if ($r.Count) {$r[0]|Select-Object Model,Context,GpuLayers,Threads,Batch,GenerationTokSec,PromptTokSec,MinFreeRamGiB,ScoreSec}
    })
    if ($batchRows.Count) {$batchRows|Export-Csv (Join-Path $script:root 'best-batch.csv') -Encoding utf8BOM}
    $style=@'
<style>body{font-family:Segoe UI,Arial,sans-serif;margin:2rem;color:#1f2937;background:#f8fafc}h1,h2{color:#17324d}table{border-collapse:collapse;font-size:12px;background:white;margin-bottom:24px}th,td{padding:7px 9px;border:1px solid #d5dce5;text-align:left;vertical-align:top}th{background:#e3eaf3;position:sticky;top:0}section{overflow:auto;max-width:100%}p{max-width:105ch}.note{background:#fff;border-left:4px solid #b7791f;padding:12px}</style>
'@
    $html=@('<!doctype html><html lang="en"><head><meta charset="utf-8"><title>Ollama Overnight Benchmark</title>',$style,'</head><body><h1>Ollama Overnight Benchmark 3.1</h1>',('<p>Updated: '+[Net.WebUtility]::HtmlEncode((Get-Date).ToString('s'))+'</p>'),'<p class="note">Performance is measured independently of coding quality. Evidence coverage is lexical only, not a correctness score; missing cases count as zero. Generated code was never executed. RAM is sampled; GPU percentage is allocation, not utilization. All context input sizes are estimates; actual token counts are in samples.csv. Context retrieval is a narrow sanity check, not proof of full context reasoning.</p>','<h2>Model summary</h2><section>')
    $html+=@($summary|ConvertTo-Html -Fragment)
    $html+=@('</section><h2>Best measured configuration by context</h2><section>')
    if ($contextRows.Count) {$html+=@($contextRows|ConvertTo-Html -Fragment)}
    $html+=@('</section><h2>Best measured batch size</h2><section>')
    if ($batchRows.Count) {$html+=@($batchRows|ConvertTo-Html -Fragment)}
    $html+=@('</section><h2>Coding evidence by technology</h2><section>')
    if ($qualityRows.Count) {$html+=@($qualityRows|Select-Object Model,Phase,Technology,Id,Context,WallSec,OutputTokens,Valid,TruncatedOutput,EvidencePct,JsonFormatOk,PowerShellParseErrors|ConvertTo-Html -Fragment)}
    $html+=@('</section><h2>All measured configurations</h2><section>')
    if ($flat.Count) {$html+=@($flat|ConvertTo-Html -Fragment)}
    $html+=@('</section></body></html>')
    $html -join "`n"|Set-Content -LiteralPath (Join-Path $script:root 'report.html') -Encoding utf8
}
function Start-Awake {
    try {
        if (!$IsWindows) {return}
        if (!('OllamaBenchmarkAwake' -as [type])) {
            Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class OllamaBenchmarkAwake {
    [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);
}
'@
        }
        $script:awake=([OllamaBenchmarkAwake]::SetThreadExecutionState([uint32]2147483649) -ne 0)
        if (!$script:awake) {Log 'Could not request system wakefulness; check Windows power settings.' Yellow}
    } catch {Log "Keep-awake unavailable: $($_.Exception.Message)" Yellow}
}
function Stop-Awake {if ($script:awake) {try {$null=[OllamaBenchmarkAwake]::SetThreadExecutionState([uint32]2147483648)} catch {}}}

# Dot-sourcing exposes helpers to the deterministic CI tests, without starting a campaign.
if ($MyInvocation.InvocationName -eq '.') {return}

# -------------------- MAIN: no command-line parameters --------------------
$exitCode=0
try {
    if (!$IsWindows) {throw 'This benchmark requires Windows; memory counters are Windows-specific.'}
    $null=New-Item -ItemType Directory -Path $OutputDirectory -Force
    $lock=[IO.File]::Open((Join-Path $OutputDirectory 'benchmark.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $ver=Invoke-Api '/api/version'
    $cpu=@(Get-CimInstance Win32_Processor|Select-Object Name,NumberOfCores,NumberOfLogicalProcessors)
    $gpu=@(Get-CimInstance Win32_VideoController|Select-Object Name,DriverVersion)
    $ram=(Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory
    $logical=[int]($cpu|Measure-Object NumberOfLogicalProcessors -Sum).Sum
    # Keep the original laptop matrix, and include representative higher thread counts on larger hosts.
    $script:threads=@((@(0,2,4,6,8,10,12,16,20,24,32,48,64,$logical) | Where-Object {$_ -le $logical} | Sort-Object -Unique))
    $envInfo=@(foreach ($n in @('OLLAMA_VULKAN','OLLAMA_IGPU_ENABLE','OLLAMA_CONTEXT_LENGTH','OLLAMA_NUM_PARALLEL','OLLAMA_FLASH_ATTENTION','OLLAMA_KV_CACHE_TYPE','OLLAMA_MAX_LOADED_MODELS','OLLAMA_MODELS','OLLAMA_KEEP_ALIVE')) {
        [pscustomobject]@{Name=$n;Process=[Environment]::GetEnvironmentVariable($n,'Process');User=[Environment]::GetEnvironmentVariable($n,'User');Machine=[Environment]::GetEnvironmentVariable($n,'Machine')}
    })
    $fingerprint=Get-Hash (([ordered]@{Version=$script:Version;Ollama=$ver.version;CPU=$cpu;GPU=$gpu;RAM=$ram;Env=$envInfo;ModelPath=$ModelsDirectory}|ConvertTo-Json -Depth 12 -Compress))
    $pointer=Join-Path $OutputDirectory 'current.json'
    if (Test-Path $pointer) {
        $old=Get-Content -LiteralPath $pointer -Raw|ConvertFrom-Json
        $oldRoot=Join-Path $OutputDirectory $old.RunId
        $oldState=Join-Path $oldRoot 'state.json'
        if ((Test-Path $oldState)) {
            $s=Get-Content -LiteralPath $oldState -Raw|ConvertFrom-Json -AsHashtable
            if (!$s.Completed -and $s.Fingerprint -eq $fingerprint) {$script:root=$oldRoot;$script:state=$s}
        }
    }
    if (!$script:root) {
        $id=Get-Date -Format 'yyyyMMdd-HHmmss-fff'
        $script:root=Join-Path $OutputDirectory $id
        $null=New-Item -ItemType Directory -Path $script:root -Force
        foreach ($d in @('records','in-progress','models','recommended')) {$null=New-Item -ItemType Directory -Path (Join-Path $script:root $d) -Force}
        $script:state=[ordered]@{RunId=$id;Version=$script:Version;Fingerprint=$fingerprint;Completed=$false;DownloadBudgetUsed=0.0;ChargedDownloads=@();Created=(Get-Date).ToString('o');LastStatus='STARTED'}
        Save-Json $script:state (Join-Path $script:root 'state.json')
        Save-Json @{RunId=$id} $pointer
        Save-Json ([ordered]@{Version=$script:Version;OllamaVersion=$ver.version;PowerShell=$PSVersionTable.PSVersion.ToString();CPU=$cpu;GPU=$gpu;RamBytes=$ram;ModelsDirectory=$ModelsDirectory;Models=$script:models;Threads=$script:threads;RamReserveGiB=$MinFreeRamGiB;HardRamFloorGiB=$AbortFreeRamGiB;DiskReserveGiB=$ReserveDiskGiB;DownloadBudgetGiB=$DownloadBudgetGiB;Environment=$envInfo;Note='Environment observed in client/session and registry, not guaranteed server configuration.'}) (Join-Path $script:root 'environment.json')
        Save-Json $script:cases (Join-Path $script:root 'quality-rubric.json')
    } else {
        foreach ($f in Get-ChildItem -LiteralPath (Join-Path $script:root 'records') -Filter '*.json' -File) {
            $r=Get-Content -LiteralPath $f.FullName -Raw|ConvertFrom-Json
            if (!$script:recordKeys.ContainsKey($r.Key)) {$script:recordKeys[$r.Key]=$r;$script:records.Add($r)}
        }
        if (Test-Path (Join-Path $script:root 'model-notes.json')) { $script:modelNotes=Get-Content -LiteralPath (Join-Path $script:root 'model-notes.json') -Raw|ConvertFrom-Json -AsHashtable }
        Log "Resuming $($script:state.RunId): $($script:records.Count) completed configuration records." Cyan
    }
    Start-Awake
    Log "Ollama $($ver.version) | $($script:models.Count) models | 12-hour invocation budget | deadline local $($script:Deadline.ToLocalTime())" Cyan
    Log "Model disk free: $(Get-DiskFreeGiB $ModelsDirectory) GiB | available RAM: $(Get-FreeRamGiB) GiB | reserve $MinFreeRamGiB GiB RAM / $ReserveDiskGiB GiB disk" Cyan
    Log 'Do not send requests from other Ollama clients during this run. Generated code will not be executed.' Yellow
    # Unload already-cached models at launch; never delete them. Close other chats before launching.
    foreach ($m in @(Get-Running)) {
        Log "Unloading previously cached model $($m.name)" Yellow
        $null=Invoke-Api '/api/generate' @{model=$m.name;prompt='';keep_alive=0;stream=$false} 60
    }
    if (@(Get-Running).Count) {throw 'CONCURRENT: unable to unload previously loaded models.'}
    $pilotJobs=@(New-Job 'review-1k' 'Performance' 1000 96)
    $screenJobs=@(New-Job 'review-1k' 'Performance' 1000 64)
    # Pilot and quality run first for every eligible model; exhaustive testing follows.
    # The 12-hour wall-clock budget includes downloads and all phases. The last configuration
    # may finish cleanup/reporting after the deadline; incomplete records are resumable.
    Log 'PHASE 1 / 8 — PREPARE AND PILOT' Cyan
    foreach ($name in $script:models.Keys) {
        Assert-Time
        if (!(Prepare-Model $name)) {continue}
        $script:Model=$name;$meta=$script:metadata[$name]
        $mid=if ($meta.Blocks -gt 0) {[int][math]::Round($meta.Blocks/2)} else {-1}
        $upper=if ($meta.Blocks -gt 0) {[int][math]::Round($meta.Blocks*0.75)} else {-1}
        $pilotConfigs=@(@{G=-1;T=0},@{G=-1;T=8},@{G=0;T=8},@{G=$mid;T=8},@{G=$upper;T=4})|Where-Object {$_.T -in $script:threads}
        foreach ($c in $pilotConfigs) {if ($meta.MaxContext -ge 8192) {$null=Test-Run 'Pilot' $c.G $c.T 8192 'v1' $pilotJobs}}
        if (!(Get-Best $name)) {
            foreach ($ctx in @(4096,2048)|Where-Object {$_ -le $meta.MaxContext}) {
                foreach ($g in @(-1,0,$mid)|Select-Object -Unique) {$null=Test-Run 'Fallback' $g 0 $ctx 'v1' $pilotJobs}
                if (Get-Best $name) {break}
            }
        }
        Save-Reports
    }
    Log 'PHASE 2 / 8 — MULTI-LANGUAGE CODE REVIEW (14 fixtures per eligible model)' Cyan
    foreach ($name in $script:models.Keys) {
        Assert-Time;$script:Model=$name
        if (!$script:metadata.ContainsKey($name)) {continue}
        $best=Get-Best $name;if (!$best) {continue}
        # Keep identical pilot placement for all quality groups, even when resuming after later phases.
        $qualityBase=@(Get-CurrentRows $name|Where-Object {$_.Phase -in @('Pilot','Fallback') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object @{Expression={$_.Context};Descending=$true},ScoreSec)|Select-Object -First 1
        if (!$qualityBase) {continue}
        for ($i=0;$i -lt $script:cases.Count;$i+=3) {
            $jobs=@(foreach ($case in $script:cases[$i..([math]::Min($i+2,$script:cases.Count-1))]) {New-Job $case.Id 'Quality' 0 $case.Output $case})
            $null=Test-Run 'Quality' $qualityBase.GpuLayers $qualityBase.Threads $qualityBase.Context "group-$i" $jobs
        }
        Save-Reports
    }
    Log 'PHASE 3 / 8 — EARLY REPOSITORY CONTEXT CHECKS' Cyan
    foreach ($ctx in @(8192,16384,32768,4096)) {
        foreach ($name in $script:models.Keys) {
            Assert-Time;$script:Model=$name
            if (!$script:metadata.ContainsKey($name)) {continue}
            $meta=$script:metadata[$name]
            if ($ctx -gt $meta.MaxContext) {continue}
            $pilot=@(Get-CurrentRows $name|Where-Object {$_.Phase -in @('Pilot','Fallback') -and $_.Status -eq 'OK' -and $null -ne $_.ScoreSec}|Sort-Object @{Expression={$_.Context};Descending=$true},ScoreSec)|Select-Object -First 1
            if (!$pilot) {continue}
            $target=[int][math]::Floor($ctx*0.65)
            $jobs=@(New-Job 'long-repository-review' 'Performance' $target 96;New-Job 'long-repository-retrieval' 'Retrieval' $target 48)
            $null=Test-Run 'ContextPilot' $pilot.GpuLayers $pilot.Threads $ctx 'stress' $jobs
        }
        Save-Reports
    }
    Log 'PHASE 4 / 8 — FULL HARDWARE MATRIX (round-robin across models)' Cyan
    $queue=[System.Collections.Generic.List[object]]::new()
    foreach ($name in $script:models.Keys) {
        if (!$script:metadata.ContainsKey($name)) {continue}
        $best=Get-Best $name;if (!$best) {continue}
        $meta=$script:metadata[$name]
        $combos=@(foreach ($g in $meta.GpuLayers) {foreach ($t in $script:threads) {[pscustomobject]@{G=$g;T=$t}}})
        # Deterministic shuffle spreads CPU/GPU tests to reduce ordering bias.
        $combos=@($combos|Get-Random -Count $combos.Count -SetSeed 42)
        $queue.Add([pscustomobject]@{Name=$name;Context=$best.Context;Combos=$combos})
    }
    $max=if ($queue.Count) {($queue|ForEach-Object {$_.Combos.Count}|Measure-Object -Maximum).Maximum} else {0}
    for ($i=0;$i -lt $max;$i++) {
        Assert-Time
        foreach ($entry in $queue) {
            if ($i -ge $entry.Combos.Count) {continue}
            $script:Model=$entry.Name;$c=$entry.Combos[$i]
            Log "Matrix position $($i+1)/$max for $($entry.Name)" DarkCyan
            $null=Test-Run 'Screen' $c.G $c.T $entry.Context 'v1' $screenJobs
        }
        if ($i%5 -eq 0) {Save-Reports}
    }
    Save-Reports
    Log 'PHASE 5 / 8 — REPEAT TOP FOUR CONFIGURATIONS (realistic longer prompts)' Cyan
    foreach ($entry in $queue) {
        Assert-Time;$script:Model=$entry.Name
        $top=@(Get-Ranked $entry.Name @('Screen') $entry.Context 4)
        $jobs=@(New-Job 'review-1k-a' 'Performance' 1000 160;New-Job 'review-4k' 'Performance' $(if ($entry.Context -ge 8192) {4000} else {1000}) 192;New-Job 'review-1k-b' 'Performance' 1000 160)
        foreach ($c in $top) {$null=Test-Run 'Final' $c.GpuLayers $c.Threads $entry.Context 'repeated' $jobs}
        Save-Reports
    }
    Log 'PHASE 6 / 8 — CONTEXT STRESS (4K, 8K, 16K, 32K; two finalists per model)' Cyan
    foreach ($ctx in @(4096,8192,16384,32768)) {
        foreach ($entry in $queue) {
            Assert-Time;$script:Model=$entry.Name;$meta=$script:metadata[$entry.Name]
            if ($ctx -gt $meta.MaxContext) {continue}
            $top=@(Get-Ranked $entry.Name @('Final') $entry.Context 2)
            if (!$top.Count) {$top=@(Get-Ranked $entry.Name @('Screen') $entry.Context 2)}
            if (!$top.Count) {continue}
            $target=[int][math]::Floor($ctx*0.65)
            $jobs=@(New-Job 'repository-review' 'Performance' $target 192;New-Job 'repository-retrieval' 'Retrieval' $target 48;New-Job 'repository-review-repeat' 'Performance' $target 192)
            foreach ($c in $top) {$null=Test-Run 'Context' $c.GpuLayers $c.Threads $ctx 'stress' $jobs}
            Save-Reports
        }
    }
    Log 'PHASE 7 / 8 — PROMPT BATCH SIZE (Auto, 64, 128, 256, 512, 1024)' Cyan
    foreach ($batchSize in @(0,64,128,256,512,1024)) {
        foreach ($entry in $queue) {
            Assert-Time;$script:Model=$entry.Name
            $best=Get-Best $entry.Name;if (!$best) {continue}
            $target=if ($best.Context -ge 8192) {4000} else {1000}
            $jobs=@(New-Job 'batch-review-a' 'Performance' $target 128;New-Job 'batch-review-b' 'Performance' $target 128)
            $null=Test-Run 'Batch' $best.GpuLayers $best.Threads $best.Context "batch-$batchSize" $jobs $false $batchSize
        }
        Save-Reports
    }
    Log 'PHASE 8 / 8 — THINKING COMPARISON (supported models only)' Cyan
    foreach ($name in $script:models.Keys) {
        Assert-Time;$script:Model=$name
        if (!$script:metadata.ContainsKey($name) -or !$script:metadata[$name].Thinking) {continue}
        $best=Get-Best $name;if (!$best) {continue}
        $jobs=@(foreach ($case in $script:cases|Where-Object {$_.Id -in @('spring-jwt','gradle-groovy','security-dedup')}) {New-Job $case.Id 'Quality' 0 1536 $case})
        $null=Test-Run 'Thinking' $best.GpuLayers $best.Threads $best.Context 'on' $jobs $true
        Save-Reports
    }
    $script:state.Completed=$true;$script:state.LastStatus='COMPLETE_WITH_ELIGIBILITY_LIMITS'
    Log 'All scheduled phases finished for eligible models. Review skipped/invalid configurations in the reports.' Green
} catch {
    $exitCode=if ($_.Exception.Message -match 'TIME_BUDGET' -or [datetime]::UtcNow -ge $script:Deadline) {0} else {1}
    if ($script:state) {$script:state.LastStatus=$_.Exception.Message}
    Log "Stopped: $($_.Exception.Message)" Yellow
    if ($script:root) {Log 'Completed records are preserved. Run the same script to resume an unfinished campaign.' Yellow}
} finally {
    if ($script:ownsModel) {try {Clear-Model;$script:ownsModel=$false} catch {Log "Final cleanup failed: $($_.Exception.Message)" Red}}
    Stop-Awake
    if ($script:root -and $script:state) {
        try {Save-Reports -Force;$script:state.Updated=(Get-Date).ToString('o');Save-Json $script:state (Join-Path $script:root 'state.json')} catch {Write-Warning "Report generation failed: $_";$exitCode=1}
        Write-Host "`nReports: $script:root" -ForegroundColor Green
        Write-Host 'Send the entire run directory as ZIP; in-progress records help diagnose interruptions.' -ForegroundColor White
    }
    $client.Dispose();if ($lock) {$lock.Dispose()}
}
exit $exitCode
