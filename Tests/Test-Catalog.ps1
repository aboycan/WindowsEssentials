#Requires -Version 5.1
<#
.SYNOPSIS
    Static validation of SoftwareCatalog.json. No network access, runs on any OS with
    PowerShell 5.1 or 7+.

.DESCRIPTION
    Checks:
      * JSON parses and matches the schema (required fields, allowed values)
      * no duplicate application ids or aliases
      * every URL is https, every regex compiles
      * resolver-specific configuration is present
      * GitHub asset patterns match the real asset names in Tests\AssetNameSamples.json
        and reject the listed decoys
      * dependencies refer to catalogue ids (or are free text)
      * SoftwareCatalog.csv is in sync with the JSON

    This is STATIC validation. It does not prove that a vendor URL works today:
    use Tests\Test-SourceUrls.ps1 on Windows for that.

.EXAMPLE
    .\Tests\Test-Catalog.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'Download-WindowsEssentials.ps1')

$problems = New-Object System.Collections.Generic.List[string]
$passed = 0
function Add-Problem([string] $Text) { $script:problems.Add($Text) }

# 1. Schema (shared rules from the main script)
$raw = Get-Content -LiteralPath (Join-Path $root 'SoftwareCatalog.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$data = ConvertTo-WeHashtable $raw
foreach ($e in (Test-WeCatalogData -Data $data)) { Add-Problem $e }
$passed++
$script:Catalog = [pscustomobject]@{ Categories = @($data.categories); Applications = @($data.applications) }
$apps = @($data.applications)

# 2. Resolver-specific configuration
$needs = @{
    Chrome = 'urls', 'versionPlatforms'; Mozilla = 'versionUrl', 'versionKey', 'archiveBase', 'fileTemplate', 'language', 'platforms'
    Edge = 'apiUrl', 'channel', 'architectures'; GitHubRelease = 'repo', 'assetPatterns'; PageScrape = 'pageUrl', 'baseUrl', 'patterns'
    VLC = 'pageUrl', 'downloadBase', 'checksumBase', 'patterns'; VSCode = 'platforms'
    Python = 'apiReleases', 'apiFiles', 'ftpRoot', 'filePatterns', 'maxCandidates'; DotNet = 'indexUrl', 'component', 'rids'
    PuTTY = 'checksumUrl', 'baseUrl', 'patterns'; WinSCP = 'versionPage', 'readMeUrl', 'downloadPage'; StaticUrl = 'urls', 'extension'
    Template = @('urls'); NodeJS = 'indexUrl', 'baseUrl', 'files'; GoLang = 'apiUrl', 'arches'
    Adoptium = 'releasesUrl', 'assetsUrl', 'arches'; JetBrains = 'code', 'apiUrl', 'platforms'; Manual = @()
}
foreach ($a in $apps) {
    foreach ($k in $needs[$a.resolver]) { if (-not $a.resolverConfig.ContainsKey($k)) { Add-Problem "$($a.id): resolver $($a.resolver) needs '$k'." } }
    # Per-architecture maps must cover every declared architecture.
    foreach ($mapKey in 'urls', 'assetPatterns', 'patterns', 'filePatterns', 'platforms', 'rids', 'files', 'arches') {
        if (-not $a.resolverConfig.ContainsKey($mapKey)) { continue }
        $map = $a.resolverConfig[$mapKey]
        if ($map -isnot [hashtable]) { continue }
        foreach ($arch in @($a.architectures)) {
            if (-not $map.ContainsKey($arch) -and -not $map.ContainsKey('Any')) { Add-Problem "$($a.id): '$mapKey' has no entry for declared architecture '$arch'." }
        }
    }
    # Every URL anywhere in the resolver config must be https.
    $json = ($a.resolverConfig | ConvertTo-Json -Depth 8)
    foreach ($m in [regex]::Matches($json, '"(https?://[^"]+)"')) {
        if ($m.Groups[1].Value -notmatch '^https://') { Add-Problem "$($a.id): non-HTTPS URL $($m.Groups[1].Value)" }
    }
    if ($a.resolverConfig.ContainsKey('versionSource')) {
        $vs = $a.resolverConfig.versionSource
        if (@('Regex', 'Text', 'JsonPath', 'GitHubLatest') -notcontains $vs.type) { Add-Problem "$($a.id): invalid versionSource.type '$($vs.type)'." }
        if ($vs.type -eq 'Regex') {
            try { $null = [regex]::new($vs.pattern) } catch { Add-Problem "$($a.id): invalid versionSource pattern." }
            if ($vs.pattern -notmatch '\(\?<ver>') { Add-Problem "$($a.id): versionSource pattern needs a (?<ver>...) group." }
        }
    }
    if ($a.resolver -eq 'Template') {
        foreach ($t in @($a.resolverConfig.urls.Values)) {
            $vars = @{}
            if ($a.resolverConfig.ContainsKey('versionSource')) { $vars = @{ version = '1.2.3'; tag = 'v1.2.3' } }
            try { $null = Expand-WeTemplate $t $vars } catch { Add-Problem "$($a.id): $($_.Exception.Message)" }
        }
    }
}
$passed++

# 3. Asset name samples
$samples = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'AssetNameSamples.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$sampleCount = 0
foreach ($p in $samples.samples.PSObject.Properties) {
    $a = @($apps | Where-Object { $_.id -eq $p.Name })[0]
    if (-not $a) { Add-Problem "AssetNameSamples: unknown app '$($p.Name)'."; continue }
    $pats = $a.resolverConfig.assetPatterns
    foreach ($archProp in $p.Value.match.PSObject.Properties) {
        foreach ($n in @($archProp.Value)) {
            $sampleCount++
            if ($n -notmatch $pats[$archProp.Name]) { Add-Problem "$($a.id): pattern for $($archProp.Name) does not match real asset '$n'." }
        }
    }
    foreach ($n in @($p.Value.reject)) {
        foreach ($arch in $pats.Keys) {
            $sampleCount++
            if ($n -match $pats[$arch]) { Add-Problem "$($a.id): pattern for $arch wrongly matches '$n'." }
        }
    }
}
foreach ($p in $samples.versionRegexSamples.PSObject.Properties) {
    $a = @($apps | Where-Object { $_.id -eq $p.Name })[0]
    $sampleCount++
    if (-not ($p.Value.tag -match $a.resolverConfig.versionRegex) -or $Matches['ver'] -ne $p.Value.expected) {
        Add-Problem "$($p.Name): versionRegex does not turn '$($p.Value.tag)' into '$($p.Value.expected)'."
    }
}
$passed++

# 4. Category consistency
foreach ($c in $data.categories) {
    if (@($apps | Where-Object { $_.category -eq $c.name }).Count -eq 0) { Add-Problem "Category '$($c.name)' has no applications." }
}
$passed++

# 5. CSV in sync
& (Join-Path $root 'Tools\Export-CatalogCsv.ps1') -Check | Out-Host
if ($LASTEXITCODE -ne 0) { Add-Problem 'SoftwareCatalog.csv is out of date (run Tools\Export-CatalogCsv.ps1).' }
$passed++

# Summary
$foss = @($apps | Where-Object { $_.licenseType -eq 'FOSS' }).Count
$check = $apps | Group-Object { $_.sourceCheck.status } | ForEach-Object { "$($_.Name)=$($_.Count)" }
Write-Host ''
Write-Host ("Catalogue: {0} applications ({1} FOSS), {2} categories. Source-check status: {3}" -f $apps.Count, $foss, @($data.categories).Count, ($check -join ', '))
Write-Host ("Asset-name samples checked: {0}" -f $sampleCount)
if ($problems.Count -gt 0) {
    Write-Host ("{0} problem(s):" -f $problems.Count) -ForegroundColor Red
    foreach ($p in $problems) { Write-Host "  - $p" -ForegroundColor Red }
    exit 1
}
Write-Host "All $passed static check groups passed." -ForegroundColor Green
exit 0
