#Requires -Version 5.1
<#
.SYNOPSIS
    Regenerates SoftwareCatalog.csv from SoftwareCatalog.json (the JSON is the source of truth).

.PARAMETER Check
    Do not write; exit 1 if the existing CSV differs from what would be generated.

.EXAMPLE
    .\Tools\Export-CatalogCsv.ps1
    .\Tools\Export-CatalogCsv.ps1 -Check
#>
[CmdletBinding()]
param([switch] $Check)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'Download-WindowsEssentials.ps1')
$script:Catalog = Import-WeCatalog -Path (Join-Path $root 'SoftwareCatalog.json')

function ConvertTo-CsvField([string] $Value) { '"' + ($Value -replace '"', '""') + '"' }

$columns = 'Id', 'Name', 'Category', 'Description', 'License', 'LicenseType', 'Publisher', 'Homepage', 'DownloadSource',
           'DownloadMethod', 'Distribution', 'PackageType', 'Status', 'Architectures', 'Dependencies', 'SignatureRequired',
           'SourceCheck', 'Notes'
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add((($columns | ForEach-Object { ConvertTo-CsvField $_ }) -join ','))
foreach ($a in $script:Catalog.Applications) {
    $values = @($a.id, $a.name, $a.category, $a.description, $a.license, $a.licenseType, $a.publisher, $a.homepage,
                $a.downloadSource, $a.downloadMethod, $a.distribution, $a.packageType, $a.status,
                (@($a.architectures) -join ';'), (@($a.dependencies) -join ';'), [string][bool]$a.signature.required,
                $a.sourceCheck.status, $a.notes)
    # Python's csv writer (used for the initial file) writes booleans as True/False; keep identical.
    $lines.Add((($values | ForEach-Object { ConvertTo-CsvField ([string]$_) }) -join ','))
}
$content = ($lines -join "`r`n") + "`r`n"
$csvPath = Join-Path $root 'SoftwareCatalog.csv'

if ($Check) {
    $existing = if (Test-Path -LiteralPath $csvPath) { [IO.File]::ReadAllText($csvPath) } else { '' }
    if ($existing -ne $content) { Write-Host 'SoftwareCatalog.csv is out of date. Run Tools\Export-CatalogCsv.ps1.' -ForegroundColor Red; exit 1 }
    Write-Host 'SoftwareCatalog.csv is up to date.' -ForegroundColor Green
    exit 0
}
[IO.File]::WriteAllText($csvPath, $content, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Wrote $csvPath ($($script:Catalog.Applications.Count) applications)."
