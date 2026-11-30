param(
    [Parameter(Mandatory = $true)][string]$BuildDirectory,
    [switch]$RequireExplorerPatcher,
    [string]$LabDll,
    [switch]$LabPassThrough,
    [switch]$LabFullWalk,
    [switch]$Junction,
    [switch]$DeniedDirectory,
    [switch]$CheckWalkCancellation,
    [switch]$CheckWalkProgress,
    [switch]$ConcurrentCopy,
    [switch]$LabWalkBudget,
    [switch]$LabAdaptiveWalkBudget,
    [switch]$MeasureConcurrentWindowResponse,
    [ValidateRange(1, 64)][int]$ConcurrentCopyMiB = 32,
    [ValidateRange(7, 120)][int]$ConcurrentTimeoutSeconds = 7,
    [ValidateRange(0, 16)][int]$Depth = 0,
    [ValidateRange(1, 50000)][int]$FileCount = 1
)

# Run with Windows PowerShell -STA on an interactive desktop.
$ErrorActionPreference = 'Stop'
$expectFallback = $Junction -or $DeniedDirectory
if (($LabWalkBudget -and $LabAdaptiveWalkBudget) -or
    (($LabWalkBudget -or $LabAdaptiveWalkBudget -or $MeasureConcurrentWindowResponse) -and !$ConcurrentCopy) -or
    ($ConcurrentCopy -and (!$LabDll -or !$LabFullWalk -or $LabPassThrough -or $expectFallback -or
                          $CheckWalkProgress -or $CheckWalkCancellation))) {
    throw 'Concurrent copy requires the active full walk with an ordinary fixture.'
}
if ($CheckWalkCancellation -and (!$LabDll -or !$LabFullWalk -or $LabPassThrough -or $expectFallback)) {
    throw 'Cancellation requires the active full walk with a regular directory.'
}
if ($CheckWalkProgress -and (!$LabDll -or !$LabFullWalk -or $LabPassThrough -or
    $expectFallback -or $CheckWalkCancellation -or $FileCount -lt 2)) {
    throw 'Progress requires the active full walk with at least two files.'
}
if (($Junction -and $DeniedDirectory) -or
    ($expectFallback -and (!$LabDll -or !$LabFullWalk -or $LabPassThrough))) {
    throw 'Select at most one fallback fixture, with the active full-walk experiment.'
}
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type -Path (Join-Path $PSScriptRoot 'explorer-process-probe.cs')

function Wait-For([scriptblock]$Read, [string]$ErrorMessage, [int]$PollMilliseconds = 50,
                  [int]$TimeoutSeconds = 7) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        $value = & $Read
        if ($value) { return $value }
        Start-Sleep -Milliseconds $PollMilliseconds
    } while ($watch.Elapsed.TotalSeconds -lt $TimeoutSeconds)
    throw $ErrorMessage
}

function Read-ByteCount([string]$Display) {
    if ($Display -match '\((?<exact>[^()]*)\)\s*$') { $Display = $Matches['exact'] }
    return [uint64]($Display -replace '[^0-9]', '')
}

function Test-ContainsFiles([string]$Display, [int]$Expected, [int]$Folders) {
    $numbers = [regex]::Matches($Display, '[0-9]+(?:[ ,\.\u00a0\u202f][0-9]{3})*')
    return $numbers.Count -eq 2 -and
        (Read-ByteCount $numbers[0].Value) -eq $Expected -and
        (Read-ByteCount $numbers[1].Value) -eq $Folders
}

function Find-PropertiesWindow {
    foreach ($element in $desktop.FindAll('Children', $dialogOwner)) {
        try {
            if (([string]$element.Current.Name).Contains($name)) { return $element }
        } catch [Windows.Automation.ElementNotAvailableException] {
            # A window can close between enumeration and the property read.
        }
    }
}

$parent = (Resolve-Path -LiteralPath $BuildDirectory).ProviderPath
$rootPrefix = if ($ConcurrentCopy) { 'stdio-transfer-' } else { 'stdio-host-' }
$root = Join-Path $parent ($rootPrefix + [guid]::NewGuid().ToString('N'))
$name = 'stdio-properties-' + [guid]::NewGuid().ToString('N')
$child = Join-Path $root $name
$outside = Join-Path $root 'junction-target'
$link = Join-Path $child 'junction'
$sentinel = Join-Path $outside 'sentinel.bin'
$denied = Join-Path $child 'denied'
$deniedFile = Join-Path $denied 'excluded.bin'
$originalAcl = $null
$expectedFolders = $Depth + [int][bool]$DeniedDirectory
$fixtureDirectories = [Collections.Generic.List[string]]::new()
$fileDirectory = $child
$expectedBytes = [uint64]16384 * $FileCount
$before = @(Get-Process explorer | Select-Object -ExpandProperty Id)
$desktop = [Windows.Automation.AutomationElement]::RootElement
$shell = New-Object -ComObject Shell.Application
$any = [Windows.Automation.Condition]::TrueCondition
$view = $null
$dialogHandle = [IntPtr]::Zero
$dll = $null
$labDirectory = $null
$copyReady = $false

try {
    [void][IO.Directory]::CreateDirectory($child)
    for ($level = 0; $level -lt $Depth; $level++) {
        $fileDirectory = Join-Path $fileDirectory "level-$level"
        [void][IO.Directory]::CreateDirectory($fileDirectory)
        $fixtureDirectories.Add($fileDirectory)
    }
    $payload = [byte[]]::new(16384)
    for ($i = 0; $i -lt $FileCount; $i++) {
        [IO.File]::WriteAllBytes((Join-Path $fileDirectory "$i.bin"), $payload)
    }
    if ($ConcurrentCopy) {
        $copySource = Join-Path $root 'copy-source'
        $copyTarget = Join-Path $root 'copy-target'
        $copyOutput = Join-Path $copyTarget 'copy-source'
        [void][IO.Directory]::CreateDirectory($copySource)
        [void][IO.Directory]::CreateDirectory($copyTarget)
        $copyBytes = [byte[]]::new($ConcurrentCopyMiB * 1MB)
        [Random]::new(2417).NextBytes($copyBytes)
        $copyNames = @(1..12 | ForEach-Object { "copy-$_.bin" })
        foreach ($filename in $copyNames) {
            [IO.File]::WriteAllBytes((Join-Path $copySource $filename), $copyBytes)
        }
        $copyFileBytes = $copyBytes.Length
        $copyBytes = $null
        $copyHash = (Get-FileHash -LiteralPath (Join-Path $copySource $copyNames[0])).Hash
    }
    if ($Junction) {
        [void][IO.Directory]::CreateDirectory($outside)
        [IO.File]::WriteAllBytes($sentinel, $payload)
        New-Item -ItemType Junction -Path $link -Target $outside | Out-Null
    }
    if ($DeniedDirectory) {
        [void][IO.Directory]::CreateDirectory($denied)
        [IO.File]::WriteAllBytes($deniedFile, $payload)
        $originalAcl = Get-Acl -LiteralPath $denied
        $acl = Get-Acl -LiteralPath $denied
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $identity, 'ListDirectory', 'Deny'))
        Set-Acl -LiteralPath $denied -AclObject $acl
    }
    Start-Process (Join-Path $env:windir 'explorer.exe') -ArgumentList "/separate,`"$root`""
    $view = Wait-For {
        $shell.Windows() | Where-Object { $_.Document.Folder.Self.Path -eq $root } | Select-Object -First 1
    } 'The isolated Explorer window did not open.'
    [uint32]$owner = 0
    [void][ExplorerProcessProbe]::GetWindowThreadProcessId([IntPtr]$view.HWND, [ref]$owner)
    if (!$owner -or $owner -in $before) {
        throw 'The test window belongs to an existing Explorer process.'
    }
    $dialogOwner = New-Object Windows.Automation.PropertyCondition(
        [Windows.Automation.AutomationElement]::ProcessIdProperty, [int]$owner)
    $explorer = Get-Process -Id $owner
    if ($explorer.Path -ne (Join-Path $env:windir 'explorer.exe')) {
        throw 'The test window does not belong to Windows Explorer.'
    }

    $window = [IntPtr]$view.HWND
    if ($LabDll) {
        $source = (Resolve-Path -LiteralPath $LabDll).ProviderPath
        # A window host can outlive its last window. Keep the pinned test image
        # separate from the build output so that it does not block relinking.
        $labDirectory = Join-Path $parent ('stdio-lab-image-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($labDirectory)
        $dll = Join-Path $labDirectory 'stdio_shell_lab.dll'
        [IO.File]::Copy($source, $dll)
        $command = if ($LabFullWalk) { 5 } else { 1 }
        if ($LabPassThrough) { $command++ }
        if ($CheckWalkCancellation -or $ConcurrentCopy) { $command = 8 }
        if ($CheckWalkProgress) { $command = 12 }
        $result = [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, $command, 'stdio.lab.install')
        if ($result) { throw "The Explorer experiment refused to install, Win32 error $result." }
        if ($ConcurrentCopy) {
            $image = $explorer.Modules | Where-Object ModuleName -eq windows.storage.dll
            $nativeCopy = [IntPtr]::Add($image.BaseAddress, 0x34AE60)
            $stockCopy = [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $nativeCopy, 7))
            $result = [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 20, 'stdio.lab.copy-install')
            if ($result) { throw "Copy accounting refused to install, Win32 error $result." }
            $copyReady = $true
            if ($LabWalkBudget -or $LabAdaptiveWalkBudget) {
                $budgetCommand = if ($LabWalkBudget) { 23 } else { 27 }
                [void][ExplorerProcessProbe]::LabCommand($window, $owner, $dll, $budgetCommand, 'stdio.lab.walk-budget')
            }
        }
    }

    $item = $view.Document.Folder.ParseName($name)
    if (!$item) { throw 'The test folder is missing from the Explorer view.' }
    $baselineCpu = $explorer.TotalProcessorTime.TotalMilliseconds
    $invokedTick = [Diagnostics.Stopwatch]::GetTimestamp()
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $item.InvokeVerb('properties')
    $dialog = Wait-For { Find-PropertiesWindow } 'Explorer did not open the properties window.' 10
    $dialogHandle = [IntPtr]$dialog.Current.NativeWindowHandle
    if ($dialog.Current.ProcessId -ne $owner) {
        throw 'Properties ran in a different process from the isolated Explorer window.'
    }
    if ($ConcurrentCopy) {
        [void](Wait-For {
            [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 9, 'stdio.lab.paused') -eq 1
        } 'The full walk did not pause before its first file.')
        $destination = $view.Document.Folder.ParseName('copy-target').GetFolder
        if (!$destination) { throw 'The copy destination is missing from Explorer.' }
        $copyStartTick = [Diagnostics.Stopwatch]::GetTimestamp()
        $destination.CopyHere($copySource)
        [void](Wait-For {
            [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 25, 'stdio.lab.copy-active') -gt 0
        } 'Explorer did not start a native copy in the properties process.' 1)
        if ($MeasureConcurrentWindowResponse) {
            $responseProbe = [ExplorerProcessProbe+WindowResponseProbe]::new($window, $owner)
        }
        [void][ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 10, 'stdio.lab.resumed')
    }

    if ($CheckWalkCancellation) {
        [void](Wait-For {
            [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 9, 'stdio.lab.paused') -eq 1
        } 'The recursive walk did not reach its first entry.')
        $closeClock = [Diagnostics.Stopwatch]::StartNew()
        if (![ExplorerProcessProbe]::PostMessage($dialogHandle, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)) {
            throw 'Could not close the paused properties dialog.'
        }
        [void](Wait-For { !(Find-PropertiesWindow) } 'The dialog did not close before resuming the walk.' 10)
        $closeMs = $closeClock.Elapsed.TotalMilliseconds
        $dialogHandle = [IntPtr]::Zero
        [void][ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 10, 'stdio.lab.resumed')
        [void](Wait-For {
            [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 11, 'stdio.lab.cancelled') -eq 1
        } 'The walk did not report cancellation.' 10)
        $hits = [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 3, 'stdio.lab.hits')
        $fallbacks = [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 7, 'stdio.lab.walk-fallbacks')
        if ($hits -or $fallbacks) { throw 'The cancelled walk committed results or called the stock walk.' }
        [pscustomobject]@{
            ExplorerPID = $owner
            Files = $FileCount
            CloseMilliseconds = [Math]::Round($closeMs, 2)
            Cancelled = 1
            OptimizedRequests = $hits
            WalkFallbacks = $fallbacks
        }
        return
    }

    $partialBytes = $null
    if ($CheckWalkProgress) {
        [void](Wait-For {
            [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 9, 'stdio.lab.paused') -eq 1
        } 'The walk did not pause after publishing progress.')
        $partialBytes = Wait-For {
            foreach ($element in $dialog.FindAll('Descendants', $any)) {
                $current = $element.Current
                if ($current.AutomationId -eq '13064' -and $current.Name -match '[0-9]') {
                    $bytes = Read-ByteCount $current.Name
                    if ($bytes -gt 0 -and $bytes -lt $expectedBytes) { return $bytes }
                }
            }
        } 'The native window did not display a partial result.' 10
        [void][ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 10, 'stdio.lab.resumed')
    }
    $fieldsTimeout = if ($ConcurrentCopy) { $ConcurrentTimeoutSeconds } else { 7 }
    $fields = Wait-For {
        $values = @{}
        foreach ($element in $dialog.FindAll('Descendants', $any)) {
            $current = $element.Current
            if ($current.AutomationId -in '13064', '13106', '13087' -and $current.Name -match '[0-9]') {
                $values[$current.AutomationId] = $current.Name
            }
        }
        if ($values.Count -eq 3 -and
            (Read-ByteCount $values['13064']) -eq $expectedBytes -and
            (Read-ByteCount $values['13106']) -eq $expectedBytes -and
            (Test-ContainsFiles $values['13087'] $FileCount $expectedFolders)) { $values }
    } "Explorer did not publish the expected totals for $FileCount files." 10 $fieldsTimeout
    $fieldsTick = [Diagnostics.Stopwatch]::GetTimestamp()
    $elapsed = $watch.Elapsed.TotalMilliseconds
    if ($ConcurrentCopy) {
        [void](Wait-For {
            [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 21, 'stdio.lab.copy-accounted') -eq $copyNames.Count
        } 'Explorer did not account for all copies.' 10 $ConcurrentTimeoutSeconds)
        $copyEnd = [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 26, 'stdio.lab.copy-finished')
        $copyElapsed = [Math]::Round(($copyEnd - $copyStartTick) * 1000 / [Diagnostics.Stopwatch]::Frequency, 2)
        if ($responseProbe) {
            $responseTimes = @($responseProbe.Finish($copyEnd))
            if (!$responseTimes.Count -and !$responseProbe.Failures) {
                throw 'No samples were recorded during the native copy.'
            }
        }
        $yields = [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 24, 'stdio.lab.walk-yields')
        $budgetLimit = [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 28, 'stdio.lab.walk-device-limit')
        if (($LabWalkBudget -or $LabAdaptiveWalkBudget) -and !$budgetLimit) {
            throw 'The background walk could not identify its physical disk.'
        }
        if ([bool]$yields -ne [bool]($LabWalkBudget -or ($LabAdaptiveWalkBudget -and $budgetLimit -eq 1))) {
            throw "Unexpected number of background yields for this mode: $yields."
        }
    }

    $explorer.Refresh()
    $cpu = $explorer.TotalProcessorTime.TotalMilliseconds - $baselineCpu
    $peakWorkingSet = $explorer.PeakWorkingSet64
    $privateBytes = $explorer.PrivateMemorySize64
    if ($ConcurrentCopy) {
        foreach ($filename in $copyNames) {
            $path = Join-Path $copyOutput $filename
            if ((Get-Item -LiteralPath $path).Length -ne $copyFileBytes -or
                (Get-FileHash -LiteralPath $path).Hash -ne $copyHash) {
                throw "Unexpected copied data in $path"
            }
        }
    }
    $image = $explorer.Modules | Where-Object { $_.ModuleName -eq 'shell32.dll' } | Select-Object -First 1
    $patcher = $explorer.Modules | Where-Object { $_.ModuleName -eq 'ExplorerPatcher.amd64.dll' } |
        Select-Object -First 1
    if (!$image -or ($RequireExplorerPatcher -and !$patcher)) {
        throw 'The expected Shell or ExplorerPatcher module was not loaded.'
    }

    # These offsets apply only to the same Shell image as the isolated in-process lab.
    $digest = (Get-FileHash -Algorithm SHA256 -LiteralPath $image.FileName).Hash
    if ($digest -ne 'C83CC7EE08E1B3380E53F8A7B00A0EA84ACD2BBDDE240223F84BD32AE868A09F') {
        throw "Unsupported Shell image $($image.FileVersionInfo.FileVersion)"
    }
    $local = (Get-Process -Id $PID).Modules | Where-Object { $_.ModuleName -eq 'shell32.dll' } |
        Select-Object -First 1
    if (!$local -or $local.FileName -ne $image.FileName) {
        throw 'The control and Explorer processes have different Shell images.'
    }
    $expectedCall = if ($LabFullWalk) { 'E8-1D-D6-0F-00' } else { 'E8-D0-AF-1A-00' }
    $callOffset = if ($LabFullWalk) { 0x34D816 } else { 0x35BF7 }
    $helperOffset = if ($LabFullWalk) { 0x44AE38 } else { 0x1E0BCC }
    $actualCall = [ExplorerProcessProbe]::ReadCode($owner,
        [IntPtr]::Add($image.BaseAddress, $callOffset), 5)
    if (!$dll -and [BitConverter]::ToString($actualCall) -ne $expectedCall) {
        throw 'The Explorer call no longer targets the expected helper.'
    }
    if ($dll -and ($actualCall[0] -ne 0xE8 -or [BitConverter]::ToString($actualCall) -eq $expectedCall)) {
        throw 'The requested Shell call was not redirected.'
    }
    foreach ($range in @(@{ Name='WalkerCall'; Offset=$callOffset; Length=12 },
                         @{ Name='OriginalHelperEntry'; Offset=$helperOffset; Length=32 })) {
        if ($dll -and $range.Name -eq 'WalkerCall') { continue }
        $stock = [ExplorerProcessProbe]::ReadCode($PID,
            [IntPtr]::Add($local.BaseAddress, $range.Offset), $range.Length)
        $actual = [ExplorerProcessProbe]::ReadCode($owner,
            [IntPtr]::Add($image.BaseAddress, $range.Offset), $range.Length)
        if ([BitConverter]::ToString($stock) -ne [BitConverter]::ToString($actual)) {
            throw "$($range.Name) differs in the Explorer process."
        }
    }

    $hits = if ($dll) { [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 3, 'stdio.lab.hits') } else { 0 }
    $expectedHits = if ($dll -and !$LabPassThrough) {
        if ($expectFallback) { 0 } elseif ($LabFullWalk) { 1 } else { $FileCount }
    } else { 0 }
    if ($hits -ne $expectedHits) { throw "Expected $expectedHits optimized requests, found $hits." }
    $fallbacks = if ($dll -and $LabFullWalk) {
        [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 7, 'stdio.lab.walk-fallbacks')
    } else { 0 }
    if ($fallbacks -ne [int]$expectFallback) {
        throw "Unexpected full-walk fallback count: $fallbacks."
    }
    $workerStartMs = $workerMs = $workerEndToFieldsMs = $null
    if ($dll -and $LabFullWalk) {
        $finishedTick = Wait-For {
            [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 14, 'stdio.lab.walk-finished')
        } 'The instrumented properties worker did not finish.'
        $startedTick = [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 13, 'stdio.lab.walk-started')
        if ($startedTick -lt $invokedTick -or $finishedTick -lt $startedTick -or
            $finishedTick -gt [Diagnostics.Stopwatch]::GetTimestamp()) {
            throw 'The properties worker timestamps are out of sequence.'
        }
        $msPerTick = 1000.0 / [Diagnostics.Stopwatch]::Frequency
        $workerStartMs = [Math]::Round(($startedTick - $invokedTick) * $msPerTick, 2)
        $workerMs = [Math]::Round(($finishedTick - $startedTick) * $msPerTick, 2)
        $workerEndToFieldsMs = [Math]::Round(($fieldsTick - $finishedTick) * $msPerTick, 2)
    }
    if ($dll) {
        [void][ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 4, 'stdio.lab.disabled')
        if ($dialogHandle -eq [IntPtr]::Zero -or
            ![ExplorerProcessProbe]::PostMessage($dialogHandle, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)) {
            $openDialog = Find-PropertiesWindow
            if ($openDialog) {
                $openDialog.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
            }
        }
        [void](Wait-For {
            !(Find-PropertiesWindow)
        } 'The first properties dialog did not close.')
        $dialogHandle = [IntPtr]::Zero
        $item.InvokeVerb('properties')
        $again = Wait-For { Find-PropertiesWindow } 'Explorer did not reopen the properties dialog.'
        $dialogHandle = [IntPtr]$again.Current.NativeWindowHandle
        if ($again.Current.ProcessId -ne $owner) {
            throw 'The reopened dialog belongs to a different process.'
        }
        [void](Wait-For {
            $matching = @($again.FindAll('Descendants', $any) | Where-Object {
                $current = $_.Current
                $fields.ContainsKey($current.AutomationId) -and
                    $fields[$current.AutomationId] -eq $current.Name
            })
            $matching.Count -eq 3
        } 'The reopened properties dialog did not return the original values.')
        $after = [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 3, 'stdio.lab.hits')
        if ($after -ne $hits) { throw 'The disabled path still used the stdio implementation.' }
    }

    [pscustomobject]@{
        ExplorerPID = $owner
        ShellVersion = $image.FileVersionInfo.FileVersion
        ExplorerPatcher = $(if ($patcher) { $patcher.FileVersionInfo.FileVersion })
        Size = $fields['13064']
        SizeOnDisk = $fields['13106']
        Contains = $fields['13087']
        ComparedCodeBytes = $(if ($dll) { 32 } else { 44 })
        OptimizedRequests = $hits
        WalkFallbacks = $fallbacks
        PartialBytes = $partialBytes
        VerifiedDisable = [bool]$dll
        FileCount = $FileCount
        Depth = $Depth
        FinalFieldsMilliseconds = [Math]::Round($elapsed, 2)
        WorkerStartMilliseconds = $workerStartMs
        WorkerMilliseconds = $workerMs
        WorkerEndToFieldsMilliseconds = $workerEndToFieldsMs
        ProcessCpuMilliseconds = [Math]::Round($cpu, 2)
        ProcessPeakWorkingSetBytes = $peakWorkingSet
        ProcessPrivateBytes = $privateBytes
        ConcurrentCopyMilliseconds = $copyElapsed
        BackgroundWalkBudget = [bool]($LabWalkBudget -or $LabAdaptiveWalkBudget)
        WalkDeviceLimit = $budgetLimit
        WalkNativeYields = $yields
        WindowResponseMilliseconds = $(if ($responseProbe) {
            ($responseTimes | ForEach-Object { $_.ToString('0.000', [Globalization.CultureInfo]::InvariantCulture) }) -join ' '
        })
        WindowResponseFailures = $(if ($responseProbe) { $responseProbe.Failures })
    }
} finally {
    if ($responseProbe) { $responseProbe.Dispose() }
    $copyCleanupError = $null
    if ($dll -and $view) {
        try {
            [void][ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 4, 'stdio.lab.disabled')
            if ($CheckWalkCancellation -or $CheckWalkProgress -or $ConcurrentCopy) {
                [void][ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 10, 'stdio.lab.resumed')
            }
        }
        catch { Write-Warning "Could not disable the experimental path: $_" }
        if ($copyReady) {
            try {
                $removed = [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, 22, 'stdio.lab.copy-remove')
                if ($removed -or [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner, $nativeCopy, 7)) -ne $stockCopy) {
                    throw 'Could not restore the native copy call.'
                }
            } catch { $copyCleanupError = $_ }
        }
    }
    if ($dialogHandle -ne [IntPtr]::Zero) {
        [void][ExplorerProcessProbe]::PostMessage($dialogHandle, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)
    }
    if ($view) { $view.Quit() }
    foreach ($path in $copyOutput, $copyTarget, $copySource) {
        if (!$path -or ![IO.Directory]::Exists($path)) { continue }
        foreach ($filename in $copyNames) { [IO.File]::Delete((Join-Path $path $filename)) }
        [IO.Directory]::Delete($path)
    }
    if ($originalAcl) { Set-Acl -LiteralPath $denied -AclObject $originalAcl }
    if ([IO.Directory]::Exists($denied)) {
        [IO.File]::Delete($deniedFile)
        [IO.Directory]::Delete($denied)
    }
    if ([IO.Directory]::Exists($link)) { [IO.Directory]::Delete($link) }
    if ([IO.Directory]::Exists($outside)) {
        [IO.File]::Delete($sentinel)
        [IO.Directory]::Delete($outside)
    }
    for ($i = 0; $i -lt $FileCount; $i++) {
        [IO.File]::Delete((Join-Path $fileDirectory "$i.bin"))
    }
    for ($level = $fixtureDirectories.Count - 1; $level -ge 0; $level--) {
        [IO.Directory]::Delete($fixtureDirectories[$level])
    }
    if ([IO.Directory]::Exists($child)) { [IO.Directory]::Delete($child) }
    if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root) }
    if ($copyCleanupError) { throw $copyCleanupError }
    if ($labDirectory) {
        try {
            [IO.File]::Delete($dll)
            [IO.Directory]::Delete($labDirectory)
        } catch [IO.IOException] {
            Write-Verbose "Test image is still mapped by the isolated Explorer host: $dll"
        } catch [UnauthorizedAccessException] {
            Write-Verbose "Test image is still mapped by the isolated Explorer host: $dll"
        }
    }
}
