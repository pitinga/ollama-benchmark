#requires -Version 7.2
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../adaptive/Policy.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Hardware.ps1')
. (Join-Path $PSScriptRoot '../adaptive/Scheduler.ps1')
$script:Checks=0
function Assert-Equal($Actual,$Expected,[string]$Label){
    if($Actual -cne $Expected){throw "$Label : expected $Expected, got $Actual"}
    $script:Checks++
}
$h=@{TotalRamBytes=16GB;AvailableRamBytes=12GB;ModelDiskFreeBytes=50GB;ReportDiskFreeBytes=10GB;DedicatedVerified=$true;DedicatedShared=$true;DedicatedFreeBytes=8GB}
$c=@{SizeBytes=6GB;Locality='LOCAL_VERIFIED';TextGeneration=$true;Digest=('a'*64);Installed=$false;DedicatedOffloadVerified=$true}
$a=Get-AdaptiveHardwareAdmission $c $h 1GB
Assert-Equal $a.Status 'PENDING' 'normal admission'
Assert-Equal $a.DedicatedCreditBytes 0 'shared not double-counted'
Assert-Equal $a.DownloadBytes 6GB 'download estimate'
Assert-Equal $a.RequiredWithReserveBytes 8GB '64-bit required RAM'
Assert-Equal $a.TotalDeficitBytes 0 'large negative difference clamps to zero'
Assert-Equal $a.AvailableDeficitBytes 0 '64-bit available difference'
$h.AvailableRamBytes=7GB
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).Status 'RAM_ADMISSION_DEFERRED' 'current RAM'
$h.AvailableRamBytes=8GB
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).Status 'PENDING' 'exact reserve'
$h.DedicatedShared=$false
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).DedicatedCreditBytes 6GB 'single verified offload capped by size'
$c.DedicatedOffloadVerified=$false
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).DedicatedCreditBytes 0 'unverified offload'
$h.ModelDiskFreeBytes=20GB
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).Status 'DISK_ADMISSION_DEFERRED' 'disk reserve'
$c.Installed=$true
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).Status 'PENDING' 'installed no new download'
$c.Installed=$false;$h.ModelDiskFreeBytes=50GB
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).Status 'PENDING' 'no cumulative download limit'
$h.TotalRamBytes=128GB;$h.AvailableRamBytes=120GB;$h.ModelDiskFreeBytes=100GB
$c.SizeBytes=50GB
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).Status 'PENDING' 'larger than historical 43 GiB admitted'
$h.ModelDiskFreeBytes=64GB
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).Status 'DISK_ADMISSION_DEFERRED' 'actual disk reserve'
$h.ModelDiskFreeBytes=65GB
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).Status 'PENDING' 'exact remaining disk reserve'
$h.TotalRamBytes=16GB;$h.AvailableRamBytes=8GB;$h.ModelDiskFreeBytes=50GB
$c.SizeBytes=16GB
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).Status 'HARDWARE_INELIGIBLE' 'physical upper limit'
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).AvailableDeficitBytes 10GB 'large positive difference'
$c.Locality='UNVERIFIED'
Assert-Equal (Get-AdaptiveHardwareAdmission $c $h 1GB).Status 'METADATA_REQUIRED' 'unknown locality'
$configs=@(Get-AdaptiveInitialConfigurations 12 8192 -GpuAvailable)
Assert-Equal ($configs.Id -join ',') 'auto-gpu,cpu' 'endpoints first'
Assert-Equal $configs[0].Threads 6 'GPU prior'
Assert-Equal $configs[0].Context 2048 'always start at 2K'
Assert-Equal $configs[1].Context 2048 'CPU also starts at 2K'
Assert-Equal $configs[1].Threads 8 'CPU prior'
Assert-Equal @(Get-AdaptiveInitialConfigurations 4 2048).Count 1 'CPU only'
Assert-Equal @(Get-AdaptiveInitialConfigurations 4 1024).Count 0 'unsupported context'
function New-M([string]$Id,[double]$A,[double]$B,[string]$Status='OK'){
    @{Id=$Id;Status=$Status;Samples=@(@{Status='OK';Rate=$A;OutputTokens=64;DoneReason='length'},@{Status='OK';Rate=$B;OutputTokens=64;DoneReason='length'})}
}
$ids=@('auto-gpu','cpu')
$ms=@((New-M 'auto-gpu' 4.1 4.2),(New-M 'cpu' 4.7 4.8))
$d=Get-AdaptiveScreenDecision $ids $ms -BoundedSearchFinished
Assert-Equal $d.Status 'BELOW_PERFORMANCE_FLOOR' 'all confirmed below'
Assert-Equal $d.Prune $true 'prune'
Assert-Equal $d.WinnerId 'cpu' 'best minimum'
Assert-Equal (Get-AdaptiveScreenDecision $ids $ms).Prune $false 'search unfinished'
Assert-Equal (Get-AdaptiveScreenDecision $ids @($ms[0]) -BoundedSearchFinished).Prune $false 'missing endpoint'
$ms[0].Status='RAM_LIMIT'
Assert-Equal (Get-AdaptiveScreenDecision $ids $ms -BoundedSearchFinished).Prune $false 'load failure not evidence'
$ms[0]=New-M 'auto-gpu' 5 5.1
Assert-Equal (Get-AdaptiveScreenDecision $ids $ms -BoundedSearchFinished).Prune $false 'exact five'
$ms[0]=New-M 'auto-gpu' 10 10.1
$d=Get-AdaptiveScreenDecision $ids $ms -BoundedSearchFinished
Assert-Equal $d.Status 'NORMAL_ADAPTIVE' 'exact ten'
Assert-Equal $d.QualityEligible $false 'short screening cannot admit quality'
$nodes=@(@{Name='a:8b';Family='a';ParametersB=8;Status='PENDING'},@{Name='a:2b';Family='a';ParametersB=2;Status='PENDING'},@{Name='b:3b';Family='b';ParametersB=3;Status='PENDING'})
Assert-Equal (Get-AdaptiveNextCandidate $nodes).Name 'a:2b' 'smallest first'
Assert-Equal (Get-AdaptiveNextCandidate $nodes @('a')).Name 'b:3b' 'fair family scheduling'
$nodes[1].Status='SKIPPED_ANCESTOR_BELOW_FLOOR'
Assert-Equal (Get-AdaptiveNextCandidate $nodes @('b')).Name 'a:8b' 'skip pruned nodes'
$orderedNodes=@([ordered]@{Name='a:8b';Family='a';ParametersB=8;Status='PENDING'},[ordered]@{Name='a:2b';Family='a';ParametersB=2;Status='PENDING'},[ordered]@{Name='b:3b';Family='b';ParametersB=3;Status='PENDING'})
Assert-Equal (Get-AdaptiveNextCandidate $orderedNodes).Name 'a:2b' 'ordered smallest first'
Assert-Equal (Get-AdaptiveNextCandidate $orderedNodes @('a')).Name 'b:3b' 'ordered fair family scheduling'
$smallFirst=@([ordered]@{Name='aaa:3b';Family='aaa';ParametersB=3;Status='PENDING'},[ordered]@{Name='zzz:135m';Family='zzz';ParametersB=0.135;Status='PENDING'})
Assert-Equal (Get-AdaptiveNextCandidate $smallFirst).Name 'zzz:135m' 'smallest among equally unserved families'
Assert-Equal (Get-AdaptiveNextCandidate $smallFirst @('zzz')).Name 'aaa:3b' 'family fairness precedes size'
# Retry only transient RAM decisions; no wait under emergency, permanent
# denial, disk denial, or when insufficient campaign time remains.
$script:admissionAttempts=0;$script:waits=0
$operation={ $script:admissionAttempts++;@{Status='RAM_ADMISSION_DEFERRED'} }
$waitFixture={ $script:waits++ }
$deadline=[datetime]::UtcNow.AddMinutes(5)
$retry=Invoke-AdaptiveRamAdmissionRetry $operation $deadline {2GB} -AdmissionDelay $waitFixture
Assert-Equal $retry.Status 'RAM_ADMISSION_DEFERRED' 'persistent pressure remains retryable'
Assert-Equal $script:admissionAttempts 4 'bounded initial plus three attempts'
Assert-Equal $script:waits 3 'bounded wait count'
$script:admissionAttempts=0;$script:waits=0
$retry=Invoke-AdaptiveRamAdmissionRetry $operation $deadline {400MB} -AdmissionDelay $waitFixture
Assert-Equal $script:admissionAttempts 1 'emergency no new retry'
Assert-Equal $script:waits 0 'emergency no wait'
$retry=Invoke-AdaptiveRamAdmissionRetry $operation ([datetime]::UtcNow.AddSeconds(60)) {2GB} -AdmissionDelay $waitFixture
Assert-Equal $script:admissionAttempts 2 'deadline only initial read-only admission'
Assert-Equal $script:waits 0 'deadline no delay'
$script:admissionAttempts=0;$script:waits=0;$script:retryFree=2GB
$retry=Invoke-AdaptiveRamAdmissionRetry $operation $deadline {$script:retryFree} -AdmissionDelay {$script:waits++;$script:retryFree=400MB}
Assert-Equal $retry.Status 'RAM_ADMISSION_DEFERRED' 'pressure becoming emergency remains deferred'
Assert-Equal $script:admissionAttempts 1 'no admission retry after emergency transition'
Assert-Equal $script:waits 1 'emergency stops immediately after first wait'
foreach($denial in @('HARDWARE_INELIGIBLE','DISK_ADMISSION_DEFERRED','METADATA_REQUIRED','PENDING')){
    $retry=Invoke-AdaptiveRamAdmissionRetry {@{Status=$denial}} $deadline {throw 'non-RAM must not sample'} -AdmissionDelay {throw 'non-RAM must not wait'}
    Assert-Equal $retry.Status $denial 'non-RAM admission unchanged'
}
Write-Host "$script:Checks hardware and scheduler assertions passed."

$preferredNodes=@(
    [ordered]@{Name='smollm2:135m';Family='smollm2';ParametersB=0.135;Status='PENDING'},
    [ordered]@{Name='qwen2.5:1.5b';Family='qwen2.5';ParametersB=1.5;Status='PENDING';SelectionDecision=@{Status='SELECTION_CANDIDATE';ActualDeveloper='Alibaba / Qwen';Confidence='PUBLISHER_DOCUMENTED_OLLAMA_DISTRIBUTION'}},
    [ordered]@{Name='qwen2.5:0.5b';Family='qwen2.5';ParametersB=0.5;Status='PENDING';SelectionDecision=@{Status='SELECTION_CANDIDATE';ActualDeveloper='Alibaba / Qwen';Confidence='PUBLISHER_DOCUMENTED_OLLAMA_DISTRIBUTION'}}
)
Assert-Equal (Get-AdaptiveNextCandidate $preferredNodes -PreferredInitialDeveloper 'Alibaba / Qwen').Name 'qwen2.5:0.5b' 'owner first verified Qwen priority, ascending size'
Assert-Equal (Get-AdaptiveNextCandidate $preferredNodes @('qwen2.5') -PreferredInitialDeveloper 'Alibaba / Qwen').Name 'smollm2:135m' 'fairness resumes after first attempt'
Assert-Equal (Get-AdaptiveNextCandidate $preferredNodes).Name 'smollm2:135m' 'default scheduler unchanged'
$preferredNodes[1].SelectionDecision.Confidence='TEMPORARY_NAME_ONLY_NOT_WEIGHT_PROOF'
$preferredNodes[2].SelectionDecision.Status='SELECTION_REVIEW_REQUIRED'
Assert-Equal (Get-AdaptiveNextCandidate $preferredNodes -PreferredInitialDeveloper 'Alibaba / Qwen').Name 'smollm2:135m' 'no priority on unverified or temporary source'
