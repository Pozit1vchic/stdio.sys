param(
    [Parameter(Mandatory = $true)][string]$BuildDirectory,
    [Parameter(Mandatory = $true)][string]$OutputDirectory
)

$ErrorActionPreference = 'Stop'
$build = (Resolve-Path -LiteralPath $BuildDirectory).ProviderPath
$output = [IO.Directory]::CreateDirectory($OutputDirectory).FullName
$archive = Join-Path $output 'stdio-1.0.0-preview.2-windows-x64.zip'
$archiveHash = $archive + '.sha256'
if ((Test-Path -LiteralPath $archive) -or (Test-Path -LiteralPath $archiveHash)) {
    throw "Preview output already exists: $archive"
}

$payload = @('stdio.exe', 'stdio.dll', 'stdioctl.exe', 'install.ps1', 'README.md', 'CHANGELOG.md')
$checksum = 'SHA256SUMS.txt'
$stage = Join-Path $output ('.stdio-package-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($stage)
try {
    & cmake --install $build --config Release --prefix $stage
    if ($LASTEXITCODE) { throw "CMake installation failed: $LASTEXITCODE" }
    $files = @($payload | ForEach-Object { Join-Path $stage $_ })
    $sums = foreach ($file in $files) {
        $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
        '{0}  {1}' -f $hash, [IO.Path]::GetFileName($file)
    }
    $checksumPath = Join-Path $stage $checksum
    Set-Content -LiteralPath $checksumPath -Value $sums -Encoding Ascii
    Compress-Archive -LiteralPath ($files + $checksumPath) -DestinationPath $archive
    $hash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash
    Set-Content -LiteralPath $archiveHash -Value ('{0}  {1}' -f $hash, [IO.Path]::GetFileName($archive)) -Encoding Ascii
    Get-Item -LiteralPath $archive, $archiveHash
} finally {
    foreach ($name in $payload + $checksum) { [IO.File]::Delete((Join-Path $stage $name)) }
    [IO.Directory]::Delete($stage)
}
