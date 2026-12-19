# Contributing to WindowsEssentials

Thanks for helping! The project's value is its trustworthiness: please keep entries **official**, **honestly labelled** and **verified**.

## Ground rules

- **Official sources only.** Use the vendor's own site, API, CDN or the vendor's own GitHub organisation. Never use download portals, unofficial mirrors or repackaged installers. Use a vendor mirror network only when the vendor publishes checksums, and then set `allowedHosts` to `["*"]` with `signature.required: true`. The tool then enforces both.
- **Accurate licensing.** `licenseType` is `FOSS` only for OSI-approved licences. Proprietary freeware, trials, source-available (BUSL, SSPL, NPSL…) and commercial products must say so.
- **Accurate packaging.** `distribution` must say whether the file is an `Offline` installer, a `WebInstaller`, `Portable`, or `Manual`. Never point an "offline" entry at a bootstrapper.
- **No unverified claims.** `sourceCheck.status` must reflect what was actually done:

  | Status | Meaning |
  |---|---|
  | `NotChecked` | Written from documentation; not yet resolved by the tool |
  | `AssetNameCrossChecked` | Asset/file names confirmed against a public listing; add samples to `Tests/AssetNameSamples.json` |
  | `RuntimeObserved` | Resolved and downloaded by the tool on real Windows; say on which OS, PowerShell version and date in `sourceCheck.method` |

- **Silent switches** go in `install.silentArgs` only if the vendor or the installer framework (MSI, Inno Setup, NSIS) documents them. Link the documentation in `install.docsUrl`, or leave `silentArgs` empty so the installer runs interactively.

## Adding an application

1. Add an object to `applications` in `SoftwareCatalog.json`. Copy an entry that uses the same resolver:

   | Resolver | Use for | Key config |
   |---|---|---|
   | `GitHubRelease` | Vendor's GitHub releases | `repo`, `assetPatterns` per arch, optional `versionRegex` |
   | `Template` | Version from a page / text / JSON / GitHub tag, then URL templates | `versionSource` (`Regex`, `Text`, `JsonPath`, `GitHubLatest`), `urls`, `checksumUrls` or `checksumUrl`, `checksumAlgorithm` |
   | `PageScrape` | Version and link from one download page | `pageUrl`, `baseUrl`, `patterns` with `(?<path>…)` and `(?<ver>…)` |
   | `StaticUrl` | Vendor "latest" permalinks | `urls`, optional `fallbackUrls`, `extension` |
   | `Manual` | No stable direct download | `distribution: Manual`, `status: ManualOnly` |
   | Vendor-specific | `Chrome`, `Mozilla`, `Edge`, `VLC`, `VSCode`, `Python`, `DotNet`, `PuTTY`, `WinSCP`, `NodeJS`, `GoLang`, `Adoptium`, `JetBrains` | see existing entries |

   Per-architecture maps use the keys `x64`, `x86`, `ARM64`, or `Any` for architecture-neutral files.
2. Keep `allowedHosts` as narrow as possible.
3. Set `signature.subjectPattern` from a known-good file: `(Get-AuthenticodeSignature .\file.exe).SignerCertificate.Subject`. Use `required: true` only when the vendor signs every release with that identity.
4. Regenerate the CSV: `.\Tools\Export-CatalogCsv.ps1`
5. Validate:
   ```powershell
   .\Tests\Test-Catalog.ps1
   Invoke-Pester .\Tests\WindowsEssentials.Tests.ps1
   .\Tests\Test-SourceUrls.ps1 -App <NewId>        # on Windows, live
   .\WindowsEssentials.bat -App <NewId>             # real download + validation
   ```
6. In the pull request, paste the `Test-SourceUrls` row and the `DownloadLog.csv` row for the new entry, and set `sourceCheck` accordingly.

## Code changes

- Keep `Download-WindowsEssentials.ps1` compatible with **Windows PowerShell 5.1**. That means no `??`, `?.`, ternaries, `&&`/`||` pipeline chains, `-AsHashtable` or `ForEach-Object -Parallel`.
- Keep files ASCII (or UTF-8 with BOM), with CRLF line endings for `.ps1`, `.psd1` and `.bat` (`.gitattributes` handles this).
- Never weaken validation. In particular, never skip certificate validation, accept `http://`, or treat an HTTP 200 as proof of a good file.
- Add or update Pester tests for new pure functions.
- Update `README.md` and `docs/TESTING.md` when behaviour changes.

## Reporting a broken source

Open an issue with the app id, the error line from the console or `DownloadLog.csv`, your Windows version and architecture, and your PowerShell version.
