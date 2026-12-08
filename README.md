# PSWinKit

**English** | [Русский](README.ru.md)

**PSWinKit** is a growing collection of independent Windows PowerShell utilities. Every utility runs without required command-line parameters and shares a small library for localization, UAC elevation, startup and shutdown.

## Utilities

| Utility | Purpose |
| --- | --- |
| [Remove-Paths](Remove-Paths/README.md) | Interactively and permanently delete selected files and directories, including protected folders |
| [Check-Windows](Check-Windows/README.md) | Check Windows health and optionally repair issues using CHKDSK, DISM and SFC |
| [Check-WinRE](Check-WinRE/README.md) | Inspect system partitions, optimize C: and Recovery, and audit obsolete partitions for removal |

## Requirements and use

**Supported operating systems:** Windows 10/11 and **Windows Server 2016 or later** (including Windows Server 2019, 2022 and 2025); Windows PowerShell 5.1; x86/x64 where supported. Some utilities require administrator privileges. The shared library does not require PowerShell 7 or third-party modules.

**Windows Server 2016 is an ongoing compatibility baseline.** Future changes must continue to work with Windows PowerShell 5.1 and supported APIs/cmdlets available on Server 2016. Newer Windows-only capabilities must be checked before use, with safe handling of unsupported operations. WinRE and disk repair operations depend on system tools and partition layout; see each utility's limitations. This is a maintenance requirement, not a claim of successful runtime testing of every operation on every server edition.

From a PowerShell console in the repository root:

```powershell
.\Remove-Paths\Remove-Paths.ps1
.\Check-Windows\Check-Windows.ps1
.\Check-WinRE\Check-WinRE.ps1
```

For utility-specific instructions and safety warnings, follow the utility link above. You can also invoke a utility from another working directory by using its full script path. Preserve the directory layout; each utility loads `Common/Common.ps1` relative to the script, not to the working directory.

## Installation and updates

### Initial installation

Open Windows PowerShell 5.1 **in the existing directory** where you want to install PSWinKit. Download the repository ZIP to a temporary location, extract it, and run `install.ps1`:

```powershell
$dir = Join-Path $env:TEMP ('PSWinKit-' + [guid]::NewGuid().ToString('N'))
$zip = "$dir.zip"

$url = 'https://github.com/Maxima-Pridex/PSWinKit/archive/refs/heads/main.zip?cacheBust=' + [guid]::NewGuid().ToString('N')
Invoke-WebRequest -Uri $url `
    -Headers @{ 'Cache-Control' = 'no-cache'; 'Pragma' = 'no-cache' } `
    -OutFile $zip -UseBasicParsing -ErrorAction Stop

Expand-Archive -LiteralPath $zip -DestinationPath $dir
& (Join-Path $dir 'PSWinKit-main\install.ps1')
```

For an initial installation from a fresh extracted archive, the installer reads its files and translations from that archive and installs them **directly into the current working directory** (`Get-Location`), **without creating a nested `PSWinKit` folder**. The `PSWinKit-main` folder exists only in the temporary ZIP extraction directory. `update.ps1` is not used for initial installation. During initial installation, `install.ps1` retrieves the latest `main` commit SHA and date from the GitHub API and stores them in `install-info`. If the API is unavailable, the commit information remains unknown.

### Subsequent updates

Run the updater from the existing PSWinKit installation directory:

```powershell
.\update.ps1
```

Alternatively, invoke the installed updater by its full path from any working directory, for example `& 'D:\PSWinKit\update.ps1'`. No destination parameter is required. The updater first looks for a valid PSWinKit `install.psd1` in the directory containing the script; otherwise it uses the current working directory, checking its inventory for version information or treating it as an initial installation if no valid inventory exists. If both contain an installation, the script directory takes precedence. An inventory with unknown commit metadata is still recognized. The updater passes the resolved absolute destination to the freshly downloaded installer via its optional `-TargetPath` parameter. The installer does not search for existing installations: without this parameter it installs into the current working directory, preserving compatibility with older updaters and direct installation.

`update.ps1` compares the installed SHA with the latest commit on GitHub's `main` branch. If they differ or the installed SHA is unknown, it downloads the source archive and invokes a fresh `install.ps1`. When the GitHub API is available, the archive is pinned to a specific commit and its SHA and date are recorded; if the API is unavailable, it falls back to `main.zip` without verified version metadata. The installer does not require elevation unless the destination directory requires it.

Before applying changes, verify the destination and the `INSTALL`, `REPLACE`, `UNCHANGED`, `REMOVE` summary. File results appear in sorted path order **as each SHA-256 check completes**; removal candidates are shown after old-inventory validation. The totals appear after the safety notes, immediately before the final confirmation. The installer preserves unrelated files, skips any path containing a dot-prefixed name (including Git metadata) and does not copy itself. It maintains a locally generated `install.psd1` with an `installed-files` list for removal of obsolete files and a separate `install-info` section containing the verified full commit SHA and UTC commit date. If the GitHub API cannot verify the commit, the fields remain empty; a missing `install-info` is reported as a first installation during the version check. If the file or list is missing or invalid, obsolete-file removal is skipped. File contents are compared with SHA-256; all changes including removals require one confirmation. Existing-version backups and automatic rollback are not provided. Do not manually edit `install.psd1`.

## Project organization

- [`Common/README.md`](Common/README.md) — **full shared API documentation and the development contract**.
- [`Remove-Paths/README.md`](Remove-Paths/README.md) — Remove-Paths usage, behavior and limitations.
- [`Check-Windows/README.md`](Check-Windows/README.md) — Check-Windows usage, safety and limitations.
- [`Check-WinRE/README.md`](Check-WinRE/README.md) — system disk diagnosis and layout optimization.
- [`README.ru.md`](README.ru.md) — this overview in Russian.

The project is available under the [MIT License](LICENSE).

Commit dates are displayed in the Windows local time and regional format. An equal commit SHA skips the file-by-file check; for a manual reinstall use the latest `install.ps1` from the source archive.

Maxima Pridex is a brand of MTG. Business Solutions.
