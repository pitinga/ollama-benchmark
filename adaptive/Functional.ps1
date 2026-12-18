#requires -Version 7.2
# Handoff after performance qualification, with the adaptive lock released.
# The Python companion independently revalidates every winning rung and takes
# both benchmark locks. No generated code executes in the PowerShell process.
function Get-AdaptiveFunctionalAdmission {
    param([Parameter(Mandatory)]$Qualification,[Parameter(Mandatory)][string]$OllamaVersion)
    if ($Qualification.QualityEligible -ne $true -or $Qualification.Prune -ne $false -or
        [string]::IsNullOrWhiteSpace($OllamaVersion)) {return}
    $fp=Get-AdaptiveFrontierPolicy
    $frontier=($Qualification.Methodology -ceq $fp.Methodology)
    if($Qualification.Methodology -and !$frontier){return}
    if($frontier){
        if($Qualification.PolicySha256 -cne $fp.PolicySha256 -or $Qualification.QualityContext -notin $fp.Contexts -or
            $Qualification.QualitySettings.PolicySha256 -cne $fp.PolicySha256 -or $Qualification.QualityContext -ne $Qualification.MaximumQualifiedContext){return}
        if($Qualification.QualityContext -eq $fp.MinimumContext -and @($Qualification.ContextResults|Where-Object {$_.Context -eq $fp.TargetContext -and $_.Outcome -ceq 'QUALIFIED'}).Count){return}
        $expected=(@($fp.Contexts|Where-Object {$_ -le $Qualification.QualityContext}) -join ',')
        if((@($Qualification.ContextResults).Context -join ',') -cnotin @(([string]$fp.MinimumContext),($fp.Contexts -join ','))){throw 'Invalid frontier context sequence.'}
        $rungs=@($Qualification.ContextResults|Where-Object {$_.Context -le $Qualification.QualityContext})
        if(($rungs.Context -join ',') -cne $expected -or $Qualification.QualitySettings.Context -ne $Qualification.QualityContext){throw 'Missing frontier qualification.'}
    }else{
        if($Qualification.QualityContext -ne 16384){return}
        $rungs=@($Qualification.ContextResults|Select-Object -First 4)
        if (($rungs.Context -join ',') -cne '2048,4096,8192,16384') {throw 'Missing sequential qualification.'}
    }
    foreach ($rung in $rungs) {
        if ($rung.Outcome -cne 'QUALIFIED' -or !$rung.Decision.ContextQualified) {throw 'Unqualified context rung.'}
    }
    [ordered]@{schema=1;protocol='3.8';ollama=$OllamaVersion;qualification=$Qualification}
}
function Invoke-AdaptiveFunctionalBenchmarks {
    param(
        [Parameter(Mandatory)]$Qualification,
        [Parameter(Mandatory)][string]$OllamaVersion,
        [Parameter(Mandatory)][string]$CampaignDirectory,
        [Parameter(Mandatory)][string]$Python,
        [Parameter(Mandatory)][string]$TaskBundle,
        [Parameter(Mandatory)][double]$RemainingHours
    )
    $admission=Get-AdaptiveFunctionalAdmission $Qualification $OllamaVersion
    if (!$admission) {return [pscustomobject]@{Status='SKIPPED_NOT_QUALIFIED';ExitCode=$null}}
    if ($RemainingHours -le 0 -or $RemainingHours -gt 12) {throw 'Invalid remaining session budget.'}
    $repo=Split-Path -Parent $PSScriptRoot
    $root=[IO.Path]::GetFullPath((Join-Path $repo 'ollama-benchmark-adaptive'))
    $directory=[IO.Path]::GetFullPath($CampaignDirectory)
    if (![string]::Equals([IO.Path]::GetDirectoryName($directory),$root,[StringComparison]::OrdinalIgnoreCase) -or
        ![IO.Directory]::Exists($directory)) {throw 'Expected existing adaptive campaign directory.'}
    $json=ConvertTo-Json -InputObject $admission -Depth 40 -Compress
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes($json)
    $hash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    $path=Join-Path $directory "functional-admission-$hash.json"
    if (![IO.File]::Exists($path)) {
        $temp="$path.$([guid]::NewGuid().ToString('N')).tmp"
        try {[IO.File]::WriteAllBytes($temp,$bytes);[IO.File]::Move($temp,$path,$false)}
        finally {if([IO.File]::Exists($temp)){[IO.File]::Delete($temp)}}
    }
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $hash) {throw 'Admission checkpoint hash mismatch.'}
    $hours=$RemainingHours.ToString('R',[cultureinfo]::InvariantCulture)
    & $Python (Join-Path $repo 'quality/run.py') --model $Qualification.Name --adaptive-admission $path --tasks $TaskBundle --output (Join-Path $directory 'functional') --limit 15 --hours $hours | Out-Host
    $code=$LASTEXITCODE
    [pscustomobject]@{Status=if($code -eq 0){'COMPLETED'}elseif($code -eq 2){'RESUMABLE'}else{'INFRASTRUCTURE_STOP'};ExitCode=$code;Admission=$path}
}
