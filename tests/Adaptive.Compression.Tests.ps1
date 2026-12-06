#requires -Version 7.2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../adaptive/Policy.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Metadata.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Compression.ps1')
function New-Variant($name,$quant,$digest,$size,$installed=$false) {
    @{Name=$name;Family='example';Release='1';Architecture='arch';ModelKind='dense';Tuning='instruct';BackendProfile='local';ParametersB=8;Quantization=$quant;Digest=($digest*64);SizeBytes=$size;Installed=$installed;Status='PENDING';Locality='LOCAL_VERIFIED';TextGeneration=$true}
}
$ref=New-Variant 'example:q4' 'Q4_K_M' 'a' 5GB
$ref.Status='HARDWARE_INELIGIBLE'
$q3=New-Variant 'example:q3' 'Q3_K_M' 'b' 4GB
$q2=New-Variant 'example:q2' 'Q2_K' 'c' 3GB $true
$alias=New-Variant 'example:q3-alias' 'Q3_K_M' 'b' 4GB
$other=New-Variant 'example:other' 'Q2_K' 'd' 3GB
$other.Release='2'
$unknown=New-Variant 'example:unknown' 'Q2_K' 'e' 3GB
$unknown.Locality='UNVERIFIED'
$rows=@(Get-AdaptiveCompressionCandidates $ref @($q3,$q2,$alias,$other,$unknown))
if ($rows.Count -ne 2) {throw 'Expected distinct verified Q3/Q2 variants even when Q4 cannot fit.'}
if ($rows[0].Candidate.Name -ne 'example:q2') {throw 'Installed variant should be prioritized.'}
if (@($rows|Where-Object {!$_.RequiresIndependentQualification}).Count) {throw 'Inherited qualification forbidden.'}
$ref.Architecture='unknown'
if (@(Get-AdaptiveCompressionCandidates $ref @($q3,$q2)).Count) {throw 'Unknown comparison identity.'}
$ref.Architecture='arch'
$q5=New-Variant 'example:q5' 'Q5_K_M' 'f' 6GB
$qualification=@{Name=$ref.Name;Digest=$ref.Digest;QualityEligible=$true;QualityContext=16384;MaximumQualifiedContext=16384;ContextResults=@();Measurements=@()}
foreach ($ctx in @(2048,4096,8192,16384)) {
    $qualification.ContextResults+=@(@{Context=$ctx;Outcome='QUALIFIED';BestSettings=@{Id="probe-$ctx"};Decision=@{ContextQualified=$true;MinimumRate=12}})
    $qualification.Measurements+=@(@{Id="probe-$ctx";Context=$ctx;Status='OK';Stable=$true;MinFreeRamBytes=3GB})
}
if (!(Get-AdaptiveQ5Decision $ref $q5 $qualification).Admitted) {throw 'Measured Q4 headroom should admit one Q5 variant.'}
$qualification.Measurements[-1].MinFreeRamBytes=2GB
if ((Get-AdaptiveQ5Decision $ref $q5 $qualification).Admitted) {throw 'Insufficient headroom admitted Q5.'}
$qualification.Measurements[-1].MinFreeRamBytes=3GB
$ref.QualityEligible=$true
$q5.Status='WAITING_Q4_EVIDENCE'
$q5b=New-Variant 'example:q5-other' 'Q5_K_M' '1' (6GB+64MB)
$q5b.Status='WAITING_Q4_EVIDENCE'
Resolve-AdaptiveQ5Queue @($ref,$q5,$q5b) @($qualification)
if ($q5.Status -ne 'PENDING' -or $q5b.Status -ne 'SKIPPED_CONDITIONAL_Q5' -or $q5b.Q5Decision.Reason -ne 'Q5_COMPARISON_LIMIT') {throw 'Q5 limit not enforced.'}
$ref.Release=$null
if ((Get-AdaptiveQ5Decision $ref $q5 $qualification).Admitted) {throw 'Unknown counterpart admitted.'}
Write-Host '8 compression candidate assertions passed.'
