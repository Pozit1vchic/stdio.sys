param(
    [Parameter(Mandatory = $true)][string]$BuildDirectory,
    [Parameter(Mandatory = $true)][string]$SecondDirectory,
    [Parameter(Mandatory = $true)][string]$LabSearchDll,
    [switch]$Active,
    [switch]$SecondVolumeRoot,
    [switch]$SecondVolumeBranches,
    [switch]$MutationRounds,
    [switch]$ReplaceBranch,
    [switch]$ExpectReplacementFallback,
    [switch]$ReconnectVolume,
    [switch]$VolumeEvents,
    [switch]$PhysicalReconnect,
    [switch]$CheckFallbackRelease,
    [switch]$MeasureVolumeArrival,
    [ValidateSet('Stock','Indexed')][string]$NestedFallback,
    [switch]$RecoverNestedParent,
    [ValidatePattern('^[A-Z]{1,26}$')][string]$NativeScopeOrder,
    [switch]$RegisteredScopeSearch,
    [ValidateRange(1,8)][int]$RegisteredScopeRounds = 1,
    [ValidateRange(1, 180)][int]$SearchTimeoutSeconds = 25
)

# Run with Windows PowerShell -STA on an interactive desktop.
$ErrorActionPreference='Stop'
if ($SecondVolumeRoot -and !$Active) { throw 'Volume-root testing requires the active lab.' }
if ($SecondVolumeBranches -and !$SecondVolumeRoot) { throw 'Branch testing requires a volume-root scope.' }
if ($MutationRounds -and !$SecondVolumeRoot) { throw 'Mutation testing requires a volume-root scope.' }
if ($ReplaceBranch -and (!$MutationRounds -or !$SecondVolumeBranches)) { throw 'Replacement requires branch mutation rounds.' }
if ($ExpectReplacementFallback -and !$ReplaceBranch) { throw 'Replacement fallback requires a replacement round.' }
if ($ReconnectVolume -and (!$SecondVolumeBranches -or $MutationRounds)) { throw 'Reconnect requires branch mode in a separate series.' }
if ($VolumeEvents -and (!$SecondVolumeBranches -or !$MutationRounds -or $ReplaceBranch)) {
    throw 'Device events require branch mutation rounds without branch replacement.'
}
if ($PhysicalReconnect -and !$ReconnectVolume) { throw 'Physical reconnect requires the reconnect series.' }
if ($CheckFallbackRelease -and !$SecondVolumeBranches) { throw 'Fallback release requires branch mode.' }
if ($NativeScopeOrder -and $Active) { throw 'Explicit native scopes are a stock Explorer control.' }
if ($RegisteredScopeSearch -and ($Active -or $NativeScopeOrder -or $SecondVolumeRoot -or $NestedFallback)) {
    throw 'The restricted search is a stock control using two fixture directories.'
}
if ($NestedFallback -and (!$Active -or $SecondVolumeRoot)) {
    throw 'Nested fallback requires active search with a separately registered test directory.'
}
if ($RecoverNestedParent -and $NestedFallback -ne 'Indexed') { throw 'Recovery requires indexed nested fallback.' }

function Wait-UsbPresence([string]$root, [bool]$present) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        $ready = ([IO.DriveInfo]::new($root)).IsReady
        if ($ready -eq $present) { return }
        Start-Sleep -Milliseconds 250
    } while ($clock.Elapsed.TotalSeconds -lt 90)
    throw "USB readiness did not reach $present within 90 seconds."
}
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
Add-Type -Path (Join-Path $PSScriptRoot 'explorer-process-probe.cs')
$shell=New-Object -ComObject Shell.Application
$computer=$shell.Namespace(17).Self.Path
if ($NativeScopeOrder -or $RegisteredScopeSearch) {
    $helperPath = Join-Path (Split-Path -Parent $LabSearchDll) 'stdio_search_scope_lab.exe'
    $nativeScopeHelper = (Resolve-Path -LiteralPath $helperPath).ProviderPath
}
if ($NativeScopeOrder) {
    $mountedRoots = @($shell.Namespace(17).Items() | ForEach-Object { [string]$_.Path } |
        Where-Object { $_ -match '^[A-Za-z]:\\$' })
    $nativeRoots = @($NativeScopeOrder.ToCharArray() | ForEach-Object { "${_}:\" })
    if ($nativeRoots.Count -eq 1) {
        if ($nativeRoots[0] -notin $mountedRoots) { throw 'The single-volume scope must be visible in This PC.' }
    } elseif (@(Compare-Object $mountedRoots $nativeRoots).Count) {
        throw 'The multi-volume scopes must match the drive roots visible in This PC.'
    }
}
$tag='stdio-global-'+[guid]::NewGuid().ToString('N')
$name=$tag+'.txt'
$first=Join-Path (Resolve-Path -LiteralPath $BuildDirectory).ProviderPath $tag
$second=Join-Path (Resolve-Path -LiteralPath $SecondDirectory).ProviderPath $tag
if ([IO.Path]::GetPathRoot($first) -eq [IO.Path]::GetPathRoot($second)) { throw 'Expected independent volumes.' }
if ($PhysicalReconnect) {
    $usbRoot = [IO.Path]::GetPathRoot($second)
    $usbLetter = $usbRoot[0]
    $disk = Get-Partition -DriveLetter $usbLetter | Get-Disk
    $volume = Get-Volume -DriveLetter $usbLetter
    if ($disk.BusType -ne 'USB' -or $volume.FileSystem -ne 'NTFS' -or !$volume.UniqueId) {
        throw 'Physical reconnect requires an identified NTFS USB volume.'
    }
    $usbId = $volume.UniqueId
}
[void](New-Item -ItemType Directory -Path $first)
try {
    [void](New-Item -ItemType Directory -Path $second)
    $secondCreated=$true
    $stock=New-Item -ItemType Directory -Path (Join-Path $BuildDirectory "$tag-stock")
    $stockFile=Join-Path $stock.FullName $name
    [IO.File]::WriteAllText($stockFile,'unregistered scope')
    $source=Join-Path $first $name
    $other=Join-Path $second $name
    [IO.File]::WriteAllText($source,'first scope')
    [IO.File]::WriteAllText($other,'second scope')
    if ($SecondVolumeRoot) {
        $extraFolder = Join-Path $second 'nested'
        [void][IO.Directory]::CreateDirectory($extraFolder)
        $extraFile = Join-Path $extraFolder $name
        [void](New-Item -ItemType HardLink -Path $extraFile -Target $other)
        $unsupported = Join-Path (Split-Path -Parent $second) "$tag-fallback"
        [void](New-Item -ItemType Directory -Path $unsupported)
        $unsupportedCreated = $true
        $unsupportedFile = Join-Path $unsupported $name
        [IO.File]::WriteAllText($unsupportedFile, 'file in a branch with a junction')
        $junctionTarget = Join-Path $unsupported 'empty'
        [void](New-Item -ItemType Directory -Path $junctionTarget)
        $junction = Join-Path $unsupported 'junction'
        [void](New-Item -ItemType Junction -Path $junction -Target $junctionTarget)
    }
    if ($NestedFallback) {
        $extraFolder = Join-Path $second 'nested'
        [void][IO.Directory]::CreateDirectory($extraFolder)
        $extraFile = Join-Path $extraFolder $name
        [void](New-Item -ItemType HardLink -Path $extraFile -Target $other)
        $junctionTarget = Join-Path $second 'empty'
        [void][IO.Directory]::CreateDirectory($junctionTarget)
        $junction = Join-Path $second 'junction'
        [void](New-Item -ItemType Junction -Path $junction -Target $junctionTarget)
    }
    $expectedPaths = @($source, $other, $stockFile)
    if ($SecondVolumeRoot) { $expectedPaths += @($extraFile, $unsupportedFile) }
    if ($NestedFallback) { $expectedPaths += $extraFile }
    $outsideScope = @()
    if ($RegisteredScopeSearch) {
        $nativeRoots = @($first,$second)
        $outsideScope = @($stockFile)
        $expectedPaths = @($source,$other)
    }
    if ($NativeScopeOrder -and $nativeRoots.Count -eq 1) {
        $outsideScope = @($expectedPaths | Where-Object { [IO.Path]::GetPathRoot($_) -ne $nativeRoots[0] })
        $expectedPaths = @($expectedPaths | Where-Object { [IO.Path]::GetPathRoot($_) -eq $nativeRoots[0] })
        if (!$expectedPaths) { throw 'No fixture path lies on the selected drive.' }
    }
    $existing=@(Get-Process explorer | Select-Object -ExpandProperty Id)
    Start-Process (Join-Path $env:windir 'explorer.exe') -ArgumentList "/separate,`"$first`""
    $clock=[Diagnostics.Stopwatch]::StartNew()
    do {
        foreach($candidate in $shell.Windows()){
            try {
                if ($candidate.Document.Folder.Self.Path -eq $first) {
                    [uint32]$owner=0
                    [void][ExplorerProcessProbe]::GetWindowThreadProcessId([IntPtr]$candidate.HWND,[ref]$owner)
                    if($owner -and $owner -notin $existing){$view=$candidate; break}
                }
            } catch [Runtime.InteropServices.COMException] {}
        }
        if(!$view){Start-Sleep -Milliseconds 50}
    } while(!$view -and $clock.ElapsedMilliseconds -lt 10000)
    if(!$view){throw 'Isolated Explorer fixture did not open.'}
    $window=[IntPtr]$view.HWND
    $condition=New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::AutomationIdProperty,'SearchEditBox')
    $dll=Join-Path $first 'stdio_shell_lab.dll'
    [IO.File]::Copy((Resolve-Path -LiteralPath $LabSearchDll).ProviderPath,$dll)
    $proc=Get-Process -Id $owner
    $shell32=$proc.Modules | Where-Object ModuleName -eq shell32.dll
    $notify=[IntPtr]::Add($shell32.BaseAddress,0x2aba7c)
    $timer=[IntPtr]::Add($shell32.BaseAddress,0x180eb4)
    $oldNotify=[BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner,$notify,5))
    $oldTimer=[BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner,$timer,7))
    $ret=[ExplorerProcessProbe]::LabCommand($window,$owner,$dll,15,'stdio.lab.search-install')
    if($ret){throw "Search installation refused: $ret"}
    $timerInstalled=$true
    $image=$proc.Modules | Where-Object ModuleName -eq Windows.Storage.Search.dll
    if(!$image){
        $localBox=[Windows.Automation.AutomationElement]::FromHandle($window).FindFirst('Descendants',$condition)
        $localBox.SetFocus()
        $localBox.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue(('System.FileName:="{0}"' -f $name))
        $clock.Restart()
        do {
            $proc.Refresh()
            $image=$proc.Modules | Where-Object ModuleName -eq Windows.Storage.Search.dll
            $primerComplete = $image -and !$view.Busy -and ([string]$view.LocationName).Contains($name)
            if (!$primerComplete) { Start-Sleep -Milliseconds 50 }
        } while (!$primerComplete -and $clock.ElapsedMilliseconds -lt 10000)
        if (!$primerComplete) { throw 'The local primer did not complete.' }
    }
    if(!$image){throw 'Search DLL did not load for the local primer.'}
    $call=[IntPtr]::Add($image.BaseAddress,0x19e8f)
    $oldCall=[BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner,$call,5))
    $ret=[ExplorerProcessProbe]::LabCommandWithPath($window,$owner,$dll,30,$first,'stdio.lab.index-install')
    if($ret){throw "Index observer installation refused: $ret"}
    $indexInstalled=$true
    if($Active){
        $registered = $second
        if ($SecondVolumeRoot) { $registered = [IO.Path]::GetPathRoot($second) }
        $ret=[ExplorerProcessProbe]::LabCommandWithPath($window,$owner,$dll,79,$registered,'stdio.lab.index-add-scope')
        if($ret){throw "Second search scope refused: $ret"}
        $ret=[ExplorerProcessProbe]::LabCommandWithPath($window,$owner,$dll,79,$registered,'stdio.lab.index-add-scope')
        if($ret -ne 183){throw "Duplicate search scope was not refused: $ret"}
        if ($SecondVolumeBranches -or $NestedFallback -eq 'Indexed') {
            $command = if ($SecondVolumeBranches) { 83 } else { 96 }
            $ret = [ExplorerProcessProbe]::LabCommand($window, $owner, $dll, (65536+$command),
                'stdio.lab.index-enable-branches')
            if ($ret) { throw "Volume branch mode refused: $ret" }
        }
        [void][ExplorerProcessProbe]::LabCommand($window,$owner,$dll,31,'stdio.lab.index-mode')
    }
    $rounds = if ($MutationRounds) { 'Initial', 'RenamedOldName', 'DeletedOldName', 'RenamedNewName' } else { 'Initial' }
    if ($ReplaceBranch) { $rounds += 'ReplacedBranch' }
    if ($ReconnectVolume) { $rounds = 'Initial','VolumeAbsent','VolumeReturned' }
    if ($VolumeEvents) { $rounds += 'NetworkDeviceEvent','VolumeDeviceEvents','OtherVolumeDuringSearch' }
    if ($RecoverNestedParent) { $rounds = 'Initial','ParentRecovered' }
    if ($RegisteredScopeSearch -and $RegisteredScopeRounds -gt 1) {
        $rounds = @('Initial') + @(2..$RegisteredScopeRounds | ForEach-Object { "Warm$_" })
    }
    $counters = @{}
    foreach ($phase in $rounds) {
        $queryName = $name
        $forbiddenPaths = $outsideScope
        $expectedBranchHits = 2
        $location = 'shell:MyComputerFolder'
        $expectedFolder = $computer
        if ($phase -ne 'Initial') {
            $view.Stop()
            [void][ExplorerProcessProbe]::LabCommand($window,$owner,$dll,31,'stdio.lab.index-mode')
        }
        switch ($phase) {
            'ParentRecovered' {
                [IO.Directory]::Delete($junction)
                $location = $expectedFolder = $second
                $expectedPaths = @($other, $extraFile)
                $forbiddenPaths = @($source, $stockFile)
            }
            'RenamedOldName' {
                $renamedName = "$tag-renamed.txt"
                $renamedLink = Join-Path $extraFolder $renamedName
                [IO.File]::Move($extraFile, $renamedLink)
                $expectedPaths = @($source, $other, $stockFile, $unsupportedFile)
                $forbiddenPaths = @($extraFile, $renamedLink)
                $expectedBranchHits = 1
            }
            'DeletedOldName' {
                [IO.File]::Delete($other)
                $expectedPaths = @($source, $stockFile, $unsupportedFile)
                $forbiddenPaths = @($other, $extraFile, $renamedLink)
                $expectedBranchHits = 1
            }
            'RenamedNewName' {
                $queryName = $renamedName
                $expectedPaths = @($renamedLink)
                $forbiddenPaths = @($source, $other, $extraFile, $stockFile, $unsupportedFile)
            }
            'ReplacedBranch' {
                $retired = Join-Path $unsupported 'retired'
                [IO.Directory]::Move($second, $retired)
                $secondCreated = $false
                $extraFolder = Join-Path $retired 'nested'
                $renamedLink = Join-Path $extraFolder $renamedName
                [void](New-Item -ItemType Directory -Path $second)
                $secondCreated = $true
                $queryName = "$tag-replacement.txt"
                $replacement = Join-Path $second $queryName
                [IO.File]::WriteAllText($replacement, 'new directory identity')
                $expectedPaths = @($replacement)
                $forbiddenPaths = @($source, $other, $extraFile, $renamedLink, $stockFile, $unsupportedFile)
                $expectedBranchHits = if ($ExpectReplacementFallback) { 0 } else { 1 }
            }
            'VolumeAbsent' {
                if ($PhysicalReconnect) {
                    Write-Host "Safely eject $usbRoot from the Windows notification area, unplug it, and wait for the next prompt."
                    Wait-UsbPresence $usbRoot $false
                } else {
                    $ret = [ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536+87),'stdio.lab.index-simulate-volume')
                    if ($ret) { throw "Could not simulate an unavailable mount: $ret" }
                }
                $location = $expectedFolder = $first
                $expectedPaths = @($source)
                $forbiddenPaths = @($other, $extraFile)
                $expectedBranchHits = 0
            }
            'VolumeReturned' {
                if ($PhysicalReconnect) {
                    Write-Host "Reconnect the same USB device. It must return as $usbRoot."
                    Wait-UsbPresence $usbRoot $true
                    if ((Get-Volume -DriveLetter $usbLetter).UniqueId -ne $usbId) {
                        throw 'Another device mounted at the original drive letter.'
                    }
                    $oldLink = $extraFile
                    $newFolder = Join-Path $second 'nested-after-reconnect'
                    [IO.Directory]::Move($extraFolder, $newFolder)
                    $extraFolder = $newFolder
                    $extraFile = Join-Path $extraFolder $name
                    $forbiddenPaths = @($oldLink)
                } else {
                    $ret = [ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536+88),'stdio.lab.index-simulate-volume')
                    if ($ret) { throw "Could not restore mount observations: $ret" }
                }
                $expectedPaths = @($source, $other, $stockFile, $extraFile, $unsupportedFile)
            }
            { $_ -in 'NetworkDeviceEvent','VolumeDeviceEvents' } {
                $command = if ($phase -eq 'NetworkDeviceEvent') { 90 } else { 89 }
                $ret = [ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536+$command),'stdio.lab.index-volume-events')
                if ($ret) { throw "Could not simulate volume notifications: $ret" }
                $queryName = $renamedName
                $expectedPaths = @($renamedLink)
                $forbiddenPaths = @($source, $other, $extraFile, $stockFile, $unsupportedFile)
            }
            'OtherVolumeDuringSearch' {
                $location = $expectedFolder = $first
                $expectedPaths = @($source)
                $forbiddenPaths = @($other, $renamedLink)
                $expectedBranchHits = 0
                [void][ExplorerProcessProbe]::LabCommand($window,$owner,$dll,51,'stdio.lab.index-pause')
            }
        }
        $box = $null
        $view.Navigate2($location)
        $clock.Restart()
        do {
            if(!$view.Busy -and $view.Document.Folder.Self.Path -eq $expectedFolder){
                $box=[Windows.Automation.AutomationElement]::FromHandle($window).FindFirst('Descendants',$condition)
            }
            if(!$box){Start-Sleep -Milliseconds 50}
        } while(!$box -and $clock.ElapsedMilliseconds -lt 12000)
        if(!$box){throw "Search box did not open. Path '$($view.Document.Folder.Self.Path)' expected '$expectedFolder'."}
        [void][ExplorerProcessProbe]::SetForegroundWindow($window)
        $box.SetFocus()
        $focusClock = [Diagnostics.Stopwatch]::StartNew()
        while (!$box.Current.HasKeyboardFocus -and $focusClock.ElapsedMilliseconds -lt 2000) {
            Start-Sleep -Milliseconds 20
        }
        if (!$box.Current.HasKeyboardFocus) { throw 'The search box did not take keyboard focus.' }
        $searchValue=$box.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
        $query='System.FileName:="{0}"' -f $queryName
        [void][ExplorerProcessProbe]::LabCommand($window,$owner,$dll,77,'stdio.lab.index-observe-roots')
        $proc.Refresh()
        $cpuBefore=$proc.TotalProcessorTime.TotalMilliseconds
        $clock.Restart()
        if ($NativeScopeOrder -or $RegisteredScopeSearch) {
            & $nativeScopeHelper ($window.ToInt64().ToString('X')) $owner $queryName @nativeRoots
            if ($LASTEXITCODE) { throw "Native scope navigation failed: $LASTEXITCODE" }
        } else {
            $searchValue.SetValue($query)
        }
        $callTime=$clock.Elapsed.TotalMilliseconds
        if ($phase -eq 'OtherVolumeDuringSearch') {
            $checkpoint = [Diagnostics.Stopwatch]::StartNew()
            do {
                $paused = [ExplorerProcessProbe]::LabCommand($window,$owner,$dll,52,'stdio.lab.index-paused')
                if (!$paused) { Start-Sleep -Milliseconds 10 }
            } until ($paused -or $checkpoint.ElapsedMilliseconds -ge 1200)
            if (!$paused) { throw 'The local index did not reach its checkpoint.' }
            $ret = [ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536+89),'stdio.lab.index-volume-events')
            if ($ret) { throw "Could not simulate notifications during search: $ret" }
        }
        $found=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $foundAt=@{}
        do {
            try {
                if(([string]$view.LocationName).Contains($queryName)){
                    foreach($item in $view.Document.Folder.Items()){
                        $path = $item.Path
                        if ($path -in $forbiddenPaths) { throw ("Stale result for {0}: {1}" -f $phase, $path) }
                        if ($path -in $expectedPaths -and $found.Add($path)) {
                            $foundAt[$path] = $clock.Elapsed.TotalMilliseconds
                        }
                    }
                }
            } catch [Runtime.InteropServices.COMException] {}
            if ($found.Count -lt $expectedPaths.Count) { Start-Sleep -Milliseconds 100 }
        } while ($found.Count -lt $expectedPaths.Count -and $clock.Elapsed.TotalSeconds -lt $SearchTimeoutSeconds)
        $mask=[ExplorerProcessProbe]::LabCommand($window,$owner,$dll,78,'stdio.lab.index-roots')
        $crawled=@(0..25 | Where-Object {$mask -band (1 -shl $_)} | ForEach-Object {[string][char](65+$_)})
        $elapsed=$clock.Elapsed.TotalMilliseconds
        $proc.Refresh()
        $cpu=$proc.TotalProcessorTime.TotalMilliseconds-$cpuBefore
        $arrival = $null
        $routes = $null
        if ($MeasureVolumeArrival) {
            $arrival = @{}
            $routes = @{}
            foreach ($letter in $crawled) {
                $slot = [int][char]$letter - [int][char]'A'
                $tick = [ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536*$slot+92),'stdio.lab.index-root-first-us')
                if (!$tick) { throw "No timestamp for observed drive $letter." }
                $arrival[$letter] = ($tick - 1) / 1000.0
                $thread = [ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536*$slot+93),'stdio.lab.index-root-route')
                $folders = [ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536*$slot+94),'stdio.lab.index-root-route')
                $group = [ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536*$slot+95),'stdio.lab.index-root-route')
                if (!$thread -or !$group) { throw "No enumeration route for observed drive $letter." }
                $routes[$letter] = @{Thread=$thread; EarlierFolderCalls=$folders; QueryGroup=[string][char](64+$group)}
            }
        }
        $firstHits=[ExplorerProcessProbe]::LabCommand($window,$owner,$dll,80,'stdio.lab.index-scope-hits')
        $totalHits=[ExplorerProcessProbe]::LabCommand($window,$owner,$dll,33,'stdio.lab.index-hits')
        $secondHits=0
        $secondAttempts=0
        $secondSkipped=0
        $branchHits=0
        if($Active){
            $secondHits=[ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536+80),'stdio.lab.index-scope-hits')
            $secondAttempts=[ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536+81),'stdio.lab.index-scope-attempts')
            $secondSkipped=[ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536+82),'stdio.lab.index-scope-skipped')
            $branchHits=[ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536+84),'stdio.lab.index-branch-hits')
        }
        $stats = @{firstHits=$firstHits; totalHits=$totalHits; secondHits=$secondHits; secondAttempts=$secondAttempts;
            secondSkipped=$secondSkipped; branchHits=$branchHits}
        $firstHits -= [long]$counters.firstHits
        $totalHits -= [long]$counters.totalHits
        $secondHits -= [long]$counters.secondHits
        $secondAttempts -= [long]$counters.secondAttempts
        $secondSkipped -= [long]$counters.secondSkipped
        $branchHits -= [long]$counters.branchHits
        $counters = $stats
        $expectedRootAttempts = if ($SecondVolumeBranches -and $phase -notin 'Initial','VolumeReturned','VolumeDeviceEvents') { 0 } else { 1 }
        $volumeFallback = ($SecondVolumeRoot -or $NestedFallback) -and !$secondHits -and
            $secondAttempts -eq $expectedRootAttempts -and $secondSkipped -gt 0
        if ($phase -in 'VolumeAbsent','OtherVolumeDuringSearch') {
            $volumeFallback = !$secondHits -and !$secondAttempts -and !$secondSkipped -and
                $registered.Substring(0, 1) -notin $crawled
        }
        $needsFirstHit = $phase -notin 'RenamedNewName','ReplacedBranch','NetworkDeviceEvent','VolumeDeviceEvents','ParentRecovered'
        if ($found.Count -ne $expectedPaths.Count -or
            ($Active -and (($needsFirstHit -and !$firstHits) -or (!$secondHits -and !$volumeFallback))) -or
            (!$Active -and $totalHits) -or $totalHits -ne ($firstHits+$secondHits+$branchHits) -or
            ($SecondVolumeBranches -and (!$volumeFallback -or $branchHits -ne $expectedBranchHits))) {
            $indexStatus = [ExplorerProcessProbe]::LabCommand($window,$owner,$dll,35,'stdio.lab.index-status')
            throw (("Unexpected search counts in {0}: results {1}/{2}, first scope found {3}, second scope found {4}, " +
                "observed crawl roots [{5}], index hits {6}/{7}, branch hits {8}, attempts {9}, skips {10}, busy {11}, status 0x{12:X8}.") -f
                $phase, $found.Count, $expectedPaths.Count, $found.Contains($source), $found.Contains($other),
                ($crawled -join ','), $firstHits, $secondHits, $branchHits, $secondAttempts, $secondSkipped, $view.Busy, $indexStatus)
        }
        $fullRefreshes = $null
        $refreshedDirectories = $null
        $retainedRoot = $null
        $nestedHits = $null
        if ($NestedFallback) {
            $clock.Restart()
            do {
                $nestedHits = [ExplorerProcessProbe]::LabCommandWithPath($window,$owner,$dll,97,$extraFolder,'stdio.lab.index-branch-stat')
                if ($nestedHits -eq ([uint32]::MaxValue - 1)) { Start-Sleep -Milliseconds 20 }
            } until ($nestedHits -ne ([uint32]::MaxValue - 1) -or $clock.ElapsedMilliseconds -ge 2000)
            $expectsNestedIndex = $NestedFallback -eq 'Indexed' -and $phase -ne 'ParentRecovered'
            if (($expectsNestedIndex -and ($nestedHits -lt 1 -or $nestedHits -gt $branchHits)) -or
                (!$expectsNestedIndex -and ($nestedHits -ne ([uint32]::MaxValue - 2) -or $branchHits)) -or
                ($phase -eq 'ParentRecovered' -and !$secondHits)) {
                throw "Unexpected nested index hits: $nestedHits for mode $NestedFallback."
            }
            if (!$expectsNestedIndex) { $nestedHits = 0 }
        }
        if ($CheckFallbackRelease) {
            $clock.Restart()
            do {
                $retainedRoot = [ExplorerProcessProbe]::LabCommand($window,$owner,$dll,(65536+91),'stdio.lab.index-scope-retained')
                if ($retainedRoot -gt 1) { Start-Sleep -Milliseconds 20 }
            } until ($retainedRoot -le 1 -or $clock.ElapsedMilliseconds -ge 2000)
            if ($retainedRoot -ne 0) { throw "The fallback volume root retained its directory watch in $phase." }
        }
        if ($SecondVolumeBranches -and ($MutationRounds -or $ReconnectVolume)) {
            $clock.Restart()
            do {
                $fullRefreshes = [ExplorerProcessProbe]::LabCommandWithPath($window,$owner,$dll,85,$second,'stdio.lab.index-branch-stat')
                $refreshedDirectories = [ExplorerProcessProbe]::LabCommandWithPath($window,$owner,$dll,86,$second,'stdio.lab.index-branch-stat')
                $available = $fullRefreshes -lt 4294967294 -and $refreshedDirectories -lt 4294967294
                if (!$available) { Start-Sleep -Milliseconds 20 }
            } while (!$available -and $clock.ElapsedMilliseconds -lt 2000)
            $expectedFull = if ($phase -eq 'ReplacedBranch' -and !$ExpectReplacementFallback) { 2 } else { 1 }
            if ($phase -eq 'VolumeAbsent') {
                if ($fullRefreshes -ne ([uint32]::MaxValue - 2) -or $refreshedDirectories -ne $fullRefreshes) {
                    throw 'The absent volume still has a branch snapshot.'
                }
                $fullRefreshes = $refreshedDirectories = $null
            } elseif (!$available -or $fullRefreshes -ne $expectedFull -or
                ($phase -in 'VolumeReturned','VolumeDeviceEvents' -and $refreshedDirectories -ne 0) -or
                ($phase -eq 'RenamedOldName' -and $refreshedDirectories -lt 1) -or
                ($phase -in 'DeletedOldName','RenamedNewName','ReplacedBranch','NetworkDeviceEvent' -and $refreshedDirectories -lt 2)) {
                throw ("Unexpected snapshot stats for {0}: full {1}, local {2}." -f $phase, $fullRefreshes, $refreshedDirectories)
            }
        }
        [pscustomobject]@{
            Phase=$phase
            BranchFullRefreshes=$fullRefreshes
            BranchRefreshedDirectories=$refreshedDirectories
            FallbackRootRetained=$retainedRoot
            CrawledDriveRoots=$crawled
            FirstObservedRootMs=$arrival
            RootEnumerationRoute=$routes
            FirstScopeHits=$firstHits
            SecondScopeHits=$secondHits
            SecondScopeAttempts=$secondAttempts
            SecondScopeSkipped=$secondSkipped
            BranchHits=$branchHits
            NestedBranchHits=$nestedHits
            NestedResultMs=$(if ($NestedFallback) { $foundAt[$extraFile] } else { $null })
            UnsupportedResultMs=$(if ($unsupportedFile) { $foundAt[$unsupportedFile] })
            StockResultMs=$foundAt[$stockFile]
            ProcessCpuMs=$cpu
            PeakWorkingSetBytes=$proc.PeakWorkingSet64
            PrivateBytes=$proc.PrivateMemorySize64
            FirstScopeMs=$foundAt[$source]
            SecondScopeMs=$foundAt[$other]
            ReplacementResultMs=$(if ($replacement) { $foundAt[$replacement] } else { $null })
            ExplorerPID=$owner
            Root=$computer
            ExplicitScopes=$nativeRoots
            Query=$query
            Scope=$view.LocationURL
            CallMs=[Math]::Round($callTime,2)
            ObservedMs=[Math]::Round($elapsed,2)
            BusyAtExit=$view.Busy
            FirstScope=$found.Contains($source)
            SecondScope=$found.Contains($other)
        } | ConvertTo-Json -Compress:($MutationRounds -or $ReconnectVolume -or $RecoverNestedParent -or $RegisteredScopeSearch)
    }
} finally {
    $restoreError=$null
    try {
        if($indexInstalled){
            $ret=[ExplorerProcessProbe]::LabCommand($window,$owner,$dll,34,'stdio.lab.index-remove')
            if($ret -or [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner,$call,5)) -ne $oldCall){
                throw "Could not restore the stock enumerator: $ret"
            }
        }
    } catch { $restoreError = $_ }
    try {
        if ($timerInstalled) {
            $ret=[ExplorerProcessProbe]::LabCommand($window,$owner,$dll,19,'stdio.lab.search-remove')
            if($ret -or [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner,$notify,5)) -ne $oldNotify -or
                [BitConverter]::ToString([ExplorerProcessProbe]::ReadCode($owner,$timer,7)) -ne $oldTimer){
                throw "Could not restore stock search code: $ret"
            }
        }
    } catch { $restoreError = $_ }
    if($view){$view.Quit()}
    if($source){[IO.File]::Delete($source)}
    if (!$PhysicalReconnect -or (Get-Volume -DriveLetter $usbLetter -ErrorAction SilentlyContinue).UniqueId -eq $usbId) {
        if($other){[IO.File]::Delete($other)}
        if ($extraFile -and [IO.File]::Exists($extraFile)) { [IO.File]::Delete($extraFile) }
        if ($renamedLink) { [IO.File]::Delete($renamedLink) }
        if ($extraFolder) { [IO.Directory]::Delete($extraFolder) }
        if ($retired -and [IO.Directory]::Exists($retired)) { [IO.Directory]::Delete($retired) }
        if ($junction -and [IO.Directory]::Exists($junction)) { [IO.Directory]::Delete($junction) }
        if ($junctionTarget -and [IO.Directory]::Exists($junctionTarget)) { [IO.Directory]::Delete($junctionTarget) }
        if ($unsupportedFile) { [IO.File]::Delete($unsupportedFile) }
        if ($unsupportedCreated) { [IO.Directory]::Delete($unsupported) }
        if ($replacement) { [IO.File]::Delete($replacement) }
        if($secondCreated){[IO.Directory]::Delete($second)}
    } elseif ($secondCreated) {
        Write-Warning "Reconnect the original drive to remove only these fixtures: $second and $unsupported"
    }
    if($dll){
        try { [IO.File]::Delete($dll) }
        catch [UnauthorizedAccessException] {}
        catch [IO.IOException] {}
    }
    if(!$dll -or ![IO.File]::Exists($dll)){[IO.Directory]::Delete($first)}
    if($stock){
        if($stockFile){[IO.File]::Delete($stockFile)}
        [IO.Directory]::Delete($stock.FullName)
    }
    if ($restoreError) { throw $restoreError }
}
