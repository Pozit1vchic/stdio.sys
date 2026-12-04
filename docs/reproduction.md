# Reproduction guide

The detailed historical measurements and test parameters are in [benchmarks.md](benchmarks.md). The experiments below patch a separate Explorer process using private, build-specific code. Run them only in a disposable Windows environment after reviewing the scripts. The published Preview does not enable these patches. Preserve existing Explorer windows and user files. Record Windows build, module versions, ExplorerPatcher version, Windows Search service state, storage and cache conditions before comparing results. Results below were obtained on Windows 11 build 28000 with ExplorerPatcher and disabled Windows Search. A clean Windows control is unavailable.

Build with MSVC x64 and a Windows SDK, from a Visual Studio developer shell.

```powershell
cmake -S . -B build/lab -A x64 -DSTDIO_SHELL_LAB=ON
cmake --build build/lab --config Release
ctest --test-dir build/lab -C Release --output-on-failure
```

Run the paired exact-name timer and index experiment in an interactive Windows PowerShell STA session. The script creates and deletes its own temporary fixture. Private module hashes and instructions must match the test implementation.

```powershell
powershell.exe -NoProfile -STA -File tests/explorer-directory-view.ps1 -BuildDirectory build/lab -LabSearchDll build/lab/Release/stdio_shell_lab.dll -FileCount 10000 -Rounds 24 -CompareSearchIndex
```

For nested search and fallback, inspect the parameter validation in [explorer-directory-view.ps1](../tests/explorer-directory-view.ps1) and use `-CompareSearchIndex -CheckIndexNested` or `-CheckIndexDirectoryFallback` with rounds divisible by four. The [global search script](../tests/explorer-global-search.ps1) includes multi-volume fixtures and requires explicitly selected disposable paths. Do not select a drive root for a write test without inspecting its safeguards.

For standalone, unprivileged directory indexing run `stdioctl index-dir PATH` against a disposable accessible tree and issue `name-exact filename`. The separate `index X:` mode needs access to volume metadata and an existing USN journal. Do not enable a journal or elevate Explorer for this test.

For copy, movement, recycle, cancellation, and USB measurements inspect [explorer-transfer.ps1](../tests/explorer-transfer.ps1), its parameters and safety checks. Use only newly created temporary source and destination directories. Timing includes the stated observation method and cache effects. Do not compare it directly with synthetic index lookup times. Historical ETL and CSV artifacts under `build/` are local and are not part of the Git repository. Obtain, review and redact them before external sharing.
