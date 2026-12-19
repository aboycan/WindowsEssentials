# Changelog

## 2.4.0 (2026-12-19)

### Browser UI
- **All applications are listed**, including freeware such as Google Chrome and Microsoft Edge under *Browsers*, each with a licence badge. FOSS-first now applies to *Select all*, which skips freeware unless *Include freeware in "Select all"* is ticked. Freeware can always be ticked individually.
- **Manual downloads page:** a separate page lists applications without a direct offline download (manual-only and web-installer-only). Each has buttons for its official download pages, which open in a new tab, plus guidance. Rows in the main list link to it. Address: `#manual`.
- **Download progress:** the version and build being downloaded, a percentage and time left for the current file, an overall percentage that includes the current file, and a progress bar with a percentage on the active row.

### Engine
- New `app-resolved` progress event with version, architecture and URL, emitted before each download.
- Catalogue: optional `manualLinks` (label + https URL) for manual and web-installer entries (Visual Studio Community, Eclipse, PostgreSQL, MySQL Workbench, Rust), validated by the catalogue checks.

## 2.3.0 (2026-12-19)

### Browser UI
- New: `WindowsEssentials.bat -UI` (or double-click `WindowsEssentials-UI.bat`) opens a browser interface served by `WindowsEssentialsUI.ps1`:
  - the catalogue by category, with search, licence, package and compatibility filters;
  - selection, **Check sources** and **Download** with live progress for each app, results, log and run summary;
  - settings for the destination, re-download and web installers;
  - GitHub token check, save and remove;
  - opt-in per-app installation with confirmation.
- Security: loopback-only TCP listener on a random port; random session key required on every request; Host and Origin checks; strict CSP with a per-load nonce; no external resources; no inline event handlers.
- The UI server never downloads or installs anything itself. Every run is a separate engine process.
- Fix (found on first Windows run): `WindowsEssentials.bat -UI` failed with "Cannot convert ... PSCustomObject to SwitchParameter" because the UI script's `-UI` switch shared its name with an engine variable. The switch is now an alias of `-LaunchFlag`.

- **Select all / Unselect all** for the list, and **Install** in the bottom bar to install several downloaded apps at once. Silent by default (vendor-documented switches only), with an option to skip or open installers that have no silent switches. A confirmation lists what runs and what is left out, and why. Unverified installers are never part of a batch.

### Engine
- `-InstallApp` accepts several ids (`-InstallApp Git,NodeJS`) and installs them in category install order. New `-SkipNonSilent` skips apps without documented silent switches. `-AllowUnverified` is accepted from the UI for single installs only.
- `-ProgressFile <path>`: writes machine-readable progress as JSON lines (`start`, `plan`, `app-start`, `progress`, `app`, `summary`, `install`, `end`). Implies non-interactive mode.
- `-InstallApp <id>` with `-InstallSilent` / `-AllowUnverified`: installs one downloaded application with the same checks as the install menu. An unverified installer runs only with `-AllowUnverified`, and never prompts.
- `-WebUI`: starts the browser UI from the `.ps1`.
- If GitHub rejects the token in `GITHUB_TOKEN` (expired or revoked), the saved token is used instead, when one exists.
- `Save-WeGitHubToken` split out of `-SetGitHubToken`, so the UI saves tokens the same way.
- `-ResolveOnly` progress is now also written to the text log.

## 2.2.0 (2026-12-19)

### GitHub token as a property
- The GitHub token is now read as a property. Lookup order: the `GITHUB_TOKEN` environment variable, then `GITHUB_TOKEN_PROTECTED` / `GITHUB_TOKEN` in `%APPDATA%\WindowsEssentials\WindowsEssentials.properties`, then `WindowsEssentials.properties` next to the script.
- New `-SetGitHubToken`: hidden prompt, checks the token with GitHub (`/rate_limit`), saves it encrypted with Windows DPAPI for the current user. New `-RemoveGitHubToken` and `-GitHubTokenHelp`.
- Step-by-step instructions are shown when a run needs 10 or more GitHub lookups without a token, and when GitHub refuses with its anonymous limit.
- A token GitHub rejects (HTTP 401: expired or revoked) is reported once. If it came from the `GITHUB_TOKEN` environment variable and a saved token exists, the saved token is used instead; otherwise the run continues without a token.
- Values that don't look like GitHub tokens are ignored with a warning. The token itself is never logged; only its source is.
- Fix: saving the token failed on Windows PowerShell 5.1 when the properties file did not exist yet ("Cannot find path"). The file is now written with .NET directly, and the settings-path list is no longer wrapped twice (the same PowerShell pitfall fixed in 2.1.1).
- Fix: `StaticUrl` entries without `fallbackUrls` (Postman, Docker Desktop, Sysinternals Suite) failed under StrictMode with "The property 'fallbackUrls' cannot be found".

### Catalogue
- **Gradle:** distributions now redirect to GitHub release assets; `github.com` and `release-assets.githubusercontent.com` added to the allowed hosts. The checksum still comes from services.gradle.org.
- **ShareX:** 22.5.0 renamed the installer to `ShareX-<ver>-setup-x64.exe`; the pattern accepts both names.

### GitHub token (continued)
- Added `WindowsEssentials.properties.example`; `WindowsEssentials.properties` is in `.gitignore`.

## 2.1.2 (2026-12-19)

Fixes from the first full `-All -ResolveOnly` run on Windows 11 x64 (Windows PowerShell 5.1).

### Engine
- **GitHub API.** Each repository is fetched once per run and cached, instead of once per architecture tried. When GitHub answers with a rate limit, the tool reads the reset time from GitHub's headers, says when it resets, and makes no further GitHub calls in that run. A rate-limit or network error no longer triggers the same request again for the fallback architecture.
- **`searchReleases`** (new GitHubRelease option). When the latest release lacks the needed package, the tool uses the newest stable release that has it and reports this. PowerShell uses this option.
- **Diagnostics.** A GitHub pattern miss now lists the release's actual installer file names, and `-ResolveOnly` rows with `HostNotAllowed` show the host the download was redirected to.

### Catalogue
- **PowerShell:** 7.7 ships no MSI. The entry now takes the newest MSI release (the 7.6 LTS line) via `searchReleases`.
- **KeePassXC:** 2.8 renamed its files and added ARM64. The patterns are tolerant: the LegacyWindows build is never selected, and the x64 pattern can't match ARM64 files.
- **DBeaver:** new `-windows-x86_64.exe` / `-windows-aarch64.exe` names; ARM64 added.
- **VeraCrypt:** Launchpad URL returned 404. The entry now uses the official 64-bit MSI from the project's GitHub releases.
- **Gradle:** `*.gradle-dn.com` (Gradle's distribution CDN) added to the allowed hosts.

## 2.1.1 (2026-12-19)

### Fixed
- **`Catalogue error: Catalogue validation failed: System.Object[]` on every run.** This was found in the first Windows run (Windows PowerShell). `Test-WeCatalogData` returns its error list as a single array, and `Import-WeCatalog` wrapped it again in `@(...)`, so an empty list counted as one "error". The catalogue itself was valid.
- **Unsupported-architecture detection.** The same double wrap meant this check never fired, both for `-All` planning and for greying out apps in `-List`.
- **Menu options 2 and 3.** These had the same double wrap, so cancelling a category or app choice would have started a download of everything.
- **Catalogue, from the first Windows `-All -ResolveOnly` run:**
  - **Audacity:** 4.x ships MSI installers (x64 and ARM64, no 32-bit), so the asset patterns, package type (MSI) and architectures were updated.
  - **Apache NetBeans:** Apache stopped publishing Windows installers with NetBeans 26, and the community installers are not ASF releases. The entry now downloads the official ASF binary ZIP (SHA-512 verified) as a **Portable** package.
- **Tests.** Pester architecture/selection tests no longer pipe a wrapped array into `Should`. Added a regression test that the shipped catalogue reports zero errors.

## 2.1.0 (2026-12-19): All-in-One download

### Added
- **`-All`** downloads every eligible catalogue application for this PC in one command. Combine it with `-IncludeFreeware`, `-Force`, `-Destination`, `-AllowWebInstaller`, `-ResolveOnly`, `-DownloadOnly` or `-NoInstall`.
- **Up-front download plan** (`New-WeDownloadPlan`, `Get-WePolicySkip`). Before any network access, each application is classified as eligible, excluded by licence, manual-only, web-installer-only or unsupported architecture, and the plan is printed.
- **Grouped final report** with counts and names for each outcome:
  - Downloaded and validated
  - Already present and skipped
  - Failed (with reason)
  - Not attempted (run stopped)
  - Unsupported architecture
  - Manual download only (with the official URL)
  - Web installer only
  - Excluded by licence policy (with licence type)
- **Validation report.** It says how many files matched a vendor checksum and how many have a valid Authenticode signature, and names files that have neither (vouched for only by HTTPS from the official host).
- **Missing-dependency hints.** For example: "Microsoft Visual C++ Redistributable (Freeware) is needed by KeePassXC. Download it with: -App VCRedist".
- **`Logs\RunSummary-<time>.txt`** stores the final report. `DownloadLog.csv` now also records `ExcludedByLicence` and `NotAttempted` rows, so every application in a run is accounted for.
- **Bounded early stop.** The run stops when the destination is full or unwritable (exit code **6**), or when the internet connection is lost (3 consecutive network failures, then a failed connectivity re-test, giving exit code 3). Remaining applications are reported as `NotAttempted`.
- **Tests.** New Pester tests cover the `-All` plan, licence policy, web-installer and manual skips, architecture skips, stop-run classification, argument conflicts, and a static AST check that processes can be started only by the opt-in installer.

### Changed
- `-All` can't be combined with `-App`/`-Category` (an error, not a guess), nor with `-Search`, `-List`, `-Install`, `-Menu` or `-ShowLogs`.
- The "non-FOSS excluded" console line is replaced by the plan line and the report section.
- Menu option 1 is now "Download all eligible software (All-in-One)". Its behaviour is unchanged.
- **Launcher.** Explorer double-click detection no longer pipes `%CMDCMDLINE%` through `echo`, which could break on paths containing `&` or parentheses. A delayed-expansion substring test is used instead. The launcher has new messages for exit codes 3 and 6, plus documentation on quoting paths with spaces.
- Tool version 2.1.0.

### Unchanged (preserved)
- **Catalogue:** schema, all 69 entries and their licence classifications. No catalogue change was needed.
- **Existing operations:** `-App`, `-Category`, `-Search`, `-List`, `-ResolveOnly`, `-Install`, `-Menu` and `-ShowLogs`, plus validation, retries, `.part` handling, host allow-lists, checksum/signature rules and download-only defaults.
- **Defaults:** a `.ps1` run with no selection still downloads all FOSS applications (now the same code path as `-All`), and `WindowsEssentials.bat` with no arguments still opens the menu.

## 2.0.0 (2026-12-19)
- JSON catalogue (69 apps, 15 categories), FOSS-first selection, `-Search`, `-IncludeFreeware`, `-AllowWebInstaller`, `-ResolveOnly`, ZIP/portable/manual handling, download-only by default, catalogue validation scripts and Pester tests.

## 1.0.x (2026-12-19)
- First version (18 apps, PSD1 catalogue). 1.0.1 fixed `The property 'Value' cannot be found` (nullable HTTP date header under strict mode).
