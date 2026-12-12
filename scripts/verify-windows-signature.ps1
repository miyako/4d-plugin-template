param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$ProfileEku
)

$ErrorActionPreference = 'Stop'
if ($ProfileEku -notmatch '^1\.3\.6\.1\.4\.1\.311\.97\.(\d+\.)*\d+$' -or
    $ProfileEku -eq '1.3.6.1.4.1.311.97.1.0') {
    throw 'A valid Artifact Signing profile EKU is required'
}
$file = (Resolve-Path -LiteralPath $Path).Path
$signature = Get-AuthenticodeSignature -LiteralPath $file
if ($signature.Status -ne 'Valid' -or -not $signature.SignerCertificate -or
    -not $signature.TimeStamperCertificate) {
    throw "A valid timestamped Authenticode signature is required: $($signature.Status)"
}
$oids = @($signature.SignerCertificate.Extensions |
    Where-Object { $_ -is [System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension] } |
    ForEach-Object { $_.EnhancedKeyUsages } | ForEach-Object { $_.Value })
if ($oids -notcontains $ProfileEku -or $oids -notcontains '1.3.6.1.5.5.7.3.3' -or
    $oids -notcontains '1.3.6.1.4.1.311.97.1.0') {
    throw 'Signer certificate does not contain the expected profile and code-signing EKUs'
}
$chain = [System.Security.Cryptography.X509Certificates.X509Chain]::new()
try {
    if (-not $chain.Build($signature.SignerCertificate)) {
        throw 'Cannot build the current signer certificate chain'
    }
    $root = $chain.ChainElements[$chain.ChainElements.Count - 1].Certificate
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try { $rootHash = [BitConverter]::ToString($sha256.ComputeHash($root.RawData)).Replace('-', '') }
    finally { $sha256.Dispose() }
    if ($rootHash -ne '5367F20C7ADE0E2BCA790915056D086B720C33C1FA2A2661ACF787E3292E1270') {
        throw 'Signer chain is not rooted in Microsoft Identity Verification Root Certificate Authority 2020'
    }
}
finally { $chain.Dispose() }
$sdkBin = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
$tools = @(Get-ChildItem -LiteralPath $sdkBin -Filter signtool.exe -Recurse -File |
    Where-Object { $_.FullName -match '\\\d+\.\d+\.\d+\.\d+\\x64\\signtool\.exe$' } |
    Sort-Object { [version]$_.Directory.Parent.Name } -Descending)
if ($tools.Count -eq 0) { throw 'Windows SDK signtool.exe not found' }
& $tools[0].FullName verify /pa /all /tw /v $file
if ($LASTEXITCODE -ne 0) { throw "SignTool verification failed: $LASTEXITCODE" }
