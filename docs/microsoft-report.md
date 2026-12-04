# File Explorer performance investigation

## Scope and evidence

This report summarizes measurements in [benchmarks.md](benchmarks.md) and [preview-validation.md](preview-validation.md). The host was Windows 11 x64 build 28000 with ExplorerPatcher 26100.9711.71.3. This was a modified Windows installation. Windows Search was stopped and disabled in the search experiments. There is no independent clean-Windows or cross-version validation. Private symbols, offsets and instruction substitutions are build-specific observations, not supported Windows contracts. User-visible timings include Shell collection polling or UI Automation where described. Working-set peaks are process lifetime peaks. CPU and memory are process measurements. Missing metrics were not measured or not recorded.

The published Preview does not speed up Explorer. Findings below identify laboratory interventions in an isolated original explorer.exe, standalone CLI measurements, and in-memory synthetic measurements separately. Raw ETL and CSV files referenced under `build/` are local and not included in the repository. Their availability and contents require review before transfer. Commands and fixture guidance appear in [reproduction.md](reproduction.md).

## Search pipeline and debounce

Tracing and breakpoints associated `CDefView::FilterByText` with a 500 ms timer and subsequent creation of a Shell results collection. For a 10,000-file fixture, twelve paired runs of an exact-name query reported first-result P50 of 661.82 ms in the stock path and 271.13 ms with a laboratory 100 ms timer. CPU P50 was 335.94 vs 273.44 ms, peak working set 135.55 vs 135.94 MiB and private bytes 84.92 vs 84.13 MiB. The follow-up canonical-name series measured 649.01 vs 269.07 ms and CPU 289.06 vs 312.50 ms. Nearest-rank P95, calculated from the retained first-result CSV samples, was 676.03 vs 282.40 ms in the first series and 706.98 vs 300.26 ms in the follow-up. Each group has 12 samples, so P95 equals the maximum. The test gates the patch to an exact query and verifies restored bytes. See [test](../tests/explorer-directory-view.ps1), [lab implementation](../tests/shell_stream_lab.c), [history](https://github.com/Pozit1vchic/stdio.sys/commit/ef97fba) and the search sections in the measurement record.

A 10 ms timer improved isolated single queries but worsened replacement of an in-progress query, with first-result P50 250.79 to 416.22 ms and CPU 312.50 to 585.93 ms against 100 ms. Microsoft could evaluate adaptive debounce at the supported query boundary with cancellation and real keyboard input. This is a proposed design, and the timing results are tied to the modified host and limited query forms.

## Recursive enumeration and indexed search

Traces link `CGrepQuery::_EnumFolder`, `CFSFolder::EnumObjects` and directory queries to the observed search path. A laboratory enumerator supplies candidate PIDLs while Shell applies the query and publishes results. For 10,000 files, six runs per mode produced stock first-result P50/P95 672.14/699.06 ms and combined index plus 100 ms timer 211.82/225.63 ms. CPU P50 was 304.69 vs 117.19 ms, peak working set 137.64 vs 137.14 MiB, private bytes 85.46 vs 84.46 MiB. P95 is the maximum of six observations. Eligible fixtures and fallback are constrained. See [implementation](../src/index.c), [lab](../tests/shell_stream_lab.c), [direct PIDL commit](https://github.com/Pozit1vchic/stdio.sys/commit/a6cdc91), and [reproduction](reproduction.md). Consider a supported candidate-provider contract with access checks, cancellation and filesystem notifications. Validate hardlinks, reparse points, case and permissions before production use.

In-memory synthetic lookup on two million names measured 0.38 microseconds per warm query and 83.23 ms construction, with 186.02 MiB private bytes. The earlier linear scan measured 9183.65 microseconds and 168.72 MiB private bytes. This excludes disk, authorization and presentation, and is not an Explorer speedup.

## MFT, USN and multi-volume search

Standalone `stdioctl index C:` built 896,442 entries in 5.216 s in one user-provided session, followed immediately by quit. A normal session got access denied. One recorded name per MFT file may omit hardlink names. No query latency, CPU or memory was collected in that run. Existing journal access and privilege constraints are described in [index.c](../src/index.c) and [README.ru.md](../README.ru.md). Consider a supported per-user index service contract that preserves access checks and multiple names. Do not infer Explorer integration from this CLI result.

In observed This PC searches the stock enumerator reached C: after approximately 42 seconds and a control file after approximately 70 seconds. Reordering factory scopes did not remove sequential traversal. One nested-scope comparison gave 72.02 vs 73.92 s, CPU 75.89 vs 75.70 s, peak working set 180.78 vs 179.56 MiB and private bytes 90.32 vs 92.82 MiB. P95 is unavailable. Independent scope delivery before serial traversal remains unconfirmed. See [test](../tests/explorer-global-search.ps1), [scope experiment](../tests/search_scope_lab.c), [commit](https://github.com/Pozit1vchic/stdio.sys/commit/c5cc48d). Investigate independently scheduled scopes and merging with full Shell conditions and cancellation.

## Copy scheduling and CopyFile2 orchestration

A single 1,024-file paste of 64 KiB files showed at most one concurrent `CopyFile2`. Eight runs per variant gave stock single-paste P50/P95 1833.78/2273.23 ms and two separate native pastes 1354.36/1501.51 ms. CPU P50 rose from 1523.44 to 2250.00 ms, peak working set stayed 158.84 MiB, private bytes changed from 95.37 to 93.91 MiB. Two pastes have independent ownership and cancellation. The experiment does not demonstrate parallel work within one operation. Callback handoff, pause and cancellation were explored without showing a speedup for a single call. See [transfer test](../tests/explorer-transfer.ps1) and [copy scheduling findings](https://github.com/Pozit1vchic/stdio.sys/commit/ffa389f). Consider bounded concurrent independent files within one Shell-owned operation only after proving progress, conflicts, retries, Undo and cancellation semantics.

## Deletion and movement

Shell recycle and restoration tests on six runs preserved file identity, hash and ADS, with median 200.32 ms to observe the item in the recycle bin and 79.06 ms to observe its restoration. The standalone deletion engine has a different contract and is not a transparent Shell replacement. Ctrl+Z and transparent replacement were not proven. See [transfer test](../tests/explorer-transfer.ps1), [standalone engine](../src/tree.c) and [benchmarks](benchmarks.md). Retain Shell ownership and investigate only bounded improvements that preserve recycle, links, access control, errors and undo. P95, CPU and RAM for the six recycle runs were not recorded here.

## Navigation, folder properties and resource consumption

ETW of nine openings of a 40,000-file NTFS directory observed two distinct enumeration paths on the first opening. The initial result was detected at 201.65 ms and full count at 233.60 ms. The record does not establish that one pass blocks the UI or that sharing a snapshot is safe. See [navigation test](../tests/explorer-directory-view.ps1) and [benchmarks](benchmarks.md). Consider correlating filters, identity, updates and access context before reusing metadata.

For folder properties on 4,000 files in eight nested directories, eight paired runs gave P50 235.43 ms stock and 241.42 ms laboratory, CPU 218.75 ms in both, peak working set 135.45 vs 131.21 MiB and private bytes 76.41 vs 76.89 MiB. The result does not establish an improvement. The lab [folder traversal](../tests/folder_walk_lab.c) requires further cancellation and progress equivalence. Investigate time around traversal and UI publication before replacing the native walker. Nearest-rank P95 calculated from the retained CSV was 983.13 vs 244.80 ms. Each group has eight samples, so P95 equals the maximum.

## Physical storage and I/O scheduling

The test USB device was a 16.04 GB NTFS Generic Flash Disk connected through USBSTOR, USBHUB3 and Intel USBXHCI, separate from the ADATA SX8200PNP NVMe. One uncached QD1 run measured sequential read 26.12 MiB/s and write 7.00 MiB/s. Write latency P50/P95/P99 was 41.861/588.850/1369.981 ms. USB link speed was not measured. Two paired concurrent-copy/property tests reported stock property completion 1.07–1.18 s and adaptive budget 2.18–4.13 s, with CPU 531–641 vs 781–1125 ms. Peak working set ranges were 132.03–134.16 vs 132.25–132.65 MiB and private bytes 75.93–76.79 vs 76.77 MiB. Keep this policy disabled pending better evidence. See [I/O budget](../src/io_budget.c), [USB results](benchmarks.md), [tests](../tests/io_budget.c). Measurements use small samples and do not establish end-to-end UI input latency.

## Cancellation and lifetime

The lab checks replacement of stale searches, releases watches on fallback, and observes device-removal notifications. Simulated disconnection and PnP handling were exercised, but physical removal during active observation was not. Guarded timer experiments restore instructions on normal close and block reactivation after a forced process exit in isolated windows. See [directory index](../src/index.c), [guard](../src/explorer_activation.c), [test](../tests/explorer-directory-view.ps1), [commit](https://github.com/Pozit1vchic/stdio.sys/commit/3af4293). Microsoft could expose a cancellable, ownership-aware search provider interface. Long-running leak, race, clean-system and crash-recovery coverage remains incomplete.

## Privacy and handoff

The English handoff documents were scanned for common credential patterns, email addresses and Windows user-profile paths. No matches were found. This targeted scan is not a forensic audit of the repository or Git history. ETL, CSV, binary dumps, local build outputs and untracked research files require individual review before transfer. Those files may contain paths, identities and machine metadata. No external message has been sent.

## Source-code licensing

No LICENSE, COPYING or NOTICE file was found among tracked files at the audited revision. Permission to copy, modify or incorporate the source code into Windows has not been established. The copyright holder must provide explicit licensing or permission before source-code reuse. The report presents observations for engineering evaluation.
