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
Write-Host '4 compression candidate assertions passed.'
