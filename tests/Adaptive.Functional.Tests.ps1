#requires -Version 7.2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../adaptive/Functional.ps1')
$q=@{QualityEligible=$false;QualityContext=8192;Prune=$false}
if (Get-AdaptiveFunctionalAdmission $q '0.40.21') {throw 'Below 16K admitted'}
$q.QualityEligible=$true;$q.QualityContext=16384
$q.ContextResults=@(2048,4096,8192,16384|ForEach-Object {@{Context=$_;Outcome='QUALIFIED';Decision=@{ContextQualified=$true}}})
$a=Get-AdaptiveFunctionalAdmission $q '0.40.21'
if ($a.protocol -cne '3.8' -or $a.qualification.QualityContext -ne 16384) {throw 'Valid evidence not accepted'}
$q.ContextResults[2].Outcome='NOT_QUALIFIED'
$failed=$false
try {Get-AdaptiveFunctionalAdmission $q '0.40.21'|Out-Null}catch{$failed=$true}
if (!$failed) {throw 'Failed rung admitted'}
Write-Host '3 functional handoff assertions passed.'
