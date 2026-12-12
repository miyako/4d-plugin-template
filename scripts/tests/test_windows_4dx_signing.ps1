$ErrorActionPreference = 'Stop'
if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'This probe requires an isolated GitHub-hosted runner'
}
$principal = [Security.Principal.WindowsPrincipal]::new(
    [Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'This probe requires an elevated GitHub-hosted runner for temporary machine trust'
}

function Invoke-CertUtil {
    param(
        [string[]] $Arguments,
        [string] $Executable = (Join-Path $env:SystemRoot 'System32\certutil.exe'),
        [int] $TimeoutMilliseconds = 45000
    )

    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Executable
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    try {
        if (-not $process.Start()) { throw 'Could not start certutil' }
        $process.StandardInput.Close()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutMilliseconds)) {
            $process.Kill($true)
            if (-not $process.WaitForExit(5000)) { throw 'Could not terminate timed-out certutil' }
            throw "certutil $($Arguments -join ' ') timed out after $TimeoutMilliseconds ms"
        }
        $output = $stdout.GetAwaiter().GetResult()
        $errorOutput = $stderr.GetAwaiter().GetResult()
        if ($output) { Write-Host $output }
        if ($errorOutput) { Write-Host $errorOutput }
        if ($process.ExitCode -ne 0) {
            throw "certutil $($Arguments -join ' ') failed with exit code $($process.ExitCode)"
        }
    }
    finally {
        $process.Dispose()
    }
}

function Test-MachineCertificate {
    param([string] $Name, [string] $Thumbprint)
    $store = [System.Security.Cryptography.X509Certificates.X509Store]::new($Name, 'LocalMachine')
    try {
        $store.Open('ReadOnly')
        return $store.Certificates.Find('FindByThumbprint', $Thumbprint, $false).Count -gt 0
    }
    finally {
        $store.Dispose()
    }
}

$directory = Join-Path $env:RUNNER_TEMP ("4dx-signing-test-" + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $directory
$rsa = [System.Security.Cryptography.RSA]::Create(2048)
$certificate = $null
$public = $null
$attemptedStores = @()
$failure = $null
$cleanupErrors = @()
try {
    Write-Host 'Preparing temporary certificate request'
    $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
        'CN=Temporary 4DX test', $rsa,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256,
        [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $oids = [System.Security.Cryptography.OidCollection]::new()
    $null = $oids.Add([System.Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.3'))
    $request.CertificateExtensions.Add(
        [System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($oids, $false))
    $request.CertificateExtensions.Add(
        [System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
            [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature, $true))
    Write-Host 'Creating self-signed test certificate'
    $certificate = $request.CreateSelfSigned(
        [DateTimeOffset]::UtcNow.AddMinutes(-5), [DateTimeOffset]::UtcNow.AddHours(1))
    Write-Host 'Exporting public test certificate'
    $public = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($certificate.Export('Cert'))
    $certFile = Join-Path $directory 'temporary.cer'
    [IO.File]::WriteAllBytes($certFile, $public.Export('Cert'))
    foreach ($name in @('Root', 'TrustedPublisher')) {
        if (Test-MachineCertificate $name $certificate.Thumbprint) {
            throw "Test certificate unexpectedly exists in LocalMachine\$name"
        }
        Write-Host "Adding temporary test certificate to LocalMachine\$name"
        $attemptedStores += $name
        Invoke-CertUtil -Arguments @('-f', '-addstore', $name, $certFile)
        if (-not (Test-MachineCertificate $name $certificate.Thumbprint)) {
            throw "Test certificate was not added to LocalMachine\$name"
        }
    }

    Write-Host 'Exporting temporary signing key'
    $password = [guid]::NewGuid().ToString()
    $pfx = Join-Path $directory 'temporary.pfx'
    [IO.File]::WriteAllBytes($pfx, $certificate.Export('Pfx', $password))
    Write-Host 'Building synthetic PE fixture with CMake'
    @'
cmake_minimum_required(VERSION 3.20)
project(Fixture LANGUAGES C)
add_library(fixture SHARED fixture.c)
'@ | Set-Content -LiteralPath (Join-Path $directory 'CMakeLists.txt') -Encoding ascii
    '__declspec(dllexport) int fixture(void) { return 42; }' |
        Set-Content -LiteralPath (Join-Path $directory 'fixture.c') -Encoding ascii
    & cmake -S $directory -B (Join-Path $directory 'build') -A x64
    if ($LASTEXITCODE -ne 0) { throw 'Fixture configure failed' }
    & cmake --build (Join-Path $directory 'build') --config Release
    if ($LASTEXITCODE -ne 0) { throw 'Fixture build failed' }
    $dll = Join-Path $directory 'build/Release/fixture.dll'
    $unsigned = Join-Path $directory 'unsigned.4DX'
    $signed = Join-Path $directory 'signed.4DX'
    Copy-Item -LiteralPath $dll -Destination $unsigned
    Copy-Item -LiteralPath $unsigned -Destination $signed

    Write-Host 'Locating SignTool in installed Windows SDK versions'
    $sdk = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
    $signtool = Get-ChildItem -LiteralPath $sdk -Directory |
        Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' } |
        Sort-Object { [version]$_.Name } -Descending |
        ForEach-Object { Join-Path $_.FullName 'x64\signtool.exe' } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
        Select-Object -First 1
    if (-not $signtool) { throw 'Windows SDK x64 SignTool not found' }
    Write-Host 'Signing synthetic .4DX with SignTool'
    & $signtool sign /fd SHA256 /f $pfx /p $password $signed
    if ($LASTEXITCODE -ne 0) { throw 'SignTool could not sign the .4DX fixture directly' }
    Write-Host 'Verifying signed synthetic .4DX with SignTool and Authenticode'
    & $signtool verify /pa /v $signed
    if ($LASTEXITCODE -ne 0) { throw 'SignTool could not verify the signed .4DX fixture' }
    $signature = Get-AuthenticodeSignature -LiteralPath $signed
    if ($signature.Status -ne 'Valid' -or
        $signature.SignerCertificate.Thumbprint -ne $certificate.Thumbprint) {
        throw "Get-AuthenticodeSignature rejected the .4DX fixture: $($signature.Status)"
    }
    Write-Host 'Checking PE byte binding and tamper rejection'
    python -c "import sys; sys.path.insert(0, 'scripts'); import package; package.windows_signature_binding(open(sys.argv[1], 'rb').read(), open(sys.argv[2], 'rb').read())" $unsigned $signed
    if ($LASTEXITCODE -ne 0) { throw 'Signed .4DX did not preserve the expected PE binding' }
    $bytes = [IO.File]::ReadAllBytes($signed)
    $bytes[2] = $bytes[2] -bxor 1
    [IO.File]::WriteAllBytes($signed, $bytes)
    if ((Get-AuthenticodeSignature -LiteralPath $signed).Status -ne 'HashMismatch') {
        throw 'Tampered .4DX did not produce an Authenticode hash mismatch'
    }
    Write-Host '4DX signing, verification, byte binding, and tamper checks passed'
}
catch {
    $failure = $_
}
finally {
    foreach ($name in $attemptedStores) {
        try {
            Write-Host "Removing temporary test certificate from LocalMachine\$name"
            if (Test-MachineCertificate $name $certificate.Thumbprint) {
                Invoke-CertUtil -Arguments @('-f', '-delstore', $name, $certificate.Thumbprint)
            }
            if (Test-MachineCertificate $name $certificate.Thumbprint) {
                throw "Test certificate remains in LocalMachine\$name"
            }
        }
        catch {
            $cleanupErrors += "LocalMachine\${name}: $_"
        }
    }
    if ($null -ne $public) { $public.Dispose() }
    if ($null -ne $certificate) { $certificate.Dispose() }
    $rsa.Dispose()
    Remove-Item -LiteralPath $directory -Recurse -Force
}
if ($cleanupErrors.Count -gt 0) {
    if ($null -ne $failure) { Write-Error -ErrorRecord $failure -ErrorAction Continue }
    throw "Failed to clean up temporary certificate: $($cleanupErrors -join '; ')"
}
if ($null -ne $failure) { throw $failure }
