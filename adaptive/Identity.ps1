#requires -Version 7.2
# Pure shared identity primitives. No campaign or policy dependency.
function Get-AdaptiveJsonBytes {
    param([Parameter(Mandatory)]$Value)
    [Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $Value -Depth 60 -Compress))
}
function ConvertFrom-AdaptiveJson {
    param([Parameter(Mandatory)][string]$Json)
    # PowerShell 7.5+ defaults to interpreting ISO timestamps. This
    # changes string identity and can change hashes on reserialization.
    # Older supported hosts have no DateKind parameter.
    if ($PSVersionTable.PSVersion -ge [version]'7.5.0') {
        ConvertFrom-Json -InputObject $Json -AsHashtable -DateKind String -ErrorAction Stop
    } else {
        ConvertFrom-Json -InputObject $Json -AsHashtable -ErrorAction Stop
    }
}
function Get-AdaptiveSha256 {
    param([Parameter(Mandatory)][byte[]]$Bytes)
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}
