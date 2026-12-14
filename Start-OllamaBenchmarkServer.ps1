#requires -Version 7.4
[CmdletBinding()]
param([ValidateSet('q8_0','q4_0')][string]$Cache='q8_0',
    [Parameter(Mandatory)][string]$ModelsDirectory,
    [Parameter(Mandatory)][string]$OllamaExecutable,
    [switch]$ExclusiveOllama)
$ErrorActionPreference='Stop'
if (!$IsWindows -or !$ExclusiveOllama) {throw 'Windows development-only launcher: close Ollama Desktop and other clients first, then explicitly acknowledge exclusive use.'}
. (Join-Path $PSScriptRoot 'adaptive/Advanced.ps1')
. (Join-Path $PSScriptRoot 'adaptive/Checkpoint.ps1')
. (Join-Path $PSScriptRoot 'adaptive/Transport.ps1')
. (Join-Path $PSScriptRoot 'adaptive/Metadata.ps1')
$exe=[IO.Path]::GetFullPath($OllamaExecutable)
if (![IO.File]::Exists($exe) -or [IO.Path]::GetFileName($exe) -ine 'ollama.exe') {throw 'PROFILE: supply the actual Ollama executable.'}
$environment=Get-AdaptiveControlledServerEnvironment $Cache $ModelsDirectory
$root=Join-Path $PSScriptRoot 'ollama-benchmark-adaptive'
$locks=Enter-AdaptiveCampaignLocks $PSScriptRoot
$campaignFailure=$null
try {
    Assert-AdaptiveNoOutstandingOwnership $root
    if (@(Get-NetTCPConnection -State Listen -LocalPort 11434 -ErrorAction SilentlyContinue).Count) {throw 'PROFILE: port already occupied. No existing process will be stopped.'}
    $logRoot=Join-Path (Join-Path $root 'controlled-server-logs') ([guid]::NewGuid().ToString('N'))
    $null=[IO.Directory]::CreateDirectory($logRoot)
    $stdout=Join-Path $logRoot 'stdout.log';$stderr=Join-Path $logRoot 'stderr.log'
    $process=Start-Process -FilePath $exe -ArgumentList 'serve' -Environment ([hashtable]$environment) -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru
    # If startup is uncertain, do not kill an unrelated listener. The user
    # reviews the exact process/logs. Never modify registry or user env.
    $deadline=[datetime]::UtcNow.AddSeconds(45)
    $ready=$false
    while ([datetime]::UtcNow -lt $deadline -and !$process.HasExited) {
        $listeners=@(Get-NetTCPConnection -State Listen -LocalPort 11434 -ErrorAction SilentlyContinue)
        if ($listeners.Count) {
            if (@($listeners|Where-Object {$_.OwningProcess -ne $process.Id -or $_.LocalAddress -ne '127.0.0.1'}).Count) {throw "PROFILE: unexpected listener; inspect owned PID $($process.Id) and logs $logRoot."}
            try {
                $version=(Invoke-AdaptiveLocalRequest '/api/version' $null 5 $deadline).Data.version
                if ($version) {$ready=$true;break}
            } catch { Write-Verbose ('SERVER_READINESS_PENDING: '+$_.Exception.GetType().Name) }
        }
        Start-Sleep -Milliseconds 300
    }
    if (!$ready) {throw "PROFILE: startup unconfirmed; inspect owned PID $($process.Id) and logs $logRoot."}
    $manifest=[ordered]@{Schema=1;Pid=$process.Id;StartedUtc=$process.StartTime.ToUniversalTime().ToString('o')
        ExecutableSha256=(Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
        OllamaVersion=$version;RequestedKvCache=$Cache;RequestedFlashAttention=$true
        EffectiveProfile='UNVERIFIED_UNTIL_MODEL_LOAD';ModelsDirectory=$environment.OLLAMA_MODELS;Stdout=$stdout;Stderr=$stderr}
    $path=Join-Path $logRoot 'server.json'
    Write-AdaptiveAtomicBytes $path (Get-AdaptiveJsonBytes $manifest)
    Write-Host "Controlled server PID: $($process.Id)"
    Write-Host "Requested cache: $Cache (effective cache must be verified per model)."
    Write-Host "Local evidence manifest: $path"
    Write-Host 'No automatic server shutdown or persistent settings changes.'
} catch {
    $campaignFailure=$_.Exception
    throw
} finally {Exit-AdaptiveCampaignLocks $locks -PrimaryException $campaignFailure}
