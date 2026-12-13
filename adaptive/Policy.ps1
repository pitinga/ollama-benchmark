#requires -Version 7.2
# Pure V3.8 policy. No API calls, filesystem mutation or historical migration.
. (Join-Path $PSScriptRoot 'Identity.ps1')
# Canonical current benchmark configuration. The raw file hash binds
# PowerShell, Python, campaign and queue receipts to the same configuration.
$script:AdaptiveBenchmarkPolicyPath=Join-Path $PSScriptRoot 'benchmark-policy.json'
$script:AdaptiveBenchmarkPolicyHash=$null
function Read-AdaptiveFrontierPolicy {
    param([Parameter(Mandatory)][string]$Path)
    $bytes=[IO.File]::ReadAllBytes($Path)
    if(!$bytes.Length -or $bytes.Length -gt 16384){throw 'POLICY: invalid configuration size.'}
    $raw=[Text.UTF8Encoding]::new($false,$true).GetString($bytes).TrimStart([char]0xfeff)
    $c=ConvertFrom-Json -InputObject $raw -AsHashtable -ErrorAction Stop
    $keys=@('MinimumContext','TargetContext','MinimumTokensPerSecond','KvCaches','WeightQuantizations','DesiredWeight','TuningAlternatives','TtftDecisionEnabled','RetrievalDecisionEnabled','PromptFraction','OutputTokens','Repeats','RamReserveBytes','RamEmergencyBytes')
    if($c -isnot [Collections.IDictionary] -or $c.Count -ne $keys.Count -or @($keys|Where-Object {$_ -cnotin @($c.Keys)}).Count){throw 'POLICY: unexpected configuration fields.'}
    foreach($key in @('MinimumContext','TargetContext','TuningAlternatives','OutputTokens','Repeats','RamReserveBytes','RamEmergencyBytes')){
        if($c[$key] -isnot [int] -and $c[$key] -isnot [long]){throw "POLICY: invalid integer $key."}
    }
    foreach($key in @('MinimumTokensPerSecond','PromptFraction')){
        if(($c[$key] -isnot [int] -and $c[$key] -isnot [long] -and $c[$key] -isnot [double]) -or ![double]::IsFinite([double]$c[$key])){throw "POLICY: invalid number $key."}
    }
    if($c.MinimumContext -lt 8192 -or $c.TargetContext -gt 65536 -or $c.MinimumContext -ge $c.TargetContext -or
        $c.MinimumTokensPerSecond -le 0 -or $c.TuningAlternatives -lt 1 -or $c.TuningAlternatives -gt 8 -or
        $c.PromptFraction -lt 0.5 -or $c.PromptFraction -gt 0.8 -or $c.OutputTokens -lt 64 -or
        $c.OutputTokens -gt ($c.MinimumContext*(1-$c.PromptFraction)-128) -or $c.Repeats -lt 2 -or $c.Repeats -gt 10 -or
        $c.TtftDecisionEnabled -isnot [bool] -or $c.TtftDecisionEnabled -or $c.RetrievalDecisionEnabled -isnot [bool] -or
        $c.RamReserveBytes -lt 1GB -or $c.RamReserveBytes -gt 64GB -or $c.RamEmergencyBytes -lt 512MB -or $c.RamEmergencyBytes -ge $c.RamReserveBytes){throw 'POLICY: unsupported or unsafe benchmark configuration.'}
    # Supported ordered prefixes preserve the first-cache Q4 proof required
    # for Q5 authorization. Extending supported algorithms needs engineering.
    $supportedCaches=@('q4_0','q8_0')
    $supportedWeights=@('Q2_K','Q3_K_M','Q4_K_M','Q5_K_M')
    $caches=@($c.KvCaches);$weights=@($c.WeightQuantizations)
    if($c.KvCaches -isnot [Collections.IList] -or $c.WeightQuantizations -isnot [Collections.IList] -or
        !$caches.Count -or $caches.Count -gt $supportedCaches.Count -or !$weights.Count -or $weights.Count -gt $supportedWeights.Count -or
        ($caches -join ',') -cne ($supportedCaches[0..($caches.Count-1)] -join ',') -or
        ($weights -join ',') -cne ($supportedWeights[0..($weights.Count-1)] -join ',') -or
        $c.DesiredWeight -cnotin $weights){throw 'POLICY: unsupported cache/weight order.'}
    [ordered]@{Methodology='FRONTIER_POLICY_V2';PolicySha256=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
        MinimumContext=[int]$c.MinimumContext;TargetContext=[int]$c.TargetContext;Contexts=@([int]$c.MinimumContext,[int]$c.TargetContext)
        MinimumRate=[double]$c.MinimumTokensPerSecond;Caches=$caches;Weights=$weights
        InitialWeight=$weights[0];InitialCache=$caches[0];TuningAlternatives=[int]$c.TuningAlternatives;TtftDecisionEnabled=$false;RetrievalDecisionEnabled=$c.RetrievalDecisionEnabled
        DesiredWeight=$c.DesiredWeight;TargetWeight=$weights[-1];TargetCache=$caches[-1]
        PromptFraction=[double]$c.PromptFraction;OutputTokens=[int]$c.OutputTokens;Repeats=[int]$c.Repeats
        RamReserveBytes=[long]$c.RamReserveBytes;RamEmergencyBytes=[long]$c.RamEmergencyBytes
        PhaseA='FRONTIER_A';PhaseB='FRONTIER_B'}
}
function Get-AdaptiveFrontierPolicy {
    $current=Read-AdaptiveFrontierPolicy $script:AdaptiveBenchmarkPolicyPath
    if($script:AdaptiveBenchmarkPolicyHash -and $script:AdaptiveBenchmarkPolicyHash -cne $current.PolicySha256){throw 'POLICY: configuration changed during execution; start a new session.'}
    $script:AdaptiveBenchmarkPolicyHash=$current.PolicySha256
    $current
}

function Get-AdaptivePolicy {
    param([switch]$Frontier)
    $frontierPolicy=Get-AdaptiveFrontierPolicy
    [ordered]@{
        Protocol = '3.8'
        ReserveRamBytes = $frontierPolicy.RamReserveBytes
        EmergencyRamBytes = $frontierPolicy.RamEmergencyBytes
        ModelDiskReserveBytes = [long]15GB
        ReportDiskReserveBytes = [long]5GB
        PruneBelowTokensPerSecond = if($Frontier){$frontierPolicy.MinimumRate}else{5.0}
        QualityMinTokensPerSecond = if($Frontier){$frontierPolicy.MinimumRate}else{10.0}
        MinimumConfirmationSamples = if($Frontier){$frontierPolicy.Repeats}else{2}
        QuickOutputTokens = if($Frontier){$frontierPolicy.OutputTokens}else{64}
        RetrievalDecisionEnabled = if($Frontier){$frontierPolicy.RetrievalDecisionEnabled}else{$true}
        PerformanceWorkload = 'RAW_CODE_CONTINUATION_V1'
        GenerationWallBudgetMultiplier = 2.0
        GenerationWallBudgetGraceSec = 15.0
        ContextSteps = if($Frontier){$frontierPolicy.Contexts}else{@(2048,4096,8192,16384,32768,65536)}
        LegacyReviewContext = 2048 # immutable GGUF metadata receipt baseline
        FunctionalMinContext = if($Frontier){$frontierPolicy.MinimumContext}else{16384}
        CompressionComparisonQuantizations = @('Q3_K_M','Q2_K')
        ReferenceWeightQuantization = 'Q4_K_M'
        ConditionalWeightQuantization = 'Q5_K_M'
        AllowedWeightQuantizations = if($Frontier){$frontierPolicy.Weights}else{@('Q4_K_M','Q3_K_M','Q2_K','Q5_K_M')}
        ConditionalWeightMarginBytes = [long]256MB
        PreferredKvCache = if($Frontier){$frontierPolicy.TargetCache}else{'q8_0'}
        AlternativeKvCache = if($Frontier){$frontierPolicy.InitialCache}else{'q4_0'}
        RungTuningMaxAlternatives = if($Frontier){$frontierPolicy.TuningAlternatives}else{8}
        MarginalGainFraction = 0.02
        MarginalStagnationLimit = 2
        BelowFloorConfirmationMaxAlternatives = 2
        OutputRoot = 'ollama-benchmark-adaptive'
        HistoricalRoot = 'ollama-benchmark-overnight'
    }
}
# CAT-02. The developer policy is a list of organizations, never a list
# of model families. A base model or distributor is not the actual author.
function Get-AdaptiveApprovedDevelopers {
    @('IBM','DeepSeek','Alibaba / Qwen','Microsoft','Google','Meta','Mistral AI','OpenAI','NVIDIA','Hugging Face',
        'Allen Institute for AI (Ai2)','Databricks','Moonshot AI','Agentica','BigCode')
}
# Publisher namespace hints are not a model/family allowlist or proof
# of actual training authorship. See the independently verified card rules.
function Get-AdaptivePublisherNamespaceMap {
    [ordered]@{'Qwen'='Alibaba / Qwen';'ibm-granite'='IBM';'deepseek-ai'='DeepSeek';'microsoft'='Microsoft'
        'google'='Google';'meta-llama'='Meta';'mistralai'='Mistral AI';'openai'='OpenAI';'nvidia'='NVIDIA'
        'HuggingFaceTB'='Hugging Face';'allenai'='Allen Institute for AI (Ai2)';'databricks'='Databricks'
        'moonshotai'='Moonshot AI';'agentica-org'='Agentica';'bigcode'='BigCode'}
}
function Test-AdaptiveRuleSourceReceipt {
    param($Candidate,$Evidence)
    $map=Get-AdaptivePublisherNamespaceMap
    if($Evidence.SourceReviewed -isnot [bool] -or $Evidence.SourceReviewed -or
        $Evidence.SourcePublisher -cnotin @($map.Keys) -or
        $Evidence.ActualDeveloper -cne $map[$Evidence.SourcePublisher] -or
        ($Evidence.BaseDeveloper -and $Evidence.BaseDeveloper -cne $Evidence.ActualDeveloper) -or
        $Evidence.SourceRuleId -cnotin @('QWEN_FIRST_PARTY_CARD_V1','QWEN_EMBEDDING_CARD_V1','EXPLICIT_DEVELOPER_INTENDED_USE_V1','IBM_CONVERSION_BASE_CARD_V1','HF_CONVERSION_BASE_CARD_V1') -or
        ($Evidence.SourceRuleId -cin @('QWEN_FIRST_PARTY_CARD_V1','QWEN_EMBEDDING_CARD_V1') -and $Evidence.SourcePublisher -cne 'Qwen') -or
        ($Evidence.SourceRuleId -ceq 'IBM_CONVERSION_BASE_CARD_V1' -and $Evidence.SourcePublisher -cne 'ibm-granite') -or
        ($Evidence.SourceRuleId -ceq 'HF_CONVERSION_BASE_CARD_V1' -and $Evidence.SourcePublisher -cne 'HuggingFaceTB') -or
        ($Evidence.SourceRuleId -cin @('IBM_CONVERSION_BASE_CARD_V1','HF_CONVERSION_BASE_CARD_V1') -and
            ($Evidence.BaseSourceRevision -cnotmatch '^https://huggingface\.co/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/blob/[a-f0-9]{40}/README\.md$' -or
                $Evidence.BaseSourceSha256 -cnotmatch '^[a-f0-9]{64}$' -or $Evidence.BaseSourceMetadataSha256 -cnotmatch '^[a-f0-9]{64}$')) -or
        $Evidence.SourceRepository -isnot [string] -or
        $Evidence.SourceRepository -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,95}/[A-Za-z0-9][A-Za-z0-9_.-]{0,95}$' -or
        $Evidence.SourceRepository -match '\.\.' -or
        $Evidence.SourceRepository.Split('/')[0] -cne $Evidence.SourcePublisher -or
        $Evidence.SourceCommit -cnotmatch '^[a-f0-9]{40}$' -or
        $Evidence.SourceRevision -cne "https://huggingface.co/$($Evidence.SourceRepository)/blob/$($Evidence.SourceCommit)/README.md" -or
        $Evidence.SourceMetadataSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $Evidence.ModelBlobDigest -cnotmatch '^[a-f0-9]{64}$' -or
        $Evidence.ModelBytes -isnot [ValueType] -or $Evidence.ModelBytes -is [bool] -or $Evidence.ModelBytes -le 0){return $false}
    $weights=@($Candidate.ModelWeightDescriptors)
    $weights.Count -eq 1 -and $weights[0].Digest -ceq $Evidence.ModelBlobDigest -and $weights[0].Bytes -eq $Evidence.ModelBytes
}
# Reviewed publisher documents, not a tag allowlist. Extract exact commands
# from the pinned bytes; never infer a developer from a family name. This
# path proves documented official distribution, NOT HF file equivalence.
function Get-AdaptiveRegistryPublicationDocuments {
    @(
        [ordered]@{Id='QWEN3_OLLAMA_DOCUMENTATION';Repository='QwenLM/Qwen3';Revision='7a2f61ffc7a20d47efcd2bf97f6f2bf52729042e'
            Path='README.md';GitBlob='d0b77b3169e32c9977e1df71eab589895507bc5e';Architecture='qwen3';Specialties=@('CODING','GENERAL','REASONING')},
        [ordered]@{Id='QWEN25_OLLAMA_DOCUMENTATION';Repository='QwenLM/Qwen3';Revision='7a2f61ffc7a20d47efcd2bf97f6f2bf52729042e'
            Path='docs/source/run_locally/ollama.md';GitBlob='42b447747b55f425b09fac14697a13fe9aabfb42';Architecture='qwen2';Specialties=@('GENERAL')}
    )
}
# Narrow publisher-documented Qwen2.5 instruct distribution. The exact
# registry variant has its own digest; the documented size is attribution,
# not an assertion of byte/tensor equality with another distribution.
function Get-AdaptiveDocumentedVariantParent {
    param($Document,$Candidate)
    if($Document.Id -cne 'QWEN25_OLLAMA_DOCUMENTATION' -or $Candidate.Family -cne 'qwen2.5' -or
        $Candidate.Name -cne "qwen2.5:$($Candidate.Tag)" -or
        $Candidate.MetadataSource -cne 'official-manifest-and-config-v1' -or
        $Candidate.RegistryManifestUrl -cne "https://registry.ollama.ai/v2/library/qwen2.5/manifests/$($Candidate.Tag)" -or
        $Candidate.Locality -cne 'REMOTE_LOCAL_WEIGHTS_VERIFIED' -or $Candidate.ConfigModelFamily -cne $Document.Architecture -or
        $Candidate.ModelFormat -cne 'gguf' -or $Candidate.DraftConfig -or $Candidate.Status -cne 'REMOTE_REVIEW_REQUIRED'){return}
    $tagMatch=[regex]::Match([string]$Candidate.Tag,'^(?<size>0\.5|1\.5|3|7|14|32|72)b-instruct-(?<weight>q[2345]_[kK](?:_[mM])?)$')
    if(!$tagMatch.Success -or $tagMatch.Groups['weight'].Value.ToUpperInvariant() -cne $Candidate.Quantization -or
        $Candidate.Quantization -cnotin @('Q2_K','Q3_K_M','Q4_K_M','Q5_K_M') -or
        ![double]::IsFinite([double]$Candidate.ParametersB) -or $Candidate.ParametersB -le 0){return}
    "qwen2.5:$($tagMatch.Groups['size'].Value)b"
}
function Test-AdaptiveDocumentedRegistryReceipt {
    param($Candidate,$Evidence)
    $docs=@(Get-AdaptiveRegistryPublicationDocuments|Where-Object Id -ceq $Evidence.PublicationDocumentId)
    if($docs.Count -ne 1){return $false}
    $doc=$docs[0]
    if($Evidence.PublicationScope -or $Evidence.PublisherTag){
        if($Evidence.PublicationScope -cne 'OFFICIAL_LIBRARY_QUANTIZED_DISTRIBUTION_V1' -or
            $Evidence.DocumentedTag -cne $Candidate.Name -or
            !$Evidence.PublisherTag -or (Get-AdaptiveDocumentedVariantParent $doc $Candidate) -cne $Evidence.PublisherTag){return $false}
    }
    if($Evidence.Method -cne 'PUBLISHER_DOCUMENTED_REGISTRY_V1' -or $Evidence.Name -cne $Candidate.Name -or
        $Evidence.ManifestDigest -cne $Candidate.Digest -or $Candidate.Digest -cnotmatch '^[a-f0-9]{64}$' -or
        $Evidence.SourceSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $Evidence.SourceReviewed -ne $true -or $Evidence.ActualDeveloper -cne 'Alibaba / Qwen' -or
        $Evidence.BaseDeveloper -cne 'Alibaba / Qwen' -or $Evidence.Distributor -cne 'Ollama' -or
        $Evidence.SourceRevision -cne "https://github.com/$($doc.Repository)/blob/$($doc.Revision)/$($doc.Path)" -or
        $Evidence.PublicationGitBlob -cne $doc.GitBlob -or ($Evidence.Specialties -join ',') -cne ($doc.Specialties -join ',') -or
        $Evidence.DocumentedTag -cnotmatch '^[a-z0-9][a-z0-9._-]*:[a-zA-Z0-9_][a-zA-Z0-9._-]*$' -or
        $Evidence.DocumentedTag.Split(':')[0] -cne $Candidate.Family -or
        $Evidence.RegistryConfigDigest -cne $Candidate.ConfigDigest -or $Candidate.ConfigDigest -cnotmatch '^[a-f0-9]{64}$' -or
        $Candidate.ConfigModelFamily -cne $doc.Architecture -or $Candidate.ModelFormat -cne 'gguf' -or
        $Evidence.ModelBlobDigest -cnotmatch '^[a-f0-9]{64}$' -or $Evidence.ModelBytes -le 0){return $false}
    $weights=@($Candidate.ModelWeightDescriptors)
    $weights.Count -eq 1 -and $weights[0].Digest -ceq $Evidence.ModelBlobDigest -and $weights[0].Bytes -eq $Evidence.ModelBytes
}

# V3.8 owner-approved temporary exception (2026-12-11). Namespace/name
# attribution, not upstream weight provenance. Remove after V3.8.1 redesign.
function Get-AdaptiveV38RepositoryNameDecision {
    param([string]$Repository)
    $developer=$null;$specialties=@()
    switch -Regex ($Repository) {
        '^google/medgemma-2-(26b-a4b|e4b)-it$' {$developer='Google';$specialties=@('OTHER');break}
        '^google/codegemma-(?:1\.1-)?(?:2b|7b)(?:-it)?-gguf$' {$developer='Google';$specialties=@('CODING');break}
        '^google/gemma-(?:(?:2b|7b)(?:-it)?(?:-gguf)?|1\.1-(?:2b|7b)-it-gguf|2-2b(?:-it)?-gguf|3-(?:1b|4b|12b|27b)-(?:it|pt)-qat-q4_0-gguf)$' {$developer='Google';$specialties=@('GENERAL');break}
        '^ibm-granite/(?:granite-docling-258m|granite-vision-3\.3-2b-chart2csv-preview)-gguf$' {$developer='IBM';$specialties=@('VISION');break}
        '^qwen/qwen2\.5-72b-instruct-gguf$' {$developer='Alibaba / Qwen';$specialties=@('GENERAL','CODING');break}
        '^meta-llama/llama-guard-3-8b$' {$developer='Meta';$specialties=@('SAFETY');break}
        '^mistralai/mathstral-7b-v0\.1$' {$developer='Mistral AI';$specialties=@('MATH');break}
        '^nvidia/llama-3\.1-nemotron-70b-reward$' {$developer='NVIDIA';$specialties=@('OTHER');break}
        '^databricks/dbrx-instruct$' {$developer='Databricks';$specialties=@('GENERAL','CODING');break}
        '^allenai/olmocr-7b-0225-preview-gguf$' {$developer='Allen Institute for AI (Ai2)';$specialties=@('VISION');break}
    }
    if(!$developer){return}
    [ordered]@{Repository=$Repository;ActualDeveloper=$developer;Specialties=$specialties
        Status=if('GENERAL' -cin $specialties -or 'CODING' -cin $specialties){'SELECTION_CANDIDATE'}else{'EXCLUDED_SPECIALTY'}
        Method='OWNER_APPROVED_NAME_REGEX_V38';Confidence='TEMPORARY_NAME_ONLY_NOT_WEIGHT_PROOF'}
}
function Get-AdaptiveV38ModelNameReceipt {
    param($Candidate)
    if($Candidate.Digest -cnotmatch '^[a-f0-9]{64}$' -or $Candidate.ConfigDigest -cnotmatch '^[a-f0-9]{64}$' -or
        $Candidate.MetadataSource -cne 'official-manifest-and-config-v1' -or
        $Candidate.Name -cne "$($Candidate.Family):$($Candidate.Tag)" -or $Candidate.ModelFormat -cne 'gguf'){return}
    $repo=$null;$architecture=$null
    switch -Regex ([string]$Candidate.Name) {
        '^gemma:(2b|7b)(?:-[a-z0-9_.-]+)?$' {$repo="google/gemma-$($Matches[1])-gguf";$architecture='gemma';break}
        '^codegemma:(2b|7b)(?:-[a-z0-9_.-]+)?$' {$repo="google/codegemma-$($Matches[1])-gguf";$architecture='gemma';break}
        '^gemma2:2b(?:-[a-z0-9_.-]+)?$' {$repo='google/gemma-2-2b-gguf';$architecture='gemma2';break}
        '^gemma3:(1b|4b|12b|27b)(?:-[a-z0-9_.-]+)?$' {$repo="google/gemma-3-$($Matches[1])-it-qat-q4_0-gguf";$architecture='gemma3';break}
        '^qwen2\.5:72b(?:-instruct)?(?:-q[0-9][a-z0-9_]*|-fp16|-bf16)?$' {$repo='Qwen/Qwen2.5-72B-Instruct-GGUF';$architecture='qwen2';break}
        '^medgemma2:(26b|e4b)(?:-[a-z0-9_.-]+)?$' {$repo=if($Matches[1] -ieq '26b'){'google/medgemma-2-26B-A4B-it'}else{'google/medgemma-2-E4B-it'};$architecture='gemma4';break}
        '^llama-guard3:8b(?:-[a-z0-9_.-]+)?$' {$repo='meta-llama/Llama-Guard-3-8B';$architecture='llama';break}
        '^mathstral:7b(?:-[a-z0-9_.-]+)?$' {$repo='mistralai/mathstral-7B-v0.1';$architecture='llama';break}
        '^dbrx:(?:132b(?:-instruct)?(?:-[a-z0-9_.-]+)?|instruct|latest)$' {$repo='databricks/dbrx-instruct';$architecture='dbrx';break}
    }
    if(!$repo -or $Candidate.ConfigModelFamily -cne $architecture){return}
    $rule=Get-AdaptiveV38RepositoryNameDecision $repo
    if(!$rule){return}
    [ordered]@{Method=$rule.Method;Name=$Candidate.Name;ManifestDigest=$Candidate.Digest;RegistryConfigDigest=$Candidate.ConfigDigest
        ActualDeveloper=$rule.ActualDeveloper;BaseDeveloper=$null;Distributor='Ollama';Specialties=@($rule.Specialties)
        SourceRepository=$repo;SourceRevision="https://huggingface.co/$repo";SourceReviewed=$false}
}

function Get-AdaptiveModelSelectionDecision {
    param($Candidate)
    $result=[ordered]@{Status='SELECTION_REVIEW_REQUIRED';Reason='SOURCE_REVIEW_MISSING';ActualDeveloper=$null;BaseDeveloper=$null
        Distributor=$null;Specialties=@();SourceRevision=$null;Confidence='UNVERIFIED'}
    $e=$Candidate.SelectionEvidence
    if(!$e){return $result}
    $result.Reason='SOURCE_REVIEW_INVALID'
    if($e.Method -ceq 'OWNER_APPROVED_NAME_REGEX_V38'){
        $expected=Get-AdaptiveV38ModelNameReceipt $Candidate
        if(!$expected -or $e -isnot [Collections.IDictionary] -or
            $Candidate.SelectionEvidenceSha256 -cnotmatch '^[a-f0-9]{64}$' -or
            (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $e)) -cne $Candidate.SelectionEvidenceSha256 -or
            (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $expected)) -cne $Candidate.SelectionEvidenceSha256){return $result}
        $result.ActualDeveloper=$expected.ActualDeveloper;$result.Distributor='Ollama';$result.Specialties=@($expected.Specialties)
        $result.SourceRevision=$expected.SourceRevision;$result.Confidence='TEMPORARY_NAME_ONLY_NOT_WEIGHT_PROOF'
        $result.Status=if('GENERAL' -cin $result.Specialties -or 'CODING' -cin $result.Specialties){'SELECTION_CANDIDATE'}else{'EXCLUDED_SPECIALTY'}
        $result.Reason='OWNER_APPROVED_NAME_REGEX_V38'
        return $result
    }
    if($e -isnot [Collections.IDictionary] -or $Candidate.Digest -cnotmatch '^[a-f0-9]{64}$' -or
        $Candidate.SelectionEvidenceSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $e)) -cne $Candidate.SelectionEvidenceSha256 -or
        $e.Method -cnotin @('EXPLICIT_REVIEWED_MODEL_SOURCE_V1','RULE_VERIFIED_FIRST_PARTY_SOURCE_V1','PUBLISHER_DOCUMENTED_REGISTRY_V1') -or $e.Name -cne $Candidate.Name -or $e.ManifestDigest -cne $Candidate.Digest -or
        $e.SourceReviewed -isnot [bool] -or
        ($e.Method -ceq 'EXPLICIT_REVIEWED_MODEL_SOURCE_V1' -and !$e.SourceReviewed) -or
        ($e.Method -ceq 'RULE_VERIFIED_FIRST_PARTY_SOURCE_V1' -and !(Test-AdaptiveRuleSourceReceipt $Candidate $e)) -or
        ($e.Method -ceq 'PUBLISHER_DOCUMENTED_REGISTRY_V1' -and !(Test-AdaptiveDocumentedRegistryReceipt $Candidate $e)) -or
        $e.SourceSha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $e.SourceRevision -isnot [string] -or $e.SourceRevision.Length -gt 512 -or
        $e.SourceRevision -cnotmatch '^https://(?:huggingface\.co|github\.com)/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/(?:tree|blob)/[a-f0-9]{40}(?:/[A-Za-z0-9_./-]+)?$' -or
        $e.SourceRevision -match '/\.\.?/' -or $e.Specialties -isnot [Collections.IList]){return $result}
    foreach($field in @('ActualDeveloper','BaseDeveloper','Distributor')){
        if($null -ne $e[$field] -and ($e[$field] -isnot [string] -or $e[$field] -cnotmatch '^[A-Za-z0-9][A-Za-z0-9 ._()/&+-]{0,127}$')){return $result}
    }
    $labels=@('GENERAL','CODING','REASONING','VISION','EMBEDDING','RERANKING','AUDIO','IMAGE','VIDEO','TRANSLATION','MATH','SAFETY','OTHER')
    if(@($e.Specialties|Where-Object {$_ -isnot [string] -or $_ -cnotin $labels}).Count){return $result}
    $result.ActualDeveloper=$e.ActualDeveloper;$result.BaseDeveloper=$e.BaseDeveloper;$result.Distributor=$e.Distributor
    if($e.PublicationScope){$result.PublicationScope=$e.PublicationScope;$result.PublisherTag=$e.PublisherTag}
    $result.Specialties=@($e.Specialties|Sort-Object -CaseSensitive -Unique)
    $result.SourceRevision=$e.SourceRevision;$result.Confidence=if($e.Method -ceq 'RULE_VERIFIED_FIRST_PARTY_SOURCE_V1'){'FIRST_PARTY_CARD_RULE_AND_EXACT_WEIGHT'}elseif($e.Method -ceq 'PUBLISHER_DOCUMENTED_REGISTRY_V1'){'PUBLISHER_DOCUMENTED_OLLAMA_DISTRIBUTION'}else{'EXPLICIT_REVIEW_RECEIPT'}
    # Explicit review is a reviewer assertion; rule receipts record a
    # narrower first-party card + exact published file binding. Neither
    # guarantees functional performance, legal permission, or model safety.
    if(!$e.ActualDeveloper){$result.Reason='ACTUAL_DEVELOPER_UNKNOWN';return $result}
    if($e.ActualDeveloper -cnotin (Get-AdaptiveApprovedDevelopers)){$result.Status='EXCLUDED_DEVELOPER';$result.Reason='DEVELOPER_OUTSIDE_APPROVED_LIST';return $result}
    if(!$result.Specialties.Count){$result.Reason='SPECIALTY_UNKNOWN';return $result}
    if('GENERAL' -cnotin $result.Specialties -and 'CODING' -cnotin $result.Specialties){
        $result.Status='EXCLUDED_SPECIALTY';$result.Reason='GENERAL_OR_CODING_NOT_REVIEWED';return $result
    }
    $result.Status='SELECTION_CANDIDATE';$result.Reason=if($e.Method -ceq 'RULE_VERIFIED_FIRST_PARTY_SOURCE_V1'){'FIRST_PARTY_CARD_RULE_AND_EXACT_WEIGHT'}elseif($e.Method -ceq 'PUBLISHER_DOCUMENTED_REGISTRY_V1'){'PUBLISHER_DOCUMENTED_OLLAMA_DISTRIBUTION'}else{'REVIEWED_DEVELOPER_AND_SCOPE'}
    $result
}
# Owner-approved personal/local/free-use policy. Only reviewed exact license
# digests may be added here. No actual restrictive digest has been verified
# against the intended use yet. Do not populate this table from keywords.

# Narrow publisher-reviewed Qwen2.5-Instruct size ladder. The pinned
# publisher document explicitly identifies all listed sizes as Instruct.
# This is comparable-branch evidence, NOT original-weight equivalence.
function Get-AdaptiveDocumentedComparableBranch {
    param($Candidate,$Review)
    $e=$Candidate.SelectionEvidence
    $documentedParent=if($e.PublicationScope -ceq 'OFFICIAL_LIBRARY_QUANTIZED_DISTRIBUTION_V1'){$e.PublisherTag}else{$e.DocumentedTag}
    if($e.Method -cne 'PUBLISHER_DOCUMENTED_REGISTRY_V1' -or $e.PublicationDocumentId -cne 'QWEN25_OLLAMA_DOCUMENTATION' -or
        $Candidate.Family -cne 'qwen2.5' -or $documentedParent -cnotmatch '^qwen2\.5:(0\.5|1\.5|3|7|14|32|72)b$' -or
        $Review.ManifestDigest -cne $Candidate.Digest -or $Review.GeometryVerified -ne $true -or
        $Review.Geometry.Architecture -cne 'qwen2' -or $Review.Geometry.MemoryGeometry.ExpertGeometry -or
        $Review.Geometry.MemoryGeometry.HybridGeometry -or $Review.ExternalDraft -or $Candidate.DraftConfig -or
        $Candidate.Quantization -cnotin @('Q2_K','Q3_K_M','Q4_K_M') -or
        (Get-AdaptiveModelSelectionDecision $Candidate).Status -cne 'SELECTION_CANDIDATE'){return}
    $size=[double]$Candidate.ParametersB
    if(![double]::IsFinite($size) -or $size -le 0){return}
    [ordered]@{Method='PUBLISHER_DOCUMENTED_COMPARABLE_BRANCH_V1';ManifestDigest=$Candidate.Digest
        Family='qwen2.5';ParametersB=$Candidate.ParametersB;Quantization=$Candidate.Quantization
        Release='2.5';Architecture='qwen2';ModelKind='dense';Tuning='instruct';BackendProfile='PRIVATE_ADAPTIVE_DUAL_CACHE_V1'
        SourceRevision=$e.SourceRevision;SourceSha256=$e.SourceSha256;SourceReviewed=$true}
}

# Verified first-party comparison identity; independent of scheduler order.
function Get-AdaptiveFirstPartyComparableIdentity {
    param($Candidate,$Review,$SelectionDecision)
    if($Candidate.Family -ceq 'qwen2.5' -and $Review.GeometryVerified -eq $true -and
        $Review.ManifestDigest -ceq $Candidate.Digest -and $Review.Geometry.Architecture -ceq 'qwen2' -and
        !$Review.Geometry.MemoryGeometry.ExpertGeometry -and !$Review.Geometry.MemoryGeometry.HybridGeometry -and
        !$Review.ExternalDraft -and !$Candidate.DraftConfig -and
        $SelectionDecision.Confidence -ceq 'FIRST_PARTY_CARD_RULE_AND_EXACT_WEIGHT' -and
        (Get-AdaptiveModelSelectionDecision $Candidate).Status -ceq 'SELECTION_CANDIDATE' -and
        $Candidate.SelectionEvidence.SourceRepository -cmatch '^Qwen/Qwen2\.5-(0\.5|1\.5|3|7|14|32|72)B-Instruct-GGUF$'){
        [ordered]@{Family='qwen2.5';Release='2.5';Architecture='qwen2';ModelKind='dense';Tuning='instruct';BackendProfile='PRIVATE_ADAPTIVE_DUAL_CACHE_V1';ActiveParametersB=$null}
    }
}
# Shared reviewed-pair admission: pure policy, independent of remote review acquisition.
function Get-AdaptiveReviewedPairKey {
    param($Node)
    $r=$Node.Review;$p=$r.PairEvidence
    if ($r.Method -cne 'BOUNDED_AUTO_REVIEW_V1' -or !$p -or $p.Key -cnotmatch '^[a-f0-9]{64}$' -or
        $p.Confidence -cne 'STRUCTURE_AND_DECLARED_REVISION_MATCH_NOT_WEIGHT_PROOF' -or
        $r.ManifestDigest -cne $Node.Digest -or $p.Identity.Method -cne 'GGUF_DECLARED_SOURCE_AND_STRUCTURE_V1' -or
        $p.Identity.Family -cne $Node.Family -or (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $p.Identity)) -cne $p.Key){return}
    if ($Node.Quantization -cnotin (Get-AdaptivePolicy).AllowedWeightQuantizations -or
        $Node.Tag -isnot [string] -or $p.Identity.TagStem -isnot [string] -or
        $Node.Tag -ine "$($p.Identity.TagStem)-$($Node.Quantization)" -or
        $p.Identity.ParametersB -ne $Node.ParametersB -or
        $p.Identity.Architecture -cne $r.Geometry.Architecture){return}
    $p.Key
}

function Get-AdaptiveFrontierComparisonKey {
    param($Identity)
    if($Identity){Get-AdaptiveSha256 (Get-AdaptiveJsonBytes @($Identity.Family,$Identity.Release,$Identity.Architecture,$Identity.ModelKind,$Identity.Tuning,$Identity.BackendProfile,$Identity.ActiveParametersB))}
}

function Get-AdaptiveLicenseRestrictionRules {
    [ordered]@{}
}
function Get-AdaptiveLicenseRuleIdentity {
    param([Collections.IDictionary]$Rules=(Get-AdaptiveLicenseRestrictionRules))
    Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Rules -Compress -Depth 5)))
}
function Get-AdaptiveLicenseExclusions {
    param([AllowEmptyCollection()][string[]]$LicenseDigests=@(),[Collections.IDictionary]$Rules=(Get-AdaptiveLicenseRestrictionRules))
    foreach($key in $Rules.Keys){
        if ($key -cnotmatch '^[a-f0-9]{64}$' -or $Rules[$key] -cnotin @('PAYMENT_REQUIRED','PROHIBITS_INTENDED_USE')){
            throw 'LICENSE: invalid reviewed restriction rule.'
        }
    }
    foreach($digest in @($LicenseDigests|Sort-Object -Unique)){
        if($digest -cmatch '^[a-f0-9]{64}$' -and $Rules.Contains($digest)){[ordered]@{Digest=$digest;Reason=$Rules[$digest]}}
    }
}
# Preserve explicit historical reviews but require the new policy receipt to
# match the exact manifest and license layers. Unknown is NOT legal approval.
function Test-AdaptiveLicenseReviewAdmission {
    param([string]$ManifestDigest,[AllowEmptyCollection()][string[]]$LicenseDigests=@(),$Review)
    if(!$Review -or $ManifestDigest -cnotmatch '^[a-f0-9]{64}$' -or $Review.ManifestDigest -cne $ManifestDigest -or $Review.LocalUseApproved -isnot [bool]){return $false}
    $digests=@($LicenseDigests|Sort-Object -Unique)
    if (@($digests|Where-Object {$_ -cnotmatch '^[a-f0-9]{64}$'}).Count -or
        ($digests -join ',') -cne (@($Review.LicenseDigests|Sort-Object -Unique) -join ',')){return $false}
    $rules=Get-AdaptiveLicenseRestrictionRules
    if (@(Get-AdaptiveLicenseExclusions $digests $rules).Count){return $false}
    $receipt=$Review.LicensePolicy
    if (!$receipt -and !$Review.LicensePolicySha256){
        return ($Review.LocalUseApproved -eq $true -and $digests.Count -gt 0)
    }
    if ($receipt -isnot [Collections.IDictionary] -or $Review.LicensePolicySha256 -cnotmatch '^[a-f0-9]{64}$' -or
        (Get-AdaptiveSha256 (Get-AdaptiveJsonBytes $receipt)) -cne $Review.LicensePolicySha256 -or
        $receipt.Policy -cne 'PERSONAL_LOCAL_FREE_V1' -or $receipt.ManifestDigest -cne $ManifestDigest -or
        $receipt.RulesSha256 -cne (Get-AdaptiveLicenseRuleIdentity $rules) -or
        $receipt.Disposition -cne 'CANDIDATE' -or $receipt.Exclusions -isnot [Collections.IList] -or @($receipt.Exclusions).Count -or
        $receipt.LicenseDigests -isnot [Collections.IList] -or $receipt.Inventory.Layers -isnot [Collections.IList] -or
        $receipt.Inventory.Layers.Count -ne $digests.Count -or
        $receipt.Authorization -cnotin @('RECOGNIZED_REFERENCE_ONLY','NOT_ESTABLISHED') -or
        ($digests -join ',') -cne (@($receipt.LicenseDigests|Sort-Object -Unique) -join ',') -or
        $receipt.Inventory.Policy -cne 'PERSONAL_LOCAL_FREE_V1' -or
        ($digests -join ',') -cne (@($receipt.Inventory.Layers|ForEach-Object {$_.Digest}|Sort-Object -Unique) -join ',')){
        return $false
    }
    if (@($receipt.Inventory.Layers|Where-Object {$_.Status -cnotin @('RECOGNIZED_REFERENCE','MISSING_TEXT','EMPTY_TEXT','POINTER_ONLY','UNRECOGNIZED_TEXT','UNKNOWN')}).Count){return $false}
    if($receipt.Authorization -ceq 'RECOGNIZED_REFERENCE_ONLY'){
        return ($Review.LocalUseApproved -eq $true -and $digests.Count -gt 0 -and
            @($receipt.Inventory.Layers|Where-Object {$_.Status -cne 'RECOGNIZED_REFERENCE'}).Count -eq 0)
    }
    return ($Review.LocalUseApproved -eq $false)
}
function Get-AdaptiveRamAction {
    param([Parameter(Mandatory)][long]$AvailableBytes)
    $policy = Get-AdaptivePolicy
    if ($AvailableBytes -lt 0) { throw 'Invalid available physical memory.' }
    if ($AvailableBytes -lt $policy.EmergencyRamBytes) { return 'CANCEL_AND_RECOVER' }
    if ($AvailableBytes -lt $policy.ReserveRamBytes) { return 'NO_NEW_WORK' }
    return 'ADMIT_IF_OTHER_GUARDS_PASS'
}
# A RAM deferral is transient, not proof of hardware incompatibility.
# Re-run the full admission callback rather than trusting an older estimate.
# The callback must be read-only; no load, transfer, eviction or journal intent
# is allowed here. Emergency pressure, other denials and deadline stop retry.
function Invoke-AdaptiveRamAdmissionRetry {
    param([Parameter(Mandatory)][scriptblock]$AdmissionOperation,
        [Parameter(Mandatory)][datetime]$AdmissionDeadline,
        [Parameter(Mandatory)][scriptblock]$ReadAvailableRam,
        [scriptblock]$AdmissionDelay={Start-Sleep -Milliseconds 1000},
        [ValidateRange(0,3)][int]$MaxRetries=3,
        [ValidateRange(0,300)][int]$MinimumRemainingSeconds=90)
    $admissionDecision=& $AdmissionOperation
    for($retry=0;$retry -lt $MaxRetries;$retry++){
        if ($admissionDecision.Status -cne 'RAM_ADMISSION_DEFERRED' -or
            $AdmissionDeadline -le [datetime]::UtcNow.AddSeconds($MinimumRemainingSeconds+1)){break}
        if ((Get-AdaptiveRamAction ([long](& $ReadAvailableRam))) -ceq 'CANCEL_AND_RECOVER'){break}
        if ($retry -eq 0){Write-Host '[RAM] Temporary admission pressure; checking again with at most three one-second waits before deferring.'}
        $null=& $AdmissionDelay
        if ($AdmissionDeadline -le [datetime]::UtcNow.AddSeconds($MinimumRemainingSeconds) -or
            (Get-AdaptiveRamAction ([long](& $ReadAvailableRam))) -ceq 'CANCEL_AND_RECOVER'){break}
        $admissionDecision=& $AdmissionOperation
    }
    $admissionDecision
}
function Get-AdaptiveRateDecision {
    param(
        [object[]]$Samples = @(),
        [switch]$ScreeningComplete,
        [switch]$RepresentativeContext,
        [switch]$RetrievalPassed,
        [switch]$Stable,
        [int]$ContextTokens = 0,[switch]$Frontier
    )
    # Samples must describe repeated measurements of an identical configuration.
    # Do not use incomplete or failed measurements as zero-rate observations.
    $policy = Get-AdaptivePolicy -Frontier:$Frontier
    $rates = @()
    foreach ($sample in $Samples) {
        if ($sample.Status -cne 'OK' -or $sample.OutputTokens -lt $policy.QuickOutputTokens) { continue }
        if ($sample.DoneReason -cnotin @('stop','length')) { continue }
        if ($null -eq $sample.Rate) { continue }
        $rate = [double]$sample.Rate
        if (![double]::IsFinite($rate) -or $rate -le 0) { continue }
        $rates += $rate
    }
    $decision = [ordered]@{
        Status = 'UNCONFIRMED'; ValidSamples = $rates.Count
        MinimumRate = $null; MaximumRate = $null; Prune = $false; QualityEligible = $false
    }
    if ($rates.Count -lt $policy.MinimumConfirmationSamples) { return $decision }
    $decision.MinimumRate = ($rates | Measure-Object -Minimum).Minimum
    $decision.MaximumRate = ($rates | Measure-Object -Maximum).Maximum
    # A caller must have exhausted bounded endpoint/rescue probes before pruning.
    if ($decision.MaximumRate -lt $policy.PruneBelowTokensPerSecond) {
        if ($ScreeningComplete) {
            $decision.Status = 'BELOW_PERFORMANCE_FLOOR'
            $decision.Prune = $true
        } else { $decision.Status = 'REDUCED_TUNING' }
    } elseif ($decision.MinimumRate -ge $policy.QualityMinTokensPerSecond) {
        $decision.Status = 'NORMAL_ADAPTIVE'
        $decision.QualityEligible = [bool]($ContextTokens -ge $policy.FunctionalMinContext -and $ContextTokens -in $policy.ContextSteps -and $RepresentativeContext -and $RetrievalPassed -and $Stable)
    } else { $decision.Status = 'REDUCED_TUNING' }
    return $decision
}
function Get-ComparableBranchKey {
    param([Parameter(Mandatory)]$Candidate)
    # Never infer dense/MoE, release, tuning or backend from parameter count alone.
    # Unknown metadata makes the candidate a singleton; it cannot inherit pruning.
    $parts = @()
    foreach ($field in @('Family','Release','Architecture','ModelKind','Tuning','Quantization','BackendProfile')) {
        $value = [string]$Candidate.$field
        if ([string]::IsNullOrWhiteSpace($value) -or $value -in @('unknown','unspecified','?')) { return $null }
        $parts += $value.Trim().ToLowerInvariant()
    }
    if ($Candidate.ModelKind -notin @('dense','moe')) { return $null }
    if ($null -eq $Candidate.ParametersB) { return $null }
    $size = [double]$Candidate.ParametersB
    if (![double]::IsFinite($size) -or $size -le 0) { return $null }
    if ($Candidate.ModelKind -eq 'moe') {
        # Different active parameter counts are not assumed monotonic.
        if ($null -eq $Candidate.ActiveParametersB) { return $null }
        $active = [double]$Candidate.ActiveParametersB
        if (![double]::IsFinite($active) -or $active -le 0 -or $active -gt $size) { return $null }
        $parts += $active.ToString('R',[cultureinfo]::InvariantCulture)
    }
    ConvertTo-Json -InputObject $parts -Compress
}
function Get-AdaptivePrunedDescendants {
    param(
        [Parameter(Mandatory)]$Ancestor,
        [Parameter(Mandatory)]$Decision,
        [object[]]$Candidates = @()
    )
    if (!$Decision.Prune -or $Decision.Status -cne 'BELOW_PERFORMANCE_FLOOR') { return }
    $branch = Get-ComparableBranchKey $Ancestor
    if (!$branch) { return }
    foreach ($candidate in $Candidates) {
        if ($candidate.Status -cne 'PENDING') { continue }
        if ((Get-ComparableBranchKey $candidate) -cne $branch) { continue }
        if ([double]$candidate.ParametersB -le [double]$Ancestor.ParametersB) { continue }
        [pscustomobject]@{
            Name = $candidate.Name
            Status = 'SKIPPED_ANCESTOR_BELOW_FLOOR'
            Ancestor = $Ancestor.Name
            AncestorMinimumRate = $Decision.MinimumRate
            AncestorMaximumRate = $Decision.MaximumRate
            BranchKey = $branch
            Rate = $null
            Quality = $null
        }
    }
}

function Get-AdaptiveGenerationWallBudget {
    param([int]$OutputTokens)
    $p=Get-AdaptivePolicy
    if ($OutputTokens -notin @(64,192)) {throw 'WALL_BUDGET: unsupported performance workload.'}
    # Operational wall budget, NOT a proof of API eval_count/eval_duration.
    [double]($p.GenerationWallBudgetMultiplier*$OutputTokens/$p.PruneBelowTokensPerSecond+$p.GenerationWallBudgetGraceSec)
}
