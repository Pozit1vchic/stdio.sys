# stdio.sys

stdio.sys is a C17 Windows file-operation and Explorer research project. The published Windows x64 Preview provides an on-demand command-line tool and optional manually registered Explorer commands. Installing it leaves Explorer search and standard file operations under Windows control. The experimental search and timing patches described in the research are not part of the Preview.

Read the [Microsoft engineering report](docs/microsoft-report.md), [reproduction guide](docs/reproduction.md), [measurement record](docs/benchmarks.md) and [Russian documentation](README.ru.md). The last two include Russian text. [Releases](https://github.com/Pozit1vchic/stdio.sys/releases) contain the Preview archive and SHA-256 checksum.

Extract the archive and run `./install.ps1` in 64-bit PowerShell. Uninstall using `& (Join-Path $env:LOCALAPPDATA 'Programs\stdio-preview\install.ps1') -Uninstall`. If the optional extension was registered manually, unregister the same DLL before uninstalling. See the Russian documentation for detailed commands and limitations.

The main measurement machine ran Windows 11 build 28000 with ExplorerPatcher, and Windows Search was disabled during the search experiments. Clean Windows and additional Windows versions were not independently verified. The project is experimental and does not establish a general Explorer speedup.

## License

The project is licensed under the [MIT License](LICENSE), copyright 2026 Pozit1vchic. Windows SDK tools, system libraries and independently obtained diagnostic tools are governed by their respective licenses.
