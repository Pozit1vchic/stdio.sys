param(
    [Parameter(Mandatory = $true)][string]$BuildDirectory,
    [ValidateRange(1, 50000)][int]$FileCount = 10000,
    [ValidateRange(1, 30)][int]$Rounds = 5,
    [switch]$Search,
    [switch]$SearchRename,
    [ValidateSet('FileSystem', 'Shell')][string]$RenameMethod = 'FileSystem',
    [string]$LabSearchDll,
    [switch]$CheckSearchFallback,
    [switch]$CheckSearchReactivation,
    [switch]$CheckSearchProcessExit,
    [switch]$CheckSearchCrashGuard,
    [switch]$ActivateOnWindowShow,
    [switch]$CheckSearchCompatibilityFallback,
    [switch]$CompareShortTimer,
    [switch]$CompareAdaptiveTimer,
    [switch]$CompareFastClosure,
    [switch]$CheckAdaptiveCompletion,
    [ValidateRange(10, 400)][int]$CompletionDelayMs = 220,
    [switch]$CheckSearchReplacement,
    [switch]$CompleteEarlierSearch,
    [switch]$CheckIndexCancellation,
    [switch]$CompareSearchIndex,
    [switch]$CheckIndexDirectoryFallback,
    [switch]$CheckIndexRename,
    [switch]$CheckIndexNested,
    [switch]$MeasureIndexConsumption,
    [switch]$MeasureViewDelivery,
    [switch]$MeasureSearchStartup,
    [switch]$MeasureTimerDelivery,
    [switch]$KeyboardSearchInput,
    [switch]$FocusSearchInput
)

# Run with Windows PowerShell -STA from an interactive desktop.
$ErrorActionPreference = 'Stop'
if ($CompareAdaptiveTimer) {
    if ($CompareShortTimer -or !$CompareSearchIndex) {
        throw 'The adaptive timer comparison requires the index and compares against 100 ms.'
    }
    $CompareShortTimer = $true
}
if ($CheckAdaptiveCompletion -and (!$CompareAdaptiveTimer -or $CheckSearchReplacement)) {
    throw 'Completion testing requires adaptive timer comparison without query replacement.'
}
if ($CompareFastClosure -and (!$CompareAdaptiveTimer -or (!$CheckAdaptiveCompletion -and !$CompleteEarlierSearch))) {
    throw 'Fast closure comparison requires a closing-quote scenario and adaptive timing.'
}
if ($CompleteEarlierSearch -and (!$CompareAdaptiveTimer -or !$CheckSearchReplacement -or $CheckIndexCancellation)) {
    throw 'Earlier query completion requires adaptive query replacement without the artificial pause.'
}
if ($CheckIndexCancellation -and (!$CompareAdaptiveTimer -or !$CheckSearchReplacement)) {
    throw 'The index cancellation check requires the adaptive replacement comparison.'
}
if ($SearchRename) { $Search = $true }
if ($CheckSearchCrashGuard) {
    $CheckSearchReactivation = $true
    $CheckSearchProcessExit = $true
}
if ($ActivateOnWindowShow -and (!$LabSearchDll -or !$CheckSearchCrashGuard)) {
    throw 'Window-show activation requires the isolated search crash-guard test.'
}
if ($ActivateOnWindowShow) { Add-Type -AssemblyName System.Windows.Forms }
if ($CheckSearchFallback -and !$LabSearchDll) { throw 'Fallback requires the search lab.' }
if ($CheckSearchReactivation -and (!$LabSearchDll -or $CheckSearchFallback -or $CompareSearchIndex -or $Rounds -lt 2)) {
    throw 'Reactivation requires paired search-timer rounds without the index experiment.'
}
if ($CheckSearchProcessExit -and (!$LabSearchDll -or $CheckSearchFallback -or $CompareSearchIndex)) {
    throw 'Process-exit testing requires the search-timer experiment without the index.'
}
if ($CheckSearchCompatibilityFallback -and (!$LabSearchDll -or $CheckSearchFallback -or $CompareSearchIndex -or
    $CheckSearchReactivation -or $CheckSearchProcessExit -or $CompareShortTimer)) {
    throw 'Compatibility fallback requires an isolated search-timer DLL built for an unsupported Windows build.'
}
if (($CompareShortTimer -or $CheckSearchReplacement) -and (!$LabSearchDll -or $CheckSearchFallback)) {
    throw 'Short timer measurements require the active exact search lab.'
}
if ($CheckSearchReplacement -and !$CompareShortTimer -and !$CompareSearchIndex) {
    throw 'Replacement requires a timer or index comparison.'
}
if ($CompareSearchIndex -and (!$LabSearchDll -or $CheckSearchFallback -or $Rounds % 4)) {
    throw 'The index comparison requires the lab DLL and a multiple of four rounds.'
}
if ($CheckIndexDirectoryFallback -and !$CompareSearchIndex) {
    throw 'The nested directory control requires the index comparison.'
}
if ($CompareSearchIndex -and $CompareShortTimer -and ($CheckIndexDirectoryFallback -or $CheckIndexRename)) {
    throw 'The indexed timer comparison requires an index-eligible fixture with stable names.'
}
if ($CheckIndexRename -and (!$CompareSearchIndex -or $CheckIndexDirectoryFallback -or $CheckSearchReplacement)) {
    throw 'The rename control requires an otherwise unmodified index comparison.'
}
if ($CheckIndexNested -and (!$CompareSearchIndex -or $CheckIndexDirectoryFallback -or
    $CheckIndexRename -or $CheckSearchReplacement)) {
    throw 'The nested match requires an otherwise unmodified index comparison.'
}
if ($MeasureIndexConsumption -and (!$CompareSearchIndex -or $CheckSearchReplacement -or
    $CheckIndexDirectoryFallback -or $CheckIndexNested)) {
    throw 'Index consumption timing requires a single indexed directory and no query replacement.'
}
if ($MeasureViewDelivery -and (!$MeasureIndexConsumption -or $CheckIndexRename)) {
    throw 'View delivery timing requires a stable, single-result index consumption measurement.'
}
if ($MeasureSearchStartup -and (!$MeasureIndexConsumption -or !$CompareAdaptiveTimer)) {
    throw 'Search startup timing requires adaptive timing and index consumption measurement.'
}
if ($MeasureTimerDelivery -and !$MeasureSearchStartup) {
    throw 'Timer delivery requires the search startup measurements.'
}
$prepareSearchFocus = $KeyboardSearchInput -or $FocusSearchInput
if ($prepareSearchFocus -and (!$MeasureSearchStartup -or $CheckAdaptiveCompletion -or $CheckIndexRename)) {
    throw 'Search focus measurement requires a complete search startup measurement in an unchanged fixture.'
}
if ($LabSearchDll) {
    if ($SearchRename) { throw 'Use a separate run for rename and the search timer.' }
    if (!$CheckSearchFallback -and $Rounds % 2) { throw 'Use an even number of paired search rounds.' }
    $Search = $true
    Add-Type -Path (Join-Path $PSScriptRoot 'explorer-process-probe.cs')
}
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public static class ExplorerViewOwner
{
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);

    [DllImport("user32.dll")]
    public static extern IntPtr GetShellWindow();

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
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

    public static void TypeSearchQuery(IntPtr window, string query)
    {
        const uint Keyboard = 1, Unicode = 4, KeyUp = 2;
        var events = new Input[query.Length * 2];
        for (int i = 0; i < query.Length; i++) {
            var input = new Input { Type = Keyboard, Data = new InputData { Key =
                new KeyboardInput { Scan = query[i], Flags = Unicode } } };
            events[i * 2] = input;
            input.Data.Key.Flags |= KeyUp;
            events[i * 2 + 1] = input;
        }
        if (GetForegroundWindow() != window)
            throw new InvalidOperationException("The search fixture lost foreground focus.");
        if (GetAsyncKeyState(0x11) < 0 || GetAsyncKeyState(0x10) < 0 || GetAsyncKeyState(0x12) < 0)
            throw new InvalidOperationException("A modifier key is already down.");
        if (SendInput((uint)events.Length, events, Marshal.SizeOf(typeof(Input))) != (uint)events.Length)
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct IoCounters
    {
        public ulong Reads, Writes, Other, ReadBytes, WriteBytes, OtherBytes;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetProcessIoCounters(IntPtr process, out IoCounters counters);

    public static IoCounters ReadIo(IntPtr process)
    {
        IoCounters counters;
        if (!GetProcessIoCounters(process, out counters))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        return counters;
    }
}

public static class ExplorerFolderView
{
    private static readonly Guid BrowserService = new Guid("4C96BE40-915C-11CF-99D3-00AA004AE837");
    private static readonly Guid ShellBrowser = new Guid("000214E2-0000-0000-C000-000000000046");
    private static readonly Guid FolderView = new Guid("CDE725B0-CCC9-4519-917E-325D72FAB4CE");
    private const int QueryActiveShellViewSlot = 15; // IShellBrowser, including IOleWindow.
    private const int ItemCountSlot = 7;            // IFolderView.
    private const uint AllViewItems = 2;           // SVGIO_ALLVIEW.

    [DllImport("shlwapi.dll", ExactSpelling = true)]
    private static extern int IUnknown_QueryService(IntPtr obj, ref Guid service, ref Guid iid, out IntPtr result);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int QueryActiveShellView(IntPtr browser, out IntPtr view);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int CountItems(IntPtr view, uint flags, out int count);

    public static IntPtr Open(object window)
    {
        IntPtr unknown = Marshal.GetIUnknownForObject(window);
        try
        {
            var service = BrowserService;
            var iid = ShellBrowser;
            IntPtr browser;
            Marshal.ThrowExceptionForHR(IUnknown_QueryService(unknown, ref service, ref iid, out browser));
            return browser;
        }
        finally { Marshal.Release(unknown); }
    }

    private static IntPtr Method(IntPtr obj, int slot)
    {
        return Marshal.ReadIntPtr(Marshal.ReadIntPtr(obj), slot * IntPtr.Size);
    }

    public static int ReadItemCount(IntPtr browser)
    {
        var query = (QueryActiveShellView)Marshal.GetDelegateForFunctionPointer(
            Method(browser, QueryActiveShellViewSlot), typeof(QueryActiveShellView));
        IntPtr shellView;
        if (query(browser, out shellView) < 0 || shellView == IntPtr.Zero) return -1;
        try
        {
            var iid = FolderView;
            IntPtr view;
            if (Marshal.QueryInterface(shellView, ref iid, out view) < 0) return -1;
            try
            {
                var countItems = (CountItems)Marshal.GetDelegateForFunctionPointer(
                    Method(view, ItemCountSlot), typeof(CountItems));
                int count;
                return countItems(view, AllViewItems, out count) < 0 ? -1 : count;
            }
            finally { Marshal.Release(view); }
        }
        finally { Marshal.Release(shellView); }
    }
}
"@

function Find-TestWindow($Shell, [string]$Path) {
    foreach ($candidate in $Shell.Windows()) {
        try {
            if ($candidate.Document.Folder.Self.Path -eq $Path) { return $candidate }
        } catch [Runtime.InteropServices.COMException] {
            # A Shell window can exit while the collection is being enumerated.
        }
    }
}

function Wait-TestValue([scriptblock]$Read, [string]$TimeoutMessage = 'The Explorer view did not reach the expected state.') {
    $timeout = [Diagnostics.Stopwatch]::StartNew()
    do {
        $value = & $Read
        if ($value) { return $value }
        Start-Sleep -Milliseconds 10
    } while ($timeout.ElapsedMilliseconds -lt 15000)
    throw $TimeoutMessage
}

function New-Condition($Property, $Value) {
    New-Object Windows.Automation.PropertyCondition($Property, $Value)
}

$parent = (Resolve-Path -LiteralPath $BuildDirectory).ProviderPath
$root = Join-Path $parent ('stdio-view-' + [Guid]::NewGuid().ToString('N'))
$target = Join-Path $root 'large'
$control = Join-Path $root 'empty'
$guardDirectory = if ($CheckSearchCrashGuard) { Join-Path $root 'activation' }
$shell = New-Object -ComObject Shell.Application
$scope = [Windows.Automation.TreeScope]::Descendants
$originalName = 'fixture-00000.bin'
$renamedName = 'fixture-00000-renamed.bin'
$firstItem = New-Condition ([Windows.Automation.AutomationElement]::NameProperty) $originalName
$renamedItem = New-Condition ([Windows.Automation.AutomationElement]::NameProperty) $renamedName
$statusGroup = New-Condition ([Windows.Automation.AutomationElement]::AutomationIdProperty) 'System.StatusBarViewItemCount'
$statusValue = New-Condition ([Windows.Automation.AutomationElement]::AutomationIdProperty) 'PropertyValue'
$searchEdit = New-Condition ([Windows.Automation.AutomationElement]::AutomationIdProperty) 'SearchEditBox'
$listPane = New-Condition ([Windows.Automation.AutomationElement]::AutomationIdProperty) 'listview'
$expectedCount = if ($Search) { 1 } else { $FileCount }
$view = $null
$folderBrowser = [IntPtr]::Zero
$labReady = $false
$unicodeName = 'fixture-00000 - ' + [char]0x041B + [char]0x0435 + [char]0x0441 + '.bin'

function Open-SearchBox {
    $view.Navigate2($target)
    $observed = @{}
    try {
        $box = Wait-TestValue {
            $observed.Path = $view.Document.Folder.Self.Path
            if ($view.Busy -or $observed.Path -ne $target) { return }
            $ui = [Windows.Automation.AutomationElement]::FromHandle($window)
            $box = $ui.FindFirst($scope, $searchEdit)
            if (!$box) { return }
            $group = $ui.FindFirst($scope, $statusGroup)
            $value = if ($group) { $group.FindFirst($scope, $statusValue) }
            $observed.Count = if ($value) { $value.Current.Name }
            if ($observed.Count -and ($observed.Count -replace '[^0-9]', '') -eq [string]$directoryCount) {
                return $box
            }
            $observed.FolderItems = $view.Document.Folder.Items().Count
            if ($observed.FolderItems -eq $directoryCount -and $ui.FindFirst($scope, $listPane)) { return $box }
        } 'Explorer did not finish opening the search fixture.'
    } catch {
        throw "$($_.Exception.Message) Path '$($observed.Path)', expected '$target'. Status '$($observed.Count)', folder count '$($observed.FolderItems)', expected $directoryCount items."
    }
    $box.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
}

function Read-RenameResult {
    $ui = [Windows.Automation.AutomationElement]::FromHandle($window)
    try {
        $list = $ui.FindFirst($scope, $listPane)
        if ($list) {
            @{
                Original = [bool]$list.FindFirst($scope, $firstItem)
                Renamed = [bool]$list.FindFirst($scope, $renamedItem)
            }
        }
    } catch [Windows.Automation.ElementNotAvailableException] {
        # The view can replace a result while this sample is in progress.
    }
}

function Restore-NativeSearchTimer {
    $removed = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 19, 'stdio.lab.search-remove')
    if ($removed) { throw "Could not restore the native search calls, Win32 error $removed." }
    if ([BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $notifyCall, 5)) -ne $originalNotify -or
        [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $timerCall, 7)) -ne $originalTimer) {
        throw 'The native search calls were not restored.'
    }
    if ($CheckSearchCrashGuard -and [IO.File]::Exists($activationMarker)) {
        throw 'Graceful restoration left a crash marker behind.'
    }
}

function Invoke-SearchInstall([IntPtr]$WindowHandle, [uint32]$ProcessId) {
    if ($CheckSearchCrashGuard) {
        return [ExplorerProcessProbe]::LabCommandWithPath($WindowHandle, $ProcessId, $labPath, 100,
            $guardDirectory, 'stdio.lab.search-install')
    }
    [ExplorerProcessProbe]::LabCommand($WindowHandle, $ProcessId, $labPath, 15, 'stdio.lab.search-install')
}

try {
    [void][IO.Directory]::CreateDirectory($target)
    [void][IO.Directory]::CreateDirectory($control)
    $openProcesses = @(Get-Process explorer | Select-Object -ExpandProperty Id)
    if ($ActivateOnWindowShow) {
        $showProbe = [ExplorerProcessProbe+FolderWindowShowProbe]::new()
        $launchTick = [Diagnostics.Stopwatch]::GetTimestamp()
    }
    $launchArguments = if ($ActivateOnWindowShow) { "`"$control`"" } else { "/separate,`"$control`"" }
    try {
        Start-Process (Join-Path $env:windir 'explorer.exe') -ArgumentList $launchArguments
        $view = Wait-TestValue {
            if ($showProbe) { [Windows.Forms.Application]::DoEvents() }
            $candidate = Find-TestWindow $shell $control
            if (!$candidate) { return }
            if (!$showProbe -or $showProbe.Find([IntPtr]$candidate.HWND)) { return $candidate }
        } 'The test Explorer window did not appear.'
        if ($showProbe) { $showTick = $showProbe.Find([IntPtr]$view.HWND) }
    } finally {
        if ($showProbe) { $showProbe.Dispose(); $showProbe = $null }
    }
    if ($MeasureViewDelivery) { $folderBrowser = [ExplorerFolderView]::Open($view) }
    $window = [IntPtr]$view.HWND
    [uint32]$owner = 0
    [void][ExplorerViewOwner]::GetWindowThreadProcessId($window, [ref]$owner)
    if (!$owner -or $owner -in $openProcesses) { throw 'The test view was not isolated.' }
    $explorer = Get-Process -Id $owner
    if ($LabSearchDll) {
        if ($explorer.Path -ne (Join-Path $env:windir 'explorer.exe')) {
            throw 'The test view does not belong to Windows Explorer.'
        }
        $labDirectory = Join-Path $root 'lab'
        [void][IO.Directory]::CreateDirectory($labDirectory)
        $labPath = Join-Path $labDirectory 'stdio_shell_lab.dll'
        [IO.File]::Copy((Resolve-Path -LiteralPath $LabSearchDll).ProviderPath, $labPath)
        $shellImage = $explorer.Modules | Where-Object ModuleName -eq shell32.dll
        $notifyOffset = 0x2ABA7C
        $timerOffset = 0x180EB4
        $notifyCall = [IntPtr]::Add($shellImage.BaseAddress, $notifyOffset)
        $timerCall = [IntPtr]::Add($shellImage.BaseAddress, $timerOffset)
        $originalNotify = [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $notifyCall, 5))
        $originalTimer = [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $timerCall, 7))
        if ($CheckSearchCrashGuard) {
            [void][IO.Directory]::CreateDirectory($guardDirectory)
            $activationMarker = Join-Path $guardDirectory "active-$owner.guard"
        }
        $install = Invoke-SearchInstall $window $owner
        $labReady = $install -eq 0
        if ($CheckSearchCompatibilityFallback) {
            if ($install -ne 1306) { throw "Expected ERROR_REVISION_MISMATCH, received $install." }
            if ([BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $notifyCall, 5)) -ne $originalNotify -or
                [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $timerCall, 7)) -ne $originalTimer) {
                throw 'An unsupported build changed the native search calls.'
            }
        } elseif ($install) {
            throw "The search timer experiment refused to install, Win32 error $install."
        }
        if ($ActivateOnWindowShow) {
            $activationTick = [Diagnostics.Stopwatch]::GetTimestamp()
            $ticksPerMs = [Diagnostics.Stopwatch]::Frequency / 1000
            Write-Information ('New Explorer window: launch to show {0:N2} ms, show to activation {1:N2} ms.' -f
                (($showTick - $launchTick) / $ticksPerMs), (($activationTick - $showTick) / $ticksPerMs)) -InformationAction Continue
        }
    }
    $patcher = $explorer.Modules | Where-Object ModuleName -eq ExplorerPatcher.amd64.dll
    $directoryCount = $FileCount
    $data = [byte[]]@()
    for ($i = 0; $i -lt $FileCount; $i++) {
        [IO.File]::WriteAllBytes((Join-Path $target ('fixture-{0:d5}.bin' -f $i)), $data)
    }
    if (($labReady -and !$CheckSearchFallback) -or $CheckSearchCompatibilityFallback) {
        $extraPaths = @(
            (Join-Path $target $unicodeName)
            (Join-Path $target ($originalName + '.bak'))
            (Join-Path $target ($unicodeName + '.bak'))
        )
        foreach ($path in $extraPaths) { [IO.File]::WriteAllBytes($path, $data) }
        $directoryCount += $extraPaths.Count
    }
    if ($CheckIndexDirectoryFallback) {
        $junction = Join-Path $target 'junction'
        New-Item -ItemType Junction -Path $junction -Target $control | Out-Null
        $nested = Join-Path $target 'fallback-descendant'
        [void][IO.Directory]::CreateDirectory($nested)
        $nestedFiles = @((Join-Path $nested $originalName), (Join-Path $nested $unicodeName))
        foreach ($path in $nestedFiles) { [IO.File]::WriteAllBytes($path, $data) }
        $directoryCount += 2
        $expectedCount = 2
    }
    if ($CheckIndexNested) {
        $nested = Join-Path $target 'nested'
        $deep = Join-Path $nested 'deep'
        $unrelated = Join-Path $target 'unrelated'
        [void][IO.Directory]::CreateDirectory($deep)
        [void][IO.Directory]::CreateDirectory($unrelated)
        $nestedFiles = @(
            (Join-Path $deep $originalName)
            (Join-Path $deep $unicodeName)
            (Join-Path $unrelated ($originalName + '.bak'))
        )
        foreach ($path in $nestedFiles) { [IO.File]::WriteAllBytes($path, $data) }
        for ($i = 0; $i -lt $FileCount; $i++) {
            [IO.File]::WriteAllBytes((Join-Path $unrelated ('unrelated-{0:d5}.bin' -f $i)), $data)
        }
        $directoryCount += 2
        $expectedCount = 2
    }
    if ($CheckSearchFallback) {
        [void][ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 16, 'stdio.lab.search-mode')
        $controls = @(
            'fixture-00000'
            'System.FileName:="fixture-00000.bin'
            'System.FileName:="fixture-00000.*"'
            'System.FileName:="fixture-00000.bin" AND System.Size:>=0'
        )
        for ($round = 1; $round -le $Rounds; $round++) {
            foreach ($searchText in $controls) {
                [void](Wait-TestValue { !$view.Busy -and $view.Document.Folder.Self.Path -eq $control })
                $searchValue = Open-SearchBox
                $before = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 18, 'stdio.lab.search-hits')
                $searchValue.SetValue($searchText)
                Start-Sleep -Milliseconds 750
                $hits = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 18, 'stdio.lab.search-hits') - $before
                if ($hits) { throw "The search timer changed for unsupported input: $searchText." }
                [pscustomobject]@{
                    Round = $round
                    SearchQuery = $searchText
                    SearchTimerMode = 'Fallback'
                    SearchTimerAdjustments = $hits
                }
                $view.Navigate2($control)
            }
        }
        return
    }
    $primerUsed = $false
    for ($round = 1; $round -le $Rounds; $round++) {
        [void](Wait-TestValue {
            !$view.Busy -and $view.Document.Folder.Self.Path -eq $control
        } "Explorer did not return to the control folder before round $round.")
        if ($CheckSearchReactivation -and $round -gt 1) {
            Restore-NativeSearchTimer
            $install = Invoke-SearchInstall $window $owner
            if ($install) { throw "The search timer could not reactivate in round $round, Win32 error $install." }
        }
        if ($CheckIndexRename -and $round -gt 1) {
            $from = if ($round % 2) { $renamedName } else { $originalName }
            $to = if ($round % 2) { $originalName } else { $renamedName }
            [IO.File]::Move((Join-Path $target $from), (Join-Path $target $to))
        }
        if ($Search) { $searchValue = Open-SearchBox }
        if ($CompareSearchIndex -and !$indexReady) {
            $explorer.Refresh()
            $searchImage = $explorer.Modules | Where-Object ModuleName -eq Windows.Storage.Search.dll
            if (!$searchImage) {
                $primerUsed = $true
                $searchValue.SetValue(('System.FileName:="{0}"' -f $originalName))
                $searchImage = Wait-TestValue {
                    if (!([string]$view.LocationName).Contains($originalName)) { return }
                    $explorer.Refresh()
                    $explorer.Modules | Where-Object ModuleName -eq Windows.Storage.Search.dll
                } 'The stock search did not initialize the search module.'
                $searchValue = Open-SearchBox
            }
            $indexCall = [IntPtr]::Add($searchImage.BaseAddress, 0x19e8f)
            $originalIndexCall = [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $indexCall, 5))
            $install = [ExplorerProcessProbe]::LabCommandWithPath($window, $owner, $labPath, 30,
                $target, 'stdio.lab.index-install')
            if ($install) { throw "The search index refused to install, Win32 error $install." }
            $indexReady = $true
        }
        $searchText = $locationNeedle = 'fixture-00000'
        $expectedItem = $firstItem
        if ($CheckSearchCompatibilityFallback) {
            $locationNeedle = $originalName
            $searchText = 'System.FileName:="{0}"' -f $originalName
        }
        if ($labReady) {
            $pair = [int][Math]::Floor(($round - 1) / 2)
            $locationNeedle = if ($pair % 2) { $unicodeName } else { $originalName }
            $expectedItem = New-Condition ([Windows.Automation.AutomationElement]::NameProperty) $locationNeedle
            $searchText = 'System.FileName:="{0}"' -f $locationNeedle
            $active = [bool](($pair % 4 -in 1,2) -xor ($round % 2 -eq 0))
            if ($CompareSearchIndex) {
                $block = [int][Math]::Floor(($round - 1) / 4)
                $mode = (($round - 1) % 4) -bxor ($block % 4)
                $locationNeedle = if ($block % 2) { $unicodeName } else { $originalName }
                if ($CheckIndexRename) {
                    $locationNeedle = if ($round % 2) { $originalName } else { $renamedName }
                }
                $expectedItem = New-Condition ([Windows.Automation.AutomationElement]::NameProperty) $locationNeedle
                $searchText = 'System.FileName:="{0}"' -f $locationNeedle
                $active = [bool]($mode -band 1)
                $indexActive = $CompareShortTimer -or [bool]($mode -band 2)
                $indexCommand = if ($indexActive) { 31 } else { 32 }
                [void][ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, $indexCommand, 'stdio.lab.index-mode')
                $indexBefore = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 33, 'stdio.lab.index-hits')
                if ($CheckIndexDirectoryFallback) {
                    $attemptsBefore = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 81,
                        'stdio.lab.index-scope-attempts')
                    $skippedBefore = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 82,
                        'stdio.lab.index-scope-skipped')
                }
            }
            $command = if ($CompareFastClosure) {
                if ($active) { 49 } else { 69 }
            } elseif ($CompareShortTimer) {
                if ($active -and $CompareAdaptiveTimer) { 49 } elseif ($active) { 29 } else { 16 }
            } elseif ($active) { 16 } else { 17 }
            [void][ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, $command, 'stdio.lab.search-mode')
            $hitsBefore = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 18, 'stdio.lab.search-hits')
        }
        $explorer.Refresh()
        $cpuStart = $explorer.TotalProcessorTime.TotalMilliseconds
        $ioStart = [ExplorerViewOwner]::ReadIo($explorer.Handle)
        $editGap = $null
        if ($CheckAdaptiveCompletion) {
            $typing = [Diagnostics.Stopwatch]::StartNew()
            $searchValue.SetValue($searchText.Substring(0, $searchText.Length - 1))
            Start-Sleep -Milliseconds $CompletionDelayMs
            $searchValue = (Wait-TestValue {
                [Windows.Automation.AutomationElement]::FromHandle($window).FindFirst($scope, $searchEdit)
            }).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
            $editGap = [Math]::Round($typing.Elapsed.TotalMilliseconds, 2)
        } elseif ($CheckSearchReplacement) {
            $earlierName = if ($locationNeedle -eq $originalName) { $unicodeName } else { $originalName }
            $earlierItem = New-Condition ([Windows.Automation.AutomationElement]::NameProperty) $earlierName
            $earlierText = 'System.FileName:="{0}"' -f $earlierName
            if ($CompleteEarlierSearch) {
                $searchValue.SetValue($earlierText.Substring(0, $earlierText.Length - 1))
                Start-Sleep -Milliseconds $CompletionDelayMs
                $searchValue = (Wait-TestValue {
                    [Windows.Automation.AutomationElement]::FromHandle($window).FindFirst($scope, $searchEdit)
                }).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
            }
            if ($CheckIndexCancellation) {
                $cancellationsBefore = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 53,
                    'stdio.lab.index-cancellations')
                [void][ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 51, 'stdio.lab.index-pause')
            }
            $typing = [Diagnostics.Stopwatch]::StartNew()
            $searchValue.SetValue($earlierText)
            if ($CheckIndexCancellation) {
                [void](Wait-TestValue {
                    [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 52, 'stdio.lab.index-paused')
                } 'The earlier indexed query did not reach its cancellation checkpoint.')
            } else {
                Start-Sleep -Milliseconds 25
            }
            $searchValue = (Wait-TestValue {
                [Windows.Automation.AutomationElement]::FromHandle($window).FindFirst($scope, $searchEdit)
            }).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
            $editGap = [Math]::Round($typing.Elapsed.TotalMilliseconds, 2)
        }
        if ($prepareSearchFocus) {
            $focus = [Diagnostics.Stopwatch]::StartNew()
            [void][ExplorerViewOwner]::SetForegroundWindow($window)
            $searchBox = [Windows.Automation.AutomationElement]::FromHandle($window).FindFirst($scope, $searchEdit)
            if (!$searchBox -or $view.Document.Folder.Self.Path -ne $target) {
                throw 'The search input fixture is no longer open.'
            }
            $searchBox.SetFocus()
            [void](Wait-TestValue {
                [ExplorerViewOwner]::GetForegroundWindow() -eq $window -and $searchBox.Current.HasKeyboardFocus
            } 'The search input fixture did not receive focus.')
            $focusMs = $focus.Elapsed.TotalMilliseconds
        }
        if ($MeasureSearchStartup) {
            $resetCommand = if ($MeasureTimerDelivery) { 76 } else { 70 }
            $reset = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, $resetCommand,
                'stdio.lab.search-startup-reset')
            if ($reset) { throw "Could not start the search startup measurement, Win32 error $reset." }
        }
        if ($prepareSearchFocus -and !$searchBox.Current.HasKeyboardFocus) {
            throw 'The search box lost keyboard focus.'
        }
        if ($MeasureSearchStartup) { $utcBefore = [Diagnostics.Stopwatch]::GetTimestamp() }
        $navigationStart = [DateTime]::UtcNow
        if ($MeasureSearchStartup) { $utcAfter = [Diagnostics.Stopwatch]::GetTimestamp() }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $inputTick = [Diagnostics.Stopwatch]::GetTimestamp()
        if ($KeyboardSearchInput) {
            [ExplorerViewOwner]::TypeSearchQuery($window, $searchText)
        } elseif ($Search) {
            $searchValue.SetValue($searchText)
        } else {
            $view.Navigate2($target)
        }
        if ($MeasureSearchStartup) { $inputReturned = [Diagnostics.Stopwatch]::GetTimestamp() }
        $sample = @{ First = $null; View = $null; ViewProbe = $null; UiProbe = $null }
        $total = Wait-TestValue {
            if (!$Search -and $view.Document.Folder.Self.Path -ne $target) { return }
            if ($Search -and !([string]$view.LocationName).Contains($locationNeedle)) { return }
            if ($MeasureViewDelivery -and $null -eq $sample.View) {
                $probeStart = $clock.Elapsed.TotalMilliseconds
                if ([ExplorerFolderView]::ReadItemCount($folderBrowser) -eq $expectedCount) {
                    $sample.View = $clock.Elapsed.TotalMilliseconds
                    $sample.ViewProbe = $sample.View - $probeStart
                }
            }
            if ($MeasureViewDelivery) { $probeStart = $clock.Elapsed.TotalMilliseconds }
            $ui = [Windows.Automation.AutomationElement]::FromHandle($window)
            try {
                $list = $ui.FindFirst($scope, $listPane)
                if ($null -eq $sample.First -and $list -and $list.FindFirst($scope, $expectedItem)) {
                    $sample.First = $clock.Elapsed.TotalMilliseconds
                    if ($MeasureViewDelivery) { $sample.UiProbe = $sample.First - $probeStart }
                }
                if ($null -eq $sample.First -or ($MeasureViewDelivery -and $null -eq $sample.View)) { return }
                $group = $ui.FindFirst($scope, $statusGroup)
                $value = if ($group) { $group.FindFirst($scope, $statusValue) }
                if ($value -and ($value.Current.Name -replace '[^0-9]', '') -eq [string]$expectedCount) {
                    return $clock.Elapsed.TotalMilliseconds
                }
                if ($Search -and !$value -and $view.Document.Folder.Items().Count -eq $expectedCount) {
                    return $clock.Elapsed.TotalMilliseconds
                }
            } catch [Windows.Automation.ElementNotAvailableException] {
                # Navigation can replace the active view during this sample.
            }
        } "Explorer did not display the expected result for round $round, query '$searchText'."
        $explorer.Refresh()
        $ioEnd = [ExplorerViewOwner]::ReadIo($explorer.Handle)
        $cpuElapsed = $explorer.TotalProcessorTime.TotalMilliseconds - $cpuStart
        if ($CheckSearchReplacement) {
            Start-Sleep -Milliseconds 600
            $currentList = [Windows.Automation.AutomationElement]::FromHandle($window).FindFirst($scope, $listPane)
            $lastLocation = [string]$view.LocationName
            $hasFinal = [bool]($currentList -and $currentList.FindFirst($scope, $expectedItem))
            $hasEarlier = [bool]($currentList -and $currentList.FindFirst($scope, $earlierItem))
            if (!$hasFinal -or $hasEarlier -or !$lastLocation.Contains($locationNeedle)) {
                throw (("Explorer did not retain the final search in round {0}: '{1}', expected '{2}', " +
                        "final result present={3}, earlier result present={4}.") -f
                       $round, $lastLocation, $locationNeedle, $hasFinal, $hasEarlier)
            }
        }
        $result = [pscustomobject]@{
            Round = $round
            ExplorerPID = $owner
            NavigationStartUtc = $navigationStart.ToString('o')
            ExplorerPatcher = $(if ($patcher) { $patcher.FileVersionInfo.FileVersion })
            Files = $FileCount
            Operation = $(if ($Search) { 'Search' } else { 'Navigation' })
            FirstItemMs = [Math]::Round($sample.First, 2)
            FullCountMs = [Math]::Round($total, 2)
            ProcessCpuMs = [Math]::Round($cpuElapsed, 2)
            PeakWorkingSetBytes = $explorer.PeakWorkingSet64
            PrivateBytes = $explorer.PrivateMemorySize64
            ProcessReads = $ioEnd.Reads - $ioStart.Reads
            ProcessWrites = $ioEnd.Writes - $ioStart.Writes
            ProcessOtherIo = $ioEnd.Other - $ioStart.Other
            ProcessReadBytes = $ioEnd.ReadBytes - $ioStart.ReadBytes
        }
        if ($labReady) {
            $hits = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 18, 'stdio.lab.search-hits') -
                    $hitsBefore
            $timerActive = $active -or $CompareShortTimer
            if ((!$CheckSearchReplacement -and $hits -ne [int]$timerActive) -or
                ($CheckSearchReplacement -and (($timerActive -and $hits -notin 1,2) -or
                    (!$timerActive -and $hits)))) {
                throw "Unexpected number of search timer adjustments: $hits."
            }
            $result | Add-Member -NotePropertyMembers @{
                SearchTimerMode = $(if ($CompareFastClosure) {
                    if ($active) { 'FastClosure' } else { 'PriorAdaptive' }
                } elseif ($CompareShortTimer) {
                    if ($active -and $CompareAdaptiveTimer) { 'Adaptive' }
                    elseif ($active) { '10ms' } else { '100ms' }
                } elseif ($active) { 'Adjusted' } else { 'PassThrough' })
                SearchTimerAdjustments = $hits
                SearchQuery = $searchText
                EarlierQueryGapMs = $editGap
            }
            if ($CompareAdaptiveTimer) {
                $delay = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 50, 'stdio.lab.search-delay')
                if ($delay -notin 10,50,100 -or (!$CompareFastClosure -and !$active -and $delay -ne 100)) {
                    throw "Unexpected negotiated search timer delay: $delay."
                }
                $result | Add-Member -NotePropertyName TimerLastDelayMs -NotePropertyValue $delay
            }
        }
        if ($indexReady) {
            $indexHits = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 33, 'stdio.lab.index-hits') - $indexBefore
            $indexStatus = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 35, 'stdio.lab.index-status')
            $lookupUs = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 36, 'stdio.lab.index-lookup-us')
            $expectIndex = $indexActive -and !$CheckIndexDirectoryFallback
            if ((!$expectIndex -and $indexHits) -or ($expectIndex -and !$indexHits) -or
                ($expectIndex -and $CheckIndexNested -and $indexHits -ne 3) -or
                ($indexActive -and $CheckIndexDirectoryFallback -and $indexStatus -ne 2147942450)) {
                throw ('Unexpected stdio index hits ({0}); last lookup returned 0x{1:X8}.' -f $indexHits, $indexStatus)
            }
            if ($CheckIndexDirectoryFallback) {
                $attempts = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 81,
                    'stdio.lab.index-scope-attempts') - $attemptsBefore
                $skipped = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 82,
                    'stdio.lab.index-scope-skipped') - $skippedBefore
                if (($indexActive -and ($attempts -ne 1 -or !$skipped)) -or
                    (!$indexActive -and ($attempts -or $skipped))) {
                    throw "Unexpected fallback attempts $attempts and skips $skipped."
                }
                $retained = Wait-TestValue {
                    $value = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 91,
                        'stdio.lab.index-scope-retained')
                    if ($value -le 1) { 1 + $value }
                } 'Could not inspect the fallback scope.'
                if ($retained -ne 1) { throw 'The fallback scope retained its directory watch.' }
                $result | Add-Member -NotePropertyMembers @{
                    IndexAttempts = $attempts
                    IndexUnavailableSkips = $skipped
                }
            }
            if ($CheckIndexCancellation) {
                $cancelled = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 53,
                    'stdio.lab.index-cancellations') - $cancellationsBefore
                if ($cancelled -ne 1) { throw "Expected one cancelled indexed query, observed $cancelled." }
                $result | Add-Member -NotePropertyName IndexCancellations -NotePropertyValue $cancelled
            }
            $result | Add-Member -NotePropertyMembers @{
                IndexEnabled = $indexActive
                IndexHits = $indexHits
                IndexLookupMs = $(if ($indexActive) { $lookupUs / 1000 })
                IndexReadyToFirstItemMs = $null
            }
            if ($CompareSearchIndex -and $indexHits -eq 1 -and !$CheckSearchReplacement) {
                $ready = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 54, 'stdio.lab.index-ready-tick')
                $readyMs = ($ready - $inputTick) * 1000 / [double][Diagnostics.Stopwatch]::Frequency
                if ($readyMs -lt 0 -or $readyMs -gt $sample.First) {
                    throw "Unexpected index ready time: $readyMs ms."
                }
                $result.IndexReadyToFirstItemMs = [Math]::Round($sample.First - $readyMs, 2)
                if ($MeasureIndexConsumption) {
                    $next = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 55,
                        'stdio.lab.index-first-next-tick')
                    $nextMs = ($next - $inputTick) * 1000 / [double][Diagnostics.Stopwatch]::Frequency
                    if ($next -lt $ready -or $nextMs -gt $sample.First) {
                        throw "Unexpected first indexed item delivery time: $nextMs ms."
                    }
                    $readyToNext = [Math]::Round($nextMs - $readyMs, 2)
                    $nextToItem = [Math]::Round($sample.First - $nextMs, 2)
                    if ($MeasureViewDelivery) {
                        if ($sample.View -lt $nextMs) {
                            throw 'The active view reported its item count before the indexed item was delivered.'
                        }
                        $nextToView = [Math]::Round($sample.View - $nextMs, 2)
                    }
                }
            }
            if ($MeasureViewDelivery) {
                $result | Add-Member -NotePropertyMembers @{
                    ViewItemCountMs = [Math]::Round($sample.View, 2)
                    ViewCountProbeMs = [Math]::Round($sample.ViewProbe, 2)
                    UiItemProbeMs = [Math]::Round($sample.UiProbe, 2)
                    IndexFirstNextToViewCountMs = $(if ($indexHits -eq 1) { $nextToView })
                }
            }
            if ($MeasureIndexConsumption) {
                $result | Add-Member -NotePropertyMembers @{
                    IndexReadyToFirstNextMs = $(if ($indexHits -eq 1) { $readyToNext })
                    IndexFirstNextToFirstItemMs = $(if ($indexHits -eq 1) { $nextToItem })
                }
            }
            if ($MeasureSearchStartup) {
                if ($indexHits -ne 1) { throw 'Search startup timing requires one indexed enumerator.' }
                $notify, $timer, $enumEnter, $enumExit = @(71..74 | ForEach-Object {
                    [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, $_, 'stdio.lab.search-startup-tick')
                })
                if ($notify -lt $inputTick -or $timer -lt $notify -or $enumEnter -lt $timer -or
                    $enumExit -lt $enumEnter -or $ready -lt $enumExit) {
                    throw "The search startup markers are missing or out of order in round $round."
                }
                $msPerTick = 1000 / [double][Diagnostics.Stopwatch]::Frequency
                if ($MeasureTimerDelivery) {
                    $retrieved = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 75,
                        'stdio.lab.search-startup-tick')
                    if ($retrieved -lt $timer -or $retrieved -gt $enumEnter) {
                        throw "The search timer retrieval marker is missing or out of order in round $round."
                    }
                    $result | Add-Member -NotePropertyMembers @{
                        SearchTimerRetrievedQpc = $retrieved
                        SearchTimerToRetrievalMs = [Math]::Round(($retrieved - $timer) * $msPerTick, 2)
                        SearchRetrievalToEnumMs = [Math]::Round(($enumEnter - $retrieved) * $msPerTick, 2)
                    }
                }
                $result | Add-Member -NotePropertyMembers @{
                    SearchQpcFrequency = [Diagnostics.Stopwatch]::Frequency
                    SearchUtcAnchorQpc = $utcBefore + [long][Math]::Floor(($utcAfter - $utcBefore) / 2)
                    SearchUtcAnchorSpanTicks = $utcAfter - $utcBefore
                    SearchInputQpc = $inputTick
                    SearchNotifyQpc = $notify
                    SearchTimerArmedQpc = $timer
                    SearchEnumEnterQpc = $enumEnter
                    SearchEnumExitQpc = $enumExit
                    SearchCandidatesReadyQpc = $ready
                    SearchFirstNextQpc = $next
                    SearchInputMethod = $(if ($KeyboardSearchInput) { 'Keyboard' } else { 'SetValue' })
                    SearchFocusMs = $(if ($prepareSearchFocus) { [Math]::Round($focusMs, 2) })
                    SearchPrimerUsed = $primerUsed
                    SearchInputCallMs = [Math]::Round(($inputReturned - $inputTick) * $msPerTick, 2)
                    SearchInputToNotifyMs = [Math]::Round(($notify - $inputTick) * $msPerTick, 2)
                    SearchNotifyToTimerMs = [Math]::Round(($timer - $notify) * $msPerTick, 2)
                    SearchTimerToEnumMs = [Math]::Round(($enumEnter - $timer) * $msPerTick, 2)
                    SearchStockEnumMs = [Math]::Round(($enumExit - $enumEnter) * $msPerTick, 2)
                    SearchEnumToReadyMs = [Math]::Round(($ready - $enumExit) * $msPerTick, 2)
                }
            }
        }
        if ($SearchRename) {
            $originalPath = Join-Path $target $originalName
            $renamedPath = Join-Path $target $renamedName
            if ($RenameMethod -eq 'Shell') {
                $renameItem = $shell.NameSpace($target).ParseName($originalName)
                if (!$renameItem) { throw 'The Shell could not resolve the rename fixture.' }
            }
            $renameStart = [DateTime]::UtcNow
            $renameClock = [Diagnostics.Stopwatch]::StartNew()
            if ($RenameMethod -eq 'Shell') { $renameItem.Name = $renamedName }
            else { [IO.File]::Move($originalPath, $renamedPath) }
            if (![IO.File]::Exists($renamedPath) -or [IO.File]::Exists($originalPath)) {
                throw 'The rename did not produce the expected fixture.'
            }
            $updatedMs = $null
            do {
                $visible = Read-RenameResult
                if ($visible -and $visible.Renamed -and !$visible.Original) {
                    $updatedMs = $renameClock.Elapsed.TotalMilliseconds
                    break
                }
                Start-Sleep -Milliseconds 10
            } while ($renameClock.ElapsedMilliseconds -lt 3000)
            $renameClock.Stop()
            $view.Navigate2($control)
            [void](Wait-TestValue { !$view.Busy -and $view.Document.Folder.Self.Path -eq $control })
            $searchValue = Open-SearchBox
            $requeryStart = [DateTime]::UtcNow
            $requeryClock = [Diagnostics.Stopwatch]::StartNew()
            $searchValue.SetValue('fixture-00000')
            $requeryMs = Wait-TestValue {
                if ($view.LocationName -notlike '*fixture-00000*') { return }
                $state = Read-RenameResult
                if ($state -and $state.Renamed -and !$state.Original) {
                    $requeryClock.Elapsed.TotalMilliseconds
                }
            }
            $result | Add-Member -NotePropertyMembers @{
                RenameMethod = $RenameMethod
                RenameStartUtc = $renameStart.ToString('o')
                RenameObservedMs = $(if ($null -ne $updatedMs) { [Math]::Round($updatedMs, 2) })
                RenameObservationMs = [Math]::Round($renameClock.Elapsed.TotalMilliseconds, 2)
                OldNameAtLastSample = $(if ($visible) { $visible.Original })
                NewNameAtLastSample = $(if ($visible) { $visible.Renamed })
                RequeryStartUtc = $requeryStart.ToString('o')
                RequeryObservedMs = [Math]::Round($requeryMs, 2)
            }
        }
        $view.Navigate2($control)
        if ($SearchRename) {
            [void](Wait-TestValue { !$view.Busy -and $view.Document.Folder.Self.Path -eq $control })
            [IO.File]::Move($renamedPath, $originalPath)
        }
        $result
    }
    if ($CheckSearchProcessExit) {
        [void](Wait-TestValue { !$view.Busy -and $view.Document.Folder.Self.Path -eq $control })
        if ($CheckSearchCrashGuard) {
            $peerDirectory = Join-Path $root 'activation-peer'
            [void][IO.Directory]::CreateDirectory($peerDirectory)
            $existing = @(Get-Process explorer | Select-Object -ExpandProperty Id)
            Start-Process (Join-Path $env:windir 'explorer.exe') -ArgumentList "/separate,`"$peerDirectory`""
            $peer = Wait-TestValue { Find-TestWindow $shell $peerDirectory } 'The second Explorer did not open.'
            $peerWindow = [IntPtr]$peer.HWND
            [uint32]$peerOwner = 0
            [void][ExplorerViewOwner]::GetWindowThreadProcessId($peerWindow, [ref]$peerOwner)
            if (!$peerOwner -or $peerOwner -in $existing) { throw 'The second window was not isolated.' }
            try {
                $peerProcess = Get-Process -Id $peerOwner
                $peerShell = $peerProcess.Modules | Where-Object ModuleName -eq shell32.dll
                $peerNotify = [IntPtr]::Add($peerShell.BaseAddress, $notifyOffset)
                $peerTimer = [IntPtr]::Add($peerShell.BaseAddress, $timerOffset)
                $peerMarker = Join-Path $guardDirectory "active-$peerOwner.guard"
                $peerStatus = Invoke-SearchInstall $peerWindow $peerOwner
                if ($peerStatus -or ![IO.File]::Exists($peerMarker)) {
                    throw "A healthy active process prevented a second activation (error $peerStatus)."
                }
                $peer.Quit()
                $peer = $null
                [void](Wait-TestValue {
                    [uint32]$remainingOwner = 0
                    [void][ExplorerViewOwner]::GetWindowThreadProcessId($peerWindow, [ref]$remainingOwner)
                    $remainingOwner -ne $peerOwner -and ![IO.File]::Exists($peerMarker)
                } 'Closing Explorer normally left an activation marker.')
                if (![IO.File]::Exists($activationMarker)) {
                    throw 'Closing the second window did not preserve the first activation.'
                }
                if (!$peerProcess.HasExited) {
                    try {
                        $restoredNotify = [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($peerOwner, $peerNotify, 5))
                        $restoredTimer = [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($peerOwner, $peerTimer, 7))
                        if ($restoredNotify -ne $originalNotify -or $restoredTimer -ne $originalTimer) {
                            throw 'Closing the second window did not restore the native search instructions.'
                        }
                    } catch {
                        if (!$peerProcess.HasExited) { throw }
                    }
                }
                Write-Information 'Normal window close restored the second activation.' -InformationAction Continue
            } finally {
                if ($peer) { $peer.Quit() }
                [IO.Directory]::Delete($peerDirectory)
            }
        }
        $searchValue = Open-SearchBox
        $baseline = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 18, 'stdio.lab.search-hits')
        [void][ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 16, 'stdio.lab.search-mode')
        $searchValue.SetValue(('System.FileName:="{0}"' -f $originalName))
        $hits = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 18, 'stdio.lab.search-hits') - $baseline
        if ($hits -ne 1 -or
            [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $notifyCall, 5)) -eq $originalNotify -or
            [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $timerCall, 7)) -eq $originalTimer) {
            throw 'The experimental timer was not active before process termination.'
        }

        [uint32]$currentOwner = 0
        [uint32]$desktopOwner = 0
        [void][ExplorerViewOwner]::GetWindowThreadProcessId($window, [ref]$currentOwner)
        [void][ExplorerViewOwner]::GetWindowThreadProcessId([ExplorerViewOwner]::GetShellWindow(), [ref]$desktopOwner)
        if (!$desktopOwner -or $desktopOwner -eq $owner -or $currentOwner -ne $owner -or
            $owner -in $openProcesses -or $explorer.HasExited) {
            throw 'The original isolated Explorer is no longer the test window owner.'
        }
        foreach ($candidate in $shell.Windows()) {
            $candidateWindow = [IntPtr]$candidate.HWND
            [uint32]$candidateOwner = 0
            [void][ExplorerViewOwner]::GetWindowThreadProcessId($candidateWindow, [ref]$candidateOwner)
            if ($candidateOwner -eq $owner -and $candidateWindow -ne $window) {
                throw 'The isolated Explorer now owns another window. Termination was skipped.'
            }
        }
        $explorer.Kill()
        if (!$explorer.WaitForExit(5000)) { throw 'The isolated Explorer did not exit.' }
        $labReady = $false
        $view = $null
        if ($CheckSearchCrashGuard -and ![IO.File]::Exists($activationMarker)) {
            throw 'Process termination did not leave its crash marker.'
        }

        $restartClock = [Diagnostics.Stopwatch]::StartNew()
        $existing = @(Get-Process explorer | Select-Object -ExpandProperty Id)
        Start-Process (Join-Path $env:windir 'explorer.exe') -ArgumentList "/separate,`"$control`""
        $view = Wait-TestValue { Find-TestWindow $shell $control } 'The Explorer restart did not open the fixture.'
        $window = [IntPtr]$view.HWND
        [uint32]$newOwner = 0
        [void][ExplorerViewOwner]::GetWindowThreadProcessId($window, [ref]$newOwner)
        if (!$newOwner -or $newOwner -in $existing -or $newOwner -eq $owner) {
            throw 'The restarted fixture window did not get a fresh isolated Explorer.'
        }
        $restarted = Get-Process -Id $newOwner
        $shellImage = $restarted.Modules | Where-Object ModuleName -eq shell32.dll
        if (!$shellImage -or ($restarted.Modules | Where-Object ModuleName -eq 'stdio_shell_lab.dll')) {
            throw 'Unexpected search modules in the restarted Explorer.'
        }
        $newNotifyCall = [IntPtr]::Add($shellImage.BaseAddress, $notifyOffset)
        $newTimerCall = [IntPtr]::Add($shellImage.BaseAddress, $timerOffset)
        if ($CheckSearchCrashGuard) {
            $retry = Invoke-SearchInstall $window $newOwner
            if ($retry -ne 995) { throw "Expected ERROR_OPERATION_ABORTED after the crash, received $retry." }
            if ([IO.File]::Exists((Join-Path $guardDirectory "active-$newOwner.guard"))) {
                throw 'An activation blocked by a crash left a new marker.'
            }
        }
        if ([BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($newOwner, $newNotifyCall, 5)) -ne $originalNotify -or
            [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($newOwner, $newTimerCall, 7)) -ne $originalTimer) {
            throw 'The restarted Explorer did not have the original search code.'
        }
        $searchValue = Open-SearchBox
        $searchValue.SetValue(('System.FileName:="{0}"' -f $originalName))
        [void](Wait-TestValue {
            if (!$view.LocationName.Contains($originalName)) { return }
            $results = $view.Document.Folder.Items()
            $match = if ($results.Count -eq 1) { $results.Item(0) }
            $match -and $match.Path -eq (Join-Path $target $originalName)
        } 'Native exact search did not return the expected result after restart.')
        Write-Information ("Search process-exit check passed: restarted Explorer returned the native result in {0:N2} ms." -f
                           $restartClock.Elapsed.TotalMilliseconds) -InformationAction Continue
    }
} finally {
    $labCleanupError = $null
    if ($labReady) {
        try {
            if ($indexReady) {
                $removed = [ExplorerProcessProbe]::LabCommand($window, $owner, $labPath, 34, 'stdio.lab.index-remove')
                if ($removed) { throw "Could not restore the native search enumerator, Win32 error $removed." }
                if ([BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $indexCall, 5)) -ne
                    $originalIndexCall) { throw 'The native search enumerator was not restored.' }
            }
            Restore-NativeSearchTimer
        } catch {
            $labCleanupError = $_
        }
    }
    if ($folderBrowser -ne [IntPtr]::Zero) { [void][Runtime.InteropServices.Marshal]::Release($folderBrowser) }
    if ($view) { $view.Quit() }
    if ([IO.Directory]::Exists($target)) {
        if ($junction -and [IO.Directory]::Exists($junction)) { [IO.Directory]::Delete($junction) }
        if ($nested) {
            foreach ($path in $nestedFiles) { [IO.File]::Delete($path) }
            if ([IO.Directory]::Exists($unrelated)) {
                for ($i = 0; $i -lt $FileCount; $i++) {
                    [IO.File]::Delete((Join-Path $unrelated ('unrelated-{0:d5}.bin' -f $i)))
                }
            }
            foreach ($directory in @($deep, $nested, $unrelated)) {
                if ($directory -and [IO.Directory]::Exists($directory)) { [IO.Directory]::Delete($directory) }
            }
        }
        foreach ($path in $extraPaths) { [IO.File]::Delete($path) }
        if ($SearchRename -or $CheckIndexRename) { [IO.File]::Delete((Join-Path $target $renamedName)) }
        for ($i = 0; $i -lt $FileCount; $i++) {
            [IO.File]::Delete((Join-Path $target ('fixture-{0:d5}.bin' -f $i)))
        }
        [IO.Directory]::Delete($target)
    }
    if ([IO.Directory]::Exists($control)) { [IO.Directory]::Delete($control) }
    if ($guardDirectory -and [IO.Directory]::Exists($guardDirectory)) {
        try {
            if ($activationMarker) { [IO.File]::Delete($activationMarker) }
            if ($peerMarker) { [IO.File]::Delete($peerMarker) }
            [IO.Directory]::Delete($guardDirectory)
        } catch [IO.IOException] {
            Write-Warning "The test state is still in use: $guardDirectory"
        }
    }
    $labMapped = $false
    if ($labDirectory -and [IO.Directory]::Exists($labDirectory)) {
        try {
            [IO.File]::Delete($labPath)
            [IO.Directory]::Delete($labDirectory)
        } catch [IO.IOException] {
            $labMapped = $true
        } catch [UnauthorizedAccessException] {
            $labMapped = $true
        }
    }
    if (!$labMapped -and [IO.Directory]::Exists($root) -and
        !(Get-ChildItem -LiteralPath $root -Force | Select-Object -First 1)) {
        [IO.Directory]::Delete($root)
    }
    if ($labCleanupError) { throw $labCleanupError }
}
