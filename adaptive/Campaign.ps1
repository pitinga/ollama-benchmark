#requires -Version 7.2
# Installed-only pilot catalog. No model pull, deletion or inferred family
# equivalence. Official remote discovery/enrichment remains a separate stage.
function Get-AdaptiveInstalledPilotCatalog {
    param([Parameter(Mandatory)][datetime]$DeadlineUtc,
        [scriptblock]$Request={param($path,$body,$timeout,$deadline) Invoke-AdaptiveLocalRequest $path $body $timeout $deadline},[switch]$Frontier)
    $fp=if($Frontier){Get-AdaptiveFrontierPolicy}
    $minimum=if($Frontier){$fp.MinimumContext}else{(Get-AdaptivePolicy).LegacyReviewContext}
    $maximum=if($Frontier){$fp.TargetContext}else{(Get-AdaptivePolicy).ContextSteps[-1]}
    $tags=& $Request '/api/tags' $null 30 $DeadlineUtc
    if ($tags.Data.models -isnot [array] -and $tags.Data.models -isnot [System.Collections.IList]) {throw 'CATALOG: invalid installed inventory.'}
    $rows=[Collections.Generic.List[object]]::new()
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($m in @($tags.Data.models|Sort-Object name)) {
        $name=[string]$m.name
        if (!$name -or !$seen.Add($name)) {throw 'CATALOG: empty or duplicate exact tag.'}
        $family=($name -split ':',2)[0]
        $tag=if($name.Contains(':')){($name -split ':',2)[1]}else{'latest'}
        $candidate=[ordered]@{Name=$name;Family=$family;Tag=$tag;Digest=(ConvertTo-AdaptiveDigest $m.digest)
            SizeBytes=$m.size;Installed=$true;Status='METADATA_REQUIRED';Locality='UNVERIFIED';TextGeneration=$null
            ParametersB=$null;Architecture=$null;Quantization=$null;Release=$null;ModelKind=$null;Tuning=$null;BackendProfile=$null
            MaxContext=$null;Blocks=$null;KvHeads=$null;KeyLength=$null;ValueLength=$null;HybridGeometry=$null;ExpertGeometry=$null;ActiveParametersB=$null}
        if ($name -match '(?i)(:cloud$|-cloud(?::|$)|@cloud)' -or $m.remote_model -or $m.remote_host) {
            $candidate.Status='EXCLUDED_REMOTE';$rows.Add($candidate);continue
        }
        if (!$candidate.Digest -or $m.size -le 0) {$rows.Add($candidate);continue}
        if ($DeadlineUtc -le [datetime]::UtcNow.AddSeconds(30)) {throw 'TIME_BUDGET: installed catalog incomplete.'}
        $show=(& $Request '/api/show' @{model=$name} 30 $DeadlineUtc).Data
        if ($show.remote_model -or $show.remote_host -or $show.details.remote_model -or $show.details.remote_host -or 'cloud' -cin @($show.capabilities)) {
            $candidate.Status='EXCLUDED_REMOTE';$rows.Add($candidate);continue
        }
        $candidate=Merge-AdaptiveInstalledMetadata $candidate $m $show
        $arch=[string]$candidate.Architecture
        $info=$show.model_info
        if ($candidate.Quantization -and $candidate.Quantization -notin (Get-AdaptivePolicy).AllowedWeightQuantizations) {$candidate.Status='EXCLUDED_WEIGHT_QUANTIZATION'}
        elseif ($candidate.TextGeneration -ne $true) {$candidate.Status='UNSUPPORTED_PROFILE'}
        elseif ($arch -and $info."$arch.context_length" -ge $minimum) {
            $candidate.MaxContext=[int][math]::Min($maximum,[double]$info."$arch.context_length")
            $candidate.Blocks=Get-AdaptiveGeometryInteger $info."$arch.block_count" 1 1024
            if ($candidate.Blocks) {
                $candidate.KvHeads=Get-AdaptiveLayerDimension $info."$arch.attention.head_count_kv" $candidate.Blocks
                $candidate.KeyLength=Get-AdaptiveLayerDimension $info."$arch.attention.key_length" $candidate.Blocks
                $candidate.ValueLength=Get-AdaptiveLayerDimension $info."$arch.attention.value_length" $candidate.Blocks
                # Only use the conventional scalar fallback if the field is
                # absent; invalid explicit geometry must not be replaced.
                $headDimension=Get-AdaptiveHeadDimensionFallback $info $arch $candidate.Blocks
                if ($headDimension) {
                    if ($null -eq $info."$arch.attention.key_length") {$candidate.KeyLength=$headDimension}
                    if ($null -eq $info."$arch.attention.value_length") {$candidate.ValueLength=$headDimension}
                }
                $candidate.HybridGeometry=Get-AdaptiveHybridGeometry $info $arch
                $candidate.ExpertGeometry=Get-AdaptiveExpertGeometry $info $arch
                if ($candidate.ExpertGeometry) {$candidate.ModelKind='moe'}
                elseif ($arch -ceq 'qwen35' -and $candidate.HybridGeometry -and !$info."$arch.expert_count") {$candidate.ModelKind='dense'}
                # Release, tuning, backend and active parameters remain
                # unknown unless independently verified. No branch pruning.
            }
            if ($candidate.Quantization -and (Get-AdaptiveContextBufferEstimate $candidate $minimum)) {
                $candidate.Status=if($candidate.Quantization -ieq 'Q5_K_M'){'WAITING_Q4_EVIDENCE'}else{'PENDING'}
            }
        }
        $rows.Add($candidate)
    }
    $aliases=@(Get-AdaptiveDigestAliases $rows.ToArray())
    foreach ($alias in $aliases) {
        $row=$rows|Where-Object {$_.Name -ceq $alias.Name}|Select-Object -First 1
        if ($row.Status -in @('PENDING','WAITING_Q4_EVIDENCE')) {$row.Status='DUPLICATE_DIGEST';$row.CanonicalName=$alias.CanonicalName}
    }
    [ordered]@{SchemaVersion=1;Method='installed-only-pilot-v1';Coverage='INSTALLED_ONLY';Candidates=$rows.ToArray()}
}
function Get-AdaptiveDiskBytes {
    param([string]$Path)
    $full=[IO.Path]::GetFullPath($Path)
    if (![IO.Directory]::Exists($full)) {throw 'DISK: model or report directory missing.'}
    [IO.DriveInfo]::new([IO.Path]::GetPathRoot($full)).AvailableFreeSpace
}
function Get-AdaptivePilotHardware {
    if (!$IsWindows) {throw 'Pilot supports Windows only.'}
    $system=Get-CimInstance Win32_ComputerSystem -OperationTimeoutSec 10 -ErrorAction Stop
    $cpu=@(Get-CimInstance Win32_Processor -OperationTimeoutSec 10 -ErrorAction Stop|Sort-Object DeviceID|ForEach-Object {
        [ordered]@{Name=$_.Name;Cores=$_.NumberOfCores;LogicalCpus=$_.NumberOfLogicalProcessors}
    })
    $gpu=@(Get-CimInstance Win32_VideoController -OperationTimeoutSec 10 -ErrorAction Stop|Sort-Object PNPDeviceID|ForEach-Object {
        [ordered]@{Name=$_.Name;Driver=$_.DriverVersion;Status=$_.Status}
    })
    $os=Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 10 -ErrorAction Stop
    $logical=[int]($cpu.LogicalCpus|Measure-Object -Sum).Sum
    if ($system.TotalPhysicalMemory -le 0 -or $logical -lt 1) {throw 'HARDWARE: incomplete inventory.'}
    [ordered]@{CPU=$cpu;GPU=$gpu;RamBytes=[long]$system.TotalPhysicalMemory;LogicalCpus=$logical
        OS=[ordered]@{Version=$os.Version;Build=$os.BuildNumber};PowerShell=$PSVersionTable.PSVersion.ToString()
        GpuAvailable=(@($gpu|Where-Object {$_.Status -eq 'OK' -and $_.Name -notmatch 'Basic Display|Remote Display'}).Count -gt 0)
        DedicatedCreditBytes=0}
}
function Get-AdaptivePilotServerIdentity {
    # Bind checkpoints to the observed running server process, not the
    # caller's environment masquerading as an effective server profile.
    $listeners=@(Get-NetTCPConnection -State Listen -LocalPort 11434 -ErrorAction Stop|Where-Object {$_.LocalAddress -in @('127.0.0.1','0.0.0.0','::','::1')})
    $owners=@($listeners.OwningProcess|Sort-Object -Unique)
    if ($owners.Count -ne 1) {throw 'PROFILE: ambiguous Ollama listener.'}
    $process=Get-Process -Id $owners[0] -ErrorAction Stop
    if ($process.ProcessName -notmatch '^ollama( app)?$' -or !$process.Path) {throw 'PROFILE: unexpected server executable.'}
    [ordered]@{Mode='UNCHANGED_EXISTING_SERVER_PILOT';ProcessId=$process.Id;StartedUtc=$process.StartTime.ToUniversalTime().ToString('o')
        ExecutableSha256=(Get-FileHash -LiteralPath $process.Path -Algorithm SHA256).Hash.ToLowerInvariant()
        EffectiveAdvancedOptions='UNVERIFIED';Backend='OBSERVED_ALLOCATION_ONLY'}
}
function Invoke-AdaptivePerformanceCampaign {
    param([Parameter(Mandatory)]$Catalog,[Parameter(Mandatory)]$Store,[Parameter(Mandatory)]$Hardware,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,[Parameter(Mandatory)][scriptblock]$Measure,
        [datetime]$SessionStartUtc=([datetime]::UtcNow),[switch]$ExportSanitized,[switch]$EnableVerifiedMMap,$PrivateQ5Authorization,[switch]$EnableVerifiedDraft,[switch]$ScreenOnly,[switch]$Frontier)
    $campaignPolicy=if($Frontier){Get-AdaptiveFrontierPolicy}
    if($Frontier){
        $campaignIdentity=Read-AdaptiveStageJson (Join-Path $Store.Directory 'identity.json')
        if($campaignIdentity.Methodology -cne $campaignPolicy.Methodology -or $campaignIdentity.PolicySha256 -cne $campaignPolicy.PolicySha256){throw 'POLICY: campaign configuration identity mismatch.'}
    }
    $queue=@($Catalog.Candidates|ForEach-Object {
        $copy=[ordered]@{};foreach($key in $_.Keys){$copy[$key]=$_[$key]};$copy
    })
    # Unique variable names avoid the nested qualification function's
    # dynamically scoped Measure/Store parameters shadowing the callback.
    $campaignMeasureService=$Measure
    $campaignEvidenceStore=$Store
    # Enforce the allowlist even when a future remote catalog supplies rows.
    foreach ($node in $queue) {
        if ($node.Status -eq 'PENDING') {
            if ($node.Quantization -notin (Get-AdaptivePolicy).AllowedWeightQuantizations) {$node.Status='EXCLUDED_WEIGHT_QUANTIZATION'}
            elseif ($node.Quantization -ieq 'Q5_K_M') {
                $authorized=$false
                if ($PrivateQ5Authorization -and $Catalog.Coverage -ceq 'SINGLE_PRIVATE_STAGED_MODEL_PILOT' -and $queue.Count -eq 1){
                    $id=Read-AdaptiveStageJson (Join-Path $Store.Directory 'identity.json')
                    $authorized=($id.Q5AuthorizationSha256 -ceq $PrivateQ5Authorization.Sha256 -and
                        $PrivateQ5Authorization.Record.CandidateDigest -ceq $node.Digest -and $id.ManifestDigest -ceq $node.Digest -and
                        $id.QueueIdentity -ceq $PrivateQ5Authorization.Record.Queue -and
                        (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $PrivateQ5Authorization.Record)) -ceq $PrivateQ5Authorization.Sha256)
                }
                if (!$authorized){$node.Status='WAITING_Q4_EVIDENCE'}
            }
        }
    }
    $history=[Collections.Generic.List[string]]::new()
    $results=[Collections.Generic.List[object]]::new()
    $summaryPath=Join-Path $Store.Directory 'performance-summary.json'
    $save={
        $snapshot=[ordered]@{Protocol='3.8';Campaign=$Store.IdentityHash;Coverage=$Catalog.Coverage
            Candidates=$queue;Qualifications=$results.ToArray();FamilyHistory=$history.ToArray();EvaluationStage=if($Frontier){if($ScreenOnly){$campaignPolicy.PhaseA}else{$campaignPolicy.PhaseB}}elseif($ScreenOnly){'SCREENING_2K'}else{'FULL'}
            TraversalFinished=(@($queue|Where-Object {$_.Status -in @('PENDING','WAITING_Q4_EVIDENCE')}).Count -eq 0)
            Completed=(@($queue|Where-Object {$_.Status -in @('PENDING','WAITING_Q4_EVIDENCE','METADATA_REQUIRED','REMOTE_METADATA_REQUIRED','REMOTE_REVIEW_REQUIRED','UNCONFIRMED','PROFILE_UNVERIFIED','RAM_ADMISSION_DEFERRED','DISK_ADMISSION_DEFERRED') -or $_.DeferredProbes -gt 0 -or $_.StopReason -in @('UNCONFIRMED','GENERATION_ERROR_DEFERRED')}).Count -eq 0)
            UpdatedUtc=[datetime]::UtcNow.ToString('o')}
        if($Frontier){$snapshot.PolicySha256=$campaignPolicy.PolicySha256}
        Write-AdaptiveAtomicBytes $summaryPath (Get-AdaptiveJsonBytes $snapshot) -Replace
        Write-AdaptiveCampaignReport $Store $snapshot $DeadlineUtc $SessionStartUtc -ExportSanitized:$ExportSanitized
    }
    & $save
    while ($DeadlineUtc -gt [datetime]::UtcNow.AddSeconds(60)) {
        $candidate=Get-AdaptiveNextCandidate $queue $history.ToArray()
        if (!$candidate -and @($queue|Where-Object Status -eq 'WAITING_Q4_EVIDENCE').Count) {
            Resolve-AdaptiveQ5Queue $queue $results.ToArray()
            & $save
            $candidate=Get-AdaptiveNextCandidate $queue $history.ToArray()
        }
        if (!$candidate) {break}
        $callback={param($c,$p) Invoke-AdaptiveCheckpointedProbe $campaignEvidenceStore $c $p $campaignMeasureService}
        $qualification=Invoke-AdaptiveModelQualification $candidate $Hardware.LogicalCpus -GpuAvailable:$Hardware.GpuAvailable -Measure $callback -EnableVerifiedMMap:$EnableVerifiedMMap -EnableVerifiedDraft:$EnableVerifiedDraft -ScreenOnly:$ScreenOnly -Frontier:$Frontier
        $candidate.Status=$qualification.Status
        $candidate.QualityEligible=$qualification.QualityEligible
        $candidate.MaximumQualifiedContext=$qualification.MaximumQualifiedContext
        $candidate.StopReason=$qualification.StopReason
        $candidate.DeferredProbes=@($qualification.Measurements|Where-Object {$_.Id -cnotmatch '^draft-' -and $_.Status -match 'DEFERRED|METADATA_REQUIRED|PROFILE_UNVERIFIED|EARLY_GENERATION_CANCELLED'}).Count
        $candidate.SpeculativeDeferredProbes=@($qualification.Measurements|Where-Object {$_.Id -cmatch '^draft-' -and $_.Status -match 'DEFERRED|METADATA_REQUIRED|PROFILE_UNVERIFIED|EARLY_GENERATION_CANCELLED'}).Count
        $results.Add($qualification);$history.Add($candidate.Family)
        foreach ($skipped in @(if(!$Frontier){Get-AdaptivePrunedDescendants $candidate $qualification $queue})) {
            $descendant=$queue|Where-Object {$_.Name -ceq $skipped.Name}|Select-Object -First 1
            $descendant.Status=$skipped.Status;$descendant.PrunedBy=$skipped.Ancestor
        }
        & $save
    }
    Get-Content -LiteralPath $summaryPath -Raw|ConvertFrom-Json -AsHashtable
}
