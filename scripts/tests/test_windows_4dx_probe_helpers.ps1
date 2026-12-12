$ErrorActionPreference = 'Stop'
$probe = Join-Path $PSScriptRoot 'test_windows_4dx_signing.ps1'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($probe, [ref]$tokens, [ref]$errors)
if ($errors.Count -gt 0) { throw "Probe script has syntax errors: $errors" }
$helper = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Invoke-CertUtil'
}, $true)
if ($null -eq $helper) { throw 'Certificate command helper not found' }
. ([scriptblock]::Create($helper.Extent.Text))
$pwsh = (Get-Process -Id $PID).Path

Invoke-CertUtil -Executable $pwsh -Arguments @('-NoProfile', '-Command', 'exit 0')
try {
    Invoke-CertUtil -Executable $pwsh -Arguments @('-NoProfile', '-Command', 'exit 7')
    throw 'Expected a nonzero exit to fail'
}
catch {
    if ($_ -notmatch 'failed with exit code 7') { throw }
}
try {
    Invoke-CertUtil -Executable $pwsh -TimeoutMilliseconds 500 -Arguments @(
        '-NoProfile', '-Command', 'Start-Sleep -Seconds 30')
    throw 'Expected a timed-out command to fail'
}
catch {
    if ($_ -notmatch 'timed out after 500 ms') { throw }
}
Write-Host 'Certificate command success, failure, and timeout checks passed'
