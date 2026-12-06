#requires -Version 7.2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../adaptive/Metadata.ps1')
$script:Checks=0
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected, got $Actual"};$script:Checks++}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$d1='sha256:'+('a'*64);$d2='sha256:'+('b'*64);$d3='sha256:'+('c'*64)
$m=@{schemaVersion=2;mediaType='application/vnd.docker.distribution.manifest.v2+json';config=@{digest=$d1;size=128;mediaType='application/vnd.docker.container.image.v1+json'};layers=@(@{digest=$d2;size=2GB;mediaType='application/vnd.ollama.image.model'},@{digest=$d3;size=64;mediaType='application/vnd.ollama.image.license'},@{digest=$d3;size=64;mediaType='application/vnd.ollama.image.license'})}
function Get-Bytes($value){return ,([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $value -Depth 10 -Compress)))}
$bytes=Get-Bytes $m
$x=ConvertFrom-AdaptiveRegistryManifest $bytes
Assert-Equal $x.HasLocalWeightLayer $true 'weight descriptor'
Assert-Equal $x.SizeBytes (2GB+192) 'deduplicated descriptor bytes'
Assert-Equal $x.LicenseDigests.Count 1 'license provenance'
Assert-Equal $x.Locality 'UNVERIFIED' 'manifest alone not enough'
Assert-Equal ($null -eq $x.TextGeneration) $true 'capabilities not inferred'
Assert-Equal (ConvertFrom-AdaptiveRegistryManifest $bytes ("sha256:"+$x.Digest)).Digest $x.Digest 'digest header'
Assert-Throws {ConvertFrom-AdaptiveRegistryManifest $bytes $d1} 'wrong digest'
$m.layers[2].size=65
Assert-Throws {ConvertFrom-AdaptiveRegistryManifest (Get-Bytes $m)} 'inconsistent size'
Assert-Throws {Get-AdaptiveRegistryManifest '../evil' 'latest'} 'invalid family'
Assert-Equal (Get-AdaptiveParameterBillions '500M') 0.5 'millions'
Assert-Equal (Get-AdaptiveParameterBillions '3.5B') 3.5 'billions'
$c=@{Name='example:2b';Tag='2b';Digest=$null;Status='METADATA_REQUIRED';Release=$null;ModelKind=$null}
$i=@{name='example:2b';digest=$d1;size=2GB;details=@{parameter_size='2B';quantization_level='Q4_K_M'}}
$s=@{capabilities=@('completion');model_info=@{'general.architecture'='example';'general.parameter_count'=2100000000}}
$row=Merge-AdaptiveInstalledMetadata $c $i $s
Assert-Equal $row.Locality 'LOCAL_VERIFIED' 'local inventory'
Assert-Equal $row.TextGeneration $true 'explicit completion'
Assert-Equal $row.ParametersB 2.1 'measured parameter metadata'
Assert-Equal $row.Quantization 'Q4_K_M' 'quantization'
Assert-Equal ($null -eq $row.ModelKind) $true 'no invented model kind'
$c.Digest=$d2
Assert-Throws {Merge-AdaptiveInstalledMetadata $c $i $s} 'changed tag'
$c.Digest=$null;$s.capabilities=@('embedding')
Assert-Equal (Merge-AdaptiveInstalledMetadata $c $i $s).Status 'UNSUPPORTED_PROFILE' 'embedding only'
$rows=@(@{Name='example:latest';Tag='latest';Digest=$d1;Locality='LOCAL_VERIFIED';Installed=$true},@{Name='example:2b';Tag='2b';Digest=$d1;Locality='LOCAL_VERIFIED';Installed=$true},@{Name='example:cloud';Tag='cloud';Digest=$d1;Locality='UNVERIFIED';Installed=$false},@{Name='example:4b';Tag='4b';Digest=$d2;Locality='LOCAL_VERIFIED';Installed=$false})
$aliases=@(Get-AdaptiveDigestAliases $rows)
Assert-Equal $aliases.Count 1 'verified aliases only'
Assert-Equal $aliases[0].Name 'example:latest' 'latest alias'
Assert-Equal $aliases[0].CanonicalName 'example:2b' 'explicit canonical'
Write-Host "$script:Checks metadata assertions passed."
