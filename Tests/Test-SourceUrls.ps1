#Requires -Version 5.1
<#
.SYNOPSIS
    LIVE check of every catalogue source on Windows: resolves the current version and
    download URL, follows redirects, and checks the final host against the allow-list.
    Nothing is downloaded (only response headers are read).

.DESCRIPTION
    Runs Download-WindowsEssentials.ps1 -ResolveOnly for all applications (FOSS and
    non-FOSS) and writes a CSV report to Tests\results\. Use it before a release and
    after editing SoftwareCatalog.json.

    Status values: Resolved, ManualOnly, Incompatible (no build for this PC's
    architecture), ResolveFailed, HttpError, HostNotAllowed, HtmlResponse, Error.

    Set GITHUB_TOKEN first if you run it repeatedly (GitHub allows 60 anonymous
    API requests per hour).

.EXAMPLE
    .\Tests\Test-SourceUrls.ps1
    .\Tests\Test-SourceUrls.ps1 -App Firefox,Git
#>
[CmdletBinding()]
param([string[]] $App, [string[]] $Category)

$root = Split-Path -Parent $PSScriptRoot
$out = Join-Path $PSScriptRoot 'results'
if (-not (Test-Path $out)) { $null = New-Item -ItemType Directory -Path $out }
$report = Join-Path $out ("SourceCheck-{0}-{1}.csv" -f $env:COMPUTERNAME, (Get-Date).ToString('yyyyMMdd-HHmmss'))

$args2 = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root 'Download-WindowsEssentials.ps1'),
           '-ResolveOnly', '-IncludeFreeware', '-ReportPath', $report)
if ($App) { $args2 += @('-App', ($App -join ',')) }
if ($Category) { $args2 += @('-Category', ($Category -join ',')) }

$exe = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh' } else { 'powershell' }
& $exe @args2
$code = $LASTEXITCODE

if (Test-Path $report) {
    $rows = Import-Csv $report
    Write-Host ''
    $rows | Group-Object Status | Sort-Object Name | ForEach-Object { Write-Host ("{0,-15} {1}" -f $_.Name, $_.Count) }
    Write-Host "Report: $report"
}
exit $code
