# Testing WindowsEssentials

This document separates **static validation** (no network, no Windows needed) from **runtime testing** (real Windows, real downloads). A feature counts as tested only after it has actually been run and its result checked.

## Status of 2.0.0 (catalogue 2026-12-19)

### Done

| What | How | Result |
|---|---|---|
| Catalogue JSON parses; required fields, ids, categories, enums | Generated and checked with Python while authoring | Pass (69 apps, 15 categories, no duplicate ids) |
| Every regex in the catalogue compiles | Python `regex` module (.NET `\k<name>` translated) | Pass (79 patterns) |
| GitHub asset patterns against **real asset names** and decoys (`Tests/AssetNameSamples.json`) | Python `regex` module | Pass (69 checks: 12 apps, with each pattern's match and reject cases) |
| WinRAR/Everything/VLC scrape patterns on sample strings (stable vs beta, localised and Lite variants) | Python `regex` module | Pass |
| PowerShell brace/parenthesis balance, ASCII-only, no PS 7-only syntax | Text scan | Pass |
| **Runtime (v1 code path):** Chrome and Firefox resolve on Windows 11 x64 build 26300, Windows PowerShell 5.1 | User test run, 2026-12-19 | Chrome resolved v160.0.8195.45; Firefox resolved v162.0.1 and downloaded ~60 MB before a bug (`.Value` on a nullable date) stopped it. The bug is fixed but the fix has not been re-run |

### Not done yet

These need to be run on Windows:

- **PowerShell parsing.** The scripts haven't been parsed by PowerShell, because PowerShell wasn't available in the authoring environment.
- `Tests/Test-Catalog.ps1` and the Pester suite haven't been executed.
- **Live resolution** of the other 67 entries (`Tests/Test-SourceUrls.ps1`).
- Full download-and-validate runs, interrupted downloads, signature checks, installation, and the CMD/PowerShell × 5.1/7 × x64/ARM64 matrix below.

Each entry's `sourceCheck.status` in `SoftwareCatalog.json` records what has been verified for it.

## 2.1.0 All-in-One (`-All`): test report

### Static checks performed while building 2.1.0
No Windows involved.

| Check | Result |
|---|---|
| Brace/parenthesis balance of every `.ps1`, ASCII-only, no PowerShell 7-only syntax (`??`, `?.`, `&&`, `-AsHashtable`, `-Parallel`) | Pass |
| Catalogue rules (Python mirror of `Test-WeCatalogData`/`Test-Catalog.ps1`), unchanged catalogue | Pass, 0 errors |
| Asset-name samples and regex compilation (unchanged from 2.0) | Pass (69 checks, 79 patterns) |
| **Dry run of the `-All` selection rules** (Python re-implementation of `Select-WeApps` + `New-WeDownloadPlan` + `Get-WeArchCandidates`) on the real catalogue | Every entry lands in exactly one group for every architecture. Win 11 x64: 49 eligible, 16 licence-excluded, 3 manual, 1 web installer, 0 unsupported. With `-IncludeFreeware`: 64 / 0 / 4 / 1 / 0. Win 10 x86: 32 eligible, 17 unsupported |
| Launcher: `%*` used only in the command line itself (not in `REM` lines), all paths quoted | Pass (text review) |

### Not executed on Windows yet
- The 2.1.0 PowerShell code has **not** run on Windows or been parsed by PowerShell. PowerShell wasn't available in the build environment, which was a Linux container plus your Mac's Linux shell.
- The new Pester tests haven't been run.
- None of the acceptance criteria below have been verified on Windows.

### Acceptance criteria for `-All` (run on Windows)

| # | Criterion | How to verify | Automated by | Result |
|---|---|---|---|---|
| 1 | `-All` selects only eligible FOSS apps by default | `-All -ResolveOnly`; plan line; Pester *All-in-One plan* | Pester | ☐ |
| 2 | `-All -IncludeFreeware` follows the licence policy | Report says "FOSS + Freeware, Trial, SourceAvailable, Commercial"; 0 licence-excluded | Pester | ☐ |
| 3 | `-All -Force` redownloads safely | Run `-All` twice, then `-All -Force`: files downloaded again; interrupt one `-Force` download → old file still present | manual | ☐ |
| 4 | `-All -Destination` writes there | `-All -Destination "D:\WE Test"` → category folders under `D:\WE Test` | manual | ☐ |
| 5 | Unsupported-architecture and manual entries skipped and reported | Report sections *Unsupported architecture* (e.g. 32-bit VM) and *Manual download only* | Pester + manual | ☐ |
| 6 | A failed download isn't counted as a success and doesn't stop others | Block one host (e.g. `nodejs.org` in `hosts`) → that app *Failed*, others continue, exit 1 | manual | ☐ |
| 7 | Valid files skipped unless `-Force` | Second `-All` run: all *Already present* | manual | ☐ |
| 8 | Checksum/signature results reported accurately | Compare the report's validation section with `DownloadLog.csv` columns | manual | ☐ |
| 9 | Nothing executed or installed | Pester *Download-only guarantee* (AST) + check *Programs and Features* is unchanged after `-All` | Pester + manual | ☐ |
| 10 | Existing commands still work | `-App`, `-Category`, `-Search`, `-List`, `-ResolveOnly`, `-Install`, menu | Pester (partly) + manual | ☐ |
| 11 | Launcher works from a path with spaces | Copy the project to `C:\Test Folder (x86) & More\WE`, then run `WindowsEssentials.bat -All -ResolveOnly` from CMD and by double-click | manual | ☐ |
| 12 | Logs and summary reflect the run | `RunSummary-*.txt`, `DownloadLog.csv` (one row per app, incl. excluded), text log | manual | ☐ |
| + | Disk full → stops with exit 6, remaining *Not attempted* | `-All -Destination` on a small USB stick / VHD | manual | ☐ |
| + | Connection lost → stops with exit 3 | Disable the network adapter mid-run | manual | ☐ |

## Static validation (any OS)

```powershell
.\Tests\Test-Catalog.ps1
Invoke-Pester .\Tests\WindowsEssentials.Tests.ps1 -Output Detailed
.\Tools\Export-CatalogCsv.ps1 -Check
```

`Test-Catalog.ps1` checks:

- the schema and allowed values
- duplicate ids and aliases
- that every URL is HTTPS
- the per-architecture map coverage
- that regexes compile and version patterns have a `(?<ver>)` group
- that template placeholders resolve
- the asset-name samples
- that every category is non-empty
- that the CSV matches the JSON

Run the Pester tests on Windows. A few of them rely on Windows path and file-name rules.

## Runtime testing (Windows)

### Release checklist

Mark a box only after running the step and confirming the result.

| # | Area | Steps | Expected |
|---|---|---|---|
| 1 | Catalogue | `Tests\Test-Catalog.ps1` | All groups pass |
| 2 | Unit tests | `Invoke-Pester .\Tests` | All pass |
| 3 | Official sources | `Tests\Test-SourceUrls.ps1` (with `GITHUB_TOKEN`) | Every app `Resolved`, `ManualOnly` or `Incompatible`; no `HostNotAllowed`/`HtmlResponse` |
| 4 | GitHub asset patterns | Included in 3; any `ResolveFailed … no asset matching` means a pattern needs updating | none |
| 5 | Listing / search | `-List`, `-List -Category Java`, `-Search java`, `-Search "password manager"` | Correct entries, colours, counts |
| 6 | FOSS-first | `-Category Browsers` | Firefox and Brave only; Chrome and Edge listed as excluded |
| 7 | Freeware opt-in | `-Category Browsers -IncludeFreeware`, and `-App Chrome` | Chrome downloaded in both cases |
| 8 | Web installer | `-App Rust`, then `-App Rust -AllowWebInstaller` | `WebInstallerOnly`, then downloaded |
| 9 | Manual | `-App PostgreSQL` | `ManualOnly` with the official URL, exit 0 |
| 10 | Portable ZIP | `-App Maven,Helm` | ZIP header OK, checksum `Match (SHA512)` / `Match (SHA256)`, signature `NotApplicable` |
| 11 | x64 selection | x64 PC: `-App Git,Firefox` | `_x64` files |
| 12 | ARM64 selection | Windows 11 ARM64: `-App Git,Everything,VCRedist` | Git ARM64; Everything x64 with a warning; VCRedist x64 package |
| 13 | x86 selection | 32-bit Windows 10 (or VM) | Native x86 where available; `Incompatible` for VSCodium, PowerToys |
| 14 | Large download | `-App LibreOffice` or `-App IntelliJIDEA -IncludeFreeware` | Progress updates continuously; no apparent hang |
| 15 | Retry / interrupted | Disconnect the network mid-download for ~10 s | "Attempt 1 failed … Retrying", resume, success |
| 16 | Failed download cleanup | Disconnect for > 1 min mid-download | `Failed`; **no** `.part` file left |
| 17 | Invalid URL | Copy the catalogue, change one URL to a 404, run that app | `Failed` with HTTP 404; other apps continue; exit 1 |
| 18 | Host allow-list | Set an app's `allowedHosts` to `example.com` | "not an approved source" |
| 19 | Checksum | Inspect `DownloadLog.csv` | `Match (…)` wherever a vendor checksum exists |
| 20 | Checksum mismatch | Edit a downloaded file, re-run without `-Force` | "Existing file failed validation" → re-download |
| 21 | Authenticode | Inspect `SignatureStatus` / `Signer` | `Valid` + expected publisher for all `required` entries |
| 22 | Existing files | Run the same command twice | Second run: `Skipped` |
| 23 | Force | `-App VLC -Force` | Downloaded again |
| 24 | Custom destination | `-Destination "D:\Software"`, and a relative path | Works, then `exit 2` for the relative path |
| 25 | No internet | Disable adapters | "No internet connection", exit 3 |
| 26 | Download-only | Any download | Nothing installed; hint about `-Install` |
| 27 | Install opt-in | `-Install`, choose one MSI and one EXE, S, Y | Installed; `InstallLog.csv` rows; UAC only for admin installers |
| 28 | Install refused | `-Install -App X`, `-Install -DownloadOnly` | exit 2 |
| 29 | CMD | `WindowsEssentials.bat -App Foo & echo %ERRORLEVEL%` | `2` |
| 30 | Explorer | Double-click the `.bat` | Menu opens; window stays open at the end |

### Test matrix

| | Windows 10 x64 | Windows 11 x64 | Windows 11 ARM64 |
|---|---|---|---|
| Windows PowerShell 5.1 via CMD | ☐ | ☐ | ☐ |
| Windows PowerShell 5.1 direct | ☐ | ☐ | ☐ |
| PowerShell 7.x via CMD | ☐ | ☐ | ☐ |
| PowerShell 7.x direct | ☐ | ☐ | ☐ |

Record results (date, OS build, PowerShell version) in the pull request. When an app has been downloaded successfully, update its `sourceCheck` to `RuntimeObserved`.

## Sample output format

The block below shows the **format** of the console output. The versions, sizes and hashes are placeholders, not results.

```
==> [1/2] Mozilla Firefox  (FOSS, Offline)
         Version <ver> (x64, EXE)
         Source  https://archive.mozilla.org/pub/firefox/releases/<ver>/win64/en-US/Firefox%20Setup%20<ver>.exe
  [ OK ] Firefox_<ver>_x64.exe  <size> MB  SHA256 <sha256>
         Checksum: Match (SHA256)   Signature: Valid (Mozilla Corporation)

==> [2/2] PostgreSQL (EDB installer)  (FOSS, Manual)
  [MANUAL] Manual download required: https://www.postgresql.org/download/windows/

==============================================================================
 DOWNLOAD SUMMARY
==============================================================================
  Downloaded       Mozilla Firefox                        <ver>            x64
  ManualOnly       PostgreSQL (EDB installer)             -

  Downloaded 1, ManualOnly 1
  Manual: PostgreSQL (EDB installer) -> https://www.postgresql.org/download/windows/
```

## 2.2.0 - Windows runtime observations (2026-12-19)

Run by the user on Windows 11 x64 (build 26300), Windows PowerShell 5.1, with a GitHub token saved via `-SetGitHubToken`.

- `-SetGitHubToken`: token checked with GitHub and saved encrypted to `%APPDATA%\WindowsEssentials\WindowsEssentials.properties` (after two fixes made during this session).
- `-All -ResolveOnly -IncludeFreeware`: 64 of 69 entries resolved or reported ManualOnly; 5 failed (Gradle, Postman, DockerDesktop, SysinternalsSuite, ShareX).
- After the fixes, `-App Gradle,Postman,DockerDesktop,SysinternalsSuite,ShareX -ResolveOnly`: all 5 resolved (Gradle 9.9.4, ShareX 22.5.0).
- Not yet executed on Windows: an actual `-All` download with file validation, the install menu, Pester tests, `Tests/Test-Catalog.ps1`.

## 2.3.0 - Browser UI: what was checked (2026-12-19)

Static and simulated checks (not on Windows):
- `ui/index.html`: JavaScript syntax checked with Node. The page was loaded in headless Chrome against a mock of the API that replays the engine's event format: catalogue view in light and dark mode, selection, a 49-app download run with progress, a source check, the summary dialog, settings, the install confirmation and the install result. There were no script errors and no CSP violations. The page has no inline event handlers or style attributes, so the nonce-only CSP holds.
- PowerShell files: ASCII-only, balanced brackets, no PowerShell 7-only syntax.

Not yet executed on Windows (to do):
- [ ] `WindowsEssentials.bat -UI` starts, opens the browser, and the page loads the catalogue.
- [ ] Check sources and Download for a few apps; progress, results, log and summary appear; Cancel stops a run.
- [ ] Token save and remove from Settings.
- [ ] Install a downloaded app (silent and interactive), with a UAC prompt where needed.
- [ ] Pester: `Invoke-Pester -Path .\Tests\WindowsEssentials.Tests.ps1` (new tests: progress events, UI static guarantees, CLI rejections).

## 2.4.0 - what was checked (2026-12-19)

- Page tested in headless Chrome against the mock API:
  - the Browsers category lists Firefox, Brave, Chrome and Edge;
  - *Select all* skips the two freeware browsers and says so;
  - the Manual downloads page renders, and its `#manual-<id>` links scroll to the entry;
  - download progress shows the version, the percentage, the time left, and an overall percentage that includes the current file.
- No script errors were seen. The JavaScript syntax was checked with Node, and the catalogue JSON parses.
- Not yet run on Windows: the same flows against the real engine.

