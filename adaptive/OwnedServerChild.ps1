#requires -Version 7.2
# Private launcher: no Ollama process starts before the parent assigns this
# wrapper to the kill-on-close job and publishes a one-use gate.
param([Parameter(Mandatory)][string]$SessionDirectory,[Parameter(Mandatory)][string]$OllamaExecutable,
    [Parameter(Mandatory)][string]$Nonce)
$ErrorActionPreference='Stop'
$gate=Join-Path $SessionDirectory 'launch.gate'
$until=[datetime]::UtcNow.AddSeconds(20)
while (![IO.File]::Exists($gate)) {
    if ([datetime]::UtcNow -ge $until) {exit 41}
    Start-Sleep -Milliseconds 100
}
if ([IO.File]::ReadAllText($gate) -cne $Nonce) {exit 42}
$process=Start-Process -FilePath $OllamaExecutable -ArgumentList 'serve' -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $SessionDirectory 'stdout.log') -RedirectStandardError (Join-Path $SessionDirectory 'stderr.log')
$receipt=Join-Path $SessionDirectory 'child.json'
$temp="$receipt.tmp"
[IO.File]::WriteAllText($temp,(ConvertTo-Json -Compress -InputObject @{Pid=$process.Id;StartedUtcTicks=$process.StartTime.ToUniversalTime().Ticks.ToString([cultureinfo]::InvariantCulture);Nonce=$Nonce}))
[IO.File]::Move($temp,$receipt,$false)
$process.WaitForExit()
exit $process.ExitCode
