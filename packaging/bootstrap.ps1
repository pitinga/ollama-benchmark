#requires -Version 7.6
# Generated single-file Ollama Benchmark V3.8 distribution.
[CmdletBinding()]
param([switch]$ExtractOnly,[switch]$CheckOnly,[switch]$PrepareOnly,[switch]$WithFunctional,
    [string]$OllamaExecutable,[string]$Python,[ValidateRange(0.1,12)][double]$Hours=12,
    [string]$CatalogPath,[string]$CatalogSha256,[string]$ReviewPath,[string]$ReviewSha256,
    [string]$AlpineImageTag,[string]$AlpineImageSha256)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$PSNativeCommandUseErrorActionPreference=$false
if (!$IsWindows -or $PSVersionTable.PSVersion.ToString() -cnotin @('7.6.10','7.7.0')){throw 'Windows and PowerShell 7.6.10 (LTS) or the previously tested 7.7.0 required.'}
if (@(@($ExtractOnly,$CheckOnly,$PrepareOnly)|Where-Object {$_}).Count -gt 1){throw 'Choose one preparation/check mode.'}
$pinned=@(@($CatalogPath,$CatalogSha256,$ReviewPath,$ReviewSha256)|Where-Object {$_}).Count
if($pinned -notin @(0,4) -or ($pinned -and ($ExtractOnly -or $CheckOnly -or $PrepareOnly))){throw 'PACKAGE: supply all four pinned input parameters only for execution.'}
$pinnedInputs=@{}
if($pinned){
    if($CatalogSha256 -cnotmatch '^[a-f0-9]{64}$' -or $ReviewSha256 -cnotmatch '^[a-f0-9]{64}$'){throw 'PACKAGE: invalid pinned input SHA256.'}
    $pinnedInputs=@{CatalogPath=$CatalogPath;CatalogSha256=$CatalogSha256;ReviewPath=$ReviewPath;ReviewSha256=$ReviewSha256}
}
$expected='__BUNDLE_SHA256__'
$payload=@'
__BUNDLE_BASE64__
'@
function Get-PackageSha([byte[]]$Bytes){
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}
function Assert-PackagePath([string]$Path){
    $full=[IO.Path]::GetFullPath($Path)
    $cursor=$full
    while ($cursor){
        try{$attributes=[IO.File]::GetAttributes($cursor)}
        catch [IO.FileNotFoundException]{$attributes=$null}
        catch [IO.DirectoryNotFoundException]{$attributes=$null}
        if ($null -ne $attributes -and ($attributes -band [IO.FileAttributes]::ReparsePoint)){throw "PACKAGE: linked path refused: $cursor"}
        $parent=[IO.Path]::GetDirectoryName($cursor)
        if (!$parent -or $parent -eq $cursor){break}
        $cursor=$parent
    }
    $full
}
function Assert-PackageExecutable([string]$Path,[string]$Name){
    if (!$Path -or ![IO.Path]::IsPathFullyQualified($Path) -or [IO.Path]::GetFileName($Path) -ine $Name){
        throw "PACKAGE: provide one absolute $Name path, not an alias or a list."
    }
    try{$resolved=Assert-PackagePath $Path}catch{throw "PACKAGE: invalid or unsafe executable path '$Path': $($_.Exception.Message)"}
    if (![IO.File]::Exists($resolved)){throw "PACKAGE: executable not found: $resolved"}
    $resolved
}
function Get-PackageApplicationPaths([string]$Name){
    foreach($command in @(Get-Command $Name -CommandType Application -All -ErrorAction SilentlyContinue)){
        if ($command.Source -is [string] -and $command.Source){$command.Source}
    }
}
function Get-PackageRegisteredPythonPaths {
    # Listing registered runtimes never asks the launcher to install one.
    # Do not execute WindowsApps reparse-point aliases.
    foreach($launcher in @(Get-PackageApplicationPaths 'py.exe')){
        try{$launcherPath=Assert-PackageExecutable $launcher 'py.exe'}catch{continue}
        try{
            $lines=@(& $launcherPath -0p 2>$null)
            if ($LASTEXITCODE -ne 0){continue}
            foreach($line in $lines){
                if ($line -is [string] -and $line -match '^\s*-(?:V:)?3\.11(?:-[^\s]+)?\s+\*?\s*(?<exe>[A-Za-z]:\\.*\\python\.exe)\s*$'){
                    $Matches.exe.Trim()
                }
            }
        }catch{continue}
    }
}
function Test-PackagePython311([string]$Executable){
    try{
        $pythonVersion=@(& $Executable -I -c 'import sys; print(".".join(map(str, sys.version_info[:2])))' 2>$null)
        $LASTEXITCODE -eq 0 -and $pythonVersion.Count -eq 1 -and $pythonVersion[0] -ceq '3.11'
    }catch{$false}
}
function Resolve-PackagePython311 {
    param([string]$Requested,
        [string[]]$RegisteredPaths,
        [string[]]$PathCandidates,
        [scriptblock]$VersionProbe={param($exePath) Test-PackagePython311 $exePath})
    if ($Requested){
        $candidate=Assert-PackageExecutable $Requested 'python.exe'
        if (!(& $VersionProbe $candidate)){throw "PACKAGE: Python 3.11.x required; incompatible interpreter: $candidate"}
        return $candidate
    }
    if (!$PSBoundParameters.ContainsKey('RegisteredPaths')){$RegisteredPaths=@(Get-PackageRegisteredPythonPaths)}
    if (!$PSBoundParameters.ContainsKey('PathCandidates')){$PathCandidates=@(Get-PackageApplicationPaths 'python.exe')}
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach($entry in @($RegisteredPaths)+@($PathCandidates)){
        try{$candidate=Assert-PackageExecutable $entry 'python.exe'}catch{continue}
        if ($seen.Add($candidate) -and (& $VersionProbe $candidate)){return $candidate}
    }
    throw 'PACKAGE: Python 3.11.x must be pre-installed. Run winget install --id Python.Python.3.11 --exact, reopen PowerShell, then retry. Other Python versions can remain installed. Alternatively supply -Python with the absolute Python 3.11 python.exe path.'
}
function Resolve-PackageOllama([string]$Requested){
    if ($Requested){return (Assert-PackageExecutable $Requested 'ollama.exe')}
    foreach($entry in @(Get-PackageApplicationPaths 'ollama.exe')){
        try{return (Assert-PackageExecutable $entry 'ollama.exe')}catch{continue}
    }
    throw 'PACKAGE: Ollama 0.40.21 must be pre-installed. Supply -OllamaExecutable with the absolute executable path if necessary.'
}
function Get-PackageEntryBytes($Entry,[long]$Max){
    if (!$Entry -or $Entry.Length -gt $Max -or $Entry.Length -lt 0){throw 'PACKAGE: invalid entry length.'}
    $stream=$Entry.Open()
    $memory=[IO.MemoryStream]::new()
    try {
        $buffer=[byte[]]::new(65536)
        while (($n=$stream.Read($buffer,0,$buffer.Length)) -gt 0){
            if ($memory.Length+$n -gt $Max){throw 'PACKAGE: expanded entry exceeds budget.'}
            $memory.Write($buffer,0,$n)
        }
        if ($memory.Length -ne $Entry.Length){throw 'PACKAGE: truncated entry.'}
        return ,$memory.ToArray()
    }finally{$stream.Dispose();$memory.Dispose()}
}
function Assert-PackageTree([string]$Runtime,$Manifest,[byte[]]$ManifestBytes){
    $null=Assert-PackagePath $Runtime
    $expectedFiles=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $null=$expectedFiles.Add('runtime-manifest.json')
    foreach($item in $Manifest.files){
        $null=$expectedFiles.Add($item.path)
        $path=Assert-PackagePath (Join-Path $Runtime $item.path)
        if (![IO.File]::Exists($path) -or [IO.FileInfo]::new($path).Length -ne $item.size -or
            (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $item.sha256){throw "PACKAGE: runtime integrity failed: $($item.path)"}
    }
    $manifestPath=Assert-PackagePath (Join-Path $Runtime 'runtime-manifest.json')
    if ((Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash -ine (Get-PackageSha $ManifestBytes)){throw 'PACKAGE: manifest changed.'}
    # Walk without following reparse points; unexpected files could shadow imports.
    $pending=[Collections.Generic.Stack[string]]::new()
    $pending.Push($Runtime)
    while($pending.Count){
        foreach($child in [IO.Directory]::EnumerateFileSystemEntries($pending.Pop())){
            $null=Assert-PackagePath $child
            if ([IO.Directory]::Exists($child)){$pending.Push($child)}
            elseif (!$expectedFiles.Contains([IO.Path]::GetRelativePath($Runtime,$child).Replace('\','/'))){throw 'PACKAGE: unexpected runtime file.'}
        }
    }
}
if ($payload.Length -gt 96MB){throw 'PACKAGE: embedded payload exceeds budget.'}
$bytes=[Convert]::FromBase64String($payload)
if ((Get-PackageSha $bytes) -cne $expected){throw 'PACKAGE: embedded archive checksum mismatch.'}
$root=Assert-PackagePath (Join-Path $PSScriptRoot 'ollama-benchmark-adaptive')
$null=[IO.Directory]::CreateDirectory($root)
$lockPath=Assert-PackagePath (Join-Path $root 'portable.lock')
$lock=[IO.FileStream]::new($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
try {
    $memory=[IO.MemoryStream]::new($bytes,$false)
    $archive=[IO.Compression.ZipArchive]::new($memory,[IO.Compression.ZipArchiveMode]::Read)
    try {
        if ($archive.Entries.Count -gt 513){throw 'PACKAGE: too many entries.'}
        $manifestBytes=Get-PackageEntryBytes ($archive.GetEntry('runtime-manifest.json')) 1MB
        $manifest=[Text.UTF8Encoding]::new($false,$true).GetString($manifestBytes)|ConvertFrom-Json -AsHashtable -DateKind String
        if ($manifest.schema -ne 1 -or $manifest.version -cne '3.8' -or $manifest.source_commit -cnotmatch '^[a-f0-9]{40}$' -or $manifest.files.Count+1 -ne $archive.Entries.Count){throw 'PACKAGE: manifest contract.'}
        $names=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $null=$names.Add('runtime-manifest.json')
        $total=0L
        foreach($item in $manifest.files){
            if ($item.path -cnotmatch '^[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*$' -or
                @($item.path.Split('/')|Where-Object {$_ -in @('.','..') -or $_ -match '[.]$|^(?i:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)'}).Count -or
                !$names.Add($item.path) -or $item.sha256 -cnotmatch '^[a-f0-9]{64}$' -or
                $item.size -lt 0 -or $item.size -gt 16MB){throw 'PACKAGE: unsafe manifest entry.'}
            $entry=$archive.GetEntry($item.path)
            if (!$entry -or $entry.Length -ne $item.size){throw 'PACKAGE: entry differs from manifest.'}
            $total+=$item.size
        }
        if ($total -gt 64MB){throw 'PACKAGE: expanded archive exceeds budget.'}
        $runtime=Assert-PackagePath (Join-Path $root "runtime/v3.8/$expected")
        if (![IO.Directory]::Exists($runtime)){
            if ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($root)).AvailableFreeSpace -lt $total+5GB){throw 'PACKAGE: insufficient disk reserve.'}
            $parent=Assert-PackagePath ([IO.Path]::GetDirectoryName($runtime))
            $null=[IO.Directory]::CreateDirectory($parent)
            $stage=Assert-PackagePath (Join-Path $parent ('.extract-'+[guid]::NewGuid().ToString('N')))
            $null=[IO.Directory]::CreateDirectory($stage)
            try {
                foreach($item in $manifest.files){
                    $data=Get-PackageEntryBytes ($archive.GetEntry($item.path)) 16MB
                    if ((Get-PackageSha $data) -cne $item.sha256){throw 'PACKAGE: entry checksum mismatch.'}
                    $path=Assert-PackagePath (Join-Path $stage $item.path)
                    $null=[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
                    $out=[IO.FileStream]::new($path,[IO.FileMode]::CreateNew)
                    try{$out.Write($data,0,$data.Length);$out.Flush($true)}finally{$out.Dispose()}
                }
                [IO.File]::WriteAllBytes((Join-Path $stage 'runtime-manifest.json'),$manifestBytes)
                Assert-PackageTree $stage $manifest $manifestBytes
                [IO.Directory]::Move($stage,$runtime)
            }finally{
                if ([IO.Directory]::Exists($stage)){Write-Warning "Incomplete extraction preserved: $stage"}
            }
        }
        Assert-PackageTree $runtime $manifest $manifestBytes
    }finally{$archive.Dispose();$memory.Dispose()}
    if ($ExtractOnly){Write-Output $runtime;return}
    $state=Assert-PackagePath (Join-Path $root 'state')
    # The default local benchmark never requires, installs, starts or queries
    # Python, Git, Docker or WSL. Keep functional execution explicitly opt-in.
    if (!$WithFunctional){
        if ($Python){Write-Warning 'Python is not used in the default performance/heuristic mode.'}
        $OllamaExecutable=Resolve-PackageOllama $OllamaExecutable
        Assert-PackageTree $runtime $manifest $manifestBytes
        & (Join-Path $runtime 'Start-Ollama-V38RC.ps1') -StateParent $state -OllamaExecutable $OllamaExecutable -Hours $Hours -CheckOnly:($CheckOnly -or $PrepareOnly) -AlpineImageTag $AlpineImageTag -AlpineImageSha256 $AlpineImageSha256 @pinnedInputs
        return
    }
    # Optional legacy isolated evaluator: fail before any expensive installs
    # when no running Linux Docker engine is available. Never start it here.
    $dockerCommand=Get-Command docker.exe -CommandType Application -ErrorAction SilentlyContinue|Select-Object -First 1
    if (!$dockerCommand){throw 'PACKAGE: optional -WithFunctional requires an existing running Linux Docker engine; omit the switch for no-Docker operation.'}
    $dockerExe=Assert-PackageExecutable $dockerCommand.Source 'docker.exe'
    $dockerInfo=@(& $dockerExe info --format '{{.ID}}|{{.OSType}}' 2>$null)
    if ($LASTEXITCODE -ne 0 -or $dockerInfo.Count -ne 1 -or $dockerInfo[0] -cnotmatch '^[A-Za-z0-9:_-]{6,128}\|linux$'){
        throw 'PACKAGE: optional -WithFunctional requires an existing running Linux Docker engine; omit the switch for no-Docker operation.'
    }
    $dataRoot=Assert-PackagePath (Join-Path $root 'quality-data')
    $venv=Assert-PackagePath (Join-Path $root '.quality-venv')
    $taskBundle=Assert-PackagePath (Join-Path $dataRoot 'tasks.json')
    $venvPython=Assert-PackagePath (Join-Path $venv 'Scripts/python.exe')
    $temp=Assert-PackagePath (Join-Path $root 'scratch')
    $saved=@{}
    foreach($key in @('PYTHONDONTWRITEBYTECODE','PYTHONNOUSERSITE','PYTHONPATH','HF_HOME','HF_DATASETS_CACHE','PIP_CACHE_DIR','TEMP','TMP')){
        $saved[$key]=[Environment]::GetEnvironmentVariable($key,'Process')
    }
    try{
        $env:PYTHONDONTWRITEBYTECODE='1';$env:PYTHONNOUSERSITE='1';Remove-Item Env:PYTHONPATH -ErrorAction SilentlyContinue
        $env:HF_HOME=Join-Path $dataRoot 'hf-cache';$env:HF_DATASETS_CACHE=Join-Path $dataRoot 'hf-datasets'
        $env:PIP_CACHE_DIR=Join-Path $root 'pip-cache'
        $null=[IO.Directory]::CreateDirectory($temp)
        $env:TEMP=$temp;$env:TMP=$temp
        if (!$PrepareOnly){$OllamaExecutable=Resolve-PackageOllama $OllamaExecutable}
        if ($CheckOnly -and ![IO.File]::Exists($venvPython)){throw 'PACKAGE: Python 3.11.x must be pre-installed; run -PrepareOnly first to create the dedicated environment.'}
        if (!$CheckOnly){
            if (![IO.File]::Exists($venvPython)){
                $Python=Resolve-PackagePython311 -Requested $Python
                Write-Host "Preparing Python 3.11 environment with $Python"
                if ([IO.Directory]::Exists($venv)){throw 'PACKAGE: incomplete existing virtual environment; inspect before retry.'}
                & $Python -m venv $venv
                if ($LASTEXITCODE){throw 'PACKAGE: virtual environment preparation failed.'}
            }
            if (!(Test-PackagePython311 $venvPython)){throw 'PACKAGE: incompatible existing virtual environment; Python 3.11.x required.'}
            & $venvPython -I -c 'import importlib.metadata as m, sys; installed={d.metadata.get("Name","").lower():d.version for d in m.distributions()}; sys.exit(0 if installed.get("evalplus")=="0.3.1" and installed.get("datasets")=="3.2.0" else 1)'
            if ($LASTEXITCODE){
                & $venvPython -m pip install --disable-pip-version-check evalplus==0.3.1 datasets==3.2.0
                if ($LASTEXITCODE){throw 'PACKAGE: Python dependencies failed.'}
                & $venvPython -m pip check
                if ($LASTEXITCODE){throw 'PACKAGE: Python dependency consistency check failed.'}
            }
            & $venvPython (Join-Path $runtime 'quality/rc_prepare.py') --data $dataRoot
            if ($LASTEXITCODE){throw 'PACKAGE: functional preparation failed.'}
        }
        Assert-PackageTree $runtime $manifest $manifestBytes
        if ($PrepareOnly){return}
        & (Join-Path $runtime 'Start-Ollama-V38RC.ps1') -StateParent $state -Python $venvPython -TaskBundle $taskBundle -OllamaExecutable $OllamaExecutable -Hours $Hours -CheckOnly:$CheckOnly -WithFunctional -AlpineImageTag $AlpineImageTag -AlpineImageSha256 $AlpineImageSha256 @pinnedInputs
    }finally{
        foreach($key in $saved.Keys){[Environment]::SetEnvironmentVariable($key,$saved[$key],'Process')}
    }
}finally{$lock.Dispose()}
