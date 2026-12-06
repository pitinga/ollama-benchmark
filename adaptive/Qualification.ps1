#requires -Version 7.2
# Model-level adaptive orchestration. The injected measurement service must
# enforce deadline, exact digest/options, ownership, checkpointing and resource
# guards. No generated code is executed by this module.
function New-AdaptiveProbe {
    param([string]$Id,[int]$Gpu,[int]$Threads,[int]$Context,[int]$Batch=0,[string]$Kind='Screen')
    [pscustomobject]@{
        Id=$Id;Gpu=$Gpu;Threads=$Threads;Context=$Context;Batch=$Batch;Kind=$Kind
        InputTarget=if($Kind -eq 'Screen'){512}else{[int][math]::Floor($Context*0.65)}
        OutputTarget=if($Kind -eq 'Screen'){64}else{192}
        Repeats=2;Retrieval=($Kind -eq 'Context');Thinking=$false
    }
}
function Get-AdaptiveContextDecision {
    param([Parameter(Mandatory)]$Probe,[Parameter(Mandatory)]$Measurement)
    $valid=$Measurement.Status -ceq 'OK' -and $Measurement.Id -ceq $Probe.Id -and $Measurement.Context -eq $Probe.Context -and
        $Measurement.RetrievalPassed -eq $true -and $Measurement.Stable -eq $true
    $samples=@($Measurement.Samples)
    if ($samples.Count -lt 2) {$valid=$false}
    foreach ($s in $samples) {
        # Actual input count must represent the target: accept tokenizer variation,
        # never a short prompt masquerading as a long-context workload.
        if ($s.Status -cne 'OK' -or $s.InputTokens -lt [math]::Floor($Probe.InputTarget*0.8) -or
            $s.OutputTokens -lt $Probe.OutputTarget -or $s.DoneReason -cnotin @('stop','length')) {$valid=$false}
    }
    $d=Get-AdaptiveRateDecision -Samples $samples -RepresentativeContext:$valid -RetrievalPassed:$valid -Stable:$valid
    $d.ContextEvidenceValid=[bool]($valid -and $d.ValidSamples -eq $samples.Count)
    if (!$d.ContextEvidenceValid) {$d.QualityEligible=$false}
    $d
}
function Invoke-AdaptiveModelQualification {
    param(
        [Parameter(Mandatory)]$Candidate,
        [Parameter(Mandatory)][int]$LogicalCpus,
        [Parameter(Mandatory)][scriptblock]$Measure,
        [switch]$GpuAvailable
    )
    $maxContext=[int]$Candidate.MaxContext
    $initial=@(Get-AdaptiveInitialConfigurations $LogicalCpus $maxContext -GpuAvailable:$GpuAvailable)
    $probes=[System.Collections.Generic.List[object]]::new()
    $measurements=[System.Collections.Generic.List[object]]::new()
    $result=[ordered]@{Name=$Candidate.Name;Digest=$Candidate.Digest;Status='UNSUPPORTED_PROFILE';Prune=$false;QualityEligible=$false;QualityContext=$null;QualitySettings=$null;Screen=$null;ContextResults=@();RepresentativeTuningAttempts=0;RepresentativeBestDecision=$null;RepresentativeBestSettings=$null;Probes=@();Measurements=@()}
    if (!$initial.Count) {return $result}
    foreach ($c in $initial) {
        $probe=New-AdaptiveProbe $c.Id $c.Gpu $c.Threads $c.Context
        $m=& $Measure $Candidate $probe
        if ($null -eq $m -or $m.Id -cne $probe.Id) {throw 'Measurement identity mismatch.'}
        $probes.Add($probe);$measurements.Add($m)
    }
    $screen=Get-AdaptiveScreenDecision @($probes.Id) $measurements.ToArray()
    # At most two additional configurations. Test auto threads and one
    # representative hybrid (if available); no Cartesian product.
    if ($screen.Status -ne 'NORMAL_ADAPTIVE') {
        $ctx=$initial[0].Context
        $rescue=@()
        if ($GpuAvailable) {
            $rescue+=New-AdaptiveProbe 'gpu-auto-threads' -1 0 $ctx
            if ($Candidate.Blocks -gt 1) {
                $rescue+=New-AdaptiveProbe 'hybrid-mid' ([int][math]::Floor($Candidate.Blocks/2)) ([math]::Min(8,$LogicalCpus)) $ctx
            } else {$rescue+=New-AdaptiveProbe 'cpu-auto-threads' 0 0 $ctx}
        } else {
            $rescue+=New-AdaptiveProbe 'cpu-auto-threads' 0 0 $ctx
            $threads=[math]::Min(4,$LogicalCpus)
            if ($threads -ne $initial[0].Threads) {$rescue+=New-AdaptiveProbe 'cpu-low-threads' 0 $threads $ctx}
        }
        foreach ($probe in $rescue) {
            $m=& $Measure $Candidate $probe
            if ($null -eq $m -or $m.Id -cne $probe.Id) {throw 'Measurement identity mismatch.'}
            $probes.Add($probe);$measurements.Add($m)
            $screen=Get-AdaptiveScreenDecision @($probes.Id) $measurements.ToArray()
            if ($screen.Status -eq 'NORMAL_ADAPTIVE') {break}
        }
    }
    $screen=Get-AdaptiveScreenDecision @($probes.Id) $measurements.ToArray() -BoundedSearchFinished
    $result.Screen=$screen;$result.Status=$screen.Status;$result.Prune=$screen.Prune
    # A 5..10 t/s short-screen candidate deserves representative-context
    # optimization, not just short-context rescue. A sub-floor or completely
    # unconfirmed result does not authorize expensive context work.
    if (!$screen.Prune -and $screen.WinnerId -and $screen.MaximumRate -ge 5) {
        $policy=Get-AdaptivePolicy
        $winner=$probes|Where-Object {$_.Id -ceq $screen.WinnerId}|Select-Object -First 1
        $representative=if($maxContext -ge 8192){8192}elseif($maxContext -ge 4096){4096}else{2048}
        $fallback=($representative -lt 8192)
        $probe=New-AdaptiveProbe "context-$representative" $winner.Gpu $winner.Threads $representative $winner.Batch 'Context'
        $m=& $Measure $Candidate $probe
        if ($null -eq $m -or $m.Id -cne $probe.Id) {throw 'Measurement identity mismatch.'}
        $probes.Add($probe);$measurements.Add($m)
        $decision=Get-AdaptiveContextDecision $probe $m
        $result.ContextResults+=@([pscustomobject]@{Context=$representative;ProbeId=$probe.Id;Decision=$decision;Fallback=$fallback})
        $bestProbe=$probe;$bestDecision=$decision
        # Compare one lever at a time at the same representative context and
        # workload. Keep the best repeatable, valid baseline. Do not multiply
        # thread, GPU and batch settings into a full matrix.
        $seen=[System.Collections.Generic.HashSet[string]]::new()
        $null=$seen.Add("$($probe.Gpu)/$($probe.Threads)/$($probe.Batch)")
        $attempts=0
        if (!$decision.QualityEligible) {
            foreach ($lever in @('threads-auto','threads-alternate','placement','batch-256','batch-512')) {
                if ($attempts -ge $policy.RepresentativeTuningMaxAlternatives) {break}
                $g=$bestProbe.Gpu;$threads=$bestProbe.Threads;$batch=$bestProbe.Batch
                switch ($lever) {
                    'threads-auto' {$threads=0}
                    'threads-alternate' {
                        $threads=if($bestProbe.Threads -eq [math]::Min(4,$LogicalCpus)){[math]::Min(8,$LogicalCpus)}else{[math]::Min(4,$LogicalCpus)}
                    }
                    'placement' {
                        if (!$GpuAvailable) {continue}
                        $g=if($bestProbe.Gpu -ne -1){-1}elseif($Candidate.Blocks -gt 1){[int][math]::Floor($Candidate.Blocks*0.75)}else{0}
                    }
                    'batch-256' {$batch=256}
                    'batch-512' {$batch=512}
                }
                if (!$seen.Add("$g/$threads/$batch")) {continue}
                $attempts++
                $probe=New-AdaptiveProbe "tune-$representative-$lever" $g $threads $representative $batch 'Context'
                $m=& $Measure $Candidate $probe
                if ($null -eq $m -or $m.Id -cne $probe.Id) {throw 'Measurement identity mismatch.'}
                $probes.Add($probe);$measurements.Add($m)
                $decision=Get-AdaptiveContextDecision $probe $m
                $result.ContextResults+=@([pscustomobject]@{Context=$representative;ProbeId=$probe.Id;Decision=$decision;Fallback=$fallback})
                if ($decision.QualityEligible -or ($decision.ContextEvidenceValid -and
                    (!$bestDecision.ContextEvidenceValid -or $decision.MinimumRate -gt $bestDecision.MinimumRate))) {
                    $bestProbe=$probe;$bestDecision=$decision
                }
                if ($bestDecision.QualityEligible) {break}
            }
        }
        $result.RepresentativeTuningAttempts=$attempts
        $result.RepresentativeBestDecision=$bestDecision
        $result.RepresentativeBestSettings=$bestProbe
        if ($bestDecision.QualityEligible) {
            $result.QualityEligible=$true
            $result.QualityContext=$representative
            $result.QualitySettings=$bestProbe
            $result.Status='QUALIFIED'
            # Only a qualified representative workload unlocks larger contexts.
            if (!$fallback) {
                foreach ($ctx in @(16384,32768)|Where-Object {$_ -le $maxContext}) {
                    $probe=New-AdaptiveProbe "context-$ctx" $bestProbe.Gpu $bestProbe.Threads $ctx $bestProbe.Batch 'Context'
                    $m=& $Measure $Candidate $probe
                    if ($null -eq $m -or $m.Id -cne $probe.Id) {throw 'Measurement identity mismatch.'}
                    $probes.Add($probe);$measurements.Add($m)
                    $decision=Get-AdaptiveContextDecision $probe $m
                    $result.ContextResults+=@([pscustomobject]@{Context=$ctx;ProbeId=$probe.Id;Decision=$decision;Fallback=$false})
                    if (!$decision.QualityEligible) {break}
                }
            }
        } else {
            $result.Status=if ($screen.Status -eq 'NORMAL_ADAPTIVE'){'CONTEXT_NOT_QUALIFIED'}else{'REDUCED_TUNING_EXHAUSTED'}
        }
    }
    $result.Probes=$probes.ToArray();$result.Measurements=$measurements.ToArray()
    $result
}
