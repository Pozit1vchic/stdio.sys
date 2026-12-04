# Drafts for Microsoft Tech Community

## Exact-name search debounce

On Windows 11 build 28000 with ExplorerPatcher and Windows Search disabled, we observed a 500 ms Explorer search debounce in the tested exact-name search path. An isolated experiment using 100 ms reduced first-result P50 from 661.82 to 271.13 ms on 10,000 files. A 10 ms setting regressed rapid query replacement. Could Windows Engineering evaluate an adaptive debounce with cancellation on a clean Windows build? Methods and caveats are in [the report](microsoft-report.md).

## Multi-volume search scheduling

On our modified Windows 11 test machine, a This PC search reached C: after approximately 42 seconds of sequential volume traversal. Rearranging explicit factory scopes did not remove the wait. Could Windows Engineering examine bounded independent scope enumeration and result merging while retaining Shell conditions and access checks? This is a limited experiment, with no clean-Windows confirmation. See [the report](microsoft-report.md).

## Copy orchestration

In an isolated Explorer test, one paste of 1,024 64 KiB files had at most one concurrent CopyFile2. Two separate native pastes reduced P50 from 1833.78 to 1354.36 ms while increasing CPU P50 from 1523.44 to 2250.00 ms. They retained separate operation ownership and cancellation. Could Windows Engineering investigate bounded parallelism inside a single operation while preserving Shell progress, conflicts and Undo? The modified-host setup and limitations are in [the report](microsoft-report.md).
