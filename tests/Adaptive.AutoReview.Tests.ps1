#requires -Version 7.2
$ErrorActionPreference='Stop'
foreach($module in @('Policy','Metadata','Hardware','Checkpoint','Transport','RemoteCatalog','Download','AutoReview')){. (Join-Path $PSScriptRoot "../adaptive/$module.ps1")}
function Assert-Equal($Actual,$Expected,[string]$Label){if($Actual -cne $Expected){throw "$Label : expected $Expected got $Actual"}}
function Assert-Throws([scriptblock]$Action,[string]$Label){$failed=$false;try{& $Action|Out-Null}catch{$failed=$true};Assert-Equal $failed $true $Label}
$license=[IO.File]::ReadAllText((Join-Path $PSScriptRoot '../adaptive/licenses/Apache-2.0.txt'))
$ld=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($license))
$manifest=@{Digest=('a'*64);SizeBytes=2GB;LicenseDigests=@($ld);Descriptors=@()}
$catalog=@{LicenseTexts=@{$ld=$license}}
Assert-Equal (Get-AdaptiveApprovedLicense $catalog $manifest) 'Apache-2.0' 'complete known license'
$catalog.LicenseTexts[$ld]+=' extra terms'
Assert-Equal ($null -eq (Get-AdaptiveApprovedLicense $catalog $manifest)) $true 'changed license refused'
$bad='Apache-2.0';$badHash=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($bad))
$catalog.LicenseTexts[$badHash]=$bad;$manifest.LicenseDigests=@($badHash)
Assert-Equal ($null -eq (Get-AdaptiveApprovedLicense $catalog $manifest)) $true 'identifier alone refused'
$catalog.LicenseTexts[$ld]=$license;$manifest.LicenseDigests=@($ld)
$references=Get-AdaptiveLicenseReferences
foreach($id in @('MIT','BSD-2-Clause','BSD-3-Clause','Unlicense','CC0-1.0')){
    $text=$references[$id].Replace('<year>','2026').Replace('<copyright holders>','Example Foundation').Replace('<owner>','Example Foundation')
    $digest=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($text))
    $catalog.LicenseTexts[$digest]=$text;$manifest.LicenseDigests=@($digest)
    Assert-Equal (Get-AdaptiveApprovedLicense $catalog $manifest) $id "known complete $id"
    $modified="$text Additional restriction applies."
    $badDigest=Get-AdaptiveSha256 ([Text.Encoding]::UTF8.GetBytes($modified))
    $catalog.LicenseTexts[$badDigest]=$modified;$manifest.LicenseDigests=@($digest,$badDigest)
    Assert-Equal ($null -eq (Get-AdaptiveApprovedLicense $catalog $manifest)) $true 'any unknown layer blocks approval'
}
$manifest.LicenseDigests=@($ld)
$mem=[IO.MemoryStream]::new();$bw=[IO.BinaryWriter]::new($mem)
function Write-Str([string]$value){$data=[Text.Encoding]::UTF8.GetBytes($value);$bw.Write([uint64]$data.Length);$bw.Write($data)}
$bw.Write([uint32]0x46554747);$bw.Write([uint32]3);$bw.Write([uint64]1);$bw.Write([uint64]7)
Write-Str 'general.architecture';$bw.Write([uint32]8);Write-Str 'qwen2'
foreach($kv in @(@('general.file_type',15),@('qwen2.context_length',32768),@('qwen2.block_count',24),
    @('qwen2.attention.head_count_kv',4),@('qwen2.attention.head_count',16),@('qwen2.embedding_length',2048))){
    Write-Str $kv[0];$bw.Write([uint32]4);$bw.Write([uint32]$kv[1])
}
$bw.Flush();$prefix=$mem.ToArray();$bw.Dispose();$mem.Dispose()
$candidate=@{Name='one:4b';Family='one';Tag='4b';Digest=$manifest.Digest;SizeBytes=2GB;Quantization='Q4_K_M';Status='REMOTE_REVIEW_REQUIRED';LicenseDigests=@($ld)}
$geometry=Get-AdaptiveRemoteGgufGeometry $prefix $candidate
Assert-Equal $geometry.Architecture 'qwen2' 'GGUF geometry from actual metadata'
Assert-Equal ($geometry.ContextBufferBytes -gt 1GB) $true 'conservative estimate'
$badPrefix=[byte[]]$prefix.Clone();$badPrefix[0]=0
Assert-Throws {Get-AdaptiveRemoteGgufGeometry $badPrefix $candidate} 'bad magic'
Assert-Throws {Get-AdaptiveRemoteGgufGeometry ([byte[]]$prefix[0..($prefix.Length-2)]) $candidate} 'truncated header'
$candidate.Quantization='Q3_K_M'
Assert-Equal ($null -eq (Get-AdaptiveRemoteGgufGeometry $prefix $candidate)) $true 'file type mismatch'
$candidate.Quantization='Q4_K_M'
$manifest.Descriptors=@(@{Digest=('b'*64);Bytes=$prefix.Length;MediaType='application/vnd.ollama.image.model'})
$catalog.Candidates=@($candidate)
$review=New-AdaptiveAutomaticReviews $catalog ('c'*64) ([datetime]::UtcNow.AddMinutes(5)) 16GB -ManifestFetcher {param($f,$t,$until)$manifest} -PrefixFetcher {param($f,$d,$until,$guard)return ,$prefix} -FreeBytes {8GB}
Assert-Equal $review.Reviews.Count 1 'auto review produced'
Assert-Equal $review.Reviews[0].GeometryVerified $true 'bounded geometry accepted'
Assert-Equal $review.Reviews[0].ModelBlobDigest ('b'*64) 'pinned layer'
$root=Join-Path ([IO.Path]::GetTempPath()) ('auto-review-prefix-'+[guid]::NewGuid())
try{
    $null=[IO.Directory]::CreateDirectory($root)
    $blob=Join-Path $root 'fixture.gguf';[IO.File]::WriteAllBytes($blob,$prefix)
    Assert-AdaptiveAutomaticReviewBlob $review.Reviews[0] $manifest.Digest $blob $prefix.Length ([datetime]::UtcNow.AddMinutes(5)) {}
    $altered=[byte[]]$prefix.Clone();$altered[0]=0
    [IO.File]::WriteAllBytes($blob,$altered)
    Assert-Throws {Assert-AdaptiveAutomaticReviewBlob $review.Reviews[0] $manifest.Digest $blob $prefix.Length ([datetime]::UtcNow.AddMinutes(5)) {}} 'different full-blob prefix refused before launch'
}finally{if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
$review=New-AdaptiveAutomaticReviews $catalog ('c'*64) ([datetime]::UtcNow.AddMinutes(5)) 16GB -MaximumPrefixBytes 1 -ManifestFetcher {param($f,$t,$until)$manifest} -PrefixFetcher {throw 'unexpected range'} -FreeBytes {8GB}
Assert-Equal $review.Reviews.Count 0 'metadata budget respected'
Assert-Equal $review.Outcomes[0].Status 'REVIEW_BUDGET_DEFERRED' 'bounded deferral'
Write-Host 'Automatic remote review controls passed.'
