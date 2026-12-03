param([Parameter(Mandatory = $true)][string]$Archive)

$ErrorActionPreference = 'Stop'
$zip = (Resolve-Path -LiteralPath $Archive).ProviderPath
$archiveHash = (Get-Content -LiteralPath ($zip + '.sha256') -Raw).Trim().Split(' ')[0]
if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $archiveHash) {
    throw 'Archive hash mismatch.'
}
$local = [Environment]::GetFolderPath('LocalApplicationData')
$destination = Join-Path $local 'Programs\stdio-preview'
if (Test-Path -LiteralPath $destination) { throw "Existing installation left intact: $destination" }
$fixture = Join-Path (Split-Path -Parent $zip) ('stdio-install-check-' + [guid]::NewGuid().ToString('N'))
$expectedFiles = @('CHANGELOG.md','README.md','SHA256SUMS.txt','install.ps1','stdio.dll','stdio.exe','stdioctl.exe')
$foreign = Join-Path $destination 'preview-test-user-file.txt'
$ownedInstall = $false

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PreviewPackageTest {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    public static extern IntPtr LoadLibraryW(string path);
    [DllImport("kernel32.dll")]
    public static extern bool FreeLibrary(IntPtr module);
}
'@

function Invoke-Installer([string]$Script, [bool]$ExpectSuccess, [string[]]$Arguments = @()) {
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & powershell.exe -NoProfile -File $Script @Arguments 2>&1 | ForEach-Object { Write-Output $_ }
        if (($LASTEXITCODE -eq 0) -ne $ExpectSuccess) { throw "Unexpected installer exit: $LASTEXITCODE" }
    } finally { $ErrorActionPreference = $previous }
}

function Assert-InstallationIntact {
    foreach ($name in $expectedFiles + '.stdio-package.json') {
        if (!(Test-Path -LiteralPath (Join-Path $destination $name) -PathType Leaf)) {
            throw "A blocked uninstall removed a file: $name"
        }
    }
}

try {
    Expand-Archive -LiteralPath $zip -DestinationPath $fixture
    if (@(Compare-Object @(Get-ChildItem -LiteralPath $fixture -Name) $expectedFiles).Count) {
        throw 'Unexpected packaged files.'
    }
    $installer = Join-Path $fixture 'install.ps1'
    $readme = Join-Path $fixture 'README.md'
    $original = [IO.File]::ReadAllBytes($readme)
    [IO.File]::AppendAllText($readme,'checksum test')
    Invoke-Installer $installer $false
    if (Test-Path -LiteralPath $destination) { throw 'Corrupted archive was installed.' }
    [IO.File]::WriteAllBytes($readme,$original)
    Invoke-Installer $installer $true
    $ownedInstall = $true
    Invoke-Installer $installer $true
    & (Join-Path $destination 'stdioctl.exe') size $fixture
    if ($LASTEXITCODE) { throw 'The installed CLI could not read the fixture.' }

    $installedScript = Join-Path $destination 'install.ps1'
    $installedReadme = Join-Path $destination 'README.md'
    [IO.File]::WriteAllText($foreign,'preserve')
    $locked = [IO.File]::Open((Join-Path $destination 'stdioctl.exe'),
        [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        Invoke-Installer $installedScript $false @('-Uninstall')
        Assert-InstallationIntact
    } finally { $locked.Dispose() }
    $module = [PreviewPackageTest]::LoadLibraryW((Join-Path $destination 'stdio.dll'))
    if ($module -eq [IntPtr]::Zero) { throw 'The test could not load the installed Explorer extension.' }
    try {
        Invoke-Installer $installedScript $false @('-Uninstall')
        Assert-InstallationIntact
    } finally { [void][PreviewPackageTest]::FreeLibrary($module) }
    [IO.File]::WriteAllText($installedReadme,'user replacement')
    Invoke-Installer $installedScript $false @('-Uninstall')
    if ([IO.File]::ReadAllText($installedReadme) -ne 'user replacement' -or
        !(Test-Path -LiteralPath (Join-Path $destination 'stdioctl.exe'))) {
        throw 'Failed uninstall changed the installation.'
    }
    [IO.File]::WriteAllBytes($installedReadme,$original)
    Invoke-Installer $installedScript $true @('-Uninstall')
    $ownedInstall = $false
    if ([IO.File]::ReadAllText($foreign) -ne 'preserve' -or
        @(Get-ChildItem -LiteralPath $destination -Force).Count -ne 1) {
        throw 'Uninstall did not preserve the unrelated file.'
    }
    Invoke-Installer $installer $false
    if ([IO.File]::ReadAllText($foreign) -ne 'preserve') { throw 'An unowned destination was changed.' }
    [IO.File]::Delete($foreign)
    [IO.Directory]::Delete($destination)
    Write-Output 'Preview package installation checks passed.'
} finally {
    if (!$ownedInstall -and [IO.Directory]::Exists($fixture)) {
        foreach ($name in $expectedFiles) { [IO.File]::Delete((Join-Path $fixture $name)) }
        if (!(Get-ChildItem -LiteralPath $fixture -Force | Select-Object -First 1)) {
            [IO.Directory]::Delete($fixture)
        }
    }
}
