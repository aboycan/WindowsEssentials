# WindowsEssentials

**Set up a Windows machine faster.** WindowsEssentials is a command-line utility that downloads commonly used Windows software from its **official sources**: browsers, developer tools, runtimes, security, networking, database and productivity applications.

**Principles:** official sources only · FOSS-first · download-only by default · no silent installations · security and transparency.

- **69 applications in 15 categories**, defined in a single catalogue (`SoftwareCatalog.json`, mirrored to `SoftwareCatalog.csv`).
- **FOSS-first:** by default only free and open-source software is selected. Freeware, trial, source-available and commercial software is labelled clearly and is only included on request.
- **Download-only:** nothing is installed or executed. Installation is a separate, explicit, confirmed step.
- **Verified downloads:** HTTPS-only redirects to allow-listed vendor hosts. File size, header, SHA-256, the vendor's published checksum and the Authenticode signer are all checked.
- **Honest about packaging:** each entry is labelled *offline installer*, *web installer*, *portable* or *manual download*, and the tool never substitutes one for another.
- Works from **CMD**, **PowerShell** and **Explorer** (double-click), on **Windows PowerShell 5.1** and **PowerShell 7+**. It picks **x64 / ARM64 / x86** builds automatically and needs no extra PowerShell modules or admin rights.

> **Project status:** version 2.0 extends the original downloader. See [docs/TESTING.md](docs/TESTING.md) for exactly what has been tested on Windows and what has only been validated statically. Most catalogue entries have not yet been resolved live on Windows; run `Tests\Test-SourceUrls.ps1` before relying on a specific entry.

---

## Contents

- [Prerequisites](#prerequisites)
- [Quick start](#quick-start)
- [All-in-One download (`-All`)](#all-in-one-download--all)
- [Commands](#commands)
- [GitHub token](#github-token)
- [Browser UI](#browser-ui)
- [Categories and software](#categories-and-software)
- [Licence types and the FOSS-first default](#licence-types-and-the-foss-first-default)
- [Offline, web, portable and manual downloads](#offline-web-portable-and-manual-downloads)
- [Download and security behaviour](#download-and-security-behaviour)
- [Optional installation](#optional-installation)
- [Folders and logs](#folders-and-logs)
- [Troubleshooting](#troubleshooting)
- [Known limitations](#known-limitations)
- [Testing](#testing)
- [Contributing](#contributing)
- [License](#license)

## Prerequisites

| | Supported |
|---|---|
| Windows | Windows 10 (build 10240 or later) and Windows 11 |
| Architecture | x64, ARM64, x86. The native architecture is detected even when PowerShell itself runs under emulation |
| PowerShell | Windows PowerShell 5.1 (built in) or PowerShell 7+ |
| Network | HTTPS access to the vendor hosts in the catalogue. The system proxy is used automatically |
| Privileges | Standard user. Admin rights are requested only if you choose to install something |

## Quick start

1. Download the repository (Code → Download ZIP). **Before extracting**, right-click the ZIP → Properties → **Unblock**. Alternatively, after extracting, run `Get-ChildItem -Recurse | Unblock-File` in the folder.
2. Keep `WindowsEssentials.bat`, `Download-WindowsEssentials.ps1` and `SoftwareCatalog.json` together.
3. Double-click **`WindowsEssentials.bat`** for the menu:

   ```
   =============================================
           WINDOWS ESSENTIALS DOWNLOADER
   =============================================
     1. Download all eligible software (All-in-One)
     2. Download by category
     3. Download individual software
     4. Search software
     5. List available software
     6. Install downloaded software (optional)
     7. View download logs
     8. Exit
   ```

   Or use the commands below from CMD or PowerShell.

## All-in-One download (`-All`)

One command downloads every eligible catalogue application for this PC:

```bat
WindowsEssentials.bat -All                                  :: all eligible FOSS applications
WindowsEssentials.bat -All -IncludeFreeware                 :: + Freeware, Trial, SourceAvailable, Commercial
WindowsEssentials.bat -All -Force                           :: download again even if valid copies exist
WindowsEssentials.bat -All -Destination "D:\My Software"     :: other destination (spaces are fine)
WindowsEssentials.bat -All -AllowWebInstaller               :: also fetch web-installer-only entries (Rust)
WindowsEssentials.bat -All -ResolveOnly                     :: check every source, download nothing
```

How `-All` decides what to download. All of this happens before anything is downloaded, using only the catalogue and the detected architecture:

| Step | Rule | Reported as |
|---|---|---|
| 1 | The catalogue is loaded and validated (the run stops if it is invalid) | – |
| 2 | Licence policy: only `FOSS` by default. `-IncludeFreeware` adds `Freeware`, `Trial`, `SourceAvailable` and `Commercial`. Licence types are never changed by the tool | *Excluded by licence policy* |
| 3 | `Manual` entries are never downloaded; the official page is listed | *Manual download only* |
| 4 | `WebInstaller` entries are not downloaded unless `-AllowWebInstaller` is given, so a bootstrapper is never substituted for an offline installer | *Web installer only* |
| 5 | Entries with no build that runs on this PC's architecture are skipped with the reason | *Unsupported architecture* |
| 6 | Everything else is downloaded and validated, one application at a time | *Downloaded and validated*, *Already present and valid (skipped)* or *Failed* |

What `-All` selects with the current catalogue (69 applications). These counts come from a static dry run of the selection rules, not from a Windows run:

| PC | Default (FOSS) | With `-IncludeFreeware` |
|---|---|---|
| Windows 11 x64 / ARM64 | 49 to download · 16 licence-excluded · 3 manual · 1 web installer | 64 to download · 4 manual · 1 web installer |
| Windows 10 ARM64 | 42 to download · 7 unsupported (no ARM64/x86 build) | 55 to download · 9 unsupported |
| Windows 10 x86 (32-bit) | 32 to download · 17 unsupported (64-bit-only apps) | 42 to download · 22 unsupported |

Behaviour during the run:

- **Download only.** Nothing is installed, launched or executed, no system settings change, and no administrator rights are needed.
- **Progress.** Each application shows its name, version, source URL and a live progress bar with size and speed. With redirected output, a line is printed every 10 %.
- **Failures don't stop the run.** A failed application is reported, and the others continue. Only two conditions stop the run early, marking the remaining applications *Not attempted*:
  - The destination is full or not writable (exit code 6).
  - The internet connection is lost. After 3 consecutive network-type failures the tool re-tests connectivity, and stops if it is gone (exit code 3).
- **Existing files.** Valid files are skipped. With `-Force`, each file is downloaded again to a `.part` file. The old copy is replaced only after the new file passes every check, so a failed `-Force` never destroys a good file.
- **Final report.** The report lists counts and names for every outcome, then an account of how files were validated: vendor checksum matched, valid signature, or neither (then it says that only HTTPS from the official host vouches for the file). It also lists catalogue dependencies that weren't downloaded, for example VCRedist (Freeware) needed by KeePassXC. The same report is saved as `Logs\RunSummary-<time>.txt`, and every application, including skipped and licence-excluded ones, gets a row in `Logs\DownloadLog.csv`.

`-All` can't be combined with `-App` or `-Category` (use one or the other), nor with `-Search`, `-List`, `-Install`, `-Menu` or `-ShowLogs`. Running `Download-WindowsEssentials.ps1` with no selection does the same as `-All`. Running `WindowsEssentials.bat` with no arguments opens the menu, where option 1 runs the All-in-One download.

## Commands

All options work the same in CMD (`WindowsEssentials.bat …`) and PowerShell (`.\Download-WindowsEssentials.ps1 …`).

> **In PowerShell, type `.\` before the file name:** `.\WindowsEssentials.bat -All`. PowerShell does not run files from the current folder by name alone ("The term 'WindowsEssentials.bat' is not recognized"). The examples below are written for CMD.
>
> The ZIP contains a `WindowsEssentials` folder, so `cd` into it after extracting.

```bat
:: Browser interface
WindowsEssentials.bat -UI

:: GitHub token (once; recommended before -All)
WindowsEssentials.bat -SetGitHubToken
WindowsEssentials.bat -GitHubTokenHelp

:: All-in-One
WindowsEssentials.bat -All
WindowsEssentials.bat -All -IncludeFreeware -Destination "D:\My Software"

:: Find software
WindowsEssentials.bat -List
WindowsEssentials.bat -List -Category "Java Development"
WindowsEssentials.bat -Search java
WindowsEssentials.bat -Search "password manager"

:: Download (FOSS-first)
WindowsEssentials.bat -App Firefox
WindowsEssentials.bat -App Git,Python,VSCodium
WindowsEssentials.bat -Category Security
WindowsEssentials.bat -Category Browsers -IncludeFreeware
WindowsEssentials.bat -App Git -DownloadOnly
WindowsEssentials.bat -App 7zip -Destination "D:\Software"
WindowsEssentials.bat -App Rust -AllowWebInstaller
WindowsEssentials.bat -Force -App VLC

:: Everything FOSS for this PC
WindowsEssentials.bat -Category Browsers,Compression,Media,Editors

:: Check sources without downloading
WindowsEssentials.bat -ResolveOnly -App Firefox,Git
WindowsEssentials.bat -ResolveOnly -IncludeFreeware -ReportPath sources.csv

:: Optional, explicit installation of already downloaded installers
WindowsEssentials.bat -Install
```

Running the PowerShell script with no options downloads all FOSS applications. Running the `.bat` with no options opens the menu.

### Options

| Option | Description |
|---|---|
| `-List` | List all applications with licence type, packaging and architectures, plus all categories |
| `-List -Category <names>` | List the applications in one or more categories |
| `-Search <text>` | Search id, name, description, tags, publisher and licence. All words must match |
| `-App <names>` | Download the named applications (comma-separated ids or aliases). **Naming an app explicitly includes it even if it is not FOSS** |
| `-All` | All-in-One: download every eligible application for this PC (see above) |
| `-Category <names>` | Download the FOSS applications of one or more categories |
| *(no selection, `.ps1` only)* | Same as `-All` |
| `-IncludeFreeware` | Also include the `Freeware`, `Trial`, `SourceAvailable` and `Commercial` licence types in `-All` and `-Category` selections |
| `-AllowWebInstaller` | Also download entries that only exist as web installers (bootstrappers) |
| `-Force` | Download again even if a valid file is already present |
| `-Destination <path>` | Absolute folder to use instead of `%USERPROFILE%\Downloads\WindowsEssentials` |
| `-DownloadOnly`, `-NoInstall` | Accepted for scripts and clarity. Downloading never installs anything anyway |
| `-ResolveOnly` | Resolve the current version and URL and check the final host and response without downloading |
| `-ReportPath <file>` | With `-ResolveOnly`: write a CSV report |
| `-Install` | Open the installation menu for downloaded installers (explicit opt-in; see below) |
| `-Menu` | Interactive menu |
| `-ShowLogs` | Recent download and installation log entries |
| `-Help` | Usage help |

Category names are case-insensitive and can be written without spaces (`JavaDevelopment`). These aliases are also accepted:

| Alias | Category |
|---|---|
| `Development`, `Runtimes`, `Languages` | Languages and Runtimes |
| `Java` | Java Development |
| `Utilities`, `Admin` | Windows Administration |
| `RemoteAccess`, `Network` | Networking |
| `API` | API Tools |
| `Testing`, `Automation` | Testing and Automation |

### Exit codes

| Code | Meaning |
|---|---|
| 0 | Success. Everything selected was downloaded or already present; manual-only, web-installer-only, unsupported and licence-excluded entries are reported but are not errors |
| 1 | At least one download or installation failed |
| 2 | Invalid arguments or destination |
| 3 | No internet connection at the start, or connection lost during the run |
| 4 | Unsupported operating system |
| 5 | Unexpected error (see the text log) |
| 6 | Run stopped early: destination full or not writable |

### Environment variables

| Variable | Purpose |
|---|---|
| `GITHUB_TOKEN` | Optional. Overrides the saved GitHub token for this window. Usually you save the token once with `-SetGitHubToken` instead; see [GitHub token](#github-token) |
| `WE_POWERSHELL` | Set to `powershell` to make the `.bat` use Windows PowerShell 5.1 even when PowerShell 7 is installed |

## GitHub token

About 30 catalogue entries look up their latest version through the GitHub API. GitHub allows only 60 anonymous requests per hour, so `-All` (and a second run within the hour) can hit the limit. With a free token the limit is 5000 per hour. The token needs **no permissions**; it only identifies you to GitHub.

The tool reads the token as a property. It looks in this order and uses the first one it finds:

1. The `GITHUB_TOKEN` environment variable (this window only).
2. `GITHUB_TOKEN_PROTECTED` or `GITHUB_TOKEN` in `%APPDATA%\WindowsEssentials\WindowsEssentials.properties` (your Windows user).
3. `GITHUB_TOKEN` in `WindowsEssentials.properties` next to the script (portable copy; see `WindowsEssentials.properties.example`).

When a run needs many GitHub lookups and no token is found, or when GitHub refuses with its limit, the tool prints these steps. You can show them any time with `WindowsEssentials.bat -GitHubTokenHelp`.

**Steps**

1. Sign in at github.com (any free account).
2. Open <https://github.com/settings/personal-access-tokens/new> (Settings → Developer settings → Personal access tokens → Fine-grained tokens → Generate new token).
3. Name it `WindowsEssentials`, pick an expiry (for example 90 days), set **Repository access** to **Public repositories**, leave every permission unchanged, click **Generate token** and copy it (it starts with `github_pat_`).
4. Save it:

   ```bat
   WindowsEssentials.bat -SetGitHubToken
   ```

   Paste the token at the prompt (the input is hidden). The tool checks it with GitHub, then saves it encrypted with Windows DPAPI in `%APPDATA%\WindowsEssentials\WindowsEssentials.properties`. Only your Windows user on this PC can decrypt it. Every later run uses it automatically.

Alternatives: add a plain line `GITHUB_TOKEN=github_pat_...` to one of the properties files, or set `$env:GITHUB_TOKEN = '...'` (PowerShell) or `set GITHUB_TOKEN=...` (CMD) on its own line before running the tool.

To delete the saved token: `WindowsEssentials.bat -RemoveGitHubToken`. To revoke it completely, delete it at <https://github.com/settings/personal-access-tokens>.

The token is never written to logs, reports or the summary; the log records only where it came from. If GitHub rejects it (expired or revoked), the tool says so, continues without it, and tells you how to replace it. Keep the token private: don't paste it into chats, screenshots or issues. `WindowsEssentials.properties` is listed in `.gitignore`.

## Browser UI

WindowsEssentials also has a browser interface. It uses the same engine as the command line, so selection, the FOSS-first licence policy, validation and logs work exactly the same way.

```bat
WindowsEssentials.bat -UI
```

Or double-click **`WindowsEssentials-UI.bat`**. A small console window opens and your default browser shows the page. Keep the console window open while you use the page. Stop it with **Quit** in the page or Ctrl+C in the window. It also stops by itself after 30 minutes without activity.

![Catalogue view](docs/images/ui-catalogue.png)

**What you can do**
- Browse all applications by category, and search by name, publisher, tag or licence. Every application is listed with a licence badge, including freeware such as Chrome and Edge in *Browsers*. FOSS-first applies to selection: *Select all* picks FOSS apps only, unless you tick *Include freeware in "Select all"*. You can always tick a freeware app yourself.
- Tick applications, or use *Select all*. Manual-only applications, web-installer-only applications and applications with no build for this PC can't be ticked.
- **Manual downloads page:** a separate page (*Manual downloads* at the top of the sidebar) lists the applications WindowsEssentials can't download for you, such as Visual Studio Community, Eclipse, PostgreSQL, MySQL Workbench and Rust. Each has buttons that open its official download pages in a new tab, plus a note on what to choose there.
- **Check sources** (the same as `-ResolveOnly`) or **Download**. The run window shows the version being downloaded, a progress bar with a percentage and time left for the current file, overall progress as a percentage, a live log, results grouped by outcome, and buttons to open the folder, the logs and the run summary. **Cancel** stops a run; partly downloaded files resume next time.
- **Settings:** download folder, re-download (`-Force`), web installers (`-AllowWebInstaller`), and the GitHub token (check and save encrypted, or remove).
- **Select all / Unselect all:** *Select all* ticks every downloadable app in the current view (category, search and filters). *Unselect all* clears the whole selection.
- **Install selected (opt-in, silent):** the **Install** button in the bottom bar installs the selected apps that are already downloaded. A confirmation lists, in install order (runtimes first), what will run and how. **Silent** uses each vendor's documented switches. Apps without them are skipped, or open their installer window if you untick *Skip*. Apps not downloaded yet, portable apps and installers that aren't Authenticode-verified are listed as not included. You must tick *Install these N applications on this PC* before anything runs. Results go to `Logs\InstallLog.csv`.
- **Install one app:** enable *Show Install buttons* in Settings for this session. Each install opens a confirmation showing the version, checksum and signature, with a choice of silent or interactive. An installer that isn't Authenticode-verified can only be installed this way, with an extra explicit confirmation. The engine re-checks the file's SHA-256 against the manifest before it runs.

![Download run](docs/images/ui-download.png)

*Screenshots from a test run of the page with sample data.*

**How it works and why it's safe**
- The server runs inside PowerShell and listens on **127.0.0.1 only**, on a random port. Other computers can't connect, and Windows Firewall isn't involved.
- Each start creates a random session key, which is part of the address the browser opens. Every request must carry it. Requests with a foreign `Host` or `Origin` header are refused, which blocks other web pages and DNS rebinding.
- The page is one self-contained file (`ui\index.html`) with a strict Content-Security-Policy and a per-load nonce. It loads nothing from the internet and works offline, apart from the downloads themselves.
- The server never downloads or installs anything itself. Each run starts `Download-WindowsEssentials.ps1` as a separate process with `-ProgressFile`, and that process writes its progress as JSON lines for the page to read. The console tool, the logs (`Logs\`) and `manifest.json` are shared with the command line.
- Options: `WindowsEssentialsUI.ps1 -NoBrowser` (don't open the browser), `-Port <n>` (fixed port; 0 = random), `-IdleMinutes <n>`.

## Categories and software

Licence types other than FOSS are shown in **bold**. *Type* describes the packaging (see [below](#offline-web-portable-and-manual-downloads)). Each "Official source" link points to the vendor page or repository the download comes from.

**Browsers**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `Firefox` | Mozilla Firefox | MPL-2.0 (FOSS) | Offline | EXE | x64, x86, ARM64 | [archive.mozilla.org](https://archive.mozilla.org/pub/firefox/releases/) |
| `Brave` | Brave Browser | MPL-2.0 (FOSS) | Offline | EXE | x64, ARM64, x86 | [github.com](https://github.com/brave/brave-browser/releases/latest) |
| `Chrome` | Google Chrome | Proprietary (Google Chrome Terms of Service) (**Freeware**) | Offline | MSI | x64, x86, ARM64 | [chromeenterprise.google](https://chromeenterprise.google/download/) |
| `Edge` | Microsoft Edge | Proprietary (Microsoft Software License Terms) (**Freeware**) | Offline | MSI | x64, x86, ARM64 | [www.microsoft.com](https://www.microsoft.com/edge/business/download) |

**Compression**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `7Zip` | 7-Zip | LGPL-2.1 (unRAR restriction) (FOSS) | Offline | EXE | x64, x86, ARM64 | [github.com](https://github.com/ip7z/7zip/releases/latest) |
| `PeaZip` | PeaZip | LGPL-3.0 (FOSS) | Offline | EXE | x64, x86 | [github.com](https://github.com/peazip/PeaZip/releases/latest) |
| `WinRAR` | WinRAR | Proprietary shareware (**Trial**) | Offline | EXE | x64, x86, ARM64 | [www.rarlab.com](https://www.rarlab.com/download.htm) |

**Media**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `VLC` | VLC Media Player | GPL-2.0 (FOSS) | Offline | EXE | x64, x86, ARM64 | [www.videolan.org](https://www.videolan.org/vlc/download-windows.html) |
| `MPC-HC` | MPC-HC (clsid2 fork) | GPL-3.0 (FOSS) | Offline | EXE | x64, x86 | [github.com](https://github.com/clsid2/mpc-hc/releases/latest) |
| `HandBrake` | HandBrake | GPL-2.0 (FOSS) | Offline | EXE | x64, ARM64 | [github.com](https://github.com/HandBrake/HandBrake/releases/latest) |
| `Audacity` | Audacity | GPL-3.0 (FOSS) | Offline | MSI | x64, ARM64 | [github.com](https://github.com/audacity/audacity/releases/latest) |
| `OBSStudio` | OBS Studio | GPL-2.0 (FOSS) | Offline | EXE | x64 | [github.com](https://github.com/obsproject/obs-studio/releases/latest) |

**Editors**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `NotepadPlusPlus` | Notepad++ | GPL-3.0 (FOSS) | Offline | EXE | x64, x86, ARM64 | [github.com](https://github.com/notepad-plus-plus/notepad-plus-plus/releases/latest) |
| `VSCodium` | VSCodium | MIT (FOSS) | Offline | EXE | x64, ARM64 | [github.com](https://github.com/VSCodium/vscodium/releases/latest) |
| `VSCode` | Visual Studio Code | Proprietary (Microsoft Software License); source is MIT (**Freeware**) | Offline | EXE | x64, ARM64 | [code.visualstudio.com](https://code.visualstudio.com/Download) |
| `WinMerge` | WinMerge | GPL-2.0 (FOSS) | Offline | EXE | x64, x86, ARM64 | [github.com](https://github.com/WinMerge/winmerge/releases/latest) |

**IDEs**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `NetBeans` | Apache NetBeans | Apache-2.0 (FOSS) | Portable | ZIP | Any | [netbeans.apache.org](https://netbeans.apache.org/front/main/download/) |
| `IntelliJIDEA` | IntelliJ IDEA | Proprietary (JetBrains EULA); free tier (**Freeware**) | Offline | EXE | x64, ARM64 | [www.jetbrains.com](https://www.jetbrains.com/idea/download/) |
| `VisualStudioCommunity` | Visual Studio Community | Proprietary (free for individuals, OSS, education, small teams) (**Freeware**) | Manual | EXE | x64, ARM64 | [visualstudio.microsoft.com](https://visualstudio.microsoft.com/downloads/) |
| `EclipseIDE` | Eclipse IDE | EPL-2.0 (FOSS) | Manual | ZIP | x64, ARM64 | [www.eclipse.org](https://www.eclipse.org/downloads/packages/) |

**Languages and Runtimes**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `Python` | Python 3 | PSF-2.0 (FOSS) | Offline | EXE | x64, x86, ARM64 | [www.python.org](https://www.python.org/downloads/windows/) |
| `NodeJS` | Node.js LTS | MIT (FOSS) | Offline | MSI | x64, ARM64, x86 | [nodejs.org](https://nodejs.org/en/download) |
| `Go` | Go | BSD-3-Clause (FOSS) | Offline | MSI | x64, ARM64, x86 | [go.dev](https://go.dev/dl/) |
| `Rust` | Rust (rustup-init) | MIT / Apache-2.0 (FOSS) | WebInstaller | EXE | x64, ARM64, x86 | [rustup.rs](https://rustup.rs/) |
| `DotNetSDK` | .NET SDK (latest LTS) | MIT (FOSS) | Offline | EXE | x64, x86, ARM64 | [dotnet.microsoft.com](https://dotnet.microsoft.com/download) |
| `DotNetDesktopRuntime` | .NET Desktop Runtime (latest LTS) | MIT (FOSS) | Offline | EXE | x64, x86, ARM64 | [dotnet.microsoft.com](https://dotnet.microsoft.com/download) |
| `VCRedist` | Microsoft Visual C++ Redistributable v14 (native) | Proprietary (Microsoft redistributable) (**Freeware**) | Offline | EXE | x64, x86, ARM64 | [learn.microsoft.com](https://learn.microsoft.com/cpp/windows/latest-supported-vc-redist) |
| `VCRedistX86` | Microsoft Visual C++ Redistributable v14 x86 (32-bit apps) | Proprietary (Microsoft redistributable) (**Freeware**) | Offline | EXE | x86 | [learn.microsoft.com](https://learn.microsoft.com/cpp/windows/latest-supported-vc-redist) |

**Java Development**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `TemurinJDK` | Eclipse Temurin JDK (latest LTS) | GPL-2.0 with Classpath Exception (FOSS) | Offline | MSI | x64, ARM64, x86 | [adoptium.net](https://adoptium.net/temurin/releases/) |
| `Maven` | Apache Maven | Apache-2.0 (FOSS) | Portable | ZIP | Any | [maven.apache.org](https://maven.apache.org/download.cgi) |
| `Gradle` | Gradle | Apache-2.0 (FOSS) | Portable | ZIP | Any | [gradle.org](https://gradle.org/releases/) |

**Security**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `KeePassXC` | KeePassXC | GPL-3.0 (FOSS) | Offline | MSI | x64, ARM64 | [github.com](https://github.com/keepassxreboot/keepassxc/releases/latest) |
| `VeraCrypt` | VeraCrypt | Apache-2.0 / TrueCrypt License 3.0 (FOSS) | Offline | MSI | x64 | [github.com](https://github.com/veracrypt/VeraCrypt/releases/latest) |
| `Gpg4win` | Gpg4win | GPL-2.0+ (FOSS) | Offline | EXE | Any | [gpg4win.org](https://gpg4win.org/download.html) |

**Networking**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `Wireshark` | Wireshark | GPL-2.0 (FOSS) | Offline | EXE | x64, ARM64 | [www.wireshark.org](https://www.wireshark.org/download.html) |
| `Nmap` | Nmap | Nmap Public Source License (NPSL) (**SourceAvailable**) | Offline | EXE | Any | [nmap.org](https://nmap.org/download.html) |
| `PuTTY` | PuTTY | MIT (FOSS) | Offline | MSI | x64, x86, ARM64 | [www.chiark.greenend.org.uk](https://www.chiark.greenend.org.uk/~sgtatham/putty/latest.html) |
| `WinSCP` | WinSCP | GPL-3.0 (FOSS) | Offline | EXE | Any | [winscp.net](https://winscp.net/eng/downloads.php) |
| `AngryIPScanner` | Angry IP Scanner | GPL-2.0 (FOSS) | Offline | EXE | Any | [github.com](https://github.com/angryip/ipscan/releases/latest) |

**API Tools**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `Bruno` | Bruno | MIT (FOSS) | Offline | EXE | x64, ARM64 | [github.com](https://github.com/usebruno/bruno/releases/latest) |
| `Insomnia` | Insomnia | Apache-2.0 (FOSS) | Offline | EXE | x64 | [github.com](https://github.com/Kong/insomnia/releases/latest) |
| `Postman` | Postman | Proprietary (Postman Terms) (**Freeware**) | Offline | EXE | x64 | [www.postman.com](https://www.postman.com/downloads/) |

**Databases**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `DBeaver` | DBeaver Community | Apache-2.0 (FOSS) | Offline | EXE | x64, ARM64 | [github.com](https://github.com/dbeaver/dbeaver/releases/latest) |
| `HeidiSQL` | HeidiSQL | GPL-2.0 (FOSS) | Offline | EXE | x64 | [github.com](https://github.com/HeidiSQL/HeidiSQL/releases/latest) |
| `DBBrowserSQLite` | DB Browser for SQLite | MPL-2.0 / GPL-3.0 (FOSS) | Offline | MSI | x64, x86 | [github.com](https://github.com/sqlitebrowser/sqlitebrowser/releases/latest) |
| `MongoDBCompass` | MongoDB Compass | SSPL-1.0 (**SourceAvailable**) | Offline | EXE | x64 | [github.com](https://github.com/mongodb-js/compass/releases/latest) |
| `PostgreSQL` | PostgreSQL (EDB installer) | PostgreSQL License (FOSS) | Manual | EXE | x64 | [www.postgresql.org](https://www.postgresql.org/download/windows/) |
| `MySQLWorkbench` | MySQL Workbench | GPL-2.0 (FOSS) | Manual | MSI | x64 | [dev.mysql.com](https://dev.mysql.com/downloads/workbench/) |

**DevOps**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `Git` | Git for Windows | GPL-2.0 (FOSS) | Offline | EXE | x64, ARM64, x86 | [github.com](https://github.com/git-for-windows/git/releases/latest) |
| `GitHubCLI` | GitHub CLI | MIT (FOSS) | Offline | MSI | x64, ARM64, x86 | [github.com](https://github.com/cli/cli/releases/latest) |
| `PodmanDesktop` | Podman Desktop | Apache-2.0 (FOSS) | Offline | EXE | x64, ARM64 | [github.com](https://github.com/podman-desktop/podman-desktop/releases/latest) |
| `DockerDesktop` | Docker Desktop | Proprietary (Docker Subscription Service Agreement) (**Commercial**) | Offline | EXE | x64, ARM64 | [docs.docker.com](https://docs.docker.com/desktop/setup/install/windows-install/) |
| `Terraform` | Terraform | Business Source License 1.1 (**SourceAvailable**) | Portable | ZIP | x64, ARM64, x86 | [developer.hashicorp.com](https://developer.hashicorp.com/terraform/install) |
| `Kubectl` | kubectl | Apache-2.0 (FOSS) | Portable | EXE | x64, ARM64, x86 | [kubernetes.io](https://kubernetes.io/docs/tasks/tools/install-kubectl-windows/) |
| `Helm` | Helm | Apache-2.0 (FOSS) | Portable | ZIP | x64, ARM64 | [github.com](https://github.com/helm/helm/releases) |

**Testing and Automation**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `JMeter` | Apache JMeter | Apache-2.0 (FOSS) | Portable | ZIP | Any | [jmeter.apache.org](https://jmeter.apache.org/download_jmeter.cgi) |
| `k6` | Grafana k6 | AGPL-3.0 (FOSS) | Offline | MSI | x64 | [github.com](https://github.com/grafana/k6/releases/latest) |
| `AutoHotkey` | AutoHotkey v2 | GPL-2.0 (FOSS) | Offline | EXE | Any | [github.com](https://github.com/AutoHotkey/AutoHotkey/releases/latest) |

**Windows Administration**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `PowerShell` | PowerShell 7 (MSI, LTS line) | MIT (FOSS) | Offline | MSI | x64, x86, ARM64 | [github.com](https://github.com/PowerShell/PowerShell/releases/latest) |
| `PowerToys` | Microsoft PowerToys | MIT (FOSS) | Offline | EXE | x64, ARM64 | [github.com](https://github.com/microsoft/PowerToys/releases/latest) |
| `SysinternalsSuite` | Sysinternals Suite | Proprietary (Sysinternals Software License Terms) (**Freeware**) | Portable | ZIP | x64, ARM64, x86 | [learn.microsoft.com](https://learn.microsoft.com/sysinternals/downloads/sysinternals-suite) |
| `Everything` | Everything Search | Proprietary freeware (voidtools licence) (**Freeware**) | Offline | EXE | x64, x86 | [www.voidtools.com](https://www.voidtools.com/downloads/) |

**Productivity**

| App ID | Application | Licence | Type | Package | Architectures | Official source |
|---|---|---|---|---|---|---|
| `LibreOffice` | LibreOffice | MPL-2.0 (FOSS) | Offline | MSI | x64, ARM64 | [www.libreoffice.org](https://www.libreoffice.org/download/download-libreoffice/) |
| `Thunderbird` | Mozilla Thunderbird | MPL-2.0 (FOSS) | Offline | EXE | x64, x86 | [archive.mozilla.org](https://archive.mozilla.org/pub/thunderbird/releases/) |
| `SumatraPDF` | SumatraPDF | GPL-3.0 (FOSS) | Offline | EXE | x64, ARM64, x86 | [www.sumatrapdfreader.org](https://www.sumatrapdfreader.org/download-free-pdf-viewer) |
| `ShareX` | ShareX | GPL-3.0 (FOSS) | Offline | EXE | x64, ARM64 | [github.com](https://github.com/ShareX/ShareX/releases/latest) |
| `Flameshot` | Flameshot | GPL-3.0 (FOSS) | Offline | MSI | x64 | [github.com](https://github.com/flameshot-org/flameshot/releases/latest) |
| `Joplin` | Joplin | AGPL-3.0 (FOSS) | Offline | EXE | Any | [github.com](https://github.com/laurent22/joplin/releases/latest) |
| `Obsidian` | Obsidian | Proprietary (Obsidian Terms of Service) (**Freeware**) | Offline | EXE | Any | [github.com](https://github.com/obsidianmd/obsidian-releases/releases/latest) |

The full metadata for every entry is in `SoftwareCatalog.json`, with a spreadsheet-friendly copy in `SoftwareCatalog.csv`. It covers the description, publisher, download method, dependencies, notes, signature policy and source-check status.

## Licence types and the FOSS-first default

| `licenseType` | Meaning | Selected by default? |
|---|---|---|
| `FOSS` | OSI-approved open-source licence | **Yes** |
| `Freeware` | Proprietary, free of charge (e.g. Chrome, VS Code binaries, Sysinternals) | No |
| `Trial` | Proprietary trial/shareware (WinRAR) | No |
| `SourceAvailable` | Source published under a non-OSI licence (Terraform BUSL, MongoDB Compass SSPL, Nmap NPSL) | No |
| `Commercial` | Proprietary with paid tiers or usage restrictions (Docker Desktop) | No |

Non-FOSS software is included only when you use `-IncludeFreeware`, or when you name the application with `-App`, which counts as an explicit request. Whenever non-FOSS entries are left out of a selection, the tool lists them so you know what was excluded.

FOSS alternatives are included where they exist: VSCodium for VS Code, Podman Desktop for Docker Desktop, PeaZip and 7-Zip for WinRAR, and Firefox or Brave for Chrome.

## Offline, web, portable and manual downloads

| `distribution` | What you get | Default behaviour |
|---|---|---|
| `Offline` | A full standalone installer. It installs without internet, and the version is fixed | Downloaded |
| `WebInstaller` | A small bootstrapper that downloads the real software during setup | **Not downloaded.** The tool reports `WebInstallerOnly`; use `-AllowWebInstaller` to fetch the bootstrapper anyway |
| `Portable` | A ZIP or single executable with nothing to install (NetBeans, Maven, Gradle, JMeter, Terraform, kubectl, Helm, Sysinternals) | Downloaded |
| `Manual` | No stable direct download, for example a version picker or a sign-in page | **Not downloaded.** The official page is shown and logged as `ManualOnly` |

The tool never silently swaps a web installer in for an offline one. Where a vendor offers both, the catalogue points at the offline package:

- Chrome Enterprise MSI instead of `ChromeSetup.exe`
- Firefox's full installer instead of the stub
- Brave's `StandaloneSetup`
- Audacity's GitHub installer instead of the Muse Hub bootstrapper

Current web-installer or manual entries:

- **Rust** (`rustup-init` downloads the toolchain)
- **Visual Studio Community** (bootstrapper only; build an offline layout with `--layout`)
- **Eclipse IDE** (package choice and mirror selection on eclipse.org)
- **PostgreSQL** (EDB version picker)
- **MySQL Workbench** (Oracle download page)

## Download and security behaviour

A successful HTTP response is **never** treated as proof of a good download. For every file:

1. **HTTPS only.** Redirects are followed manually (up to 10) and any `http://` hop is refused. TLS 1.2 is enabled on Windows PowerShell 5.1. Certificate validation and Windows security controls are never bypassed.
2. **Official source.** The final host after redirects must match the entry's `allowedHosts` (vendor domains, the vendor's GitHub releases, or the vendor's documented CDN).
3. **Response.** It must be a 2xx status, and `text/html` responses are rejected.
4. **Completeness.** The bytes received must equal `Content-Length`. A stalled connection times out after 60 s. Up to **3 attempts** are made with back-off, resuming with HTTP Range. If all attempts fail, the partial file is **deleted**.
5. **Content.** The file must reach a minimum size and have the right header: `MZ` for EXE, the OLE signature for MSI, `PK` for ZIP. HTML/XML is rejected.
6. **Checksum.** SHA-256 is always calculated and logged. When the vendor publishes a checksum (GitHub asset digests, SHA256SUMS, `.sha256`/`.sha512` files, API fields), the file must match it exactly.
7. **Authenticode** (EXE/MSI). The signature status and signer are recorded. For entries marked `signature.required` (Microsoft, Mozilla, Google, Git for Windows, Python, PuTTY, WinSCP, VLC, LibreOffice, WinRAR), the signature must be `Valid` and the signer must match the publisher. `HashMismatch` always fails. ZIP files can't carry Authenticode signatures, which is reported as `NotApplicable`.
8. **Mirror networks.** VLC and LibreOffice may come from vendor mirrors, which are accepted only with **both** the vendor's published checksum and a valid vendor signature.

Downloads are written as `<name>.part` and renamed only after every check passes. Output file names are sanitised, and paths can't escape the destination folder.

**Re-runs are safe.** If the current release is already present and still passes validation, it is skipped. For permalink sources with no version in the URL, the tool compares the server's size, ETag and Last-Modified with `manifest.json`.

## Optional installation

Installation is **disabled by default** and never happens as a side effect of downloading. To install files you already downloaded, opt in explicitly:

```bat
WindowsEssentials.bat -Install
```

or use menu option 6. Then:

1. Choose all, a selection (e.g. `1,3,5-7`) or one application. Portable and manual items are never offered.
2. Choose **S** (silent) or **I** (interactive).
   - Silent mode uses only switches that the vendor or installer framework documents (see `install.docsUrl`).
   - Entries without documented switches always open their normal setup wizard.
   - No optional bundled software is selected.
3. Confirm the list with **Y**.

Before each installer runs, its SHA-256 is compared with the manifest and its signature is checked again. An installer that needs a signature but fails the check is blocked. An unverified installer needs you to type `YES`. Admin rights are requested per installer, through UAC, only when needed. Results go to `Logs\InstallLog.csv`.

## Folders and logs

```
%USERPROFILE%\Downloads\WindowsEssentials\
├── Browsers\                 Firefox_<ver>_x64.exe ...
├── Languages and Runtimes\   Python_<ver>_x64.exe, NodeJS_<ver>_x64.msi ...
├── Java Development\         TemurinJDK_<ver>_x64.msi, apache-maven_<ver>_Any.zip ...
├── ...                       (a folder per category, created on first use)
├── Logs\
│   ├── DownloadLog.csv                 one row per app per run
│   ├── InstallLog.csv                  one row per installation
│   ├── RunSummary-<time>.txt           final report of a download run
│   ├── WindowsEssentials-<time>.log    full text log of a run
│   └── Install-<App>-<time>.log        verbose MSI log
└── manifest.json             current verified file per app (version, SHA-256, signature, source)
```

`DownloadLog.csv` records the timestamp, app, licence type, distribution, version, architecture, URL, final URL, file name, size, SHA-256, checksum status and source, signature status, signer, status and error. The status is one of:

| Status | Meaning |
|---|---|
| `Downloaded` | Downloaded and passed every check |
| `Skipped` | A valid copy of the current release was already present |
| `Failed` | Resolving, downloading or validation failed. The error column says why |
| `ManualOnly` | Must be downloaded manually; the official page is logged |
| `WebInstallerOnly` | Only a web installer exists and `-AllowWebInstaller` wasn't given |
| `Incompatible` | The vendor has no build that runs on this PC's architecture (shown as "Unsupported architecture") |
| `ExcludedByLicence` | Not FOSS and `-IncludeFreeware` wasn't given |
| `NotAttempted` | The run stopped early (destination full or connection lost) before this application |

File names include version and architecture, so new releases sit next to old ones. Old versions are not deleted automatically.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| *"running scripts is disabled on this system"* | Use the `.bat` launcher, or unblock the files (`Get-ChildItem -Recurse \| Unblock-File`) |
| Exit code 3, "No internet connection" | No HTTPS access to microsoft.com, github.com or google.com. Check the network, VPN or proxy |
| `HTTP 403 … GitHub API rate limit` | Over 60 GitHub API calls per hour from your IP. Add a token (`WindowsEssentials.bat -SetGitHubToken`, see [GitHub token](#github-token)) or wait until the reset time shown |
| `GitHub rejected the token … (expired or revoked)` | Create a new token and run `WindowsEssentials.bat -SetGitHubToken` again |
| `The saved GitHub token … can't be decrypted` | It was saved by another Windows user or on another PC. Run `-SetGitHubToken` again |
| `… page layout may have changed` | A version is read from a vendor web page (WinRAR, Everything, VLC, WinSCP, Wireshark, Nmap, NetBeans, JMeter, Maven, VeraCrypt, Gpg4win, LibreOffice, SumatraPDF) and the page changed. Update the pattern in `SoftwareCatalog.json` and run `Tests\Test-Catalog.ps1` |
| `… has no asset matching …` | A GitHub project renamed its release files. Update `assetPatterns` (add the real name to `Tests\AssetNameSamples.json`) |
| `Download host 'x' is not an approved source` | A redirect went somewhere unexpected (captive portal, proxy block page or a vendor CDN change). Add the host to `allowedHosts` only after confirming it belongs to the vendor |
| `Checksum mismatch` | The file differs from what the vendor published. It is deleted; try again on another network if it keeps happening |
| `Authenticode signature required but status is 'NotTrusted'/'UnknownError'` | Outdated root certificates (run Windows Update) or TLS inspection on the network |
| `Signed by '…', which differs from the expected publisher pattern` (warning) | The vendor's certificate subject differs from the catalogue pattern. Check, then update `signature.subjectPattern` |
| `Download stalled` / `Connection interrupted` | Retried 3 times with resume. Run again; the partial file is cleaned up |
| Paths with spaces from CMD | Quote them: `-Destination "D:\My Software"`. Don't end a quoted path with a backslash (`"D:\Soft\"`), because Windows treats `\"` as an escaped quote |
| An installer exits with 1603 | Generic MSI failure. See `Logs\Install-<App>-<time>.log`, search `return value 3` |

## Known limitations

- **Live coverage.** Most entries have been validated statically but not yet resolved on Windows. See [docs/TESTING.md](docs/TESTING.md) and run `Tests\Test-SourceUrls.ps1`.
- **Page-scraped versions** depend on vendor page layouts, and a redesign breaks detection until the catalogue pattern is updated. The failure is reported; nothing is guessed.
- **No vendor checksum** is published for some sources (Chrome, WinRAR, Everything, VC++ Redistributable, VeraCrypt, Gpg4win, SumatraPDF, Postman, Docker Desktop, Sysinternals). Where a signature is required, it compensates. Otherwise the tool warns that integrity rests on HTTPS from the official host alone.
- **Not every vendor signs its installers reliably** (7-Zip, several GitHub projects). Signatures are recorded but not enforced for those entries; publisher patterns marked as not required only produce warnings.
- **OpenPGP / Sigstore signatures** (Python, Gpg4win, HandBrake `.sig` files) aren't verified, because Windows has no built-in tool for them.
- **Moving targets:**
  - Python is moving to the "Python install manager", and the tool uses the newest release that still ships the classic installer.
  - JetBrains changed IntelliJ IDEA's distribution in 2025.
  - Node.js and Git for Windows are phasing out 32-bit builds.
- **Dependencies are informational.** For example, HandBrake needs the .NET Desktop Runtime and Maven needs a JDK. The tool lists them but doesn't download them automatically.
- **Licence classification** is a best-effort summary. Read the vendor's licence before using software commercially.

## Testing

```powershell
# Static (no network, any OS with PowerShell):
.\Tests\Test-Catalog.ps1                                         # schema, ids, URLs, regexes, asset-name samples, CSV sync
Invoke-Pester .\Tests\WindowsEssentials.Tests.ps1 -Output Detailed  # unit tests (Pester 5; run on Windows)

# Live (Windows, network; reads headers only, downloads nothing):
.\Tests\Test-SourceUrls.ps1
```

[docs/TESTING.md](docs/TESTING.md) has the full release checklist, a list of what is tested statically versus at runtime, and the current test status.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Contributions that add an application, fix a source or improve a resolver are welcome. Every entry must use an official source and carry an accurate licence type.

## License

MIT. See [LICENSE](LICENSE). The downloaded applications are licensed by their vendors under their own terms. This project redistributes no third-party software.
