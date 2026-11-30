param(
    [Parameter(Mandatory = $true)][string]$BuildDirectory,
    [string]$SourceBuildDirectory,
    [ValidateRange(1, 4096)][int]$FileCount = 256,
    [ValidateRange(1, 20)][int]$Rounds = 5,
    [switch]$Recycle,
    [switch]$ClipboardVerbs,
    [switch]$KeyboardShortcuts,
    [switch]$CompareKeyboardShortcuts,
    [switch]$CheckCopyMetadata,
    [switch]$ObserveCopyProgress,
    [switch]$CheckCopyCancellation,
    [switch]$CheckCopyPause,
    [switch]$CompareClipboardParents,
    [switch]$CheckCollision,
    [switch]$FlatSelection,
    [switch]$ProfileCopyPhases,
    [string]$LabCopyDll,
    [ValidateSet('Both', 'Copy', 'Move')][string]$Operation = 'Both'
)

# Run with Windows PowerShell -STA on an interactive desktop and local NTFS.
$ErrorActionPreference = 'Stop'
if (($KeyboardShortcuts -or $CompareKeyboardShortcuts) -and
    (!$FlatSelection -or !$ClipboardVerbs -or $Operation -ne 'Copy')) {
    throw 'Keyboard shortcuts require a flat clipboard copy in the isolated window.'
}
if ($CompareKeyboardShortcuts -and ($KeyboardShortcuts -or $Rounds % 4)) {
    throw 'The keyboard comparison requires a multiple of four rounds.'
}
if ($CheckCopyMetadata -and (!$KeyboardShortcuts -or $SourceBuildDirectory)) {
    throw 'The metadata control requires keyboard copy within the isolated NTFS fixture.'
}
if ($ObserveCopyProgress -and !$ProfileCopyPhases) {
    throw 'Progress observation requires phase profiling.'
}
if (($CheckCopyCancellation -or $CheckCopyPause) -and
    (!$ObserveCopyProgress -or !$KeyboardShortcuts -or $FileCount -lt 128 -or
        ($CheckCopyCancellation -and $CheckCopyPause))) {
    throw 'Select one progress action with keyboard copy, progress observation and at least 128 test files.'
}
if ($CompareClipboardParents -and (!$CheckCopyMetadata -or !$ProfileCopyPhases -or
    $CheckCopyCancellation -or $CheckCopyPause -or $FileCount % 2 -or $Rounds % 4)) {
    throw 'Clipboard parent comparison requires phase profiling, metadata checks and balanced rounds.'
}
if ($Recycle -and $ClipboardVerbs) { throw 'Choose recycle or clipboard transfer.' }
if ($Recycle -and $Operation -ne 'Both') { throw 'The operation filter applies to transfers only.' }
if ($Recycle -and !$PSBoundParameters.ContainsKey('FileCount')) { $FileCount = 1 }
if ($FlatSelection -and (!$ClipboardVerbs -or $Operation -ne 'Copy')) {
    throw 'Flat selection requires clipboard copy.'
}
if ($ProfileCopyPhases -and (!$LabCopyDll -or !$FlatSelection)) {
    throw 'Copy phase profiling requires the lab DLL and a flat clipboard selection.'
}
if ($SourceBuildDirectory -and (!$FlatSelection -or $LabCopyDll)) {
    throw 'Separate source and destination roots require a flat native clipboard copy.'
}
if ($CheckCollision -and ($Recycle -or $ClipboardVerbs -or $Operation -ne 'Both')) {
    throw 'The collision control uses clipboard copy and paste.'
}
if ($LabCopyDll) {
    if (!$CheckCollision -and (!$ClipboardVerbs -or $Operation -ne 'Copy')) {
        throw 'Copy accounting requires clipboard copy or the collision control.'
    }
    Add-Type -Path (Join-Path $PSScriptRoot 'explorer-process-probe.cs')
}
if ($ClipboardVerbs -or $CheckCollision) { Add-Type -AssemblyName System.Windows.Forms }
if ($KeyboardShortcuts -or $CompareKeyboardShortcuts) { Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes }
Add-Type @"
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class TransferProbe
{
    [DllImport("ole32.dll")]
    private static extern int OleInitialize(IntPtr reserved);
    [DllImport("ole32.dll")]
    private static extern void OleUninitialize();
    [DllImport("ole32.dll")]
    private static extern int OleGetClipboard(out IntPtr data);
    [DllImport("ole32.dll")]
    private static extern int OleSetClipboard(IntPtr data);
    [DllImport("ole32.dll")]
    private static extern int OleIsCurrentClipboard(IntPtr data);
    [DllImport("user32.dll")]
    public static extern uint GetClipboardSequenceNumber();

    public sealed class ClipboardBackup : IDisposable
    {
        private IntPtr saved;
        public ClipboardBackup()
        {
            Marshal.ThrowExceptionForHR(OleInitialize(IntPtr.Zero));
            try { Marshal.ThrowExceptionForHR(OleGetClipboard(out saved)); }
            catch { OleUninitialize(); throw; }
        }
        public bool Restore(uint expectedSequence)
        {
            if (GetClipboardSequenceNumber() != expectedSequence) return false;
            int result = OleSetClipboard(saved);
            if (result == unchecked((int)0x800401D4) && OleIsCurrentClipboard(saved) == 0)
                return true;
            Marshal.ThrowExceptionForHR(result);
            return true;
        }
        public void Dispose()
        {
            if (saved != IntPtr.Zero) Marshal.Release(saved);
            saved = IntPtr.Zero;
            OleUninitialize();
        }
    }
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")]
    private static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint count, Input[] events, int size);

    [StructLayout(LayoutKind.Sequential)]
    private struct Input { public uint Type; public InputData Data; }
    [StructLayout(LayoutKind.Explicit)]
    private struct InputData
    {
        [FieldOffset(0)] public KeyboardInput Key;
        [FieldOffset(0)] public MouseInput Mouse;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct KeyboardInput
    {
        public ushort Key, Scan;
        public uint Flags, Time;
        public UIntPtr Extra;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct MouseInput
    {
        public int X, Y;
        public uint Data, Flags, Time;
        public UIntPtr Extra;
    }

    private static Input KeyEvent(ushort key, bool up)
    {
        return new Input { Type = 1, Data = new InputData { Key =
            new KeyboardInput { Key = key, Flags = up ? 2u : 0u } } };
    }

    public static void SendControlKey(IntPtr target, ushort key)
    {
        const ushort Control = 0x11;
        if (GetForegroundWindow() != target)
            throw new InvalidOperationException("The keyboard fixture lost foreground focus.");
        if (GetAsyncKeyState(Control) < 0 || GetAsyncKeyState(0x10) < 0 || GetAsyncKeyState(0x12) < 0)
            throw new InvalidOperationException("A modifier key is already down.");
        var events = new[] { KeyEvent(Control, false), KeyEvent(key, false),
                             KeyEvent(key, true), KeyEvent(Control, true) };
        if (SendInput((uint)events.Length, events, Marshal.SizeOf(typeof(Input))) != (uint)events.Length)
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandleEx(SafeFileHandle file, int infoClass,
        [Out] byte[] info, uint size);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(string path, uint access, uint sharing,
        IntPtr security, uint disposition, uint flags, IntPtr template);

    public static string DirectoryIdentity(string path)
    {
        const uint ReadAttributes = 0x80, ShareAll = 7, OpenExisting = 3, BackupSemantics = 0x02000000;
        using (var handle = CreateFile(path, ReadAttributes, ShareAll, IntPtr.Zero,
            OpenExisting, BackupSemantics, IntPtr.Zero))
        {
            if (handle.IsInvalid)
                throw new Win32Exception(Marshal.GetLastWin32Error());
            return Identity(handle);
        }
    }

    public static string Identity(string path)
    {
        using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read,
            FileShare.ReadWrite | FileShare.Delete))
            return Identity(stream.SafeFileHandle);
    }

    private static string Identity(SafeFileHandle handle)
    {
        var identity = new byte[24]; // FILE_ID_INFO: volume serial followed by FILE_ID_128.
        if (!GetFileInformationByHandleEx(handle, 18, identity, 24))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        return BitConverter.ToString(identity);
    }
}
"@

function Wait-Observed([scriptblock]$Read, [string]$Message) {
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    do {
        $value = & $Read
        if ($value) { return $value }
        Start-Sleep -Milliseconds 10
    } while ($deadline.ElapsedMilliseconds -lt 15000)
    throw $Message
}

function Set-FixtureInheritance([string]$Path, [Security.Principal.SecurityIdentifier]$Identity) {
    $acl = Get-Acl -LiteralPath $Path
    $rule = [Security.AccessControl.FileSystemAccessRule]::new($Identity, 'ReadAttributes',
        'ObjectInherit', 'InheritOnly', 'Allow')
    $acl.AddAccessRule($rule)
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Test-FixtureAccessRule([string]$Path, [Security.Principal.SecurityIdentifier]$Identity,
                                [switch]$IncludeExplicit) {
    foreach ($rule in (Get-Acl -LiteralPath $Path).GetAccessRules([bool]$IncludeExplicit, $true,
        [Security.Principal.SecurityIdentifier])) {
        if ($rule.IdentityReference -eq $Identity -and $rule.AccessControlType -eq 'Allow' -and
            ($rule.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ReadAttributes)) {
            return $true
        }
    }
    return $false
}

function Wait-TransferClipboard([uint32]$PriorSequence, [string[]]$Paths, [string]$Action,
                                [switch]$ConfirmExisting) {
    $expected = [Collections.Generic.HashSet[string]]::new($Paths, [StringComparer]::OrdinalIgnoreCase)
    Wait-Observed {
        $sequence = [TransferProbe]::GetClipboardSequenceNumber()
        if (!$ConfirmExisting -and $sequence -eq $PriorSequence) { return }
        $pathsOnClipboard = [Windows.Forms.Clipboard]::GetFileDropList()
        if ($sequence -eq [TransferProbe]::GetClipboardSequenceNumber() -and
            $pathsOnClipboard.Count -eq $expected.Count -and $expected.SetEquals([string[]]@($pathsOnClipboard))) {
            $sequence
        }
    } "Explorer did not set the clipboard for $Action."
}

function Set-TransferClipboard($Item, [string[]]$Paths, [string]$Verb, [switch]$Collection) {
    if (!$Item) { throw 'The source fixture did not resolve in Explorer.' }
    $priorSequence = [TransferProbe]::GetClipboardSequenceNumber()
    if ($Collection) { $Item.InvokeVerbEx($Verb) } else { $Item.InvokeVerb($Verb) }
    Wait-TransferClipboard $priorSequence $Paths $Verb
}

function Test-KeyboardLocation([string]$Path, [switch]$Search) {
    if (!$Search) { return $view.Document.Folder.Self.Path -eq $Path }
    $location = [string]$view.Document.Folder.Self.Path
    return $location.Contains([IO.Path]::GetFileName($Path)) -and $location.Contains($copySearchQuery)
}

function Open-KeyboardFolder([string]$Path, [switch]$Search, [int]$ExpectedItems) {
    $view.Navigate2($Path)
    $window = [IntPtr]$view.HWND
    if ($Search) {
        $searchCondition = New-Object Windows.Automation.PropertyCondition(
            [Windows.Automation.AutomationElement]::AutomationIdProperty, 'SearchEditBox')
        $box = Wait-Observed {
            if ($view.Busy -or !(Test-KeyboardLocation $Path)) { return }
            $rootElement = [Windows.Automation.AutomationElement]::FromHandle($window)
            $rootElement.FindFirst('Descendants', $searchCondition)
        } 'Explorer did not open the fixture search box.'
        $box.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($copySearchQuery)
    }
    [void](Wait-Observed {
        if ($view.Busy -or !(Test-KeyboardLocation $Path -Search:$Search) -or
            ($Search -and $view.Document.Folder.Items().Count -ne $ExpectedItems)) { return }
        try {
            $rootElement = [Windows.Automation.AutomationElement]::FromHandle($window)
            $list = $rootElement.FindFirst([Windows.Automation.TreeScope]::Descendants, $keyboardListCondition)
            if (!$list) { return }
            [void][TransferProbe]::SetForegroundWindow($window)
            $list.SetFocus()
            $true
        } catch [Windows.Automation.ElementNotAvailableException] {}
    } "Explorer did not open the keyboard fixture: $Path")
}

function Send-TransferShortcut([string]$Path, [char]$Key, [switch]$Search) {
    $window = [IntPtr]$view.HWND
    $walker = [Windows.Automation.TreeWalker]::RawViewWalker
    [void](Wait-Observed {
        [uint32]$actual = 0
        [void][TransferProbe]::GetWindowThreadProcessId($window, [ref]$actual)
        if ($actual -ne $owner -or [TransferProbe]::GetForegroundWindow() -ne $window) {
            throw "The isolated Explorer window lost focus before Ctrl+$Key."
        }
        if (!(Test-KeyboardLocation $Path -Search:$Search)) {
            throw "The isolated Explorer window changed folders before Ctrl+$Key."
        }
        try {
            $element = [Windows.Automation.AutomationElement]::FocusedElement
            while ($element -and $element.Current.ProcessId -eq $owner) {
                if ($element.Current.AutomationId -eq 'listview') { return $true }
                $element = $walker.GetParent($element)
            }
            $rootElement = [Windows.Automation.AutomationElement]::FromHandle($window)
            $list = $rootElement.FindFirst([Windows.Automation.TreeScope]::Descendants, $keyboardListCondition)
            if ($list) { $list.SetFocus() }
        } catch [Windows.Automation.ElementNotAvailableException] {}
    } "The file list did not get keyboard focus before Ctrl+$Key.")
    [TransferProbe]::SendControlKey($window, [uint16]$Key)
}

function Wait-CopyAccounting([long]$Before, [int]$Minimum) {
    if (!$labReady) { return }
    Wait-Observed {
        $now = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 21,
                                                'stdio.lab.copy-accounted') - $Before
        if ($now -ge $Minimum) { $now }
    } 'Explorer did not account for the expected native copies.'
}

function Find-CopyProgressButton([string]$FixtureName, [string]$AutomationId) {
    $classProperty = [Windows.Automation.AutomationElement]::ClassNameProperty
    $idProperty = [Windows.Automation.AutomationElement]::AutomationIdProperty
    $windowCondition = New-Object Windows.Automation.PropertyCondition($classProperty, 'OperationStatusWindow')
    $tileCondition = New-Object Windows.Automation.PropertyCondition($classProperty, 'OperationTileDialog')
    $sourceCondition = New-Object Windows.Automation.PropertyCondition($idProperty, 'eltFirstLocation')
    $destinationCondition = New-Object Windows.Automation.PropertyCondition($idProperty, 'eltSecondLocation')
    $buttonCondition = New-Object Windows.Automation.PropertyCondition($idProperty, $AutomationId)
    $desktop = [Windows.Automation.AutomationElement]::RootElement
    foreach ($dialog in $desktop.FindAll('Children', $windowCondition)) {
        try {
            foreach ($tile in $dialog.FindAll('Descendants', $tileCondition)) {
                $sourceLink = $tile.FindFirst('Descendants', $sourceCondition)
                $destinationLink = $tile.FindFirst('Descendants', $destinationCondition)
                if ($sourceLink -and $destinationLink -and $sourceLink.Current.Name -ceq $FixtureName -and
                    $destinationLink.Current.Name -ceq $FixtureName) {
                    return $tile.FindFirst('Descendants', $buttonCondition)
                }
            }
        } catch [Windows.Automation.ElementNotAvailableException] {}
    }
}

function Invoke-CopyProgressButton($Button) {
    $pattern = $null
    if ($Button.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) {
        $pattern.Invoke()
    } else {
        $Button.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
    }
}

$parent = (Resolve-Path -LiteralPath $BuildDirectory).ProviderPath
$fixtureName = 'stdio-transfer-' + [guid]::NewGuid().ToString('N')
$root = Join-Path $parent $fixtureName
$sourceParent = if ($SourceBuildDirectory) { (Resolve-Path -LiteralPath $SourceBuildDirectory).ProviderPath } else { $parent }
$sourceRoot = Join-Path $sourceParent $fixtureName
$target = Join-Path $root 'destination'
$recycleName = 'stdio-recycle-' + [guid]::NewGuid().ToString('N')
$recyclePath = Join-Path $target $recycleName
$shell = New-Object -ComObject Shell.Application
$view = $null
$clipboard = $null
$clipboardSequence = $null
$labReady = $false
$payloadSize = 65536
$copySearchQuery = 'System.FileExtension:=".bin"'
if ($KeyboardShortcuts -or $CompareKeyboardShortcuts) {
    $keyboardListCondition = New-Object Windows.Automation.PropertyCondition(
        [Windows.Automation.AutomationElement]::AutomationIdProperty, 'listview')
}
$bytes = [byte[]]::new($payloadSize)
[Random]::new(12345).NextBytes($bytes)

try {
    [void][IO.Directory]::CreateDirectory($target)
    $existing = @(Get-Process explorer | Select-Object -ExpandProperty Id)
    Start-Process (Join-Path $env:windir 'explorer.exe') -ArgumentList "/separate,`"$target`""
    $view = Wait-Observed {
        $shell.Windows() | Where-Object { $_.Document.Folder.Self.Path -eq $target } |
            Select-Object -First 1
    } 'The isolated Explorer window did not open.'
    [uint32]$owner = 0
    [void][TransferProbe]::GetWindowThreadProcessId([IntPtr]$view.HWND, [ref]$owner)
    if (!$owner -or $owner -in $existing) { throw 'The transfer window was not isolated.' }
    $explorer = Get-Process -Id $owner
    if ($LabCopyDll) {
        if ($explorer.Path -ne (Join-Path $env:windir 'explorer.exe')) {
            throw 'The test view does not belong to Windows Explorer.'
        }
        $labDirectory = Join-Path $parent ('stdio-copy-lab-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($labDirectory)
        $labPath = Join-Path $labDirectory 'stdio_shell_lab.dll'
        [IO.File]::Copy((Resolve-Path -LiteralPath $LabCopyDll).ProviderPath, $labPath)
        $image = $explorer.Modules | Where-Object ModuleName -eq windows.storage.dll
        $copyCall = [IntPtr]::Add($image.BaseAddress, 0x34AE60)
        $originalCopy = [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $copyCall, 7))
        $install = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 20, 'stdio.lab.copy-install')
        if ($install) { throw "Copy accounting refused to install, Win32 error $install." }
        $labReady = $true
        if ($ProfileCopyPhases) {
            $phaseSites = @(0x1c985f, 0x098e4f) | ForEach-Object {
                $address = [IntPtr]::Add($image.BaseAddress, $_)
                [pscustomobject]@{
                    Address = $address
                    Original = [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $address, 5))
                }
            }
            $install = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 41,
                'stdio.lab.copy-phase-install')
            if ($install) { throw "Copy phase profiling refused to install, Win32 error $install." }
        }
        if ($CheckCopyCancellation -or $CheckCopyPause) {
            [void][ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 66,
                'stdio.lab.copy-slow-progress')
        }
    }
    $patcher = $explorer.Modules | Where-Object ModuleName -eq ExplorerPatcher.amd64.dll
    $destination = $view.Document.Folder
    if ($CheckCollision) {
        $clipboard = [TransferProbe+ClipboardBackup]::new()
        for ($round = 1; $round -le $Rounds; $round++) {
            if ($labReady) {
                $before = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 21, 'stdio.lab.copy-accounted')
            }
            if ($null -ne $clipboardSequence -and
                [TransferProbe]::GetClipboardSequenceNumber() -ne $clipboardSequence) {
                throw 'The clipboard changed outside the test.'
            }
            $folder = 'stdio-collision-' + [guid]::NewGuid().ToString('N')
            $source = Join-Path $root $folder
            $output = Join-Path $target $folder
            [void][IO.Directory]::CreateDirectory($source)
            [void][IO.Directory]::CreateDirectory($output)
            $original = Join-Path $source '5000-collision.bin'
            $existingFile = Join-Path $output '5000-collision.bin'
            [IO.File]::WriteAllText($original, 'source bytes')
            [IO.File]::WriteAllText($existingFile, 'destination bytes')
            $sourceId = [TransferProbe]::Identity($original)
            $targetId = [TransferProbe]::Identity($existingFile)
            $markers = @('0000-before.bin', '9999-after.bin')
            foreach ($marker in $markers) {
                [IO.File]::WriteAllText((Join-Path $source $marker), $marker)
            }
            $item = $destination.ParentFolder.ParseName($folder)
            $clipboardSequence = Set-TransferClipboard $item $source 'copy'
            $explorer.Refresh()
            $cpu = $explorer.TotalProcessorTime.TotalMilliseconds
            $started = [DateTime]::UtcNow
            $watch = [Diagnostics.Stopwatch]::StartNew()
            if ([TransferProbe]::GetClipboardSequenceNumber() -ne $clipboardSequence) {
                throw 'The clipboard changed before paste.'
            }
            $destination.Self.InvokeVerb('paste')
            $elapsed = Wait-Observed {
                try {
                    foreach ($marker in $markers) {
                        if ([IO.File]::ReadAllText((Join-Path $output $marker)) -cne $marker) { return }
                    }
                } catch [IO.IOException] {
                    # The destination may not exist yet or Explorer may still have it open.
                    return
                }
                $watch.Elapsed.TotalMilliseconds
            } 'Explorer did not produce both noncolliding files.'
            $explorer.Refresh()
            $cpuMs = $explorer.TotalProcessorTime.TotalMilliseconds - $cpu
            foreach ($marker in $markers) {
                if ([IO.File]::ReadAllText((Join-Path $source $marker)) -cne $marker) {
                    throw "Unexpected content for $marker."
                }
            }
            if ([IO.File]::ReadAllText($original) -cne 'source bytes' -or
                [IO.File]::ReadAllText($existingFile) -cne 'destination bytes' -or
                [TransferProbe]::Identity($original) -ne $sourceId -or
                [TransferProbe]::Identity($existingFile) -ne $targetId -or
                [IO.Directory]::GetFiles($output).Count -ne 3) {
                throw 'The sampled paste outcome differed from the skip-collision control.'
            }
            [pscustomobject]@{
                Operation = 'CopyCollision'
                EntryPoint = 'ClipboardVerbs'
                Round = $round
                ExplorerPID = $owner
                ExplorerPatcher = $(if ($patcher) { $patcher.FileVersionInfo.FileVersion })
                StartedUtc = $started.ToString('o')
                ObservedUtc = $started.AddMilliseconds($elapsed).ToString('o')
                SourcePath = $source
                DestinationPath = $output
                ObservedMs = [Math]::Round($elapsed, 2)
                ExplorerCpuMs = [Math]::Round($cpuMs, 2)
                PeakWorkingSetBytes = $explorer.PeakWorkingSet64
                PrivateBytes = $explorer.PrivateMemorySize64
                NoncollidingFilesCopied = $markers.Count
                CollidingFilesPreserved = $true
                AccountedNativeCalls = Wait-CopyAccounting $before $markers.Count
            }
        }
        return
    }
    if ($Recycle) {
        $bin = $shell.NameSpace(10)
        $fileDirectory = if ($FileCount -eq 1) { $recyclePath } else { Join-Path $recyclePath 'nested' }
        [void][IO.Directory]::CreateDirectory($fileDirectory)
        $identities = @{}
        for ($i = 0; $i -lt $FileCount; $i++) {
            $path = Join-Path $fileDirectory ('fixture-{0:d4}.bin' -f $i)
            [IO.File]::WriteAllBytes($path, $bytes)
            $identities[$path] = [TransferProbe]::Identity($path)
        }
        $fixture = Join-Path $fileDirectory 'fixture-0000.bin'
        Set-Content -LiteralPath $fixture -Stream stdio-test -Value 'native-recycle' -NoNewline
        $directoryId = [TransferProbe]::DirectoryIdentity($recyclePath)
        $nestedId = [TransferProbe]::DirectoryIdentity($fileDirectory)
        if ($FileCount -gt 1) {
            $link = Join-Path $fileDirectory 'hardlink.bin'
            New-Item -ItemType HardLink -Path $link -Target $fixture | Out-Null
            $identities[$link] = $identities[$fixture]
        }
        $hash = (Get-FileHash -LiteralPath $fixture).Hash
        $item = $destination.ParseName($recycleName)
        if (!$item) { throw 'The fixture is missing in the Explorer namespace.' }
        $started = [DateTime]::UtcNow
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $item.InvokeVerb('delete')
        $recycled = Wait-Observed {
            if ([IO.Directory]::Exists($recyclePath)) { return }
            $bin.Items() | Where-Object {
                $_.Name -eq $recycleName -and $_.ExtendedProperty('System.Recycle.DeletedFrom') -eq $target
            } | Select-Object -First 1
        } 'The fixture did not appear in the Recycle Bin.'
        $recycleMs = $timer.Elapsed.TotalMilliseconds
        $timer.Restart()
        $recycled.InvokeVerb('undelete')
        $restoreMs = Wait-Observed {
            if ([IO.File]::Exists($fixture)) { $timer.Elapsed.TotalMilliseconds }
        } 'Explorer did not restore the fixture from the Recycle Bin.'
        if ([TransferProbe]::DirectoryIdentity($recyclePath) -ne $directoryId -or
            [TransferProbe]::DirectoryIdentity($fileDirectory) -ne $nestedId -or
            [IO.Directory]::GetFiles($fileDirectory).Length -ne $identities.Count -or
            (Get-Content -LiteralPath $fixture -Stream stdio-test -Raw) -ne 'native-recycle') {
            throw 'The restored tree differs from the original.'
        }
        foreach ($path in $identities.Keys) {
            if ([TransferProbe]::Identity($path) -ne $identities[$path] -or
                (Get-FileHash -LiteralPath $path).Hash -ne $hash) {
                throw "The restored file differs from the original: $path"
            }
        }
        [pscustomobject]@{
            Operation = 'RecycleAndRestore'
            ExplorerPID = $owner
            ExplorerPatcher = $(if ($patcher) { $patcher.FileVersionInfo.FileVersion })
            StartedUtc = $started.ToString('o')
            RecycleMs = [Math]::Round($recycleMs, 2)
            RestoreMs = [Math]::Round($restoreMs, 2)
            IdentityPreserved = $true
            Files = $identities.Count
        }
        return
    }
    if ($CheckCopyMetadata) {
        $metadataFiles = [Collections.Generic.List[string]]::new()
        $sourceAclIdentity = [Security.Principal.SecurityIdentifier]::new('S-1-5-21-13744-34861-159834-1010')
        $destinationAclIdentity = [Security.Principal.SecurityIdentifier]::new('S-1-5-21-13744-34861-159834-1011')
        $zone = "[ZoneTransfer]`r`nZoneId=3`r`n"
    }
    $operations = if ($Operation -eq 'Both') { @('Copy', 'Move') } else { @($Operation) }
    $operations = @($operations)
    if ($ClipboardVerbs) { $clipboard = [TransferProbe+ClipboardBackup]::new() }
    for ($round = 1; $round -le $Rounds; $round++) {
        $useKeyboard = $KeyboardShortcuts -or ($CompareKeyboardShortcuts -and $round % 4 -in 2,3)
        if ($CompareKeyboardShortcuts -and !$useKeyboard -and $view.Document.Folder.Self.Path -ne $target) {
            $view.Navigate2($target)
            [void](Wait-Observed {
                !$view.Busy -and $view.Document.Folder.Self.Path -eq $target
            } 'Explorer did not return to the clipboard-verb fixture.')
        }
        foreach ($transfer in $operations) {
            if ($labReady) {
                $before = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 21, 'stdio.lab.copy-accounted')
            }
            $fixtureName = if ($CompareClipboardParents) { 'stdio-copy-search-' + [guid]::NewGuid().ToString('N') }
                           elseif ($CheckCopyCancellation -or $CheckCopyPause) { 'stdio-progress-' + [guid]::NewGuid().ToString('N') }
                           else { "$transfer-$round" }
            $source = Join-Path $sourceRoot $fixtureName
            $output = Join-Path $target $fixtureName
            [void][IO.Directory]::CreateDirectory($source)
            $pasteFolder = $destination
            if ($FlatSelection) {
                [void][IO.Directory]::CreateDirectory($output)
                $pasteFolder = $destination.ParseName([IO.Path]::GetFileName($output)).GetFolder
                if (!$pasteFolder) { throw 'The flat destination did not resolve in Explorer.' }
            }
            if ($CheckCopyMetadata) {
                Set-FixtureInheritance $source $sourceAclIdentity
                Set-FixtureInheritance $output $destinationAclIdentity
            }
            $secondParent = $source
            if ($CompareClipboardParents) {
                $reverse = [Math]::Floor(($round - 1) / 4) % 2 -eq 1
                $mixedParents = ($round % 4 -in 2,3) -xor $reverse
                if ($mixedParents) {
                    $secondParent = Join-Path $source 'second-parent'
                    [void][IO.Directory]::CreateDirectory($secondParent)
                    Set-FixtureInheritance $secondParent $sourceAclIdentity
                }
                $clipboardPaths = [Collections.Specialized.StringCollection]::new()
            }
            $expectedHashes = @{}
            $paths = for ($i = 0; $i -lt $FileCount; $i++) {
                $name = '{0:d4}.bin' -f $i
                $fileParent = if ($i -lt ($FileCount / 2)) { $source } else { $secondParent }
                $sourcePath = Join-Path $fileParent $name
                if ($FlatSelection) { [BitConverter]::GetBytes($i).CopyTo($bytes, 0) }
                [IO.File]::WriteAllBytes($sourcePath, $bytes)
                if ($FlatSelection) { $expectedHashes[$name] = (Get-FileHash -LiteralPath $sourcePath).Hash }
                if ($CompareClipboardParents) { [void]$clipboardPaths.Add($sourcePath) }
                Join-Path $output $name
            }
            $firstSource = Join-Path $source '0000.bin'
            $sourceId = [TransferProbe]::Identity($firstSource)
            $expectedHash = (Get-FileHash -LiteralPath $firstSource).Hash
            Set-Content -LiteralPath $firstSource -Stream stdio-test -Value 'native-transfer' -NoNewline
            if ($CheckCopyMetadata) {
                if (!(Test-FixtureAccessRule $firstSource $sourceAclIdentity)) {
                    throw 'The source did not inherit its test ACL.'
                }
                Set-Content -LiteralPath $firstSource -Stream Zone.Identifier -Value $zone -NoNewline
                $metadataFiles.Add($firstSource)
                $metadataFiles.Add($paths[0])
                [IO.File]::SetAttributes($firstSource,
                    [IO.File]::GetAttributes($firstSource) -bor [IO.FileAttributes]::ReadOnly)
            }
            if ($clipboard) {
                if ($null -ne $clipboardSequence -and
                    [TransferProbe]::GetClipboardSequenceNumber() -ne $clipboardSequence) {
                    throw 'The clipboard changed outside the test.'
                }
                if ($useKeyboard) {
                    Open-KeyboardFolder $source -Search:$CompareClipboardParents -ExpectedItems $FileCount
                    $priorSequence = [TransferProbe]::GetClipboardSequenceNumber()
                    Send-TransferShortcut $source 'A' -Search:$CompareClipboardParents
                    [void](Wait-Observed {
                        $view.Document.SelectedItems().Count -eq $FileCount
                    } 'Explorer did not select the complete fixture.')
                    Send-TransferShortcut $source 'C' -Search:$CompareClipboardParents
                    $keyboardPaths = if ($CompareClipboardParents) { [string[]]@($clipboardPaths) }
                                     else { [IO.Directory]::GetFiles($source) }
                    $clipboardSequence = Wait-TransferClipboard $priorSequence $keyboardPaths 'Ctrl+C'
                    Open-KeyboardFolder $output
                    $clipboardSequence = Wait-TransferClipboard $clipboardSequence $keyboardPaths 'Ctrl+V' -ConfirmExisting
                } else {
                    $sourceFolder = if ($SourceBuildDirectory) {
                        $shell.NameSpace($sourceRoot)
                    } else { $view.Document.Folder.ParentFolder }
                    if (!$sourceFolder) { throw 'The test source folder did not resolve in Explorer.' }
                    $item = $sourceFolder.ParseName([IO.Path]::GetFileName($source))
                    $verb = if ($transfer -eq 'Copy') { 'copy' } else { 'cut' }
                    if ($FlatSelection) {
                        $clipboardSequence = Set-TransferClipboard ($item.GetFolder.Items()) ([IO.Directory]::GetFiles($source)) $verb -Collection
                    } else {
                        $clipboardSequence = Set-TransferClipboard $item $source $verb
                    }
                }
            }
            $explorer.Refresh()
            $cpu = $explorer.TotalProcessorTime.TotalMilliseconds
            if ($ProfileCopyPhases) {
                $reset = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 37,
                    'stdio.lab.copy-profile-reset')
                if ($reset) { throw "The copy profiler could not reset, Win32 error $reset." }
            }
            if ($ObserveCopyProgress) {
                $reset = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 57,
                    'stdio.lab.copy-progress-mode')
                if ($reset) { throw "The copy progress probe could not reset, Win32 error $reset." }
            }
            $started = [DateTime]::UtcNow
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $submittedTick = [Diagnostics.Stopwatch]::GetTimestamp()
            if ($clipboard) {
                if ([TransferProbe]::GetClipboardSequenceNumber() -ne $clipboardSequence) {
                    throw 'The clipboard changed before paste.'
                }
                if ($useKeyboard) { Send-TransferShortcut $output 'V' }
                else { $pasteFolder.Self.InvokeVerb('paste') }
            }
            elseif ($transfer -eq 'Copy') { $destination.CopyHere($source) }
            else { $destination.MoveHere($source) }

            if ($CheckCopyCancellation) {
                $cancel = Wait-Observed { Find-CopyProgressButton $fixtureName 'eltCancelButton' } 'The fixture copy progress tile did not appear.'
                $cancelAt = $watch.Elapsed.TotalMilliseconds
                Invoke-CopyProgressButton $cancel
                [void](Wait-Observed { !(Find-CopyProgressButton $fixtureName 'eltCancelButton') } 'The fixture copy progress tile did not close.')
                Start-Sleep -Milliseconds 600
                $remainingPaths = @($paths | Where-Object { [IO.File]::Exists($_) })
                $completedCalls = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 21,
                    'stdio.lab.copy-accounted') - $before
                $stillActive = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 25,
                    'stdio.lab.copy-active')
                if (!$remainingPaths.Count -or $remainingPaths.Count -ge $FileCount -or $stillActive) {
                    throw 'Cancellation did not leave a completed subset of the copy fixture.'
                }
                foreach ($path in $remainingPaths) {
                    if ((Get-FileHash -LiteralPath $path).Hash -ne $expectedHashes[[IO.Path]::GetFileName($path)]) {
                        throw "Cancellation left an incomplete file: $path"
                    }
                }
                $cancelActions = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 67,
                    'stdio.lab.copy-progress-cancel-actions')
                if ($completedCalls -ne ($remainingPaths.Count + 1) -or !$cancelActions -or
                    [IO.Directory]::GetFiles($source).Count -ne $FileCount) {
                    throw 'Cancellation did not preserve the expected copy and source state.'
                }
                [pscustomobject]@{
                    Round = $round
                    RequestedFiles = $FileCount
                    CompletedFiles = $remainingPaths.Count
                    AccountedNativeCalls = $completedCalls
                    CancelActions = $cancelActions
                    PasteToCancelMs = [Math]::Round($cancelAt, 2)
                }
                continue
            }
            if ($CheckCopyPause) {
                $pause = Wait-Observed { Find-CopyProgressButton $fixtureName 'eltPauseButton' } 'The fixture pause control did not appear.'
                $pauseLabel = $pause.Current.Name
                $pauseAt = $watch.Elapsed.TotalMilliseconds
                Invoke-CopyProgressButton $pause
                try {
                    [void](Wait-Observed {
                        $control = Find-CopyProgressButton $fixtureName 'eltPauseButton'
                        if ($control -and $control.Current.Name -ne $pauseLabel -and
                            ![ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 25, 'stdio.lab.copy-active')) {
                            $true
                        }
                    } 'Explorer did not reach the paused state between copy calls.')
                    $pauseSettled = $watch.Elapsed.TotalMilliseconds
                    $pausedCount = [IO.Directory]::GetFiles($output).Count
                    $pausedCalls = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 21,
                        'stdio.lab.copy-accounted')
                    Start-Sleep -Milliseconds 500
                    if (!$pausedCount -or $pausedCount -ge $FileCount -or
                        [IO.Directory]::GetFiles($output).Count -ne $pausedCount -or
                        [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 21,
                            'stdio.lab.copy-accounted') -ne $pausedCalls) {
                        throw 'The paused operation did not hold its partial result.'
                    }
                } finally {
                    $resume = Find-CopyProgressButton $fixtureName 'eltPauseButton'
                    if ($resume -and $resume.Current.Name -ne $pauseLabel) { Invoke-CopyProgressButton $resume }
                }
                $resumeAt = $watch.Elapsed.TotalMilliseconds
            }
            $elapsed = Wait-Observed {
                if ($transfer -eq 'Move' -and [IO.Directory]::Exists($source)) { return }
                foreach ($path in $paths) {
                    $file = [IO.FileInfo]::new($path)
                    if (!$file.Exists -or $file.Length -ne $payloadSize) { return }
                }
                $watch.Elapsed.TotalMilliseconds
            } "Explorer did not produce the expected $transfer tree."
            $observed = $started.AddMilliseconds($elapsed)
            $explorer.Refresh()
            $cpuMs = $explorer.TotalProcessorTime.TotalMilliseconds - $cpu
            foreach ($path in $paths) {
                $hash = if ($FlatSelection) { $expectedHashes[[IO.Path]::GetFileName($path)] } else { $expectedHash }
                if ((Get-FileHash -LiteralPath $path).Hash -ne $hash) {
                    throw "Unexpected output hash for $path"
                }
            }
            $targetId = [TransferProbe]::Identity($paths[0])
            if (($targetId -eq $sourceId) -ne ($transfer -eq 'Move')) {
                throw "Unexpected file identity after $transfer."
            }
            if ((Get-Content -LiteralPath $paths[0] -Stream stdio-test -Raw) -ne 'native-transfer') {
                throw "Alternate data stream did not survive $transfer."
            }
            if ($CheckCopyMetadata) {
                foreach ($path in $firstSource, $paths[0]) {
                    if ((Get-Content -LiteralPath $path -Stream Zone.Identifier -Raw) -ne $zone -or
                        !([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReadOnly)) {
                        throw "Unexpected zone or read-only attribute after copy: $path"
                    }
                }
                if (!(Test-FixtureAccessRule $firstSource $sourceAclIdentity) -or
                    !(Test-FixtureAccessRule $paths[0] $destinationAclIdentity) -or
                    (Test-FixtureAccessRule $paths[0] $sourceAclIdentity -IncludeExplicit)) {
                    throw 'The copy did not inherit the destination ACL independently of the source ACL.'
                }
            }
            if ($transfer -eq 'Copy') {
                $sourceCount = [IO.Directory]::GetFiles($source).Count
                if ($source -ne $secondParent) { $sourceCount += [IO.Directory]::GetFiles($secondParent).Count }
                if ($sourceCount -ne $FileCount) { throw 'Copy changed the source tree.' }
            }
            if ($clipboard -and $transfer -eq 'Move' -and
                [TransferProbe]::GetClipboardSequenceNumber() -ne $clipboardSequence) {
                $afterPaste = [TransferProbe]::GetClipboardSequenceNumber()
                if ([Windows.Forms.Clipboard]::GetDataObject().GetFormats().Count -ne 0 -or
                    [TransferProbe]::GetClipboardSequenceNumber() -ne $afterPaste) {
                    throw 'The clipboard changed during paste.'
                }
                $clipboardSequence = $afterPaste
            }
            $accounted = Wait-CopyAccounting $before $FileCount
            if ($labReady -and $accounted -ne $FileCount) { throw "Expected $FileCount native copies, saw $accounted." }
            $result = [pscustomobject]@{
                Operation = $transfer
                EntryPoint = $(if ($useKeyboard) { 'KeyboardShortcuts' }
                               elseif ($clipboard) { 'ClipboardVerbs' } else { 'FolderAutomation' })
                FlatSelection = [bool]$FlatSelection
                Round = $round
                ExplorerPID = $owner
                StartedUtc = $started.ToString('o')
                ObservedUtc = $observed.ToString('o')
                SourcePath = $source
                DestinationPath = $output
                ExplorerPatcher = $(if ($patcher) { $patcher.FileVersionInfo.FileVersion })
                Files = $FileCount
                FirstFileIdentityPreserved = $targetId -eq $sourceId
                ObservedMs = [Math]::Round($elapsed, 2)
                ExplorerCpuMs = [Math]::Round($cpuMs, 2)
                PeakWorkingSetBytes = $explorer.PeakWorkingSet64
                PrivateBytes = $explorer.PrivateMemorySize64
                AccountedNativeCalls = $accounted
            }
            if ($CheckCopyMetadata) {
                $result | Add-Member -NotePropertyName CopyMetadataVerified -NotePropertyValue $true
            }
            if ($CheckCopyPause) {
                $pauseActions = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 68,
                    'stdio.lab.copy-progress-pause-actions')
                $result | Add-Member -NotePropertyMembers @{
                    PasteToPauseMs = [Math]::Round($pauseAt, 2)
                    PauseToIdleMs = [Math]::Round($pauseSettled - $pauseAt, 2)
                    FilesWhilePaused = $pausedCount
                    CallsWhilePaused = $pausedCalls - $before
                    PauseActions = $pauseActions
                    PauseToResumeMs = [Math]::Round($resumeAt - $pauseAt, 2)
                }
            }
            if ($CompareClipboardParents) {
                $result | Add-Member -NotePropertyMembers @{
                    SourceParents = 1 + [int]$mixedParents
                    CopyFromSearchResults = $true
                }
            }
            if ($ObserveCopyProgress) {
                $callbacks = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 59,
                    'stdio.lab.copy-progress-calls')
                $otherThread = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 60,
                    'stdio.lab.copy-progress-other-thread')
                $chunkStarts = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 61,
                    'stdio.lab.copy-progress-start')
                $unexpected = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 62,
                    'stdio.lab.copy-progress-unexpected')
                if ($callbacks -lt $FileCount -or $unexpected) {
                    throw "Unexpected copy progress sample: $callbacks callbacks, $unexpected non-continue actions."
                }
                $result | Add-Member -NotePropertyMembers @{
                    CopyProgressCalls = $callbacks
                    CopyProgressOtherThread = $otherThread
                    CopyProgressChunkStarts = $chunkStarts
                }
            }
            if ($ProfileCopyPhases) {
                $first = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 38,
                    'stdio.lab.copy-profile-first')
                $last = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 26,
                    'stdio.lab.copy-finished')
                $sum = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 39,
                    'stdio.lab.copy-profile-ticks')
                $peak = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 40,
                    'stdio.lab.copy-profile-peak')
                $queueTicks = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 42,
                    'stdio.lab.copy-queue-ticks')
                $queueEnd = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 56,
                    'stdio.lab.copy-queue-finished')
                $itemTicks = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 43,
                    'stdio.lab.copy-item-ticks')
                $queues = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 44,
                    'stdio.lab.copy-queue-count')
                $items = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 45,
                    'stdio.lab.copy-item-count')
                if (!$peak -or $queueEnd -lt $submittedTick -or $first -lt $submittedTick -or
                    $last -lt $first -or $sum -le 0) {
                    throw 'Explorer returned invalid copy phase counters.'
                }
                if ($items -ne $FileCount -or $queues -ne 1 -or $itemTicks -lt $sum) {
                    throw "Unexpected copy phase coverage: $queues queue initializations and $items file operations."
                }
                $msPerTick = 1000 / [double][Diagnostics.Stopwatch]::Frequency
                $result | Add-Member -NotePropertyMembers @{
                    PasteToFirstCopyMs = [Math]::Round(($first - $submittedTick) * $msPerTick, 2)
                    CopyCallWindowMs = [Math]::Round(($last - $first) * $msPerTick, 2)
                    TotalCopyCallMs = [Math]::Round($sum * $msPerTick, 2)
                    PeakConcurrentCopyCalls = $peak
                    QueueInitializationMs = [Math]::Round($queueTicks * $msPerTick, 2)
                    QueueReturnToFirstCopyMs = [Math]::Round(($first - $queueEnd) * $msPerTick, 2)
                    FileOperationTotalMs = [Math]::Round($itemTicks * $msPerTick, 2)
                    FileOperationOutsideCopyMs = [Math]::Round(($itemTicks - $sum) * $msPerTick, 2)
                }
            }
            $result
        }
        [array]::Reverse($operations)
    }
} finally {
    $labCleanupError = $null
    if ($labReady) {
        try {
            $restored = [ExplorerProcessProbe]::LabCommand([IntPtr]$view.HWND, $owner, $labPath, 22, 'stdio.lab.copy-remove')
            if ($restored -or [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $copyCall, 7)) -ne $originalCopy) {
                throw "Could not restore native copy call, Win32 error $restored."
            }
            foreach ($site in $phaseSites) {
                if ([BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $site.Address, 5)) -ne
                    $site.Original) { throw 'A copy profiling call site was not restored.' }
            }
        } catch { $labCleanupError = $_ }
    }
    $clipboardError = $null
    if ($clipboard) {
        try {
            if ($null -ne $clipboardSequence -and !$clipboard.Restore($clipboardSequence)) {
                Write-Verbose 'Clipboard changed after the test copy/cut and was left alone.'
            }
        } catch {
            $clipboardError = $_
        } finally { $clipboard.Dispose() }
    }
    if ($view) { $view.Quit() }
    foreach ($path in $metadataFiles) {
        if ([IO.File]::Exists($path)) {
            [IO.File]::SetAttributes($path, [IO.File]::GetAttributes($path) -band (-bnot [IO.FileAttributes]::ReadOnly))
        }
    }
    if ($labPath -and [IO.Directory]::Exists($labDirectory)) {
        try {
            [IO.File]::Delete($labPath)
            [IO.Directory]::Delete($labDirectory)
        } catch [IO.IOException] {
            Write-Verbose "Isolated Explorer still has the lab image mapped: $labPath"
        } catch [UnauthorizedAccessException] {
            Write-Verbose "Isolated Explorer still has the lab image mapped: $labPath"
        }
    }
    foreach ($fixtureRoot in @($root, $sourceRoot) | Select-Object -Unique) {
        if (![IO.Directory]::Exists($fixtureRoot)) { continue }
        $resolved = (Resolve-Path -LiteralPath $fixtureRoot).ProviderPath
        $fixtureParent = if ($fixtureRoot -eq $root) { $parent } else { $sourceParent }
        if ([IO.Path]::GetDirectoryName($resolved) -ne $fixtureParent -or
            ([IO.File]::GetAttributes($resolved) -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Unexpected fixture location: $resolved"
        }
        [IO.Directory]::Delete($resolved, $true)
    }
    if ($clipboardError) { throw $clipboardError }
    if ($labCleanupError) { throw $labCleanupError }
}
