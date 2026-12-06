#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Scheduler','PrivateQueue')) {. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Candidate($Family,$Tag,$Digest,$Size,$Quant='Q4_K_M'){
    [ordered]@{Name="$Family"+':'+$Tag;Family=$Family;Tag=$Tag;Digest=$Digest;ParametersB=$Size;SizeBytes=$Size*1GB
        Quantization=$Quant;Status='REMOTE_REVIEW_REQUIRED';Installed=$false;Locality='REMOTE_LOCAL_WEIGHTS_VERIFIED'
        TextGeneration=$true;ModelFormat='gguf';LicenseDigests=@(('f'*64))}
}
function Review($Digest){@{ManifestDigest=$Digest;LocalUseApproved=$true;GeometryVerified=$true;Context=2048;ContextBufferBytes=1GB;LicenseDigests=@(('f'*64))}}
$a=Candidate one 2b ('a'*64) 2
$b=Candidate two 3b ('b'*64) 3
$c=Candidate one 4b ('c'*64) 4
$d=Candidate three 8b ('d'*64) 8
$alias=Candidate one latest ('a'*64) 2
$q5=Candidate two q5 ('e'*64) 3 'Q5_K_M'
$catalog=@{Candidates=@($a,$b,$c,$d,$alias,$q5)}
$review=@{Schema=1;Reviews=@((Review $a.Digest),(Review $b.Digest),(Review $c.Digest),(Review $q5.Digest))}
$nodes=New-AdaptivePrivateQueue $catalog $review
Assert-Equal (@($nodes|Where-Object Status -ceq 'PENDING').Count) 3 'three reviewed digests only'
Assert-Equal ($nodes|Where-Object Name -ceq 'one:latest').Status 'DUPLICATE_DIGEST' 'alias not repeated'
Assert-Equal ($nodes|Where-Object Name -ceq 'three:8b').Status 'REMOTE_REVIEW_REQUIRED' 'unreviewed not admitted'
Assert-Equal ($nodes|Where-Object Name -ceq 'two:q5').Status 'WAITING_Q4_EVIDENCE' 'Q5 blocked'
$script:events=[Collections.Generic.List[string]]::new()
$prepare={param($node,$until)
    $script:events.Add("prepare:$($node.Name)")
    if ($node.Name -ceq 'two:3b'){return @{Status='DISK_ADMISSION_DEFERRED'}}
    @{Status='READY'}
}
$run={param($node,$cache,$until)
    $script:events.Add("$($node.Name):$cache")
    @{Status='PERFORMANCE_RECORDED';Profile=@{Cache=$cache}}
}
$save={param($rows)}
$evaluate={param($node)
    Assert-Equal $node.Profiles.Count 2 'both profiles before outcome'
    if ($node.Name -ceq 'one:2b'){'CONFIRMED_REJECTED'}else{'QUALITY_PENDING'}
}
$reject={param($node,$until) $script:events.Add("reject:$($node.Name)")}
Invoke-AdaptivePrivateQueue $nodes ([datetime]::UtcNow.AddMinutes(5)) $prepare $run $save $evaluate $reject
Assert-Equal ($script:events -join ',') 'prepare:one:2b,one:2b:q8_0,one:2b:q4_0,reject:one:2b,prepare:two:3b,prepare:one:4b,one:4b:q8_0,one:4b:q4_0' 'fair queue and cleanup before next download'
Assert-Equal ($nodes|Where-Object Name -ceq 'two:3b').Status 'DISK_ADMISSION_DEFERRED' 'disk deferral not failure'
Assert-Equal ($nodes|Where-Object Name -ceq 'one:4b').Status 'QUALITY_PENDING' 'quality pending not removed'
$script:events.Clear()
Invoke-AdaptivePrivateQueue (New-AdaptivePrivateQueue $catalog $review) ([datetime]::UtcNow.AddSeconds(5)) $prepare $run $save $evaluate $reject
Assert-Equal $script:events.Count 0 'absolute deadline prevents new work'
Write-Host 'Reviewed private queue controls passed.'
