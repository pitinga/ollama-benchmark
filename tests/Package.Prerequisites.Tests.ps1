#requires -Version 7.2
$ErrorActionPreference='Stop'
# Extract only functions from the bootstrap template; do not execute payload.
$tokens=$null;$errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../packaging/bootstrap.ps1'),[ref]$tokens,[ref]$errors)
if ($errors.Count){throw 'Bootstrap syntax invalid.'}
foreach($entryPath in @('../packaging/bootstrap.ps1','../Start-Ollama-V38RC.ps1')){
    $entryTokens=$null;$entryErrors=$null
    $entryAst=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot $entryPath),[ref]$entryTokens,[ref]$entryErrors)
    if ($entryErrors.Count -or $entryAst.ScriptRequirements.RequiredPSVersion -ne [version]'7.6'){throw "Portable LTS #requires regression: $entryPath"}
    $entryText=$entryAst.Extent.Text
    if (!$entryText.Contains("@('7.6.10','7.7.0')")){throw "Portable supported-version gate regression: $entryPath"}
}
foreach($fn in $ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst]},$false)){
    . ([scriptblock]::Create($fn.Extent.Text))
}
function Assert-Equal($actual,$expected,$label){if($actual -cne $expected){throw "$label expected $expected, got $actual"}}
function Assert-Error([scriptblock]$Action,[string]$Expected){
    $message=$null
    try{& $Action|Out-Null}catch{$message=$_.Exception.Message}
    if (!$message -or !$message.Contains($Expected)){throw "Expected error '$Expected', got '$message'"}
}
$root=Join-Path ([IO.Path]::GetTempPath()) ('package-python-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($root)
try{
    foreach($name in @('Python315','Python314','Python311','WindowsApps')){
        $dir=Join-Path $root $name
        $null=[IO.Directory]::CreateDirectory($dir)
        [IO.File]::WriteAllText((Join-Path $dir 'python.exe'),'fixture')
    }
    $py315=Join-Path $root 'Python315/python.exe'
    $py314=Join-Path $root 'Python314/python.exe'
    $py311=Join-Path $root 'Python311/python.exe'
    $windowsApps=Join-Path $root 'WindowsApps/python.exe'
    $script:probed=[Collections.Generic.List[string]]::new()
    $probe={param($exePath);$script:probed.Add($exePath);$exePath -ceq $py311}
    Assert-Equal (Resolve-PackagePython311 -RegisteredPaths @($py311) -PathCandidates @($py315,$py314,$windowsApps) -VersionProbe $probe) $py311 'registered interpreter wins'
    Assert-Equal $script:probed.Count 1 'only exact candidate probed'
    $script:probed.Clear()
    Assert-Equal (Resolve-PackagePython311 -RegisteredPaths @() -PathCandidates @($py315,$py314,$py311) -VersionProbe $probe) $py311 'multiple PATH entries examined separately'
    Assert-Equal $script:probed.Count 3 'three independent candidates'
    Assert-Error {Resolve-PackagePython311 -RegisteredPaths @() -PathCandidates @($py315,$py314,$windowsApps) -VersionProbe $probe} 'Python 3.11.x must be pre-installed'
    Assert-Error {Resolve-PackagePython311 -Requested $py315 -RegisteredPaths @() -PathCandidates @() -VersionProbe $probe} 'incompatible interpreter'
    Assert-Equal (Resolve-PackagePython311 -Requested $py311 -RegisteredPaths @() -PathCandidates @() -VersionProbe $probe) $py311 'explicit interpreter'
    Assert-Error {Resolve-PackagePython311 -Requested "$py315 $py311" -RegisteredPaths @() -PathCandidates @() -VersionProbe $probe} 'PACKAGE:'
    if($IsWindows){
        $junction=Join-Path $root 'linked-python'
        $null=New-Item -ItemType Junction -Path $junction -Target (Join-Path $root 'Python311')
        try{
            $linked=Join-Path $junction 'python.exe'
            Assert-Error {Assert-PackageExecutable $linked 'python.exe'} 'linked path refused:'
            Assert-Equal (Resolve-PackagePython311 -RegisteredPaths @($linked) -PathCandidates @($py311) -VersionProbe $probe) $py311 'skip linked interpreter, choose real path'
        }finally{[IO.Directory]::Delete($junction)}
    }
    Write-Host 'Package prerequisite discovery regression passed.'
}finally{Remove-Item -LiteralPath $root -Recurse -Force}
