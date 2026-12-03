param([switch]$Uninstall)

$ErrorActionPreference = 'Stop'
$product = 'Pozit1vchic.stdio.preview'
$local = [Environment]::GetFolderPath('LocalApplicationData')
if (!$local) { throw 'Windows did not provide a local profile directory.' }
$programs = Join-Path $local 'Programs'
$destination = Join-Path $programs 'stdio-preview'
$marker = '.stdio-package.json'
$checksums = 'SHA256SUMS.txt'
$payload = @('stdio.exe', 'stdio.dll', 'stdioctl.exe', 'README.md', $checksums, 'install.ps1')

function Confirm-OwnedDirectory([string]$Path) {
    $item = Get-Item -LiteralPath $Path
    if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "The installation path is not a regular directory: $Path"
    }
    $manifestPath = Join-Path $Path $marker
    $manifestFile = Get-Item -LiteralPath $manifestPath -Force
    if ($manifestFile.PSIsContainer -or ($manifestFile.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "The installation marker is not a regular file: $manifestPath"
    }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    if ($manifest.Product -ne $product) { throw "The directory is not owned by the stdio preview: $Path" }
    return $manifest
}

if ($Uninstall) {
    if (!(Test-Path -LiteralPath $destination)) { return }
    [void](Confirm-OwnedDirectory $destination)
    foreach ($name in $payload) {
        $path = Join-Path $destination $name
        if (Test-Path -LiteralPath $path) {
            $item = Get-Item -LiteralPath $path -Force
            if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "The installed path was replaced with a directory or link: $path"
            }
        }
    }
    foreach ($name in $payload) {
        [IO.File]::Delete((Join-Path $destination $name))
    }
    [IO.File]::Delete((Join-Path $destination $marker))
    if (!(Get-ChildItem -LiteralPath $destination -Force | Select-Object -First 1)) {
        [IO.Directory]::Delete($destination)
    }
    Write-Output 'stdio Preview was removed from this profile.'
    return
}

if (![Environment]::Is64BitProcess -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64' -or
    [Environment]::OSVersion.Version.Build -lt 26100) {
    throw 'Install from 64-bit PowerShell on Windows 11 x64 build 26100 or later.'
}

$expected = @{}
$checksumPath = Join-Path $PSScriptRoot $checksums
foreach ($line in Get-Content -LiteralPath $checksumPath) {
    if (!($line -match '^([0-9A-Fa-f]{64})  ([A-Za-z0-9.]+)$') -or $expected.ContainsKey($Matches[2])) {
        throw "Invalid package checksum line: $line"
    }
    $expected[$Matches[2]] = $Matches[1]
}
foreach ($name in $payload | Where-Object { $_ -ne $checksums }) {
    $path = Join-Path $PSScriptRoot $name
    if (!$expected.ContainsKey($name) -or (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $expected[$name]) {
        throw "Package checksum verification failed: $name"
    }
}

if (Test-Path -LiteralPath $destination) {
    [void](Confirm-OwnedDirectory $destination)
    foreach ($name in $payload) {
        $current = Join-Path $destination $name
        $incoming = Join-Path $PSScriptRoot $name
        if (!(Test-Path -LiteralPath $current -PathType Leaf) -or
            (Get-FileHash -LiteralPath $current -Algorithm SHA256).Hash -ne
            (Get-FileHash -LiteralPath $incoming -Algorithm SHA256).Hash) {
            throw 'A different or incomplete stdio Preview is installed. Run its uninstaller before replacing it.'
        }
    }
    Write-Output "stdio Preview is already installed in $destination"
    return
}

[void][IO.Directory]::CreateDirectory($programs)
$staging = Join-Path $programs ('.stdio-preview-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($staging)
try {
    foreach ($name in $payload) {
        [IO.File]::Copy((Join-Path $PSScriptRoot $name), (Join-Path $staging $name), $false)
    }
    $manifest = @{ Product = $product } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText((Join-Path $staging $marker), $manifest)
    [IO.Directory]::Move($staging, $destination)
    Write-Output "stdio Preview is installed in $destination"
} finally {
    if ([IO.Directory]::Exists($staging)) {
        foreach ($name in $payload + $marker) { [IO.File]::Delete((Join-Path $staging $name)) }
        [IO.Directory]::Delete($staging)
    }
}
