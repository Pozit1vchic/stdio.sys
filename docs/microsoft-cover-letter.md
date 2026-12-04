# Cover letter to Windows Engineering

Subject: File Explorer search and file-operation performance observations on Windows 11

Dear Windows Engineering team,

We are sharing an engineering investigation of File Explorer search, enumeration and file-operation performance. The report includes controlled experiments, negative results, code references and reproduction guidance.

The test machine ran Windows 11 build 28000 with ExplorerPatcher installed. Windows Search was disabled during the search experiments. We have not independently reproduced the results on clean Windows or other Windows versions. The published stdio Preview leaves standard Explorer operations under Windows control.

The most promising observation was a reduction in first-result latency for a narrowly defined exact-name search when a laboratory patch shortened the debounce timer. Other experiments exposed sequential multi-volume traversal and a tradeoff between latency and CPU in concurrent native copy operations. We would appreciate your assessment of whether these observations reproduce on supported Windows configurations and whether corresponding improvements could be implemented inside the existing Shell.

The report and reproduction guide identify sample counts, measurement methods and limitations. ETL traces, binary dumps and other diagnostic artifacts have not been approved for publication. The project is released under the MIT License. I welcome Microsoft’s use of these findings and implementations to improve Windows. If this research contributes to future File Explorer improvements, I would greatly appreciate an acknowledgment of my contribution.

- Technical report: microsoft-report.md
- Reproduction guide: reproduction.md
- Focused issue drafts: microsoft-community-drafts.md

Thank you for considering these observations.
