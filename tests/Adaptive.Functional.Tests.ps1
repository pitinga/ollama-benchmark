#requires -Version 7.2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../adaptive/Policy.ps1')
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

$fp=Get-AdaptiveFrontierPolicy
$frontierAdmission=@{Methodology=$fp.Methodology;PolicySha256=$fp.PolicySha256;QualityEligible=$true;QualityContext=8192;MaximumQualifiedContext=8192;Prune=$false
    QualitySettings=@{Context=8192;PolicySha256=$fp.PolicySha256};ContextResults=@(@{Context=8192;Outcome='QUALIFIED';Decision=@{ContextQualified=$true}})}
if(!(Get-AdaptiveFunctionalAdmission $frontierAdmission '0.40.21')){throw '8K functional admission missing'}
$frontierAdmission.QualityContext=65536;$frontierAdmission.MaximumQualifiedContext=65536;$frontierAdmission.QualitySettings.Context=65536
$frontierAdmission.ContextResults+=@(@{Context=65536;Outcome='QUALIFIED';Decision=@{ContextQualified=$true}})
if(!(Get-AdaptiveFunctionalAdmission $frontierAdmission '0.40.21')){throw '64K functional admission missing'}
$frontierAdmission.QualityEligible=$false
if(Get-AdaptiveFunctionalAdmission $frontierAdmission '0.40.21'){throw 'screening incorrectly admitted to functional phase'}
Write-Host 'Frontier functional admission controls passed.'
