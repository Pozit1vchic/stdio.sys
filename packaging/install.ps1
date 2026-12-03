param([switch]$Uninstall)

$ErrorActionPreference = 'Stop'
$product = 'Pozit1vchic.stdio.preview'
$local = [Environment]::GetFolderPath('LocalApplicationData')
if (!$local) { throw 'Windows did not provide a local profile directory.' }
$programs = Join-Path $local 'Programs'
$destination = Join-Path $programs 'stdio-preview'
$marker = '.stdio-package.json'
$checksums = 'SHA256SUMS.txt'
$payload = @('stdio.exe', 'stdio.dll', 'stdioctl.exe', 'README.md', 'CHANGELOG.md', $checksums, 'install.ps1')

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

function Read-PayloadHashes([string]$Directory) {
    $result = @{}
    $path = Join-Path $Directory $checksums
    foreach ($line in Get-Content -LiteralPath $path) {
        if (!($line -match '^([0-9A-Fa-f]{64})  ([A-Za-z0-9.]+)$') -or
            $Matches[2] -notin $payload -or $Matches[2] -eq $checksums -or
            $result.ContainsKey($Matches[2])) {
            throw "Invalid package checksum line: $line"
        }
        $result[$Matches[2]] = $Matches[1]
    }
    $result[$checksums] = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    return $result
}

if ($Uninstall) {
    if (!(Test-Path -LiteralPath $destination)) { return }
    $manifest = Confirm-OwnedDirectory $destination
    $hashes = @{}
    if ($manifest.Hashes) {
        foreach ($entry in $manifest.Hashes.PSObject.Properties) { $hashes[$entry.Name] = $entry.Value }
    } else {
        $hashes = Read-PayloadHashes $destination
    }
    $installedDll = Join-Path $destination 'stdio.dll'
    $classes = @('{F64C0D11-F4C2-4358-8085-931059E284F6}', '{05305729-BFAD-4019-A851-DB75544E6BC0}')
    foreach ($class in $classes) {
        $key = Get-Item -LiteralPath "HKCU:\Software\Classes\CLSID\$class\InprocServer32" -ErrorAction SilentlyContinue
        if ($key -and $key.GetValue('') -eq $installedDll) {
            throw 'The packaged Explorer extension was registered manually. Unregister it before uninstalling.'
        }
    }
    foreach ($name in $payload) {
        $path = Join-Path $destination $name
        if (Test-Path -LiteralPath $path) {
            $item = Get-Item -LiteralPath $path -Force
            if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "The installed path was replaced with a directory or link: $path"
            }
            if (!$hashes.ContainsKey($name) -or
                (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $hashes[$name]) {
                throw "The installed file was changed and has been preserved: $path"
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

$expected = Read-PayloadHashes $PSScriptRoot

if (Test-Path -LiteralPath $destination) {
    [void](Confirm-OwnedDirectory $destination)
    foreach ($name in $payload) {
        $current = Join-Path $destination $name
        if (!$expected.ContainsKey($name) -or !(Test-Path -LiteralPath $current -PathType Leaf) -or
            (Get-FileHash -LiteralPath $current -Algorithm SHA256).Hash -ne $expected[$name]) {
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
        $file = Join-Path $staging $name
        [IO.File]::Copy((Join-Path $PSScriptRoot $name), $file, $false)
        if (!$expected.ContainsKey($name) -or (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $expected[$name]) {
            throw "Package checksum verification failed: $name"
        }
    }
    $manifest = @{ Product = $product; Hashes = $expected } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText((Join-Path $staging $marker), $manifest)
    [IO.Directory]::Move($staging, $destination)
    Write-Output "stdio Preview is installed in $destination"
} finally {
    if ([IO.Directory]::Exists($staging)) {
        foreach ($name in $payload + $marker) { [IO.File]::Delete((Join-Path $staging $name)) }
        [IO.Directory]::Delete($staging)
    }
}
