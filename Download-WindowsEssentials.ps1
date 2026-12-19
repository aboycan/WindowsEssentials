#Requires -Version 5.1
<#
.SYNOPSIS
    WindowsEssentials - downloads common Windows applications from their official
    sources. FOSS-first, download-only by default, verified downloads.

.DESCRIPTION
    Resolves current download URLs from official vendor websites, vendor APIs and
    official GitHub releases (see SoftwareCatalog.json) and downloads them into
    %USERPROFILE%\Downloads\WindowsEssentials\<Category>.

    Every file is checked: HTTPS-only redirects to an allow-listed vendor host, size,
    file header (EXE/MSI/ZIP, rejects HTML error pages), SHA-256 (plus the vendor's
    published checksum when one exists) and the Authenticode signature where
    applicable. Results are logged to the Logs folder.

    Defaults: only FOSS applications, only offline installers and portable packages,
    nothing is ever installed or executed. Use -IncludeFreeware, -AllowWebInstaller
    and -Install to opt in explicitly.

    Run with -Help for full usage.

.NOTES
    Project : WindowsEssentials
    License : MIT
    Requires: Windows 10/11, Windows PowerShell 5.1 or PowerShell 7+
#>
[CmdletBinding()]
param(
    [switch]   $All,
    [string[]] $Category,
    [string[]] $App,
    [string]   $Search,
    [switch]   $List,
    [switch]   $IncludeFreeware,
    [switch]   $AllowWebInstaller,
    [switch]   $Force,
    [switch]   $DownloadOnly,
    [switch]   $NoInstall,
    [switch]   $Install,
    [switch]   $ResolveOnly,
    [string]   $Destination,
    [string]   $ReportPath,
    [switch]   $Menu,
    [switch]   $ShowLogs,
    [switch]   $SetGitHubToken,
    [switch]   $RemoveGitHubToken,
    [switch]   $GitHubTokenHelp,
    [switch]   $WebUI,
    [string[]] $InstallApp,
    [switch]   $InstallSilent,
    [switch]   $SkipNonSilent,
    [switch]   $AllowUnverified,
    [string]   $ProgressFile,
    [switch]   $Help
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# ======================================================================================
#  Constants and script state
# ======================================================================================
$script:ToolName     = 'WindowsEssentials'
$script:ToolVersion  = '2.4.0'
$script:ScriptRoot   = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:CatalogPath  = Join-Path $script:ScriptRoot 'SoftwareCatalog.json'
$script:MaxAttempts  = 3
$script:StallSeconds = 60
$script:UserAgent    = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) $($script:ToolName)/$($script:ToolVersion)"
$script:RunId        = (Get-Date).ToString('yyyyMMdd-HHmmss')
$script:ExitCode     = 0
$script:Catalog      = $null
$script:Paths        = $null
$script:CategoryDirs = @{}
$script:Sys          = $null
$script:Http         = $null
$script:TextLog      = $null
$script:UI           = $null
$script:GitHubCache  = @{}      # repo -> release objects, one API call per repository per run
$script:GitHubLimitedUntil = $null   # set when GitHub refuses with a rate limit; later calls fail fast
$script:GitHubAuth   = $null      # @{ Token; Source } resolved once per run (the token itself is never logged)
$script:GitHubHelpShown = $false
$script:PropertiesFileName = 'WindowsEssentials.properties'
# Machine-readable progress for the browser UI (-ProgressFile). Separate name from the
# parameter on purpose: script-scope parameters and $script: variables are the same variable.
$script:EventFile    = $null
$script:CurrentAppId = $null
$script:LastProgressEvent = 0
$script:BoundArgs    = ($PSBoundParameters.Keys | ForEach-Object { '-' + $_ }) -join ' '

$EXIT_OK          = 0
$EXIT_PARTIAL     = 1
$EXIT_USAGE       = 2
$EXIT_OFFLINE     = 3
$EXIT_UNSUPPORTED = 4
$EXIT_FATAL       = 5
$EXIT_ABORTED     = 6

$script:SuccessCodes = @(0, 3010, 1641)
$script:RebootCodes  = @(3010, 1641)
$script:CategoryInstallOrder = @('Languages and Runtimes', 'Java Development', 'DevOps', 'Browsers', 'Compression',
                                 'Media', 'Editors', 'IDEs', 'Security', 'Networking', 'API Tools', 'Databases',
                                 'Testing and Automation', 'Windows Administration', 'Productivity')
$script:LicenseTypes      = @('FOSS', 'Freeware', 'Trial', 'SourceAvailable', 'Commercial')
# Licence types that -IncludeFreeware adds to category / -All selections (FOSS is always included).
$script:OptInLicenseTypes = @('Freeware', 'Trial', 'SourceAvailable', 'Commercial')
# Consecutive network-type failures after which connectivity is re-tested during a run.
$script:NetworkFailureLimit = 3
$script:DistributionTypes = @('Offline', 'WebInstaller', 'Portable', 'Manual')
$script:PackageTypes      = @('exe', 'msi', 'zip')
$script:KnownResolvers    = @('Chrome', 'Mozilla', 'Edge', 'GitHubRelease', 'PageScrape', 'VLC', 'VSCode', 'Python',
                              'DotNet', 'PuTTY', 'WinSCP', 'StaticUrl', 'Template', 'NodeJS', 'GoLang', 'Adoptium',
                              'JetBrains', 'Manual')

# ======================================================================================
#  Console output and logging
# ======================================================================================
function Write-WeLog {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Message,
        [ValidateSet('INFO', 'OK', 'WARN', 'ERROR', 'DETAIL', 'STEP', 'MANUAL')] [string] $Level = 'INFO',
        [switch] $NoConsole
    )
    if (-not $NoConsole) {
        switch ($Level) {
            'OK'     { Write-Host "  [ OK ] $Message" -ForegroundColor Green }
            'WARN'   { Write-Host "  [WARN] $Message" -ForegroundColor Yellow }
            'ERROR'  { Write-Host "  [FAIL] $Message" -ForegroundColor Red }
            'MANUAL' { Write-Host "  [MANUAL] $Message" -ForegroundColor Magenta }
            'DETAIL' { Write-Host "         $Message" -ForegroundColor DarkGray }
            'STEP'   { Write-Host ''; Write-Host "==> $Message" -ForegroundColor Cyan }
            default  { Write-Host "  $Message" }
        }
    }
    if ($script:TextLog) {
        $line = '{0} [{1,-6}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
        try { Add-Content -LiteralPath $script:TextLog -Value $line -Encoding UTF8 } catch { }
    }
}

function Write-WeEvent {
    <# Appends one JSON line to the progress file used by the browser UI. Never fails the run. #>
    param([Parameter(Mandatory)] [string] $Type, [System.Collections.IDictionary] $Data)
    if (-not $script:EventFile) { return }
    $o = [ordered]@{ type = $Type; time = (Get-Date).ToString('o') }
    if ($Data) { foreach ($k in $Data.Keys) { $o[[string]$k] = $Data[$k] } }
    try {
        $json = ([pscustomobject]$o | ConvertTo-Json -Compress -Depth 5)
        [IO.File]::AppendAllText($script:EventFile, $json + "`n", (New-Object System.Text.UTF8Encoding $false))
    } catch { }
}

function ConvertTo-WeEventRecord {
    <# Picks the fields the UI shows from a download record or a -ResolveOnly row. #>
    param($Record)
    $o = [ordered]@{}
    foreach ($n in @('AppId', 'Application', 'Status', 'Version', 'Architecture', 'FileName', 'SizeBytes', 'ChecksumStatus',
                     'SignatureStatus', 'Signer', 'Url', 'FinalHost', 'Error')) {
        $p = $Record.PSObject.Properties[$n]
        if ($p) { $o[$n] = [string]$p.Value }
        elseif ($Record -is [System.Collections.IDictionary] -and $Record.Contains($n)) { $o[$n] = [string]$Record[$n] }
    }
    return $o
}

function Get-WeUiCapabilities {
    $inputRedirected = $false; $outputRedirected = $false
    try { $inputRedirected  = [Console]::IsInputRedirected }  catch { }
    try { $outputRedirected = [Console]::IsOutputRedirected } catch { }
    [pscustomobject]@{
        Interactive = ([Environment]::UserInteractive -and -not $inputRedirected)
        ProgressBar = (-not $outputRedirected -and $ProgressPreference -ne 'SilentlyContinue')
        HostName    = $Host.Name
    }
}

function Format-WeSize {
    param([double] $Bytes)
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N0} KB' -f ($Bytes / 1KB) }
    return '{0:N0} B' -f $Bytes
}

# ======================================================================================
#  Environment: platform, architecture, folders
# ======================================================================================
function Test-WeIsWindows {
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        return [System.Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([System.Runtime.InteropServices.OSPlatform]::Windows)
    }
    return $true
}

function Get-WeNativeArchitecture {
    # The registry value reflects the native OS architecture even when PowerShell runs emulated.
    $raw = $null
    try {
        $raw = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' `
                                 -Name PROCESSOR_ARCHITECTURE -ErrorAction Stop).PROCESSOR_ARCHITECTURE
    } catch { }
    if (-not $raw) { $raw = $env:PROCESSOR_ARCHITEW6432 }
    if (-not $raw) { $raw = $env:PROCESSOR_ARCHITECTURE }
    return (ConvertTo-WeArchName $raw)
}

function ConvertTo-WeArchName {
    param([string] $Raw)
    switch -Regex ($Raw) {
        '^ARM64$'         { return 'ARM64' }
        '^(AMD64|EM64T)$' { return 'x64' }
        '^x86$'           { return 'x86' }
        default           { return 'x64' }
    }
}

function Get-WeSystemInfo {
    $caption = 'Windows'; $build = [Environment]::OSVersion.Version.Build; $display = ''
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $caption = $os.Caption; $build = [int]$os.BuildNumber
    } catch { }
    try { $display = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop).DisplayVersion } catch { }
    $family = 'Windows 10'
    if ($build -ge 22000) { $family = 'Windows 11' } elseif ($build -lt 10240) { $family = 'Unsupported (pre-Windows 10)' }
    $isAdmin = $false
    try {
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
                    [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { }
    [pscustomobject]@{
        Caption        = $caption
        Family         = $family
        Build          = $build
        DisplayVersion = $display
        Architecture   = (Get-WeNativeArchitecture)
        PSVersion      = $PSVersionTable.PSVersion.ToString()
        PSEdition      = $(if ($PSVersionTable.ContainsKey('PSEdition')) { $PSVersionTable.PSEdition } else { 'Desktop' })
        IsAdmin        = $isAdmin
    }
}

function Get-WeDownloadsFolder {
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
    try {
        $value = (Get-ItemProperty -LiteralPath $key -ErrorAction Stop).'{374DE290-123F-4565-9164-39C4925E467B}'
        if ($value) {
            $expanded = [Environment]::ExpandEnvironmentVariables($value)
            if (Test-Path -LiteralPath $expanded -PathType Container) { return $expanded }
        }
    } catch { }
    return (Join-Path $env:USERPROFILE 'Downloads')
}

function Resolve-WeDestination {
    param([string] $Requested)
    if ([string]::IsNullOrWhiteSpace($Requested)) { return (Join-Path (Get-WeDownloadsFolder) $script:ToolName) }
    $Requested = $Requested.Trim().Trim('"')
    if ($Requested -match '[\*\?"<>\|]' -or $Requested.IndexOfAny([IO.Path]::GetInvalidPathChars()) -ge 0) {
        throw "Destination contains invalid characters: $Requested"
    }
    if ($Requested -match '^\\\\[\?\.]\\') { throw "Device paths are not supported as destination: $Requested" }
    if (-not [IO.Path]::IsPathRooted($Requested)) {
        throw "Destination must be an absolute path (for example D:\Software\WindowsEssentials): $Requested"
    }
    $full = [IO.Path]::GetFullPath($Requested)
    $root = [IO.Path]::GetPathRoot($full)
    if ($full.TrimEnd('\') -eq $root.TrimEnd('\')) {
        throw "Refusing to use a drive root as destination. Use a sub-folder, e.g. $(Join-Path $root $script:ToolName)"
    }
    return $full.TrimEnd('\')
}

function Initialize-WeFolders {
    param([string] $Root)
    $logs = Join-Path $Root 'Logs'
    foreach ($p in @($Root, $logs)) {
        if (-not (Test-Path -LiteralPath $p -PathType Container)) { $null = New-Item -ItemType Directory -Path $p -Force }
    }
    $script:CategoryDirs = @{}
    foreach ($c in $script:Catalog.Categories) {
        # Category folders are created on first download only, so unused categories stay out of the way.
        $script:CategoryDirs[$c.name] = Join-Path $Root (Get-WeSafeFileName -Name $c.name -AllowSpaces)
    }
    [pscustomobject]@{
        Root        = $Root
        Logs        = $logs
        Manifest    = Join-Path $Root 'manifest.json'
        DownloadCsv = Join-Path $logs 'DownloadLog.csv'
        InstallCsv  = Join-Path $logs 'InstallLog.csv'
    }
}

function Assert-WePathWithin {
    param([string] $Path, [string] $Root)
    $fullPath = [IO.Path]::GetFullPath($Path)
    $fullRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
    if (-not $fullPath.StartsWith($fullRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Path '$fullPath' is outside '$fullRoot' (blocked)."
    }
    return $fullPath
}

function Get-WeSafeFileName {
    param([string] $Name, [switch] $AllowSpaces)
    $invalid = [IO.Path]::GetInvalidFileNameChars()
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Name.ToCharArray()) {
        if ($invalid -contains $ch -or ($ch -eq ' ' -and -not $AllowSpaces)) { [void]$sb.Append('_') } else { [void]$sb.Append($ch) }
    }
    $safe = ($sb.ToString() -replace '\.{2,}', '.' -replace '^[\.\s]+', '').TrimEnd('.', ' ')
    if ($safe.Length -gt 120) { $safe = $safe.Substring(0, 120) }
    if ([string]::IsNullOrWhiteSpace($safe)) { throw 'Derived file name is empty.' }
    return $safe
}

# ======================================================================================
#  Catalogue (JSON -> hashtables; hashtable keys are case-insensitive)
# ======================================================================================
function ConvertTo-WeHashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [string] -or $InputObject -is [ValueType]) { return $InputObject }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in $InputObject.Keys) { $h[[string]$k] = ConvertTo-WeHashtable $InputObject[$k] }
        return $h
    }
    if ($InputObject -is [System.Collections.IEnumerable]) {
        $list = New-Object System.Collections.ArrayList
        foreach ($item in $InputObject) { [void]$list.Add((ConvertTo-WeHashtable $item)) }
        return ,$list.ToArray()
    }
    if ($InputObject -is [psobject]) {
        $h = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = ConvertTo-WeHashtable $p.Value }
        return $h
    }
    return $InputObject
}

function Import-WeCatalog {
    param([string] $Path = $script:CatalogPath)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Software catalogue not found: $Path" }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    try { $obj = $raw | ConvertFrom-Json } catch { throw "SoftwareCatalog.json is not valid JSON: $($_.Exception.Message)" }
    $data = ConvertTo-WeHashtable $obj
    # Test-WeCatalogData returns one array (return ,$x): assign it, never wrap it in @().
    $errors = Test-WeCatalogData -Data $data
    if (@($errors).Count -gt 0) { throw ("Catalogue validation failed:`n  " + ($errors -join "`n  ")) }
    return [pscustomobject]@{
        SchemaVersion = $data.schemaVersion
        Updated       = $data.catalogUpdated
        Categories    = @($data.categories)
        Applications  = @($data.applications)
    }
}

function Test-WeCatalogData {
    <# Returns a list of error strings (empty = valid). Shared with Tests/Test-Catalog.ps1. #>
    param([hashtable] $Data)
    $errs = New-Object System.Collections.ArrayList
    if ($Data.schemaVersion -ne 2) { [void]$errs.Add("schemaVersion must be 2 (found '$($Data.schemaVersion)').") }
    $catNames = @($Data.categories | ForEach-Object { $_.name })
    $required = 'id', 'name', 'category', 'description', 'license', 'licenseType', 'publisher', 'homepage', 'downloadSource',
                'downloadMethod', 'distribution', 'packageType', 'status', 'architectures', 'resolver', 'resolverConfig',
                'allowedHosts', 'signature', 'minSizeMB', 'fileStem', 'sourceCheck'
    $ids = @{}; $aliasOwner = @{}
    foreach ($a in @($Data.applications)) {
        $id = [string]$a['id']
        foreach ($k in $required) { if (-not $a.ContainsKey($k)) { [void]$errs.Add("${id}: missing field '$k'.") } }
        if ($errs.Count -gt 0 -and -not $a.ContainsKey('id')) { continue }
        if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9+.\-]{0,39}$') { [void]$errs.Add("${id}: invalid id.") }
        $key = $id.ToLowerInvariant()
        if ($ids.ContainsKey($key)) { [void]$errs.Add("${id}: duplicate application id.") } else { $ids[$key] = $true }
        foreach ($al in @($a['aliases'])) {
            if (-not $al) { continue }
            $ak = ([string]$al).ToLowerInvariant()
            if ($aliasOwner.ContainsKey($ak) -and $aliasOwner[$ak] -ne $key) { [void]$errs.Add("${id}: alias '$al' also used by '$($aliasOwner[$ak])'.") }
            $aliasOwner[$ak] = $key
        }
        if ($catNames -notcontains $a['category']) { [void]$errs.Add("${id}: unknown category '$($a['category'])'.") }
        if ($script:LicenseTypes -notcontains $a['licenseType']) { [void]$errs.Add("${id}: invalid licenseType '$($a['licenseType'])'.") }
        if ($script:DistributionTypes -notcontains $a['distribution']) { [void]$errs.Add("${id}: invalid distribution '$($a['distribution'])'.") }
        if ($script:PackageTypes -notcontains $a['packageType']) { [void]$errs.Add("${id}: invalid packageType '$($a['packageType'])'.") }
        if (@('Available', 'ManualOnly') -notcontains $a['status']) { [void]$errs.Add("${id}: invalid status '$($a['status'])'.") }
        if ($script:KnownResolvers -notcontains $a['resolver']) { [void]$errs.Add("${id}: unknown resolver '$($a['resolver'])'.") }
        if (($a['resolver'] -eq 'Manual') -ne ($a['distribution'] -eq 'Manual')) { [void]$errs.Add("${id}: resolver 'Manual' and distribution 'Manual' must go together.") }
        if (($a['status'] -eq 'ManualOnly') -ne ($a['distribution'] -eq 'Manual')) { [void]$errs.Add("${id}: status 'ManualOnly' and distribution 'Manual' must go together.") }
        if ($a['fileStem'] -notmatch '^[A-Za-z0-9_.+\-]+$') { [void]$errs.Add("${id}: invalid fileStem.") }
        foreach ($u in @($a['homepage'], $a['downloadSource'])) {
            if ($u -notmatch '^https://[^\s/]+') { [void]$errs.Add("${id}: URL must be https: '$u'.") }
        }
        $archs = @($a['architectures'])
        if ($archs.Count -eq 0) { [void]$errs.Add("${id}: no architectures.") }
        foreach ($ar in $archs) { if (@('x64', 'x86', 'ARM64', 'Any') -notcontains $ar) { [void]$errs.Add("${id}: invalid architecture '$ar'.") } }
        if (@($a['allowedHosts']).Count -eq 0) { [void]$errs.Add("${id}: allowedHosts is empty.") }
        if (@($a['allowedHosts']) -contains '*' -and -not $a['signature']['required']) {
            [void]$errs.Add("${id}: mirror downloads ('*' host) require signature.required = true.")
        }
        if ($a['packageType'] -eq 'zip' -and $a['signature']['required']) { [void]$errs.Add("${id}: ZIP files cannot carry an Authenticode signature.") }
        if ($a.ContainsKey('manualLinks')) {
            foreach ($l in @($a['manualLinks'])) {
                if (-not ($l -is [System.Collections.IDictionary]) -or -not $l.ContainsKey('label') -or -not $l.ContainsKey('url') -or [string]$l['url'] -notmatch '^https://') {
                    [void]$errs.Add("${id}: manualLinks entries need a label and an https url.")
                }
            }
        }
        if ($a['distribution'] -eq 'Portable' -and $null -ne $a['install']) { [void]$errs.Add("${id}: portable packages must not define install.") }
        if ($null -ne $a['install']) {
            if (@('exe', 'msi') -notcontains $a['install']['type']) { [void]$errs.Add("${id}: install.type must be exe or msi.") }
            if ($a['install']['type'] -ne $a['packageType']) { [void]$errs.Add("${id}: install.type differs from packageType.") }
        }
        $cfg = $a['resolverConfig']
        foreach ($pk in @('assetPatterns', 'patterns', 'filePatterns')) {
            if ($cfg -is [hashtable] -and $cfg.ContainsKey($pk)) {
                foreach ($pv in $cfg[$pk].Values) {
                    try { $null = [regex]::new([string]$pv) } catch { [void]$errs.Add("${id}: invalid regex in ${pk}: $pv") }
                }
            }
        }
        if ($a['resolver'] -eq 'GitHubRelease' -and ($cfg['repo'] -notmatch '^[A-Za-z0-9_.\-]+/[A-Za-z0-9_.\-]+$')) {
            [void]$errs.Add("${id}: GitHubRelease needs repo 'owner/name'.")
        }
        foreach ($d in @($a['dependencies'])) {
            if ($d -and $d -match '^[A-Za-z0-9+.\-]+$' -and -not $ids.ContainsKey($d.ToLowerInvariant())) {
                $known = @($Data.applications | Where-Object { $_['id'] -ieq $d })
                if ($known.Count -eq 0) { [void]$errs.Add("${id}: dependency '$d' is not a catalogue id (use free text with spaces for external items).") }
            }
        }
    }
    return ,$errs.ToArray()
}

function Get-WeCategoryName {
    param([string] $Name)
    $n = ($Name -replace '[\s_\-]', '').ToLowerInvariant()
    foreach ($c in $script:Catalog.Categories) {
        if ((($c.name -replace '[\s_\-]', '').ToLowerInvariant()) -eq $n) { return $c.name }
        foreach ($al in @($c.aliases)) { if ($al -and ($al -replace '[\s_\-]', '').ToLowerInvariant() -eq $n) { return $c.name } }
    }
    return $null
}

function Find-WeApp {
    param([string] $Name)
    $n = $Name.Trim()
    foreach ($a in $script:Catalog.Applications) {
        if ($a.id -ieq $n) { return $a }
        foreach ($al in @($a.aliases)) { if ($al -and $al -ieq $n) { return $a } }
    }
    return $null
}

function Split-WeListArgument {
    param([string[]] $Values)
    $out = @()
    foreach ($v in @($Values)) {
        if ($null -eq $v) { continue }
        foreach ($part in ($v -split '[,;]')) {
            $p = $part.Trim()
            if ($p) {
                if ($p -notmatch '^[A-Za-z0-9 _.+\-]{1,40}$') { throw "Invalid value '$p'." }
                $out += $p
            }
        }
    }
    return ,$out
}

function Test-WeLicenseIncluded {
    param([hashtable] $AppDef)
    return ($AppDef.licenseType -eq 'FOSS' -or $IncludeFreeware)
}

function Select-WeApps {
    <#
      Returns @{ Apps = [...]; Excluded = [...] }.
      -App names are explicit requests and bypass the FOSS filter; categories and "all"
      honour it unless -IncludeFreeware is given.
    #>
    param([string[]] $Categories, [string[]] $Apps)
    $catList = Split-WeListArgument $Categories
    $appList = Split-WeListArgument $Apps
    $selected = New-Object System.Collections.ArrayList
    $excluded = New-Object System.Collections.ArrayList

    $pool = @()
    if ($catList.Count -eq 0 -and $appList.Count -eq 0) { $pool = @($script:Catalog.Applications) }
    foreach ($c in $catList) {
        $name = Get-WeCategoryName $c
        if (-not $name) { throw "Unknown category '$c'. Valid categories: $(($script:Catalog.Categories | ForEach-Object { $_.name }) -join ', ')" }
        $pool += @($script:Catalog.Applications | Where-Object { $_.category -eq $name })
    }
    foreach ($a in $pool) {
        if ($selected.Contains($a) -or $excluded.Contains($a)) { continue }
        if (Test-WeLicenseIncluded $a) { [void]$selected.Add($a) } else { [void]$excluded.Add($a) }
    }
    foreach ($n in $appList) {
        $a = Find-WeApp $n
        if (-not $a) { throw "Unknown application '$n'. Run with -List or -Search to see valid names." }
        if ($excluded.Contains($a)) { $excluded.Remove($a) }
        if (-not $selected.Contains($a)) { [void]$selected.Add($a) }
    }
    return @{ Apps = $selected.ToArray(); Excluded = $excluded.ToArray() }
}

function Search-WeApps {
    param([string] $Text)
    $terms = @($Text -split '\s+' | Where-Object { $_ })
    if ($terms.Count -eq 0) { return @() }
    $hits = foreach ($a in $script:Catalog.Applications) {
        $hay = (@($a.id, $a.name, $a.category, $a.description, $a.publisher, $a.license, $a.notes) + @($a.aliases) + @($a.tags)) -join ' '
        $all = $true
        foreach ($t in $terms) { if ($hay.IndexOf($t, [StringComparison]::OrdinalIgnoreCase) -lt 0) { $all = $false; break } }
        if ($all) { $a }
    }
    return @($hits)
}

function Get-WeArchCandidates {
    param([hashtable] $AppDef)
    $available = @($AppDef.architectures)
    if ($available -contains 'Any') { return ,@('Any') }
    if ($AppDef.forceArch) {
        if ($available -contains $AppDef.forceArch) { return ,@($AppDef.forceArch) }
        return ,@()
    }
    $os = $script:Sys.Architecture
    $order = switch ($os) {
        'ARM64' { if ($script:Sys.Build -ge 22000) { @('ARM64', 'x64', 'x86') } else { @('ARM64', 'x86') } }
        'x64'   { @('x64', 'x86') }
        default { @('x86') }
    }
    $prefs = $AppDef.archPreference
    if ($prefs -is [hashtable] -and $prefs.ContainsKey($os)) {
        $pref = @($prefs[$os])
        $order = @($pref) + @($order | Where-Object { $pref -notcontains $_ })
    }
    return ,@($order | Where-Object { $available -contains $_ })
}

# ======================================================================================
#  HTTP (HTTPS only, manual redirects, host allow-list, resumable downloads)
# ======================================================================================
# ======================================================================================
#  GitHub token (read as a property; never logged)
# ======================================================================================
function Get-WePropertiesPaths {
    <# Settings files in lookup order: the per-user file first, then the one next to the script. #>
    $paths = @()
    if ($env:APPDATA) { $paths += (Join-Path (Join-Path $env:APPDATA $script:ToolName) $script:PropertiesFileName) }
    $paths += (Join-Path $script:ScriptRoot $script:PropertiesFileName)
    return $paths
}

function Read-WeProperties {
    <# Parses a simple key=value file. Blank lines and lines starting with # or ; are ignored. #>
    param([string] $Path)
    $props = @{}
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $props }
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        $l = $line.Trim()
        if (-not $l -or $l.StartsWith('#') -or $l.StartsWith(';')) { continue }
        $i = $l.IndexOf('=')
        if ($i -lt 1) { continue }
        $k = $l.Substring(0, $i).Trim()
        $v = $l.Substring($i + 1).Trim().Trim('"').Trim("'")
        if ($k) { $props[$k] = $v }
    }
    return $props
}

function Test-WeGitHubTokenFormat {
    param([string] $Token)
    return ($Token -match '^(github_pat_|ghp_|gho_|ghu_|ghs_|ghr_)[A-Za-z0-9_]{20,}$')
}

function Unprotect-WeSecret {
    <# Decrypts a value written by Protect-WeSecret (Windows DPAPI, current user only). #>
    param([string] $Protected)
    $ss = ConvertTo-SecureString -String $Protected
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($ss)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Protect-WeSecret {
    param([Security.SecureString] $Secure)
    return (ConvertFrom-SecureString -SecureString $Secure)   # DPAPI: only this Windows user on this PC can decrypt it
}

function Resolve-WeGitHubAuth {
    param([switch] $SkipEnvironment)
    <#
      Finds a GitHub token. Order: GITHUB_TOKEN environment variable, then
      GITHUB_TOKEN_PROTECTED / GITHUB_TOKEN in the per-user properties file, then in the
      properties file next to the script. Returns @{ Token; Source } (Token may be $null).
    #>
    if ($env:GITHUB_TOKEN -and -not $SkipEnvironment) {
        if (Test-WeGitHubTokenFormat $env:GITHUB_TOKEN) { return @{ Token = $env:GITHUB_TOKEN; Source = 'GITHUB_TOKEN environment variable' } }
        Write-WeLog 'GITHUB_TOKEN environment variable does not look like a GitHub token; ignoring it.' 'WARN'
    }
    foreach ($path in (Get-WePropertiesPaths)) {
        $props = Read-WeProperties -Path $path
        if ($props.ContainsKey('GITHUB_TOKEN_PROTECTED') -and $props['GITHUB_TOKEN_PROTECTED']) {
            try {
                $t = Unprotect-WeSecret $props['GITHUB_TOKEN_PROTECTED']
                if (Test-WeGitHubTokenFormat $t) { return @{ Token = $t; Source = "$path (encrypted)" } }
            } catch {
                Write-WeLog "The saved GitHub token in $path can't be decrypted (it was saved by another Windows user or PC). Run -SetGitHubToken again." 'WARN'
            }
        }
        if ($props.ContainsKey('GITHUB_TOKEN') -and $props['GITHUB_TOKEN']) {
            $t = $props['GITHUB_TOKEN']
            if (Test-WeGitHubTokenFormat $t) { return @{ Token = $t; Source = $path } }
            Write-WeLog "GITHUB_TOKEN in $path does not look like a GitHub token; ignoring it." 'WARN'
        }
    }
    return @{ Token = $null; Source = '' }
}

function Get-WeGitHubAuth {
    if ($null -eq $script:GitHubAuth) { $script:GitHubAuth = Resolve-WeGitHubAuth }
    return $script:GitHubAuth
}

function Get-WeGitHubTokenSteps {
    $userFile = @(Get-WePropertiesPaths)[0]
    return @(
        'How to add a GitHub token (free; needs no permissions):',
        '  1. Sign in at github.com (any free account).',
        '  2. Open https://github.com/settings/personal-access-tokens/new',
        '     (Settings > Developer settings > Personal access tokens > Fine-grained tokens > Generate new token).',
        '  3. Name: WindowsEssentials. Expiration: e.g. 90 days. Repository access: Public repositories.',
        '     Leave all permissions unchanged, then click Generate token and copy it (starts with github_pat_).',
        '  4. Save it with ONE of these:',
        '       WindowsEssentials.bat -SetGitHubToken     (recommended: hidden input, checked, saved encrypted for your Windows user)',
        "       or add a line  GITHUB_TOKEN=<token>  to $userFile",
        "       or for this window only:  `$env:GITHUB_TOKEN = '<token>'  (PowerShell)   set GITHUB_TOKEN=<token>  (CMD)",
        '  Keep the token private: do not paste it into chats, screenshots or issues.'
    )
}

function Show-WeGitHubTokenHelp {
    param([string] $Reason)
    if ($Reason) { Write-Host "  $Reason" -ForegroundColor Yellow }
    foreach ($l in (Get-WeGitHubTokenSteps)) { Write-Host "  $l" -ForegroundColor Yellow }
    $script:GitHubHelpShown = $true
}

function Get-WeGitHubAppCount {
    param([object[]] $Apps)
    return @(@($Apps) | Where-Object {
        $_ -and ($_.resolver -eq 'GitHubRelease' -or
                 ($_.resolver -eq 'Template' -and $_.resolverConfig.ContainsKey('versionSource') -and $_.resolverConfig.versionSource.type -eq 'GitHubLatest'))
    }).Count
}

function Show-WeGitHubTokenNotice {
    <# Before a run: report the token source, or explain how to add one when many GitHub lookups are coming. #>
    param([object[]] $Apps)
    $n = Get-WeGitHubAppCount -Apps $Apps
    if ($n -eq 0) { return }
    $auth = Get-WeGitHubAuth
    if ($auth.Token) {
        Write-WeLog "GitHub token found ($($auth.Source)); $n GitHub lookups this run." 'DETAIL'
        return
    }
    if ($n -ge 10) {
        Show-WeGitHubTokenHelp -Reason ("No GitHub token found. This run needs $n GitHub lookups; GitHub allows 60 per hour without a token, so repeated runs will hit its limit.")
    } else {
        Write-WeLog "No GitHub token found ($n GitHub lookups). Fine for occasional runs; see -GitHubTokenHelp to add one." 'DETAIL'
    }
}

function Set-WeGitHubToken {
    <# Prompts for a token (hidden input), checks it with GitHub, and saves it DPAPI-encrypted to the per-user properties file. #>
    if (-not $script:UI.Interactive) { Write-Host '-SetGitHubToken needs an interactive console.' -ForegroundColor Red; return $EXIT_USAGE }
    foreach ($l in (Get-WeGitHubTokenSteps | Select-Object -First 6)) { Write-Host "  $l" -ForegroundColor DarkGray }
    Write-Host ''
    $secure = Read-Host 'Paste your GitHub token (input is hidden)' -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    $plain = $plain.Trim()
    if (-not (Test-WeGitHubTokenFormat $plain)) {
        Write-Host 'That does not look like a GitHub token (expected github_pat_... or ghp_...). Nothing was saved.' -ForegroundColor Red
        return $EXIT_USAGE
    }
    # Check the token with GitHub (reads only the caller's rate limit).
    Initialize-WeHttp
    $script:GitHubAuth = @{ Token = $plain; Source = 'new token' }
    try {
        $rl = Get-WeJson -GitHub 'https://api.github.com/rate_limit'
        Write-Host ("  GitHub accepted the token: limit {0} requests/hour, {1} left." -f $rl.resources.core.limit, $rl.resources.core.remaining) -ForegroundColor Green
    } catch {
        Write-Host "  GitHub did not accept the token: $($_.Exception.Message) Nothing was saved." -ForegroundColor Red
        return $EXIT_USAGE
    }
    $path = Save-WeGitHubToken -Secure $secure
    Write-Host "  Saved (encrypted) to $path" -ForegroundColor Green
    Write-Host '  Remove it any time with: WindowsEssentials.bat -RemoveGitHubToken' -ForegroundColor DarkGray
    return $EXIT_OK
}

function Save-WeGitHubToken {
    <# Writes the token DPAPI-encrypted to the per-user properties file; returns the file path. #>
    param([Parameter(Mandatory)] [Security.SecureString] $Secure)
    $path = @(Get-WePropertiesPaths)[0]
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
    $lines = @()
    if (Test-Path -LiteralPath $path) { $lines = @(Get-Content -LiteralPath $path -Encoding UTF8 | Where-Object { $_ -notmatch '^\s*GITHUB_TOKEN(_PROTECTED)?\s*=' }) }
    else { $lines = @('# WindowsEssentials settings (per-user). GITHUB_TOKEN_PROTECTED is encrypted with Windows DPAPI for this user only.') }
    $lines += ('GITHUB_TOKEN_PROTECTED=' + (Protect-WeSecret $Secure))
    [IO.File]::WriteAllLines($path, [string[]]$lines)
    return $path
}

function Remove-WeGitHubToken {
    $removed = 0
    foreach ($path in (Get-WePropertiesPaths)) {
        if (-not (Test-Path -LiteralPath $path)) { continue }
        $all = @(Get-Content -LiteralPath $path -Encoding UTF8)
        $keep = @($all | Where-Object { $_ -notmatch '^\s*GITHUB_TOKEN(_PROTECTED)?\s*=' })
        if ($keep.Count -ne $all.Count) {
            [IO.File]::WriteAllLines($path, [string[]]$keep)
            $removed++
            Write-Host "  Removed the GitHub token from $path" -ForegroundColor Green
        }
    }
    if ($removed -eq 0) { Write-Host '  No saved GitHub token found.' -ForegroundColor DarkGray }
    if ($env:GITHUB_TOKEN) { Write-Host '  Note: GITHUB_TOKEN is still set as an environment variable in this window.' -ForegroundColor Yellow }
    Write-Host '  To revoke it completely, delete it at https://github.com/settings/personal-access-tokens' -ForegroundColor DarkGray
    return $EXIT_OK
}

function Initialize-WeHttp {
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        Add-Type -AssemblyName System.Net.Http
        # Enable TLS 1.2 (and 1.3 when available). Certificate validation is never altered.
        $proto = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        try { $proto = $proto -bor [Net.SecurityProtocolType]'Tls13' } catch { }
        try { [Net.ServicePointManager]::SecurityProtocol = $proto } catch { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 }
    }
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    $handler.UseProxy = $true
    try { $handler.DefaultProxyCredentials = [Net.CredentialCache]::DefaultCredentials } catch { }
    $handler.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
    $client = New-Object System.Net.Http.HttpClient -ArgumentList $handler
    $client.Timeout = [TimeSpan]::FromMinutes(2)   # time to receive response headers
    [void]$client.DefaultRequestHeaders.TryAddWithoutValidation('User-Agent', $script:UserAgent)
    $script:Http = $client
}

function Test-WeHostAllowed {
    param([string] $HostName, [string[]] $AllowedHosts)
    foreach ($pattern in $AllowedHosts) {
        if ($pattern -eq '*') { return $true }
        if ($pattern.StartsWith('*.')) {
            if ($HostName.EndsWith($pattern.Substring(1), [StringComparison]::OrdinalIgnoreCase)) { return $true }
            if ($HostName -ieq $pattern.Substring(2)) { return $true }
        } elseif ($HostName -ieq $pattern) { return $true }
    }
    return $false
}

function Send-WeRequest {
    <# GET with manual redirects (max 10); every hop must be https. Caller disposes .Response. #>
    param([Parameter(Mandatory)] [string] $Uri, [hashtable] $Headers, [long] $RangeFrom = 0)
    $current = [Uri]$Uri
    for ($hop = 0; $hop -le 10; $hop++) {
        if ($current.Scheme -ne 'https') { throw "Refusing non-HTTPS URL: $current" }
        $req = New-Object System.Net.Http.HttpRequestMessage -ArgumentList ([System.Net.Http.HttpMethod]::Get), $current
        if ($Headers) { foreach ($k in $Headers.Keys) { [void]$req.Headers.TryAddWithoutValidation($k, [string]$Headers[$k]) } }
        if ($RangeFrom -gt 0) { $req.Headers.Range = New-Object System.Net.Http.Headers.RangeHeaderValue -ArgumentList $RangeFrom, $null }
        try {
            $resp = $script:Http.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        } catch {
            $inner = $_.Exception
            while ($inner.InnerException) { $inner = $inner.InnerException }
            throw "Network error contacting $($current.Host): $($inner.Message)"
        }
        $code = [int]$resp.StatusCode
        if ($code -ge 300 -and $code -lt 400 -and $null -ne $resp.Headers.Location) {
            $loc = $resp.Headers.Location
            if (-not $loc.IsAbsoluteUri) { $loc = New-Object Uri -ArgumentList $current, $loc }
            $resp.Dispose()
            $current = $loc
            continue
        }
        return [pscustomobject]@{ Response = $resp; FinalUri = $current; StatusCode = $code }
    }
    throw "Too many redirects for $Uri"
}

function Get-WeString {
    param([Parameter(Mandatory)] [string] $Uri, [hashtable] $Headers)
    $r = Send-WeRequest -Uri $Uri -Headers $Headers
    try {
        if ($r.StatusCode -lt 200 -or $r.StatusCode -ge 300) {
            $hint = ''
            if ($Uri -like 'https://api.github.com/*' -and $r.StatusCode -in 403, 429) {
                # Read GitHub's rate-limit headers so the rest of the run can fail fast.
                $remaining = $null; $reset = $null; $vals = $null
                if ($r.Response.Headers.TryGetValues('X-RateLimit-Remaining', [ref]$vals)) { $remaining = @($vals)[0] }
                if ($r.Response.Headers.TryGetValues('X-RateLimit-Reset', [ref]$vals)) { $reset = @($vals)[0] }
                if ($remaining -eq '0' -or $r.StatusCode -eq 429 -or -not $remaining) {
                    $until = (Get-Date).AddMinutes(60)
                    if ($reset -match '^\d+$') { $until = ([DateTimeOffset]::FromUnixTimeSeconds([long]$reset)).LocalDateTime }
                    $script:GitHubLimitedUntil = $until
                    $hint = " (GitHub API rate limit reached; it resets at $($until.ToString('HH:mm')). A GitHub token raises the limit to 5000/hour: run WindowsEssentials.bat -GitHubTokenHelp.)"
                    if (-not $script:GitHubHelpShown -and -not (Get-WeGitHubAuth).Token) { Show-WeGitHubTokenHelp -Reason 'GitHub refused further anonymous requests (60/hour limit).' }
                }
            }
            throw "HTTP $($r.StatusCode) from $Uri$hint"
        }
        return $r.Response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    } finally { $r.Response.Dispose() }
}

function Get-WeJson {
    param([Parameter(Mandatory)] [string] $Uri, [switch] $GitHub)
    $headers = @{ 'Accept' = 'application/json' }
    if ($GitHub) {
        if ($script:GitHubLimitedUntil -and (Get-Date) -lt $script:GitHubLimitedUntil) {
            throw "GitHub API rate limit reached earlier in this run (resets at $($script:GitHubLimitedUntil.ToString('HH:mm'))); not calling GitHub again. Add a token (-GitHubTokenHelp) and run again."
        }
        $headers['Accept'] = 'application/vnd.github+json'
        $headers['X-GitHub-Api-Version'] = '2022-11-28'
        $auth = Get-WeGitHubAuth
        if ($auth.Token) { $headers['Authorization'] = "Bearer $($auth.Token)" }
    }
    try { $text = Get-WeString -Uri $Uri -Headers $headers }
    catch {
        if ($GitHub -and $headers.ContainsKey('Authorization') -and $_.Exception.Message -match 'HTTP 401') {
            # Expired or revoked token: say so once, then continue without it.
            $bad = Get-WeGitHubAuth
            $next = @{ Token = $null; Source = '' }
            if ($bad.Source -eq 'GITHUB_TOKEN environment variable') {
                $next = Resolve-WeGitHubAuth -SkipEnvironment
                if ($next.Token -eq $bad.Token) { $next = @{ Token = $null; Source = '' } }
            }
            if ($next.Token) {
                Write-WeLog "GitHub rejected the token in the GITHUB_TOKEN environment variable (expired or revoked); using the saved token from $($next.Source) instead." 'WARN'
                Write-WeLog 'To stop this warning, clear it in this window: Remove-Item Env:GITHUB_TOKEN (PowerShell) or set GITHUB_TOKEN= (CMD).' 'DETAIL'
            } else {
                Write-WeLog "GitHub rejected the token from $($bad.Source) (expired or revoked). Continuing without a token for this run." 'WARN'
                if ($bad.Source -eq 'GITHUB_TOKEN environment variable') {
                    Write-WeLog 'Fix: clear it with Remove-Item Env:GITHUB_TOKEN (PowerShell) or set GITHUB_TOKEN= (CMD), and save a valid token with -SetGitHubToken.' 'DETAIL'
                } else {
                    Write-WeLog 'Fix: create a new token and run WindowsEssentials.bat -SetGitHubToken (see -GitHubTokenHelp).' 'DETAIL'
                }
            }
            $script:GitHubAuth = $next
            $headers.Remove('Authorization')
            if ($next.Token) { $headers['Authorization'] = "Bearer $($next.Token)" }
            $text = Get-WeString -Uri $Uri -Headers $headers
        } else { throw }
    }
    try { return ($text | ConvertFrom-Json) } catch { throw "Invalid JSON returned by $Uri" }
}

function Format-WeHttpDate {
    # HTTP date headers are Nullable<DateTimeOffset>; PowerShell unwraps nullables, so never use '.Value'.
    param($Date)
    if ($null -eq $Date) { return '' }
    try { return ([DateTimeOffset]$Date).ToString('o') } catch { return [string]$Date }
}

function Get-WeRemoteFingerprint {
    param([string] $Uri, [string[]] $AllowedHosts)
    $r = Send-WeRequest -Uri $Uri
    try {
        if ($r.StatusCode -lt 200 -or $r.StatusCode -ge 300) { throw "HTTP $($r.StatusCode) from $Uri" }
        if (-not (Test-WeHostAllowed $r.FinalUri.Host $AllowedHosts)) { throw "Download host '$($r.FinalUri.Host)' is not an approved source." }
        $etag = ''
        if ($r.Response.Headers.ETag) { $etag = $r.Response.Headers.ETag.Tag }
        $ctype = ''
        if ($r.Response.Content.Headers.ContentType) { $ctype = $r.Response.Content.Headers.ContentType.MediaType }
        return [pscustomobject]@{
            Length       = $r.Response.Content.Headers.ContentLength
            ETag         = $etag
            LastModified = (Format-WeHttpDate $r.Response.Content.Headers.LastModified)
            ContentType  = $ctype
            FinalUri     = $r.FinalUri.AbsoluteUri
        }
    } finally { $r.Response.Dispose() }
}

function Write-WeDownloadProgress {
    param([string] $Activity, [long] $Done, [long] $Total, [double] $Rate, [ref] $LastPct)
    if ($script:EventFile) {
        $now = [Environment]::TickCount
        if ([Math]::Abs($now - $script:LastProgressEvent) -ge 700 -or ($Total -gt 0 -and $Done -ge $Total)) {
            $script:LastProgressEvent = $now
            Write-WeEvent 'progress' ([ordered]@{ id = $script:CurrentAppId; done = $Done; total = $Total; rate = [long]$Rate })
        }
    }
    $pct = -1
    if ($Total -gt 0) { $pct = [int][Math]::Min(100, [Math]::Floor($Done * 100.0 / $Total)) }
    $rateText = if ($Rate -gt 0) { '{0}/s' -f (Format-WeSize $Rate) } else { '' }
    $status = if ($Total -gt 0) { '{0} of {1}  {2}' -f (Format-WeSize $Done), (Format-WeSize $Total), $rateText }
              else { '{0}  {1}' -f (Format-WeSize $Done), $rateText }
    if ($script:UI.ProgressBar) {
        if ($pct -ge 0) { Write-Progress -Id 1 -Activity $Activity -Status $status -PercentComplete $pct }
        else { Write-Progress -Id 1 -Activity $Activity -Status $status }
    } else {
        $bucket = if ($pct -ge 0) { [int]([Math]::Floor($pct / 10) * 10) } else { [int]([Math]::Floor($Done / 25MB)) * 10 }
        if ($bucket -gt $LastPct.Value) {
            $LastPct.Value = $bucket
            if ($pct -ge 0) { Write-Host ('         {0,3}%  {1}' -f $bucket, $status) } else { Write-Host ('         {0}' -f $status) }
        }
    }
}

function Save-WeFile {
    param(
        [Parameter(Mandatory)] [string]   $Uri,
        [Parameter(Mandatory)] [string]   $PartPath,
        [Parameter(Mandatory)] [string[]] $AllowedHosts,
        [string] $Activity = 'Downloading',
        [switch] $Resume
    )
    $existing = 0
    if ($Resume -and (Test-Path -LiteralPath $PartPath -PathType Leaf)) { $existing = (Get-Item -LiteralPath $PartPath).Length }
    elseif (Test-Path -LiteralPath $PartPath) { Remove-Item -LiteralPath $PartPath -Force }

    $r = Send-WeRequest -Uri $Uri -RangeFrom $existing
    $resp = $r.Response; $fs = $null; $stream = $null
    try {
        if (-not (Test-WeHostAllowed $r.FinalUri.Host $AllowedHosts)) {
            throw "Download host '$($r.FinalUri.Host)' is not an approved source for this application."
        }
        if ($r.StatusCode -eq 416) {
            $resp.Dispose(); $resp = $null
            Remove-Item -LiteralPath $PartPath -Force -ErrorAction SilentlyContinue
            return (Save-WeFile -Uri $Uri -PartPath $PartPath -AllowedHosts $AllowedHosts -Activity $Activity)
        }
        if ($r.StatusCode -lt 200 -or $r.StatusCode -ge 300) { throw "HTTP $($r.StatusCode) $($resp.ReasonPhrase) from $($r.FinalUri.Host)" }
        $ctype = ''
        if ($resp.Content.Headers.ContentType) { $ctype = $resp.Content.Headers.ContentType.MediaType }
        if ($ctype -match '^text/html') { throw "Server returned an HTML page (Content-Type $ctype) instead of a download." }

        $append = ($r.StatusCode -eq 206 -and $existing -gt 0)
        if (-not $append) { $existing = 0 }
        $len = $resp.Content.Headers.ContentLength
        $total = if ($null -ne $len) { [long]$len + $existing } else { -1 }
        $mode = if ($append) { [IO.FileMode]::Append } else { [IO.FileMode]::Create }
        $fs = New-Object IO.FileStream -ArgumentList $PartPath, $mode, ([IO.FileAccess]::Write), ([IO.FileShare]::None)
        $stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()

        $buffer = New-Object byte[] 262144
        $done = $existing; $startDone = $done
        $sw = [Diagnostics.Stopwatch]::StartNew(); $lastUi = -1000; $lastPct = -1
        while ($true) {
            $task = $stream.ReadAsync($buffer, 0, $buffer.Length)
            $completed = $false
            try { $completed = $task.Wait([TimeSpan]::FromSeconds($script:StallSeconds)) }
            catch {
                $inner = $_.Exception
                while ($inner.InnerException) { $inner = $inner.InnerException }
                throw "Connection interrupted: $($inner.Message)"
            }
            if (-not $completed) { throw "Download stalled (no data for $($script:StallSeconds) seconds)." }
            $read = $task.Result
            if ($read -le 0) { break }
            $fs.Write($buffer, 0, $read)
            $done += $read
            if ($sw.ElapsedMilliseconds - $lastUi -ge 400) {
                $lastUi = $sw.ElapsedMilliseconds
                $rate = if ($sw.Elapsed.TotalSeconds -gt 0) { ($done - $startDone) / $sw.Elapsed.TotalSeconds } else { 0 }
                Write-WeDownloadProgress -Activity $Activity -Done $done -Total $total -Rate $rate -LastPct ([ref]$lastPct)
            }
        }
        $fs.Flush()
        if ($total -gt 0 -and $done -ne $total) { throw "Incomplete download: received $done of $total bytes." }
        $etag = ''
        if ($resp.Headers.ETag) { $etag = $resp.Headers.ETag.Tag }
        return [pscustomobject]@{
            FinalUri     = $r.FinalUri.AbsoluteUri
            Bytes        = $done
            StatusCode   = $r.StatusCode
            ETag         = $etag
            LastModified = (Format-WeHttpDate $resp.Content.Headers.LastModified)
        }
    } finally {
        if ($stream) { $stream.Dispose() }
        if ($fs) { $fs.Dispose() }
        if ($resp) { $resp.Dispose() }
        if ($script:UI -and $script:UI.ProgressBar) { Write-Progress -Id 1 -Activity $Activity -Completed }
    }
}

function Invoke-WeDownloadWithRetry {
    param([string] $Uri, [string] $PartPath, [string[]] $AllowedHosts, [string] $Activity)
    $lastError = $null
    for ($attempt = 1; $attempt -le $script:MaxAttempts; $attempt++) {
        try {
            # Later attempts resume the partial file of this run with an HTTP Range request.
            return (Save-WeFile -Uri $Uri -PartPath $PartPath -AllowedHosts $AllowedHosts -Activity $Activity -Resume:($attempt -gt 1))
        } catch {
            $lastError = $_.Exception.Message
            if ($lastError -match 'not an approved source|Refusing non-HTTPS|HTML page|HTTP 4\d\d' -and $lastError -notmatch 'HTTP (408|416|429)') { break }
            if ($attempt -lt $script:MaxAttempts) {
                $delay = [int][Math]::Pow(2, $attempt + 1)
                Write-WeLog "Attempt $attempt failed: $lastError Retrying in $delay s..." 'WARN'
                Start-Sleep -Seconds $delay
            }
        }
    }
    # Partial download cleanup: never leave a half-written file behind.
    Remove-Item -LiteralPath $PartPath -Force -ErrorAction SilentlyContinue
    throw $lastError
}

function Test-WeInternet {
    foreach ($p in @('https://www.microsoft.com/', 'https://github.com/', 'https://dl.google.com/')) {
        try { $r = Send-WeRequest -Uri $p; $r.Response.Dispose(); return $true } catch { }
    }
    return $false
}

# ======================================================================================
#  Version and checksum helpers
# ======================================================================================
function ConvertTo-WeVersion {
    param([string] $Text)
    if (-not $Text) { return [version]'0.0' }
    $nums = @([regex]::Matches($Text, '\d+') | Select-Object -First 4 | ForEach-Object { [int]$_.Value })
    while ($nums.Count -lt 2) { $nums += 0 }
    return [version]($nums -join '.')
}

function Format-WeVersion {
    param([string] $Raw, [string] $Format)
    if ($Format -eq 'WinRAR' -and $Raw -match '^\d{3,4}$') { return $Raw.Substring(0, $Raw.Length - 2) + '.' + $Raw.Substring($Raw.Length - 2) }
    return $Raw
}

function Get-WeChecksumFromText {
    <#
      Extracts the checksum for $FileName from common checksum file formats:
        <hash>  <name>  /  <hash> *<name>       (sha256sum, SHASUMS256.txt, SHA256SUMS)
        SHA256(<name>)= <hash>                  (OpenSSL style, Wireshark SIGNATURES)
        SHA256 = 1234ABCD 5678EF00 ...          (Nmap digest files, grouped hex)
        <hash>                                  (single-hash .sha256 / .sha512 files)
    #>
    param([string] $Text, [string] $FileName, [ValidateSet('SHA256', 'SHA512')] [string] $Algorithm = 'SHA256')
    $len = if ($Algorithm -eq 'SHA512') { 128 } else { 64 }
    $name = [regex]::Escape($FileName)
    # A bare file name may be listed under a directory; a path (a/b/file) must match exactly,
    # so that e.g. partner-repack entries in Mozilla's SHA256SUMS are never picked.
    $prefix = if ($FileName.Contains('/')) { '' } else { '(?:.*/)?' }
    foreach ($line in ($Text -split "`r?`n")) {
        $l = $line.Trim()
        if ($l -match "^([0-9a-fA-F]{$len})\s+\*?(?:\./)?$prefix$name$") { return $Matches[1].ToLowerInvariant() }
        if ($l -match "^$Algorithm\s*\(\s*$prefix$name\s*\)\s*=\s*([0-9a-fA-F]{$len})$") { return $Matches[1].ToLowerInvariant() }
    }
    if ($Text -match "(?is)$Algorithm\s*=\s*([0-9a-f ]{$len,$($len + 20)})") {
        $hex = ($Matches[1] -replace '\s', '')
        if ($hex.Length -ge $len) { return $hex.Substring(0, $len).ToLowerInvariant() }
    }
    $all = @([regex]::Matches($Text, "(?<![0-9a-fA-F])[0-9a-fA-F]{$len}(?![0-9a-fA-F])") | ForEach-Object { $_.Value.ToLowerInvariant() } | Select-Object -Unique)
    if ($all.Count -eq 1) { return $all[0] }
    return $null
}

function Get-WeUrlFileName {
    param([string] $Url)
    return [Uri]::UnescapeDataString([IO.Path]::GetFileName(([Uri]$Url).AbsolutePath))
}

function New-WeResolution {
    param(
        [string] $Arch, [string] $Url, [string] $Version, [string] $Extension,
        [string] $OfficialHash, [string] $HashAlgorithm = 'SHA256', [string] $HashSource = '',
        [bool] $VersionAuthoritative = $true, [string] $Note = ''
    )
    if (-not $Url) { throw 'Resolver returned no URL.' }
    if ($Url -notmatch '^https://') { throw "Resolved URL is not HTTPS: $Url" }
    if (-not $Extension) { $Extension = [IO.Path]::GetExtension(([Uri]$Url).AbsolutePath).TrimStart('.').ToLowerInvariant() }
    if ($script:PackageTypes -notcontains $Extension) { throw "Unexpected package type '.$Extension' at $Url" }
    if ($OfficialHash) { $OfficialHash = $OfficialHash.Trim().ToLowerInvariant() }
    [pscustomobject]@{
        Arch = $Arch; Url = $Url; Version = $Version; VersionAuthoritative = $VersionAuthoritative; Extension = $Extension
        OfficialHash = $OfficialHash; HashAlgorithm = $HashAlgorithm; HashSource = $HashSource; Note = $Note
    }
}

function Get-WeArchValue {
    <# Looks up a per-architecture value; 'Any' is the fallback key. #>
    param([hashtable] $Map, [string] $Arch)
    if ($null -eq $Map) { return $null }
    if ($Map.ContainsKey($Arch)) { return $Map[$Arch] }
    if ($Map.ContainsKey('Any')) { return $Map['Any'] }
    return $null
}

# ======================================================================================
#  Resolvers (configuration comes from the catalogue)
# ======================================================================================
function Resolve-WeChrome {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $url = Get-WeArchValue $cfg.urls $Arch
    if (-not $url) { throw "No $Arch build." }
    $ver = $null
    try {
        $plat = Get-WeArchValue $cfg.versionPlatforms $Arch
        $j = Get-WeJson "https://versionhistory.googleapis.com/v1/chrome/platforms/$plat/channels/stable/versions"
        $ver = @(@($j.versions) | ForEach-Object { $_.version } | Sort-Object { ConvertTo-WeVersion $_ } -Descending)[0]
    } catch { Write-WeLog "Chrome version lookup failed ($($_.Exception.Message)); the version will be read from the MSI." 'WARN' }
    New-WeResolution -Arch $Arch -Url $url -Version $ver -Extension 'msi' -VersionAuthoritative $false
}

function Resolve-WeMozilla {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $plat = Get-WeArchValue $cfg.platforms $Arch
    if (-not $plat) { throw "No $Arch build." }
    $j = Get-WeJson $cfg.versionUrl
    $v = [string]$j.($cfg.versionKey)
    if ($v -notmatch '^\d+(\.\d+)+$') { throw "Unexpected version '$v' from $($cfg.versionUrl)." }
    $file = $cfg.fileTemplate -replace '\{version\}', $v
    $rel  = "$plat/$($cfg.language)/$file"
    $base = $cfg.archiveBase.TrimEnd('/') + "/$v/"
    $url  = $base + ($rel -replace ' ', '%20')
    $hash = $null
    try { $hash = Get-WeChecksumFromText -Text (Get-WeString ($base + 'SHA256SUMS')) -FileName $rel -Algorithm SHA256 }
    catch { Write-WeLog "Could not read SHA256SUMS: $($_.Exception.Message)" 'WARN' }
    New-WeResolution -Arch $Arch -Url $url -Version $v -Extension 'exe' -OfficialHash $hash -HashSource $(if ($hash) { 'archive.mozilla.org SHA256SUMS' } else { '' })
}

function Resolve-WeEdge {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $edgeArch = Get-WeArchValue $cfg.architectures $Arch
    if (-not $edgeArch) { throw "No $Arch build." }
    $products = Get-WeJson $cfg.apiUrl
    $product = @(@($products) | ForEach-Object { $_ } | Where-Object { $_.Product -eq $cfg.channel })[0]
    if (-not $product) { throw "Channel '$($cfg.channel)' not found in the Edge update API." }
    $release = @($product.Releases) |
        Where-Object { $_.Platform -eq 'Windows' -and $_.Architecture -eq $edgeArch -and @($_.Artifacts | Where-Object { $_.ArtifactName -eq 'msi' }).Count -gt 0 } |
        Sort-Object { ConvertTo-WeVersion $_.ProductVersion } -Descending | Select-Object -First 1
    if (-not $release) { throw "No Windows $edgeArch MSI in Edge $($cfg.channel)." }
    $art = @($release.Artifacts | Where-Object { $_.ArtifactName -eq 'msi' })[0]
    $algo = 'SHA256'
    if ($art.PSObject.Properties['HashAlgorithm'] -and $art.HashAlgorithm) { $algo = ([string]$art.HashAlgorithm).ToUpperInvariant() }
    $hash = $null
    if ($art.PSObject.Properties['Hash']) { $hash = $art.Hash }
    New-WeResolution -Arch $Arch -Url $art.Location -Version $release.ProductVersion -Extension 'msi' -OfficialHash $hash `
        -HashAlgorithm $algo -HashSource $(if ($hash) { 'edgeupdates.microsoft.com API' } else { '' })
}

function Get-WeGitHubLatestRelease {
    param([string] $Repo)
    $key = "latest:$Repo"
    if (-not $script:GitHubCache.ContainsKey($key)) {
        $rel = Get-WeJson -GitHub "https://api.github.com/repos/$Repo/releases/latest"
        if ($rel.draft -or $rel.prerelease) { throw "Latest GitHub release of $Repo is a draft/pre-release." }
        $script:GitHubCache[$key] = $rel
    }
    return $script:GitHubCache[$key]
}

function Get-WeGitHubStableReleases {
    <# Recent stable releases (newest first), for entries whose latest release lacks the package type we need. #>
    param([string] $Repo)
    $key = "list:$Repo"
    if (-not $script:GitHubCache.ContainsKey($key)) {
        $list = @(Get-WeJson -GitHub "https://api.github.com/repos/$Repo/releases?per_page=30")
        $script:GitHubCache[$key] = @($list | ForEach-Object { $_ } | Where-Object { -not $_.draft -and -not $_.prerelease })
    }
    return ,@($script:GitHubCache[$key])
}

function Get-WeAssetNameHint {
    <# Short list of installable asset names, shown when a pattern finds nothing (helps fix the catalogue). #>
    param($Release)
    $names = @(@($Release.assets) | ForEach-Object { $_.name } | Where-Object { $_ -match '\.(exe|msi|zip|msix)$' } | Select-Object -First 12)
    if ($names.Count -eq 0) { return ' (the release has no .exe/.msi/.zip assets)' }
    return " Available: $($names -join ', ')"
}

function Resolve-WeGitHubRelease {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $pattern = Get-WeArchValue $cfg.assetPatterns $Arch
    if (-not $pattern) { throw "No $Arch build." }
    $rel = Get-WeGitHubLatestRelease $cfg.repo
    $asset = @(@($rel.assets) | Where-Object { $_.name -match $pattern })[0]
    $note = ''
    if (-not $asset -and $cfg.ContainsKey('searchReleases') -and $cfg.searchReleases) {
        # The newest release lacks this package type (e.g. PowerShell 7.7 dropped MSI):
        # use the newest stable release that still has it, and say so.
        $latestTag = $rel.tag_name
        foreach ($older in (Get-WeGitHubStableReleases $cfg.repo)) {
            $a2 = @(@($older.assets) | Where-Object { $_.name -match $pattern })[0]
            if ($a2) { $rel = $older; $asset = $a2; $note = "Latest release $latestTag has no matching $Arch package; using $($older.tag_name)."; break }
        }
    }
    if (-not $asset) { throw ("Release $($rel.tag_name) has no asset matching $pattern." + (Get-WeAssetNameHint $rel)) }
    $hash = $null
    if ($asset.PSObject.Properties['digest'] -and $asset.digest -match '^sha256:([0-9a-fA-F]{64})$') { $hash = $Matches[1] }
    $ver = ([string]$rel.tag_name -replace '^[vV]', '')
    if ($cfg.ContainsKey('versionRegex') -and $rel.tag_name -match $cfg.versionRegex) { $ver = $Matches['ver'] }
    New-WeResolution -Arch $Arch -Url $asset.browser_download_url -Version $ver -OfficialHash $hash `
        -HashSource $(if ($hash) { 'GitHub release asset digest' } else { '' }) -Note $note
}

function Resolve-WePageScrape {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $pattern = Get-WeArchValue $cfg.patterns $Arch
    if (-not $pattern) { throw "No $Arch build." }
    $html = Get-WeString $cfg.pageUrl
    $format = ''
    if ($cfg.ContainsKey('versionFormat')) { $format = $cfg.versionFormat }
    $best = $null; $bestVer = $null; $bestText = $null
    foreach ($m in [regex]::Matches($html, $pattern, 'IgnoreCase')) {
        $v = Format-WeVersion $m.Groups['ver'].Value $format
        $vv = ConvertTo-WeVersion $v
        if ($null -eq $best -or $vv -gt $bestVer) { $best = $m; $bestVer = $vv; $bestText = $v }
    }
    if (-not $best) { throw "No $Arch download link found on $($cfg.pageUrl) (page layout may have changed)." }
    $path = $best.Groups['path'].Value
    $url = if ($path -match '^https://') { $path } else { $cfg.baseUrl.TrimEnd('/') + '/' + $path.TrimStart('/') }
    New-WeResolution -Arch $Arch -Url $url -Version $bestText
}

function Resolve-WeVLC {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $pattern = Get-WeArchValue $cfg.patterns $Arch
    if (-not $pattern) { throw "No $Arch build." }
    $html = Get-WeString $cfg.pageUrl
    $best = $null; $bestVer = $null
    foreach ($m in [regex]::Matches($html, $pattern, 'IgnoreCase')) {
        $vv = ConvertTo-WeVersion $m.Groups['ver'].Value
        if ($null -eq $best -or $vv -gt $bestVer) { $best = $m; $bestVer = $vv }
    }
    if (-not $best) { throw "No $Arch installer link found on $($cfg.pageUrl)." }
    $path = $best.Groups['path'].Value
    $url  = $cfg.downloadBase.TrimEnd('/') + $path
    $hash = $null; $src = ''
    try {
        $page = Get-WeString ($cfg.checksumBase.TrimEnd('/') + $path) -Headers @{ 'Accept' = 'text/html' }
        if ($page -match '(?is)SHA-?256\s+checksum.{0,200}?\b([0-9a-f]{64})\b') { $hash = $Matches[1]; $src = 'get.videolan.org' }
    } catch { }
    if (-not $hash) {
        try {
            $hash = Get-WeChecksumFromText -Text (Get-WeString ($url + '.sha256')) -FileName (Get-WeUrlFileName $url)
            if ($hash) { $src = 'download.videolan.org .sha256' }
        } catch { }
    }
    if (-not $hash) { throw 'VideoLAN published no SHA-256 for this file; a mirror download is refused without it.' }
    New-WeResolution -Arch $Arch -Url $url -Version $best.Groups['ver'].Value -OfficialHash $hash -HashSource $src
}

function Resolve-WeVSCode {
    param([hashtable] $App, [string] $Arch)
    $plat = Get-WeArchValue $App.resolverConfig.platforms $Arch
    if (-not $plat) { throw "No $Arch build." }
    try {
        $j = Get-WeJson "https://update.code.visualstudio.com/api/update/$plat/stable/latest"
        if (-not $j.PSObject.Properties['url'] -or -not $j.url) { throw 'Update API returned no URL.' }
        $ver = $null
        if ($j.PSObject.Properties['productVersion']) { $ver = $j.productVersion }
        if (-not $ver -and $j.PSObject.Properties['name']) { $ver = $j.name }
        $hash = $null
        if ($j.PSObject.Properties['sha256hash']) { $hash = $j.sha256hash }
        return (New-WeResolution -Arch $Arch -Url $j.url -Version $ver -Extension 'exe' -OfficialHash $hash `
                    -HashSource $(if ($hash) { 'update.code.visualstudio.com API' } else { '' }))
    } catch {
        Write-WeLog "VS Code update API unavailable ($($_.Exception.Message)); using the permalink." 'WARN'
        return (New-WeResolution -Arch $Arch -Url "https://update.code.visualstudio.com/latest/$plat/stable" -Version $null -Extension 'exe' -VersionAuthoritative $false)
    }
}

function Resolve-WePython {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $pattern = Get-WeArchValue $cfg.filePatterns $Arch
    if (-not $pattern) { throw "No $Arch build." }
    $max = [int]$cfg.maxCandidates
    try {
        $rels = Get-WeJson $cfg.apiReleases
        if ($rels -and $rels.PSObject.Properties['results']) { $rels = $rels.results }
        $cands = foreach ($r in @($rels)) {
            if ($r.name -match '^Python (3\.\d+\.\d+)$') {
                $ver = $Matches[1]
                if ($r.resource_uri -match '/release/(\d+)/?$') { [pscustomobject]@{ Version = $ver; Id = $Matches[1] } }
            }
        }
        $cands = @($cands | Sort-Object { ConvertTo-WeVersion $_.Version } -Descending | Select-Object -First $max)
        $newest = if ($cands.Count) { $cands[0].Version } else { $null }
        foreach ($c in $cands) {
            $files = Get-WeJson ($cfg.apiFiles -f $c.Id)
            if ($files -and $files.PSObject.Properties['results']) { $files = $files.results }
            foreach ($f in @($files)) {
                $name = Get-WeUrlFileName $f.url
                if ($name -match $pattern) {
                    $hash = $null
                    if ($f.PSObject.Properties['sha256_sum'] -and $f.sha256_sum -match '^[0-9a-fA-F]{64}$') { $hash = $f.sha256_sum }
                    $note = ''
                    if ($c.Version -ne $newest) { $note = "Python $newest has no classic $Arch installer; using $($c.Version)." }
                    return (New-WeResolution -Arch $Arch -Url $f.url -Version $c.Version -OfficialHash $hash `
                                -HashSource $(if ($hash) { 'python.org downloads API' } else { '' }) -Note $note)
                }
            }
        }
        throw 'No matching installer in the newest releases.'
    } catch { Write-WeLog "python.org API lookup failed ($($_.Exception.Message)); falling back to the FTP index." 'WARN' }

    $root = $cfg.ftpRoot
    $index = Get-WeString $root
    $vers = @([regex]::Matches($index, 'href="(3\.\d+\.\d+)/"') | ForEach-Object { $_.Groups[1].Value } |
              Sort-Object { ConvertTo-WeVersion $_ } -Descending -Unique | Select-Object -First $max)
    foreach ($v in $vers) {
        $dir = Get-WeString ($root + $v + '/')
        foreach ($m in [regex]::Matches($dir, 'href="([^"/]+\.exe)"')) {
            $name = $m.Groups[1].Value
            if ($name -match $pattern -and $Matches['ver'] -eq $v) {
                $note = ''
                if ($v -ne $vers[0]) { $note = "Python $($vers[0]) has no classic $Arch installer; using $v." }
                return (New-WeResolution -Arch $Arch -Url ($root + $v + '/' + $name) -Version $v -Note $note)
            }
        }
    }
    throw "No classic Python $Arch installer found in the $max newest releases."
}

function Resolve-WeDotNet {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $rid = Get-WeArchValue $cfg.rids $Arch
    if (-not $rid) { throw "No $Arch build." }
    $component = $cfg.component
    $idx = Get-WeJson $cfg.indexUrl
    $all = @($idx.'releases-index')
    $lts = @($all | Where-Object { $_.'release-type' -eq 'lts' -and $_.'support-phase' -eq 'active' })
    if ($lts.Count -eq 0) { $lts = @($all | Where-Object { $_.'release-type' -eq 'lts' -and $_.'support-phase' -eq 'maintenance' }) }
    if ($lts.Count -eq 0) { throw 'No supported LTS channel found in .NET release metadata.' }
    $chan = $lts | Sort-Object { ConvertTo-WeVersion $_.'channel-version' } -Descending | Select-Object -First 1
    $rj = Get-WeJson $chan.'releases.json'
    $latest = $chan.'latest-release'
    $rel = @(@($rj.releases) | Where-Object { $_.'release-version' -eq $latest })[0]
    if (-not $rel) { $rel = @($rj.releases)[0] }
    if (-not $rel.PSObject.Properties[$component] -or -not $rel.$component) { throw "Release $latest has no '$component' component." }
    $part = $rel.$component
    $file = @(@($part.files) | Where-Object { $_.PSObject.Properties['rid'] -and $_.rid -eq $rid -and $_.name -like '*.exe' })[0]
    if (-not $file) { throw "No $rid installer for $component in .NET $latest." }
    New-WeResolution -Arch $Arch -Url $file.url -Version $part.version -Extension 'exe' -OfficialHash $file.hash `
        -HashAlgorithm 'SHA512' -HashSource 'dotnet release metadata' -Note ".NET $($chan.'channel-version') LTS"
}

function Resolve-WePuTTY {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $pattern = Get-WeArchValue $cfg.patterns $Arch
    if (-not $pattern) { throw "No $Arch build." }
    $txt = Get-WeString $cfg.checksumUrl
    foreach ($line in ($txt -split "`r?`n")) {
        if ($line -match '^([0-9a-fA-F]{64})\s+\*?(\S+)\s*$') {
            $hash = $Matches[1]; $path = $Matches[2]
            if ($path -match $pattern) {
                $ver = $Matches['ver']
                return (New-WeResolution -Arch $Arch -Url (($cfg.baseUrl -f $ver) + $path) -Version $ver -Extension 'msi' `
                            -OfficialHash $hash -HashSource 'the.earth.li sha256sums')
            }
        }
    }
    throw "No $Arch installer listed in $($cfg.checksumUrl)."
}

function Resolve-WeWinSCP {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $page = Get-WeString $cfg.versionPage
    $ver = [regex]::Matches($page, 'WinSCP-(\d+(?:\.\d+)+)-Setup\.exe') | ForEach-Object { $_.Groups[1].Value } |
           Sort-Object { ConvertTo-WeVersion $_ } -Descending | Select-Object -First 1
    if (-not $ver) { throw 'Could not determine the current WinSCP version.' }
    $esc = [regex]::Escape($ver)
    $hash = $null
    try {
        $readme = Get-WeString ($cfg.readMeUrl -f $ver)
        if ($readme -match "(?s)WinSCP-$esc-Setup\.exe\s*\r?\n(?:[ \t]*-[^\r\n]*\r?\n){0,4}?[ \t]*- SHA-256:\s*([0-9a-fA-F]{64})") { $hash = $Matches[1] }
    } catch { Write-WeLog "Could not read WinSCP release notes: $($_.Exception.Message)" 'WARN' }
    $dl = Get-WeString ($cfg.downloadPage -f $ver) -Headers @{ 'Accept' = 'text/html' }
    $url = $null
    foreach ($m in [regex]::Matches($dl, "href=""(?<u>[^""]*WinSCP-$esc-Setup\.exe(?!/download)[^""]*)""", 'IgnoreCase')) {
        $u = [Net.WebUtility]::HtmlDecode($m.Groups['u'].Value)
        if ($u -match '/download/?$') { continue }
        if ($u.StartsWith('/')) { $u = 'https://winscp.net' + $u }
        if ($u -match '^https://') { $url = $u; break }
    }
    if (-not $url) { throw 'Direct download link not found on the WinSCP download page (page layout may have changed).' }
    New-WeResolution -Arch $Arch -Url $url -Version $ver -Extension 'exe' -OfficialHash $hash -HashSource $(if ($hash) { 'WinSCP release ReadMe' } else { '' })
}

function Resolve-WeStaticUrl {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $primary = Get-WeArchValue $cfg.urls $Arch
    if (-not $primary) { throw "No $Arch build." }
    $urls = @($primary)
    $fb = $null
    if ($cfg.ContainsKey('fallbackUrls')) { $fb = Get-WeArchValue $cfg.fallbackUrls $Arch }
    if ($fb) { $urls += $fb }
    $errors = @()
    foreach ($u in $urls) {
        try {
            $fp = Get-WeRemoteFingerprint -Uri $u -AllowedHosts $App.allowedHosts
            if ($fp.ContentType -match '^text/html') { throw 'permalink returned an HTML page' }
            return (New-WeResolution -Arch $Arch -Url $u -Version $null -Extension $(if ($cfg.ContainsKey('extension')) { $cfg.extension } else { $null }) -VersionAuthoritative $false)
        } catch { $errors += "$u -> $($_.Exception.Message)" }
    }
    throw ($errors -join '; ')
}

function Get-WeTemplateVersion {
    param([hashtable] $Source)
    $type = $Source.type
    switch ($type) {
        'Regex' {
            $text = Get-WeString $Source.url
            $vals = @([regex]::Matches($text, $Source.pattern, 'IgnoreCase') | ForEach-Object { $_.Groups['ver'].Value } | Where-Object { $_ })
            if ($vals.Count -eq 0) { throw "No version found on $($Source.url) (page layout may have changed)." }
            $v = $vals | Sort-Object { ConvertTo-WeVersion $_ } -Descending | Select-Object -First 1
            return @{ Version = $v; Tag = $v }
        }
        'Text' {
            $t = (Get-WeString $Source.url).Trim()
            if ($t -notmatch '^[vV]?\d+(\.\d+)+$') { throw "Unexpected version text '$t' from $($Source.url)." }
            return @{ Version = ($t -replace '^[vV]', ''); Tag = $t }
        }
        'JsonPath' {
            $obj = Get-WeJson $Source.url
            foreach ($seg in ($Source.path -split '\.')) { $obj = $obj.$seg }
            $v = [string]$obj
            if ($v -notmatch '^\d+(\.\d+)+') { throw "Unexpected version '$v' from $($Source.url)." }
            return @{ Version = $v; Tag = $v }
        }
        'GitHubLatest' {
            $rel = Get-WeGitHubLatestRelease $Source.repo
            return @{ Version = ([string]$rel.tag_name -replace '^[vV]', ''); Tag = [string]$rel.tag_name }
        }
        default { throw "Unknown versionSource type '$type'." }
    }
}

function Expand-WeTemplate {
    param([string] $Template, [hashtable] $Vars)
    $out = $Template
    foreach ($k in $Vars.Keys) { $out = $out.Replace('{' + $k + '}', [string]$Vars[$k]) }
    if ($out -match '\{[a-zA-Z]+\}') { throw "Unexpanded placeholder in '$Template'." }
    return $out
}

function Resolve-WeTemplate {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $urlT = Get-WeArchValue $cfg.urls $Arch
    if (-not $urlT) { throw "No $Arch build." }
    $vars = @{}; $version = $null
    if ($cfg.ContainsKey('versionSource') -and $cfg.versionSource) {
        $vi = Get-WeTemplateVersion $cfg.versionSource
        $version = $vi.Version
        $vars = @{ version = $vi.Version; tag = $vi.Tag }
    }
    $url = Expand-WeTemplate $urlT $vars
    $algo = 'SHA256'
    if ($cfg.ContainsKey('checksumAlgorithm')) { $algo = $cfg.checksumAlgorithm }
    $ckT = $null
    if ($cfg.ContainsKey('checksumUrls')) { $ckT = Get-WeArchValue $cfg.checksumUrls $Arch }
    if (-not $ckT -and $cfg.ContainsKey('checksumUrl')) { $ckT = $cfg.checksumUrl }
    $hash = $null; $src = ''
    if ($ckT) {
        $ckUrl = Expand-WeTemplate $ckT $vars
        try {
            $hash = Get-WeChecksumFromText -Text (Get-WeString $ckUrl) -FileName (Get-WeUrlFileName $url) -Algorithm $algo
            if ($hash) { $src = ([Uri]$ckUrl).Host + ' ' + (Get-WeUrlFileName $ckUrl) }
            else { Write-WeLog "Checksum file $ckUrl has no entry for $(Get-WeUrlFileName $url)." 'WARN' }
        } catch { Write-WeLog "Could not read checksum file $($ckUrl): $($_.Exception.Message)" 'WARN' }
    }
    New-WeResolution -Arch $Arch -Url $url -Version $version -Extension $App.packageType -OfficialHash $hash -HashAlgorithm $algo `
        -HashSource $src -VersionAuthoritative ([bool]$version)
}

function Resolve-WeNodeJS {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $fileT = Get-WeArchValue $cfg.files $Arch
    if (-not $fileT) { throw "No $Arch build." }
    $index = Get-WeJson $cfg.indexUrl
    # index.json is newest-first; 'lts' is false or the LTS codename.
    $lts = @(@($index) | ForEach-Object { $_ } | Where-Object { $_.lts -and $_.lts -ne $false })[0]
    if (-not $lts) { throw 'No LTS release found in the Node.js index.' }
    $ver = ([string]$lts.version) -replace '^v', ''
    $vars = @{ version = $ver }
    $file = Expand-WeTemplate $fileT $vars
    $base = Expand-WeTemplate $cfg.baseUrl $vars
    $hash = $null
    try { $hash = Get-WeChecksumFromText -Text (Get-WeString ($base + 'SHASUMS256.txt')) -FileName $file } catch { }
    if (-not $hash) { throw "Node.js $ver has no $file (SHASUMS256.txt has no entry)." }
    New-WeResolution -Arch $Arch -Url ($base + $file) -Version $ver -Extension 'msi' -OfficialHash $hash -HashSource 'nodejs.org SHASUMS256.txt' -Note "LTS '$($lts.lts)'"
}

function Resolve-WeGoLang {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $goArch = Get-WeArchValue $cfg.arches $Arch
    if (-not $goArch) { throw "No $Arch build." }
    $rels = @(Get-WeJson $cfg.apiUrl)
    $rel = @($rels | ForEach-Object { $_ } | Where-Object { $_.stable })[0]
    if (-not $rel) { throw 'No stable Go release in the go.dev feed.' }
    $file = @(@($rel.files) | Where-Object { $_.os -eq 'windows' -and $_.arch -eq $goArch -and $_.kind -eq 'installer' })[0]
    if (-not $file) { throw "No Windows $goArch installer for $($rel.version)." }
    New-WeResolution -Arch $Arch -Url ("https://go.dev/dl/" + $file.filename) -Version (([string]$rel.version) -replace '^go', '') `
        -Extension 'msi' -OfficialHash $file.sha256 -HashSource 'go.dev/dl JSON'
}

function Resolve-WeAdoptium {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $aArch = Get-WeArchValue $cfg.arches $Arch
    if (-not $aArch) { throw "No $Arch build." }
    $info = Get-WeJson $cfg.releasesUrl
    $feature = [int]$info.most_recent_lts
    $url = Expand-WeTemplate $cfg.assetsUrl @{ feature = $feature; arch = $aArch }
    $items = @(Get-WeJson $url)
    $item = @($items | ForEach-Object { $_ } | Where-Object { $_.binary.PSObject.Properties['installer'] -and $_.binary.installer })[0]
    if (-not $item) { throw "No Windows $aArch MSI for Temurin $feature." }
    $inst = $item.binary.installer
    $ver = [string]$item.version.semver
    New-WeResolution -Arch $Arch -Url $inst.link -Version $ver -Extension 'msi' -OfficialHash $inst.checksum -HashSource 'Adoptium API' -Note "JDK $feature (LTS)"
}

function Resolve-WeJetBrains {
    param([hashtable] $App, [string] $Arch)
    $cfg = $App.resolverConfig
    $plat = Get-WeArchValue $cfg.platforms $Arch
    if (-not $plat) { throw "No $Arch build." }
    $j = Get-WeJson (Expand-WeTemplate $cfg.apiUrl @{ code = $cfg.code })
    $rel = @($j.($cfg.code))[0]
    if (-not $rel) { throw "JetBrains API returned no release for product code '$($cfg.code)'." }
    if (-not $rel.downloads.PSObject.Properties[$plat]) { throw "No '$plat' download for $($cfg.code) $($rel.version)." }
    $d = $rel.downloads.$plat
    $hash = $null
    if ($d.PSObject.Properties['checksumLink'] -and $d.checksumLink) {
        try { $hash = Get-WeChecksumFromText -Text (Get-WeString $d.checksumLink) -FileName (Get-WeUrlFileName $d.link) } catch { }
    }
    New-WeResolution -Arch $Arch -Url $d.link -Version $rel.version -Extension 'exe' -OfficialHash $hash -HashSource $(if ($hash) { 'JetBrains checksum file' } else { '' })
}

function Resolve-WeDownload {
    param([hashtable] $App, [string] $Arch)
    switch ($App.resolver) {
        'Chrome'        { return Resolve-WeChrome        -App $App -Arch $Arch }
        'Mozilla'       { return Resolve-WeMozilla       -App $App -Arch $Arch }
        'Edge'          { return Resolve-WeEdge          -App $App -Arch $Arch }
        'GitHubRelease' { return Resolve-WeGitHubRelease -App $App -Arch $Arch }
        'PageScrape'    { return Resolve-WePageScrape    -App $App -Arch $Arch }
        'VLC'           { return Resolve-WeVLC           -App $App -Arch $Arch }
        'VSCode'        { return Resolve-WeVSCode        -App $App -Arch $Arch }
        'Python'        { return Resolve-WePython        -App $App -Arch $Arch }
        'DotNet'        { return Resolve-WeDotNet        -App $App -Arch $Arch }
        'PuTTY'         { return Resolve-WePuTTY         -App $App -Arch $Arch }
        'WinSCP'        { return Resolve-WeWinSCP        -App $App -Arch $Arch }
        'StaticUrl'     { return Resolve-WeStaticUrl     -App $App -Arch $Arch }
        'Template'      { return Resolve-WeTemplate      -App $App -Arch $Arch }
        'NodeJS'        { return Resolve-WeNodeJS        -App $App -Arch $Arch }
        'GoLang'        { return Resolve-WeGoLang        -App $App -Arch $Arch }
        'Adoptium'      { return Resolve-WeAdoptium      -App $App -Arch $Arch }
        'JetBrains'     { return Resolve-WeJetBrains     -App $App -Arch $Arch }
        default         { throw "Resolver '$($App.resolver)' cannot download (manual source)." }
    }
}

# ======================================================================================
#  Validation
# ======================================================================================
function Test-WeFileHeader {
    param([string] $Path, [string] $Extension)
    $bytes = New-Object byte[] 512
    $fs = [IO.File]::OpenRead($Path)
    try { $n = $fs.Read($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
    $head = [Text.Encoding]::ASCII.GetString($bytes, 0, $n)
    if ($Extension -ne 'zip' -and $head -match '(?i)<!doctype|<html|<head|<body|<\?xml') { return 'File is an HTML/XML document, not an installer.' }
    switch ($Extension) {
        'exe' { if ($n -lt 2 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) { return 'File does not have a Windows executable (MZ) header.' } }
        'msi' {
            $sig = [byte[]](0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1)
            for ($i = 0; $i -lt 8; $i++) { if ($n -lt 8 -or $bytes[$i] -ne $sig[$i]) { return 'File does not have a Windows Installer (MSI) header.' } }
        }
        'zip' { if ($n -lt 4 -or $bytes[0] -ne 0x50 -or $bytes[1] -ne 0x4B -or $bytes[2] -ne 0x03 -or $bytes[3] -ne 0x04) { return 'File does not have a ZIP header.' } }
    }
    return $null
}

function Get-WeSignature {
    param([string] $Path, [string] $SubjectPattern, [string] $Extension)
    if ($Extension -eq 'zip') {
        return [pscustomobject]@{ Status = 'NotApplicable'; Subject = ''; SignerMatches = $false; Message = 'ZIP archives carry no Authenticode signature.' }
    }
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    if ($Path.EndsWith('.part') -and [string]$sig.Status -in @('NotSupportedFileFormat', 'UnknownError')) {
        # Some subject interface packages pick the file type by extension: check under the real extension.
        $probe = $Path.Substring(0, $Path.Length - 5) + '.verify.' + $Extension
        Move-Item -LiteralPath $Path -Destination $probe -Force
        try { $sig = Get-AuthenticodeSignature -LiteralPath $probe } finally { Move-Item -LiteralPath $probe -Destination $Path -Force }
    }
    $subject = ''
    if ($sig.SignerCertificate) { $subject = $sig.SignerCertificate.Subject }
    [pscustomobject]@{
        Status        = [string]$sig.Status
        Subject       = $subject
        SignerMatches = [bool]($subject -and $SubjectPattern -and ($subject -match $SubjectPattern))
        Message       = $sig.StatusMessage
    }
}

function Test-WeInstaller {
    <# Full validation of a downloaded file. A successful HTTP response alone is never trusted. #>
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [hashtable] $App,
        [Parameter(Mandatory)] [string] $Extension,
        [string] $OfficialHash,
        [string] $HashAlgorithm = 'SHA256'
    )
    $r = [ordered]@{ Passed = $false; Reason = ''; SizeBytes = 0; Sha256 = ''; ChecksumStatus = 'NotPublished'; SignatureStatus = ''; Signer = ''; Warnings = @() }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { $r.Reason = 'File does not exist.'; return [pscustomobject]$r }
    $r.SizeBytes = (Get-Item -LiteralPath $Path).Length
    if ($r.SizeBytes -lt ([double]$App.minSizeMB * 1MB)) {
        $r.Reason = "File is too small ($(Format-WeSize $r.SizeBytes); expected at least $($App.minSizeMB) MB)."
        return [pscustomobject]$r
    }
    $hdr = Test-WeFileHeader -Path $Path -Extension $Extension
    if ($hdr) { $r.Reason = $hdr; return [pscustomobject]$r }

    $r.Sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($OfficialHash) {
        $actual = if ($HashAlgorithm -eq 'SHA256') { $r.Sha256 } else { (Get-FileHash -LiteralPath $Path -Algorithm $HashAlgorithm).Hash.ToLowerInvariant() }
        if ($actual -eq $OfficialHash.ToLowerInvariant()) { $r.ChecksumStatus = "Match ($HashAlgorithm)" }
        else {
            $r.ChecksumStatus = "MISMATCH ($HashAlgorithm)"
            $r.Reason = "Checksum mismatch: expected $OfficialHash, got $actual."
            return [pscustomobject]$r
        }
    }

    $required = [bool]$App.signature.required
    $mirror = (@($App.allowedHosts) -contains '*')
    $sig = Get-WeSignature -Path $Path -SubjectPattern $App.signature.subjectPattern -Extension $Extension
    $r.SignatureStatus = $sig.Status; $r.Signer = $sig.Subject
    if ($sig.Status -eq 'HashMismatch') { $r.Reason = 'Authenticode signature present but the file was modified (HashMismatch).'; return [pscustomobject]$r }
    if ($sig.Status -eq 'Valid') {
        if (-not $sig.SignerMatches -and $App.signature.subjectPattern) {
            if ($required) {
                $r.Reason = "Unexpected signer '$($sig.Subject)' (expected pattern '$($App.signature.subjectPattern)')."
                return [pscustomobject]$r
            }
            $r.Warnings += "Signed by '$($sig.Subject)', which differs from the expected publisher pattern '$($App.signature.subjectPattern)'."
        }
    } elseif ($required -or $mirror) {
        $r.Reason = "Authenticode signature required but status is '$($sig.Status)'. $($sig.Message)"
        return [pscustomobject]$r
    } elseif ($sig.Status -ne 'NotApplicable') {
        $r.Warnings += "Not Authenticode-verified ($($sig.Status))."
    }
    if (-not $OfficialHash -and $sig.Status -ne 'Valid') {
        $r.Warnings += 'No vendor checksum and no valid signature: integrity rests on HTTPS from the official host only.'
    }
    if ($mirror -and -not $OfficialHash) { $r.Reason = 'Mirror download without a published checksum is not accepted.'; return [pscustomobject]$r }
    $r.Passed = $true
    return [pscustomobject]$r
}

function Get-WeMsiProperty {
    param([string] $Path, [string] $Property)
    $installer = $null; $db = $null; $view = $null; $rec = $null
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $db   = $installer.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $installer, @($Path, 0))
        $view = $db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $db, @("SELECT ``Value`` FROM ``Property`` WHERE ``Property``='$Property'"))
        [void]$view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null)
        $rec  = $view.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $view, $null)
        if ($rec) { return $rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $rec, 1) }
        return $null
    } catch { return $null }
    finally {
        if ($view) { try { [void]$view.GetType().InvokeMember('Close', 'InvokeMethod', $null, $view, $null) } catch { } }
        foreach ($o in @($rec, $view, $db, $installer)) { if ($o) { try { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($o) } catch { } } }
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
    }
}

function Get-WeFileVersion {
    param([string] $Path, [string] $Extension)
    $v = $null
    if ($Extension -eq 'msi') { $v = Get-WeMsiProperty -Path $Path -Property 'ProductVersion' }
    elseif ($Extension -eq 'exe') {
        $vi = (Get-Item -LiteralPath $Path).VersionInfo
        $v = $vi.ProductVersion
        if (-not $v -or $v -notmatch '\d') { $v = $vi.FileVersion }
    }
    if ($v -and $v -match '(\d+(?:\.\d+){0,3})') { return $Matches[1] }
    return $null
}

# ======================================================================================
#  Manifest and CSV logs
# ======================================================================================
function Read-WeManifest {
    $m = @{}
    if (Test-Path -LiteralPath $script:Paths.Manifest -PathType Leaf) {
        try {
            $raw = Get-Content -LiteralPath $script:Paths.Manifest -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $raw.PSObject.Properties) { $m[$p.Name] = $p.Value }
        } catch { Write-WeLog "manifest.json is unreadable and will be rebuilt: $($_.Exception.Message)" 'WARN' }
    }
    return $m
}

function Save-WeManifest {
    param([hashtable] $Manifest)
    $ordered = [ordered]@{}
    foreach ($k in ($Manifest.Keys | Sort-Object)) { $ordered[$k] = $Manifest[$k] }
    $tmp = $script:Paths.Manifest + '.tmp'
    Set-Content -LiteralPath $tmp -Value ([pscustomobject]$ordered | ConvertTo-Json -Depth 6) -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $script:Paths.Manifest -Force
}

function Add-WeCsvLog {
    param([string] $Path, [pscustomobject] $Record)
    try { $Record | Export-Csv -LiteralPath $Path -Append -NoTypeInformation -Encoding UTF8 -Force }
    catch { Write-WeLog "Could not write log ${Path}: $($_.Exception.Message)" 'WARN' }
}

function New-WeDownloadRecord {
    param([hashtable] $App)
    [pscustomobject][ordered]@{
        Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); RunId = $script:RunId
        AppId = $App.id; Application = $App.name; Category = $App.category; LicenseType = $App.licenseType
        Distribution = $App.distribution; Version = ''; Architecture = ''; Url = ''; FinalUrl = ''; FileName = ''
        SizeBytes = ''; Sha256 = ''; ChecksumStatus = ''; ChecksumSource = ''; SignatureStatus = ''; Signer = ''
        Status = ''; Error = ''
    }
}

# ======================================================================================
#  Download orchestration
# ======================================================================================
function Get-WeTargetName {
    param([hashtable] $App, [string] $Version, [string] $Arch, [string] $Extension)
    $v = if ($Version) { $Version } else { 'latest' }
    return Get-WeSafeFileName ('{0}_{1}_{2}.{3}' -f $App.fileStem, $v, $Arch, $Extension)
}

function Resolve-WeForApp {
    <# Returns @{ Resolution; Errors; Candidates }. #>
    param([hashtable] $App)
    $cands = Get-WeArchCandidates -AppDef $App
    $res = $null; $errs = @()
    foreach ($arch in $cands) {
        try { $res = Resolve-WeDownload -App $App -Arch $arch; break }
        catch {
            $errs += "${arch}: $($_.Exception.Message)"
            # A rate limit or network failure affects every architecture alike: don't repeat it.
            if ($_.Exception.Message -match 'rate limit|Network error contacting') { break }
        }
    }
    return @{ Resolution = $res; Errors = $errs; Candidates = $cands }
}

function Get-WePolicySkip {
    <#
      Decides, without any network access, whether an application must be skipped by
      policy. Returns a download record (ManualOnly, WebInstallerOnly, Incompatible) or
      $null when the application is eligible for download on this PC.
    #>
    param([hashtable] $App)
    $rec = New-WeDownloadRecord -App $App
    if ($App.distribution -eq 'Manual') {
        $rec.Status = 'ManualOnly'; $rec.Url = $App.downloadSource
        $rec.Error = 'No stable direct download; download manually from the official page.'
        return $rec
    }
    if ($App.distribution -eq 'WebInstaller' -and -not $AllowWebInstaller) {
        $rec.Status = 'WebInstallerOnly'; $rec.Url = $App.downloadSource
        $rec.Error = 'Only a web installer (bootstrapper) exists; not downloaded. Use -AllowWebInstaller to download it anyway.'
        return $rec
    }
    $archCands = Get-WeArchCandidates -AppDef $App
    if (@($archCands).Count -eq 0) {
        $rec.Status = 'Incompatible'
        $rec.Error = "No build for $($script:Sys.Architecture) (vendor ships: $(@($App.architectures) -join ', '))."
        return $rec
    }
    return $null
}

function New-WeLicenceExcludedRecord {
    param([hashtable] $App)
    $rec = New-WeDownloadRecord -App $App
    $rec.Status = 'ExcludedByLicence'
    $rec.Error = "Licence type '$($App.licenseType)' ($($App.license)) is excluded by the FOSS-first policy. Use -IncludeFreeware or name it with -App."
    return $rec
}

function New-WeDownloadPlan {
    <#
      Classifies a selection before anything is downloaded. Returns
      @{ Eligible = [apps to download]; Skipped = [records]; } where Skipped holds
      ExcludedByLicence, ManualOnly, WebInstallerOnly and Incompatible records.
      Uses only the catalogue and the detected architecture (no network).
    #>
    param([object[]] $Apps, [object[]] $Excluded)
    $eligible = New-Object System.Collections.ArrayList
    $skipped  = New-Object System.Collections.ArrayList
    foreach ($a in @($Excluded)) { if ($a) { [void]$skipped.Add((New-WeLicenceExcludedRecord -App $a)) } }
    foreach ($a in @($Apps)) {
        if (-not $a) { continue }
        $skip = Get-WePolicySkip -App $a
        if ($skip) { [void]$skipped.Add($skip) } else { [void]$eligible.Add($a) }
    }
    return @{ Eligible = $eligible.ToArray(); Skipped = $skipped.ToArray() }
}

function Invoke-WeAppDownload {
    param([hashtable] $App, [hashtable] $Manifest, [int] $Index, [int] $Count)
    Write-WeLog ("[{0}/{1}] {2}  ({3}, {4})" -f $Index, $Count, $App.name, $App.licenseType, $App.distribution) 'STEP'

    # --- manual-only, web-installer and architecture policy (no network) -------------
    $skip = Get-WePolicySkip -App $App
    if ($skip) {
        if ($skip.Status -eq 'ManualOnly') {
            Write-WeLog "Manual download required: $($App.downloadSource)" 'MANUAL'
            if ($App.notes) { Write-WeLog $App.notes 'DETAIL' }
        } else { Write-WeLog $skip.Error 'WARN' }
        return $skip
    }
    $rec = New-WeDownloadRecord -App $App

    $rr = Resolve-WeForApp -App $App
    $res = $rr.Resolution
    if (-not $res) {
        $rec.Status = 'Failed'; $rec.Error = 'Could not resolve download URL. ' + ($rr.Errors -join ' | ')
        Write-WeLog $rec.Error 'ERROR'
        return $rec
    }
    if ($res.Arch -ne $rr.Candidates[0]) { Write-WeLog "Native $($rr.Candidates[0]) build unavailable; using the $($res.Arch) build." 'WARN' }
    if ($res.Note) { Write-WeLog $res.Note 'DETAIL' }
    Write-WeEvent 'app-resolved' ([ordered]@{ id = $App.id; version = [string]$res.Version; arch = [string]$res.Arch; url = [string]$res.Url })
    $rec.Architecture = $res.Arch; $rec.Version = $res.Version; $rec.Url = $res.Url; $rec.ChecksumSource = $res.HashSource
    Write-WeLog ("Version {0} ({1}, {2})" -f $(if ($res.Version) { $res.Version } else { 'latest' }), $res.Arch, $res.Extension.ToUpperInvariant()) 'DETAIL'
    Write-WeLog "Source  $($res.Url)" 'DETAIL'

    $catDir = $script:CategoryDirs[$App.category]
    if (-not (Test-Path -LiteralPath $catDir -PathType Container)) { $null = New-Item -ItemType Directory -Path $catDir -Force }
    $name   = Get-WeTargetName -App $App -Version $res.Version -Arch $res.Arch -Extension $res.Extension
    $target = Assert-WePathWithin -Path (Join-Path $catDir $name) -Root $catDir
    $prev   = $null
    if ($Manifest.ContainsKey($App.id)) { $prev = $Manifest[$App.id] }

    # --- skip existing valid file -------------------------------------------------
    if (-not $Force) {
        $candidatePath = $null
        if ($res.VersionAuthoritative -and (Test-Path -LiteralPath $target -PathType Leaf)) { $candidatePath = $target }
        elseif (-not $res.VersionAuthoritative -and $prev -and $prev.Url -eq $res.Url -and $prev.Arch -eq $res.Arch) {
            $prevPath = Join-Path $script:Paths.Root $prev.File
            if (Test-Path -LiteralPath $prevPath -PathType Leaf) {
                try {
                    $fp = Get-WeRemoteFingerprint -Uri $res.Url -AllowedHosts $App.allowedHosts
                    if ($prev.PSObject.Properties['RemoteLength'] -and [string]$fp.Length -eq [string]$prev.RemoteLength -and
                        [string]$fp.ETag -eq [string]$prev.RemoteETag -and [string]$fp.LastModified -eq [string]$prev.RemoteLastModified) {
                        $candidatePath = $prevPath
                    }
                } catch { Write-WeLog "Could not compare with the server copy: $($_.Exception.Message)" 'WARN' }
            }
        }
        if ($candidatePath) {
            $expected = $res.OfficialHash; $algo = $res.HashAlgorithm; $fromManifest = $false
            if (-not $expected -and $prev -and $prev.File -and ((Join-Path $script:Paths.Root $prev.File) -eq $candidatePath)) {
                $expected = $prev.Sha256; $algo = 'SHA256'; $fromManifest = $true
            }
            $v = Test-WeInstaller -Path $candidatePath -App $App -Extension $res.Extension -OfficialHash $expected -HashAlgorithm $algo
            if ($v.Passed) {
                $rec.Status = 'Skipped'; $rec.FileName = Split-Path -Leaf $candidatePath
                $rec.SizeBytes = $v.SizeBytes; $rec.Sha256 = $v.Sha256
                $rec.ChecksumStatus = $(if ($fromManifest) { 'Unchanged since download (no vendor checksum)' } else { $v.ChecksumStatus })
                $rec.SignatureStatus = $v.SignatureStatus; $rec.Signer = $v.Signer
                if ($prev -and $prev.PSObject.Properties['Version'] -and -not $rec.Version) { $rec.Version = $prev.Version }
                Write-WeLog "Already downloaded and valid: $($rec.FileName) (use -Force to re-download)" 'OK'
                return $rec
            }
            Write-WeLog "Existing file failed validation ($($v.Reason)); downloading again." 'WARN'
        }
    }

    # --- download -------------------------------------------------------------------
    $part = $target + '.part'
    try {
        $dl = Invoke-WeDownloadWithRetry -Uri $res.Url -PartPath $part -AllowedHosts $App.allowedHosts -Activity "Downloading $($App.name)"
    } catch {
        $rec.Status = 'Failed'; $rec.Error = "Download failed: $($_.Exception.Message)"
        Write-WeLog $rec.Error 'ERROR'
        return $rec
    }
    $rec.FinalUrl = $dl.FinalUri

    # --- validate -------------------------------------------------------------------
    $v = Test-WeInstaller -Path $part -App $App -Extension $res.Extension -OfficialHash $res.OfficialHash -HashAlgorithm $res.HashAlgorithm
    $rec.SizeBytes = $v.SizeBytes; $rec.Sha256 = $v.Sha256
    $rec.ChecksumStatus = $v.ChecksumStatus; $rec.SignatureStatus = $v.SignatureStatus; $rec.Signer = $v.Signer
    if (-not $v.Passed) {
        Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        $rec.Status = 'Failed'; $rec.Error = "Validation failed: $($v.Reason)"
        Write-WeLog $rec.Error 'ERROR'
        return $rec
    }
    foreach ($w in $v.Warnings) { Write-WeLog $w 'WARN' }

    # --- final name -------------------------------------------------------------------
    if (-not $res.VersionAuthoritative) {
        $fileVer = Get-WeFileVersion -Path $part -Extension $res.Extension
        if ($fileVer -and $fileVer -ne $res.Version) {
            if ($res.Version) { Write-WeLog "File reports version $fileVer (API said $($res.Version))." 'DETAIL' }
            $rec.Version = $fileVer
            $name   = Get-WeTargetName -App $App -Version $fileVer -Arch $res.Arch -Extension $res.Extension
            $target = Assert-WePathWithin -Path (Join-Path $catDir $name) -Root $catDir
        }
        if (-not $rec.Version) { $rec.Version = 'unknown' }
    }
    Move-Item -LiteralPath $part -Destination $target -Force
    $rec.FileName = $name; $rec.Status = 'Downloaded'

    $sigText = $v.SignatureStatus
    if ($v.SignatureStatus -eq 'Valid' -and $v.Signer -match 'CN=([^,]+)') { $sigText = "Valid ($($Matches[1]))" }
    Write-WeLog ("{0}  {1}  SHA256 {2}" -f $name, (Format-WeSize $v.SizeBytes), $v.Sha256) 'OK'
    Write-WeLog ("Checksum: {0}   Signature: {1}" -f $v.ChecksumStatus, $sigText) 'DETAIL'
    if ($App.distribution -eq 'Portable') { Write-WeLog 'Portable package: extract or copy it; there is nothing to install.' 'DETAIL' }
    if (@($App.dependencies).Count -gt 0) { Write-WeLog ("Dependencies: " + (@($App.dependencies) -join ', ')) 'DETAIL' }

    $relFile = (Join-Path (Split-Path -Leaf $catDir) $name)
    $Manifest[$App.id] = [pscustomobject][ordered]@{
        Id = $App.id; Name = $App.name; Category = $App.category; Version = $rec.Version; Arch = $res.Arch
        File = $relFile; PackageType = $res.Extension; Url = $res.Url; FinalUrl = $dl.FinalUri; Sha256 = $v.Sha256
        ChecksumStatus = $v.ChecksumStatus; SignatureStatus = $v.SignatureStatus; Signer = $v.Signer
        Distribution = $App.distribution; DownloadedAt = (Get-Date).ToString('o')
        RemoteLength = [string]$dl.Bytes; RemoteETag = $dl.ETag; RemoteLastModified = $dl.LastModified
    }
    Save-WeManifest -Manifest $Manifest
    return $rec
}

function Get-WeStopReason {
    <#
      Classifies a failed record. Returns 'Destination' for problems that will affect
      every remaining download (disk full, destination not writable), 'Network' for
      connectivity-type errors, or $null for an application-specific failure.
    #>
    param([pscustomobject] $Record)
    $e = [string]$Record.Error
    if ($e -match '(?i)not enough space|disk is full|disk full|0x80070070|Access to the path .* is denied|UnauthorizedAccess|read-only file system') { return 'Destination' }
    if ($e -match '(?i)Network error contacting|Connection interrupted|Download stalled|No such host|name could not be resolved|timed out|actively refused') { return 'Network' }
    return $null
}

function Invoke-WeDownloads {
    <#
      Downloads a selection. $Excluded are applications left out by the licence policy;
      they are reported and logged but never downloaded. Policy skips (manual-only,
      web-installer-only, unsupported architecture) are classified up front without
      network access. Individual failures do not stop the run; a full or unwritable
      destination, or a lost internet connection, stops it and the remaining
      applications are reported as NotAttempted.
    #>
    param([object[]] $Apps, [object[]] $Excluded = @(), [string] $Title = 'DOWNLOAD')
    $plan = New-WeDownloadPlan -Apps $Apps -Excluded $Excluded
    $eligible = @($plan.Eligible)
    $results = New-Object System.Collections.ArrayList
    foreach ($r in @($plan.Skipped)) { Add-WeCsvLog -Path $script:Paths.DownloadCsv -Record $r; [void]$results.Add($r) }

    $counts = @{}
    foreach ($r in @($plan.Skipped)) { if ($counts.ContainsKey($r.Status)) { $counts[$r.Status]++ } else { $counts[$r.Status] = 1 } }
    $planText = "Plan: {0} to download" -f $eligible.Count
    foreach ($k in @('ExcludedByLicence', 'ManualOnly', 'WebInstallerOnly', 'Incompatible')) {
        if ($counts.ContainsKey($k)) { $planText += ", {0} {1}" -f $counts[$k], (Get-WeStatusLabel $k -Short) }
    }
    Write-WeLog $planText 'INFO'
    Write-WeLog ("Licence policy: " + (Get-WeLicencePolicyText)) 'DETAIL'
    Write-WeEvent 'plan' ([ordered]@{ mode = 'download'; eligible = @($eligible | ForEach-Object { $_.id }); total = @($Apps).Count + @($Excluded).Count })
    foreach ($r in @($plan.Skipped)) { Write-WeEvent 'app' (ConvertTo-WeEventRecord $r) }
    Show-WeGitHubTokenNotice -Apps $eligible

    $abort = $null
    if ($eligible.Count -gt 0) {
        if (-not (Test-WeInternet)) {
            Write-WeLog 'No internet connection (could not reach microsoft.com, github.com or google.com over HTTPS).' 'ERROR'
            Write-WeLog 'Check the network, VPN or proxy and try again. Existing downloads are untouched.' 'DETAIL'
            $script:ExitCode = $EXIT_OFFLINE
            $abort = 'No internet connection at start.'
        }
    }

    $manifest = $null
    if (-not $abort -and $eligible.Count -gt 0) { $manifest = Read-WeManifest }
    $netFailures = 0
    $i = 0
    foreach ($a in $eligible) {
        $i++
        if ($abort) {
            $rec = New-WeDownloadRecord -App $a
            $rec.Status = 'NotAttempted'; $rec.Error = "Run stopped: $abort"
            Add-WeCsvLog -Path $script:Paths.DownloadCsv -Record $rec
            [void]$results.Add($rec)
            Write-WeEvent 'app' (ConvertTo-WeEventRecord $rec)
            continue
        }
        $script:CurrentAppId = $a.id
        Write-WeEvent 'app-start' ([ordered]@{ id = $a.id; name = $a.name; index = $i; count = $eligible.Count })
        try { $rec = Invoke-WeAppDownload -App $a -Manifest $manifest -Index $i -Count $eligible.Count }
        catch {
            $rec = New-WeDownloadRecord -App $a
            $rec.Status = 'Failed'; $rec.Error = "Unexpected error: $($_.Exception.Message)"
            Write-WeLog $rec.Error 'ERROR'
        }
        Add-WeCsvLog -Path $script:Paths.DownloadCsv -Record $rec
        [void]$results.Add($rec)
        Write-WeEvent 'app' (ConvertTo-WeEventRecord $rec)

        if ($rec.Status -eq 'Failed') {
            $why = Get-WeStopReason -Record $rec
            if ($why -eq 'Destination') {
                $abort = "destination problem ($($rec.Error))"
                Write-WeLog "Stopping the run: the destination folder cannot take more files. $($rec.Error)" 'ERROR'
                $script:ExitCode = $EXIT_ABORTED
            } elseif ($why -eq 'Network') {
                $netFailures++
                if ($netFailures -ge $script:NetworkFailureLimit) {
                    if (Test-WeInternet) { $netFailures = 0 }
                    else {
                        $abort = 'internet connection lost during the run.'
                        Write-WeLog 'Stopping the run: the internet connection was lost. Run the same command again to continue; finished files will be skipped.' 'ERROR'
                        $script:ExitCode = $EXIT_OFFLINE
                    }
                }
            } else { $netFailures = 0 }
        } else { $netFailures = 0 }
    }
    if ($script:UI -and $script:UI.ProgressBar) { Write-Progress -Id 1 -Activity 'Downloading' -Completed }
    Show-WeDownloadSummary -Results $results -Title $Title -AbortReason $abort
    Write-WeEvent 'summary' ([ordered]@{ summaryFile = (Join-Path $script:Paths.Logs ("RunSummary-{0}.txt" -f $script:RunId)); abort = [string]$abort; exitCode = $script:ExitCode })
    return ,$results.ToArray()
}

function Get-WeLicencePolicyText {
    if ($IncludeFreeware) { return ('FOSS + ' + ($script:OptInLicenseTypes -join ', ') + ' (-IncludeFreeware)') }
    return 'FOSS only (default). Applications named with -App are always included.'
}

function Get-WeStatusLabel {
    param([string] $Status, [switch] $Short)
    $labels = [ordered]@{
        Downloaded        = @('Downloaded and validated', 'downloaded')
        Skipped           = @('Already present and valid (skipped)', 'already present')
        Failed            = @('Failed', 'failed')
        NotAttempted      = @('Not attempted (run stopped)', 'not attempted')
        Incompatible      = @('Unsupported architecture', 'unsupported architecture')
        ManualOnly        = @('Manual download only', 'manual only')
        WebInstallerOnly  = @('Web installer only (not downloaded)', 'web installer only')
        ExcludedByLicence = @('Excluded by licence policy', 'excluded by licence')
    }
    if (-not $labels.Contains($Status)) { return $Status }
    if ($Short) { return $labels[$Status][1] }
    return $labels[$Status][0]
}

function Show-WeDownloadSummary {
    <#
      Prints the final report grouped by outcome, with names, plus an honest account of
      how each successful file was validated. The same text is written to
      Logs\RunSummary-<RunId>.txt.
    #>
    param($Results, [string] $Title = 'DOWNLOAD', [string] $AbortReason)
    $Results = @($Results)
    $lines = New-Object System.Collections.Generic.List[object]   # each: @(text, colour)
    function Add-Line([string] $Text, [string] $Color = 'Gray') { $lines.Add(@($Text, $Color)) }

    Add-Line ''
    Add-Line ('=' * 78) 'Cyan'
    Add-Line (" $Title SUMMARY  ({0}, {1}, run {2})" -f $script:Sys.Architecture, $script:Sys.Family, $script:RunId) 'Cyan'
    Add-Line ('=' * 78) 'Cyan'
    Add-Line ("  Licence policy: " + (Get-WeLicencePolicyText)) 'DarkGray'
    if ($AllowWebInstaller) { Add-Line '  Web installers: allowed (-AllowWebInstaller)' 'DarkGray' }
    Add-Line ("  Destination:    $($script:Paths.Root)") 'DarkGray'

    $groups = @(
        @{ S = 'Downloaded';        C = 'Green' },
        @{ S = 'Skipped';           C = 'DarkGreen' },
        @{ S = 'Failed';            C = 'Red' },
        @{ S = 'NotAttempted';      C = 'Red' },
        @{ S = 'Incompatible';      C = 'Yellow' },
        @{ S = 'ManualOnly';        C = 'Magenta' },
        @{ S = 'WebInstallerOnly';  C = 'Yellow' },
        @{ S = 'ExcludedByLicence'; C = 'DarkYellow' }
    )
    $known = @($groups | ForEach-Object { $_.S })
    foreach ($g in $groups) {
        $items = @($Results | Where-Object { $_.Status -eq $g.S })
        Add-Line ''
        Add-Line ('  {0} ({1})' -f (Get-WeStatusLabel $g.S), $items.Count) $(if ($items.Count) { $g.C } else { 'DarkGray' })
        foreach ($r in $items) {
            switch ($g.S) {
                { $_ -in 'Downloaded', 'Skipped' } {
                    $ver = if ($r.Version) { $r.Version } else { '-' }
                    Add-Line ('    {0,-38} {1,-18} {2,-5} {3}' -f $r.Application, $ver, $r.Architecture, $r.FileName) $g.C
                }
                'Failed'            { Add-Line ('    {0,-38} {1}' -f $r.Application, $r.Error) $g.C }
                'NotAttempted'      { Add-Line ('    {0}' -f $r.Application) $g.C }
                'Incompatible'      { Add-Line ('    {0,-38} {1}' -f $r.Application, $r.Error) $g.C }
                'ManualOnly'        { Add-Line ('    {0,-38} {1}' -f $r.Application, $r.Url) $g.C }
                'WebInstallerOnly'  { Add-Line ('    {0,-38} {1}' -f $r.Application, $r.Url) $g.C }
                'ExcludedByLicence' { Add-Line ('    {0,-38} {1}' -f $r.Application, $r.LicenseType) $g.C }
            }
        }
    }
    foreach ($r in @($Results | Where-Object { $known -notcontains $_.Status })) {
        Add-Line ('  {0}: {1} {2}' -f $r.Status, $r.Application, $r.Error) 'Red'
    }

    # How the files on disk were validated. Nothing is reported as verified unless it was checked.
    $ok = @($Results | Where-Object { $_.Status -in 'Downloaded', 'Skipped' })
    if ($ok.Count -gt 0) {
        $ck  = @($ok | Where-Object { [string]$_.ChecksumStatus -like 'Match*' })
        $sig = @($ok | Where-Object { $_.SignatureStatus -eq 'Valid' })
        $same = @($ok | Where-Object { [string]$_.ChecksumStatus -like 'Unchanged*' })
        $none = @($ok | Where-Object { [string]$_.ChecksumStatus -notlike 'Match*' -and $_.SignatureStatus -ne 'Valid' })
        Add-Line ''
        Add-Line '  Validation of files on disk (SHA-256 is recorded for every file)' 'Cyan'
        Add-Line ('    Vendor checksum matched:            {0}' -f $ck.Count)
        Add-Line ('    Authenticode signature valid:       {0}' -f $sig.Count)
        if ($same.Count) {
            Add-Line ('    Unchanged since an earlier download (no vendor checksum published): {0}' -f (($same | ForEach-Object { $_.Application }) -join ', ')) 'DarkGray'
        }
        if ($none.Count) {
            Add-Line ('    No vendor checksum and no valid signature (HTTPS from the official host only): {0}' -f (($none | ForEach-Object { $_.Application }) -join ', ')) 'Yellow'
        } else {
            Add-Line '    Every file has a matched vendor checksum or a valid signature.' 'Green'
        }
    }

    # Catalogue dependencies of the files on disk that this run did not provide.
    $have = @($ok | ForEach-Object { $_.AppId })
    $missing = [ordered]@{}
    foreach ($r in $ok) {
        $def = Find-WeApp $r.AppId
        if (-not $def) { continue }
        foreach ($d in @($def.dependencies)) {
            $dep = if ($d) { Find-WeApp $d } else { $null }
            if ($dep -and $have -notcontains $dep.id) {
                if (-not $missing.Contains($dep.id)) { $missing[$dep.id] = @() }
                $missing[$dep.id] += $r.Application
            }
        }
    }
    if ($missing.Count -gt 0) {
        Add-Line ''
        Add-Line '  Dependencies not downloaded in this run' 'Cyan'
        foreach ($k in $missing.Keys) {
            $dep = Find-WeApp $k
            Add-Line ('    {0} ({1}) is needed by {2}. Download it with: -App {3}' -f $dep.name, $dep.licenseType, (($missing[$k] | Select-Object -Unique) -join ', '), $dep.id) 'Yellow'
        }
    }

    Add-Line ''
    $tot = @{}
    foreach ($r in $Results) { if ($tot.ContainsKey($r.Status)) { $tot[$r.Status]++ } else { $tot[$r.Status] = 1 } }
    Add-Line ('  Totals: ' + ((@($groups | ForEach-Object { $_.S }) | Where-Object { $tot.ContainsKey($_) } | ForEach-Object { '{0} {1}' -f $tot[$_], (Get-WeStatusLabel $_ -Short) }) -join ', '))
    if ($AbortReason) { Add-Line ("  RUN STOPPED EARLY: $AbortReason") 'Red' }
    Add-Line '  Nothing was installed or executed.' 'DarkGray'

    $failed = @($Results | Where-Object { $_.Status -eq 'Failed' }).Count
    if ($failed -gt 0 -and $script:ExitCode -eq $EXIT_OK) { $script:ExitCode = $EXIT_PARTIAL }
    $summaryFile = Join-Path $script:Paths.Logs ("RunSummary-{0}.txt" -f $script:RunId)
    Add-Line ("  Exit code: {0}" -f $script:ExitCode) 'DarkGray'
    Add-Line ("  Details:   $($script:Paths.DownloadCsv)") 'DarkGray'
    Add-Line ("  Summary:   $summaryFile") 'DarkGray'

    foreach ($l in $lines) { Write-Host $l[0] -ForegroundColor $l[1] }
    try {
        $text = @("WindowsEssentials $($script:ToolVersion) run $($script:RunId) finished $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))",
                  "Arguments: $($script:BoundArgs)") + @($lines | ForEach-Object { $_[0] })
        Set-Content -LiteralPath $summaryFile -Value $text -Encoding UTF8
        foreach ($l in $lines) { if ($l[0].Trim()) { Write-WeLog $l[0].TrimEnd() 'INFO' -NoConsole } }
    } catch { Write-WeLog "Could not write $($summaryFile): $($_.Exception.Message)" 'WARN' }
}

function Invoke-WeResolveOnly {
    <# Resolves URLs (and checks the final host) without downloading. Used by Tests/Test-SourceUrls.ps1. #>
    param([object[]] $Apps)
    $rows = New-Object System.Collections.ArrayList
    Show-WeGitHubTokenNotice -Apps @($Apps | Where-Object { $_.distribution -ne 'Manual' })
    $i = 0
    foreach ($a in $Apps) {
        $i++
        $row = [ordered]@{ AppId = $a.id; Application = $a.name; Distribution = $a.distribution; Resolver = $a.resolver; Architecture = ''
                           Version = ''; Url = ''; FinalHost = ''; HostAllowed = ''; ContentType = ''; SizeBytes = ''
                           ChecksumSource = ''; Status = ''; Error = '' }
        Write-Host ("[{0}/{1}] {2}" -f $i, $Apps.Count, $a.name) -ForegroundColor Cyan
        $script:CurrentAppId = $a.id
        Write-WeEvent 'app-start' ([ordered]@{ id = $a.id; name = $a.name; index = $i; count = @($Apps).Count })
        if ($script:TextLog) { Write-WeLog ("[{0}/{1}] {2}" -f $i, $Apps.Count, $a.name) 'INFO' -NoConsole }
        if ($a.distribution -eq 'Manual') { $row.Status = 'ManualOnly'; $row.Url = $a.downloadSource }
        else {
            try {
                $rr = Resolve-WeForApp -App $a
                if ($rr.Candidates.Count -eq 0) { $row.Status = 'Incompatible' }
                elseif (-not $rr.Resolution) { $row.Status = 'ResolveFailed'; $row.Error = $rr.Errors -join ' | ' }
                else {
                    $res = $rr.Resolution
                    $row.Architecture = $res.Arch; $row.Version = $res.Version; $row.Url = $res.Url; $row.ChecksumSource = $res.HashSource
                    $fp = Send-WeRequest -Uri $res.Url
                    try {
                        $row.FinalHost = $fp.FinalUri.Host
                        $row.HostAllowed = Test-WeHostAllowed $fp.FinalUri.Host $a.allowedHosts
                        if ($fp.Response.Content.Headers.ContentType) { $row.ContentType = $fp.Response.Content.Headers.ContentType.MediaType }
                        $row.SizeBytes = [string]$fp.Response.Content.Headers.ContentLength
                        if ($fp.StatusCode -lt 200 -or $fp.StatusCode -ge 300) { $row.Status = 'HttpError'; $row.Error = "HTTP $($fp.StatusCode)" }
                        elseif (-not $row.HostAllowed) { $row.Status = 'HostNotAllowed'; $row.Error = "Redirected to $($fp.FinalUri.Host), which is not in allowedHosts ($(@($a.allowedHosts) -join ', '))." }
                        elseif ($row.ContentType -match '^text/html') { $row.Status = 'HtmlResponse' }
                        else { $row.Status = 'Resolved' }
                    } finally { $fp.Response.Dispose() }
                }
            } catch { $row.Status = 'Error'; $row.Error = $_.Exception.Message }
        }
        $color = if ($row.Status -in 'Resolved', 'ManualOnly') { 'Green' } elseif ($row.Status -eq 'Incompatible') { 'Yellow' } else { 'Red' }
        Write-Host ("    {0}  {1}  {2}" -f $row.Status, $row.Version, $(if ($row.Error) { $row.Error } else { $row.Url })) -ForegroundColor $color
        [void]$rows.Add([pscustomobject]$row)
        Write-WeEvent 'app' (ConvertTo-WeEventRecord ([pscustomobject]$row))
        if ($script:TextLog) { Write-WeLog ("    {0}  {1}  {2}" -f $row.Status, $row.Version, $(if ($row.Error) { $row.Error } else { $row.Url })) 'DETAIL' -NoConsole }
    }
    if ($ReportPath) {
        $rows | Export-Csv -LiteralPath $ReportPath -NoTypeInformation -Encoding UTF8
        Write-Host "Report written to $ReportPath"
    }
    if (@($rows | Where-Object { $_.Status -notin 'Resolved', 'ManualOnly', 'Incompatible' }).Count -gt 0) { $script:ExitCode = $EXIT_PARTIAL }
    Write-WeEvent 'summary' ([ordered]@{ reportFile = [string]$ReportPath; exitCode = $script:ExitCode })
    return ,$rows.ToArray()
}

# ======================================================================================
#  Optional installation (explicit opt-in only: -Install or menu option)
# ======================================================================================
function Get-WeInstallableItems {
    $manifest = Read-WeManifest
    $items = New-Object System.Collections.ArrayList
    foreach ($a in $script:Catalog.Applications) {
        if (-not $manifest.ContainsKey($a.id) -or $null -eq $a.install) { continue }
        $e = $manifest[$a.id]
        $path = Join-Path $script:Paths.Root $e.File
        $ext = [IO.Path]::GetExtension($path).TrimStart('.').ToLowerInvariant()
        if ($ext -notin 'exe', 'msi') { continue }
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        [void]$items.Add([pscustomobject]@{ App = $a; Entry = $e; Path = $path })
    }
    return ,@($items | Sort-Object { [array]::IndexOf($script:CategoryInstallOrder, $_.App.category) }, { $_.App.name })
}

function ConvertFrom-WeSelection {
    param([string] $Text, [int] $Max)
    $set = New-Object 'System.Collections.Generic.SortedSet[int]'
    if ($Text -notmatch '^[\d,\s\-]+$') { throw 'Use numbers, commas and ranges only (e.g. 1,3,5-7).' }
    foreach ($tok in ($Text -split ',')) {
        $t = $tok.Trim()
        if (-not $t) { continue }
        if ($t -match '^(\d+)\s*-\s*(\d+)$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -gt $b) { $tmp = $a; $a = $b; $b = $tmp }
            for ($i = $a; $i -le $b; $i++) { [void]$set.Add($i) }
        } elseif ($t -match '^\d+$') { [void]$set.Add([int]$t) }
        else { throw "Invalid selection '$t'." }
    }
    foreach ($n in $set) { if ($n -lt 1 -or $n -gt $Max) { throw "Selection $n is out of range (1-$Max)." } }
    return ,@($set)
}

function Read-WeChoice {
    param([string] $Prompt, [string[]] $Valid)
    while ($true) {
        $ans = Read-Host $Prompt
        if ($null -eq $ans) { return $null }
        $ans = $ans.Trim().ToUpperInvariant()
        if ($Valid -contains $ans) { return $ans }
        Write-Host "  Please enter one of: $($Valid -join ', ')" -ForegroundColor Yellow
    }
}

function Invoke-WeInstallItem {
    param([pscustomobject] $Item, [bool] $Silent, [int] $Index, [int] $Count)
    $app = $Item.App; $entry = $Item.Entry; $path = $Item.Path
    $ext = [IO.Path]::GetExtension($path).TrimStart('.').ToLowerInvariant()
    $useSilent = ($Silent -and [bool]$app.install.silentArgs)
    $rec = [pscustomobject][ordered]@{
        Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); RunId = $script:RunId; AppId = $app.id; Application = $app.name
        Version = $entry.Version; File = $entry.File; Mode = $(if ($useSilent) { 'Silent' } else { 'Interactive' })
        Elevated = ''; ExitCode = ''; Status = ''; RebootRequired = $false; Error = ''
    }
    Write-WeLog ("[{0}/{1}] Installing {2} {3}" -f $Index, $Count, $app.name, $entry.Version) 'STEP'
    if ($Silent -and -not $useSilent) { Write-WeLog 'No vendor-documented silent switches: the installer will run interactively.' 'DETAIL' }

    $sha = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($sha -ne [string]$entry.Sha256) {
        $rec.Status = 'Blocked'; $rec.Error = 'File changed since download (SHA-256 differs from manifest). Download it again.'
        Write-WeLog $rec.Error 'ERROR'; return $rec
    }
    $sig = Get-WeSignature -Path $path -SubjectPattern $app.signature.subjectPattern -Extension $ext
    if ($sig.Status -ne 'Valid' -or ($app.signature.required -and -not $sig.SignerMatches)) {
        if ($app.signature.required) {
            $rec.Status = 'Blocked'; $rec.Error = "Signature check failed ($($sig.Status) $($sig.Subject)); refusing to run it."
            Write-WeLog $rec.Error 'ERROR'; return $rec
        }
        Write-WeLog "$($app.name) is not Authenticode-verified ($($sig.Status)). Checksum: $($entry.ChecksumStatus)." 'WARN'
        if ($script:EventFile -or -not $script:UI.Interactive) {
            # Browser UI / non-interactive: only run it when the user confirmed this specific risk.
            if (-not $AllowUnverified) {
                $rec.Status = 'Blocked'; $rec.Error = "Not Authenticode-verified ($($sig.Status)); confirm 'run unverified installer' to run it anyway."
                Write-WeLog $rec.Error 'WARN'; return $rec
            }
            Write-WeLog 'Running the unverified installer because the user confirmed it.' 'DETAIL'
        } else {
            $ans = Read-Host '  Type YES to run it anyway, anything else to skip'
            if ($ans -cne 'YES') { $rec.Status = 'Skipped'; $rec.Error = 'Unverified installer declined by user.'; return $rec }
        }
    }

    $logFile = Join-Path $script:Paths.Logs ("Install-{0}-{1}.log" -f $app.id, $script:RunId)
    if ($ext -eq 'msi') {
        $exe = Join-Path $env:SystemRoot 'System32\msiexec.exe'
        $argLine = '/i "{0}"' -f $path
        if ($useSilent) { $argLine += ' ' + $app.install.silentArgs }
        $argLine += ' /l*v "{0}"' -f $logFile
    } else {
        $exe = $path
        $argLine = if ($useSilent) { $app.install.silentArgs } else { '' }
    }
    $elevate = ([bool]$app.install.requiresAdmin -and -not $script:Sys.IsAdmin)
    $rec.Elevated = ($elevate -or $script:Sys.IsAdmin)
    if ($elevate) { Write-WeLog 'Administrator rights required - Windows will show a UAC prompt.' 'DETAIL' }
    Write-WeLog "Command: `"$exe`" $argLine" 'DETAIL'

    $spArgs = @{ FilePath = $exe; PassThru = $true }
    if ($argLine) { $spArgs['ArgumentList'] = $argLine }
    if ($elevate) { $spArgs['Verb'] = 'RunAs' }
    try { $proc = Start-Process @spArgs }
    catch {
        $msg = $_.Exception.Message
        if ($msg -match 'cancel') { $rec.Status = 'Cancelled'; $rec.Error = 'Elevation was cancelled by the user.' }
        else { $rec.Status = 'Failed'; $rec.Error = "Could not start installer: $msg" }
        Write-WeLog $rec.Error 'ERROR'; return $rec
    }
    $null = $proc.Handle
    $sw = [Diagnostics.Stopwatch]::StartNew(); $k = 0
    while (-not $proc.HasExited) {
        if ($script:UI.ProgressBar) { Write-Progress -Id 2 -Activity "Installing $($app.name)" -Status ("Running... {0:mm\:ss} elapsed" -f $sw.Elapsed) }
        elseif (($k % 20) -eq 0) { Write-Host ("         still running ({0:mm\:ss})" -f $sw.Elapsed) }
        $k++; Start-Sleep -Milliseconds 500
    }
    if ($script:UI.ProgressBar) { Write-Progress -Id 2 -Activity "Installing $($app.name)" -Completed }
    $code = $proc.ExitCode
    $rec.ExitCode = $code
    if ($script:SuccessCodes -contains $code) {
        $rec.Status = 'Installed'
        if ($script:RebootCodes -contains $code) { $rec.RebootRequired = $true }
        Write-WeLog ("{0} installed (exit code {1}{2})" -f $app.name, $code, $(if ($rec.RebootRequired) { ', restart required' } else { '' })) 'OK'
    } elseif ($code -eq 1602 -or $code -eq 1223) {
        $rec.Status = 'Cancelled'; $rec.Error = "Installation cancelled (exit code $code)."; Write-WeLog $rec.Error 'WARN'
    } else {
        $rec.Status = 'Failed'; $rec.Error = "Installer exited with code $code."
        if ($ext -eq 'msi') { $rec.Error += " See $logFile" }
        Write-WeLog $rec.Error 'ERROR'
    }
    return $rec
}

function Invoke-WeInstallFromUi {
    <#
      Installs downloaded applications on request from the browser UI (-InstallApp, one
      or several ids). The UI asks the user to confirm the list before it calls this.
      Same checks as the menu: SHA-256 against the manifest, Authenticode, and
      vendor-documented silent switches only. Order follows the category install order
      (runtimes first). With -SkipNonSilent, applications without documented silent
      switches are skipped instead of opening their installer window.
    #>
    param([string[]] $Ids)
    $items = Get-WeInstallableItems
    $todo = New-Object System.Collections.ArrayList
    $missing = New-Object System.Collections.ArrayList
    foreach ($id in $Ids) {
        $found = $null
        foreach ($x in $items) { if ($x.App.id -eq $id) { $found = $x; break } }
        if ($found) { [void]$todo.Add($found) } else { [void]$missing.Add($id) }
    }
    # Keep the engine's install order (dependencies such as runtimes first).
    $ordered = @($items | Where-Object { $todo.Contains($_) })
    foreach ($id in $missing) {
        Write-WeLog "$id has no downloaded installer in $($script:Paths.Root) (or it has no installer to run)." 'ERROR'
        Write-WeEvent 'install' ([ordered]@{ AppId = $id; Status = 'NotAvailable'; Error = 'No downloaded installer found for this application.' })
    }
    $failed = $missing.Count
    $i = 0
    foreach ($item in $ordered) {
        $i++
        $script:CurrentAppId = $item.App.id
        Write-WeEvent 'app-start' ([ordered]@{ id = $item.App.id; name = $item.App.name; index = $i; count = $ordered.Count })
        $hasSilent = ($item.App.install -is [System.Collections.IDictionary] -and $item.App.install.ContainsKey('silentArgs') -and [bool]$item.App.install.silentArgs)
        if ($SkipNonSilent -and -not $hasSilent) {
            $rec = [pscustomobject][ordered]@{
                Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); RunId = $script:RunId; AppId = $item.App.id; Application = $item.App.name
                Version = $item.Entry.Version; File = $item.Entry.File; Mode = 'Silent'; Elevated = ''; ExitCode = ''; Status = 'Skipped'
                RebootRequired = $false; Error = 'No vendor-documented silent switches; skipped (install it on its own to use its installer window).'
            }
            Write-WeLog ("[{0}/{1}] {2}: {3}" -f $i, $ordered.Count, $item.App.name, $rec.Error) 'WARN'
        } else {
            try { $rec = Invoke-WeInstallItem -Item $item -Silent ([bool]$InstallSilent) -Index $i -Count $ordered.Count }
            catch {
                $rec = [pscustomobject][ordered]@{
                    Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); RunId = $script:RunId; AppId = $item.App.id; Application = $item.App.name
                    Version = $item.Entry.Version; File = $item.Entry.File; Mode = ''; Elevated = ''; ExitCode = ''; Status = 'Failed'
                    RebootRequired = $false; Error = "Unexpected error: $($_.Exception.Message)"
                }
                Write-WeLog $rec.Error 'ERROR'
            }
        }
        Add-WeCsvLog -Path $script:Paths.InstallCsv -Record $rec
        Write-WeEvent 'install' ([ordered]@{ AppId = $rec.AppId; Status = $rec.Status; Mode = $rec.Mode; ExitCode = [string]$rec.ExitCode
                                            RebootRequired = [bool]$rec.RebootRequired; Error = $rec.Error })
        if ($rec.Status -notin 'Installed', 'Skipped') { $failed++ }
    }
    if ($failed -gt 0) { return $EXIT_PARTIAL }
    return $EXIT_OK
}

function Start-WeInstallMenu {
    if (-not $script:UI.Interactive) { Write-WeLog 'Installation needs an interactive console; nothing was installed.' 'WARN'; return }
    $items = Get-WeInstallableItems
    if ($items.Count -eq 0) { Write-WeLog 'No downloaded installers found (portable and manual items cannot be installed).' 'WARN'; return }
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor Cyan
    Write-Host ' INSTALL DOWNLOADED SOFTWARE (optional - nothing runs without confirmation)' -ForegroundColor Cyan
    Write-Host ('=' * 78) -ForegroundColor Cyan
    for ($i = 0; $i -lt $items.Count; $i++) {
        $it = $items[$i]
        $adm = if ($it.App.install.requiresAdmin) { 'admin' } else { 'user' }
        $mode = if ($it.App.install.silentArgs) { 'silent ok' } else { 'interactive' }
        Write-Host ('  {0,2}. {1,-38} {2,-16} {3,-6} {4,-12} {5}' -f ($i + 1), $it.App.name, $it.Entry.Version, $adm, $mode, $it.Entry.SignatureStatus)
    }
    Write-Host ''
    Write-Host '  1. Install all listed applications'
    Write-Host '  2. Install selected applications'
    Write-Host '  3. Install an individual application'
    Write-Host '  4. Cancel'
    $choice = Read-WeChoice -Prompt 'Select an option [1-4]' -Valid @('1', '2', '3', '4')
    $chosen = @()
    switch ($choice) {
        '1' { $chosen = $items }
        '2' {
            while ($true) {
                $txt = Read-Host 'Enter numbers (e.g. 1,3,5-7), or blank to cancel'
                if ([string]::IsNullOrWhiteSpace($txt)) { return }
                try { $idx = ConvertFrom-WeSelection -Text $txt -Max $items.Count; break } catch { Write-Host "  $($_.Exception.Message)" -ForegroundColor Yellow }
            }
            $chosen = foreach ($n in $idx) { $items[$n - 1] }
        }
        '3' {
            while ($true) {
                $txt = Read-Host "Enter the number (1-$($items.Count)), or blank to cancel"
                if ([string]::IsNullOrWhiteSpace($txt)) { return }
                if ($txt -match '^\d+$' -and [int]$txt -ge 1 -and [int]$txt -le $items.Count) { break }
                Write-Host '  Invalid number.' -ForegroundColor Yellow
            }
            $chosen = @($items[[int]$txt - 1])
        }
        default { Write-WeLog 'Installation cancelled.' 'INFO'; return }
    }
    $chosen = @($chosen)
    if ($chosen.Count -eq 0) { return }
    Write-Host ''
    Write-Host '  S = silent, only where the vendor documents silent switches (default options,'
    Write-Host '      no optional bundled software); other installers open normally'
    Write-Host '  I = interactive: every installer opens its normal setup wizard'
    $silent = ((Read-WeChoice -Prompt 'Install mode [S/I]' -Valid @('S', 'I')) -eq 'S')
    Write-Host ''
    Write-Host '  The following will be installed:' -ForegroundColor Cyan
    foreach ($c in $chosen) { Write-Host ("    - {0} {1}" -f $c.App.name, $c.Entry.Version) }
    if ((Read-WeChoice -Prompt 'Proceed? [Y/N]' -Valid @('Y', 'N')) -ne 'Y') { Write-WeLog 'Installation cancelled by user.' 'INFO'; return }

    $results = @(); $n = 0
    foreach ($c in $chosen) {
        $n++
        try { $r = Invoke-WeInstallItem -Item $c -Silent $silent -Index $n -Count $chosen.Count }
        catch {
            $r = [pscustomobject][ordered]@{ Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); RunId = $script:RunId; AppId = $c.App.id
                Application = $c.App.name; Version = $c.Entry.Version; File = $c.Entry.File; Mode = ''; Elevated = ''; ExitCode = ''
                Status = 'Failed'; RebootRequired = $false; Error = $_.Exception.Message }
            Write-WeLog $r.Error 'ERROR'
        }
        Add-WeCsvLog -Path $script:Paths.InstallCsv -Record $r
        $results += $r
    }
    Write-Host ''
    Write-Host ' INSTALLATION SUMMARY' -ForegroundColor Cyan
    foreach ($r in $results) {
        $color = switch ($r.Status) { 'Installed' { 'Green' } 'Skipped' { 'Yellow' } 'Cancelled' { 'Yellow' } default { 'Red' } }
        Write-Host ('  {0,-10} {1,-40} exit {2}' -f $r.Status, $r.Application, $r.ExitCode) -ForegroundColor $color
    }
    if (@($results | Where-Object { $_.RebootRequired }).Count -gt 0) { Write-Host '  A restart is required to finish one or more installations.' -ForegroundColor Yellow }
    Write-Host "  Install log: $($script:Paths.InstallCsv)"
    if (@($results | Where-Object { $_.Status -in 'Failed', 'Blocked' }).Count -gt 0 -and $script:ExitCode -eq $EXIT_OK) { $script:ExitCode = $EXIT_PARTIAL }
}

# ======================================================================================
#  User interface
# ======================================================================================
function Show-WeBanner {
    Write-Host ''
    Write-Host ('=' * 45) -ForegroundColor Cyan
    Write-Host '        WINDOWS ESSENTIALS DOWNLOADER' -ForegroundColor Cyan
    Write-Host ('=' * 45) -ForegroundColor Cyan
    if ($script:Sys) {
        Write-Host ("  {0} (build {1}{2})  {3}" -f $script:Sys.Family, $script:Sys.Build,
            $(if ($script:Sys.DisplayVersion) { ", $($script:Sys.DisplayVersion)" } else { '' }), $script:Sys.Architecture) -ForegroundColor DarkGray
        Write-Host ("  PowerShell {0} ({1})" -f $script:Sys.PSVersion, $script:Sys.PSEdition) -ForegroundColor DarkGray
    }
    if ($script:Paths) { Write-Host "  Destination: $($script:Paths.Root)" -ForegroundColor DarkGray }
    $mode = @('FOSS-first')
    if ($IncludeFreeware) { $mode = @('FOSS + freeware/proprietary') }
    if ($AllowWebInstaller) { $mode += 'web installers allowed' }
    $mode += 'download-only'
    Write-Host ("  Mode: " + ($mode -join ', ')) -ForegroundColor DarkGray
}

function Show-WeAppTable {
    param([object[]] $Apps)
    $arch = if ($script:Sys) { $script:Sys.Architecture } else { $null }
    Write-Host ('{0,-22} {1,-36} {2,-15} {3,-12} {4,-4} {5}' -f 'App (-App)', 'Name', 'Licence', 'Type', 'Pkg', 'Architectures') -ForegroundColor Cyan
    Write-Host ('-' * 110) -ForegroundColor DarkCyan
    $lastCat = $null
    foreach ($a in $Apps) {
        if ($a.category -ne $lastCat) { Write-Host ''; Write-Host "  [$($a.category)]" -ForegroundColor Cyan; $lastCat = $a.category }
        $color = 'Gray'
        if ($a.licenseType -ne 'FOSS') { $color = 'DarkYellow' }
        if ($a.distribution -eq 'Manual') { $color = 'Magenta' }
        if ($arch -and @($a.architectures) -notcontains 'Any' -and @(Get-WeArchCandidates -AppDef $a | ForEach-Object { $_ }).Count -eq 0) { $color = 'DarkGray' }
        Write-Host ('{0,-22} {1,-36} {2,-15} {3,-12} {4,-4} {5}' -f $a.id, $a.name, $a.licenseType, $a.distribution, $a.packageType, (@($a.architectures) -join ',')) -ForegroundColor $color
    }
}

function Show-WeList {
    param([string[]] $Categories)
    $cats = Split-WeListArgument $Categories
    $apps = @($script:Catalog.Applications)
    if ($cats.Count -gt 0) {
        $names = foreach ($c in $cats) {
            $n = Get-WeCategoryName $c
            if (-not $n) { throw "Unknown category '$c'." }
            $n
        }
        $apps = @($apps | Where-Object { $names -contains $_.category })
    }
    $order = @($script:Catalog.Categories | ForEach-Object { $_.name })
    $apps = @($apps | Sort-Object { [array]::IndexOf($order, $_.category) }, { $_.name })
    Write-Host ''
    Show-WeAppTable -Apps $apps
    Write-Host ''
    Write-Host ("{0} applications. Colours: grey = FOSS (default), dark yellow = freeware/trial/source-available/commercial (needs -IncludeFreeware or -App), magenta = manual download only, dark grey = no build for this PC." -f $apps.Count)
    Write-Host ''
    Write-Host 'Categories (-Category):' -ForegroundColor Cyan
    foreach ($c in $script:Catalog.Categories) {
        $cnt = @($script:Catalog.Applications | Where-Object { $_.category -eq $c.name }).Count
        $al = if (@($c.aliases).Count) { "  (also: $(@($c.aliases) -join ', '))" } else { '' }
        Write-Host ('  {0,-24} {1,2} apps  {2}{3}' -f $c.name, $cnt, $c.description, $al)
    }
}

function Show-WeSearch {
    param([string] $Text)
    $hits = @(Search-WeApps -Text $Text)
    Write-Host ''
    if ($hits.Count -eq 0) { Write-Host "No application matches '$Text'." -ForegroundColor Yellow; return }
    Write-Host "$($hits.Count) match(es) for '$Text':" -ForegroundColor Cyan
    Show-WeAppTable -Apps $hits
    Write-Host ''
    foreach ($h in $hits) { Write-Host ("  {0}: {1} [{2}] {3}" -f $h.id, $h.description, $h.license, $h.homepage) -ForegroundColor DarkGray }
    Write-Host ''
    Write-Host ("Download with: WindowsEssentials.bat -App {0}" -f (($hits | Select-Object -First 3 | ForEach-Object { $_.id }) -join ','))
}

function Show-WeLogs {
    $csv = $script:Paths.DownloadCsv
    if (-not (Test-Path -LiteralPath $csv)) { Write-WeLog 'No download log yet.' 'WARN'; return }
    $rows = @(Import-Csv -LiteralPath $csv | Select-Object -Last 30)
    Write-Host ''
    Write-Host "Last $($rows.Count) download log entries ($csv):" -ForegroundColor Cyan
    $rows | Format-Table Timestamp, Application, Version, Architecture, Status, ChecksumStatus, SignatureStatus -AutoSize | Out-Host
    foreach ($f in @($rows | Where-Object { $_.Status -eq 'Failed' })) { Write-Host ("  {0}: {1}" -f $f.Application, $f.Error) -ForegroundColor Red }
    if (Test-Path -LiteralPath $script:Paths.InstallCsv) {
        $irows = @(Import-Csv -LiteralPath $script:Paths.InstallCsv | Select-Object -Last 15)
        Write-Host "Last $($irows.Count) installation log entries:" -ForegroundColor Cyan
        $irows | Format-Table Timestamp, Application, Version, Mode, Status, ExitCode -AutoSize | Out-Host
    }
    Write-Host "Detailed text logs: $($script:Paths.Logs)" -ForegroundColor DarkGray
}

function Read-WeCategoryChoice {
    $cats = @($script:Catalog.Categories | ForEach-Object { $_.name })
    for ($i = 0; $i -lt $cats.Count; $i++) { Write-Host ('  {0,2}. {1}' -f ($i + 1), $cats[$i]) }
    $txt = Read-Host 'Select categories (e.g. 1,3), or blank to cancel'
    if ([string]::IsNullOrWhiteSpace($txt)) { return ,@() }
    $idx = ConvertFrom-WeSelection -Text $txt -Max $cats.Count
    return ,@($idx | ForEach-Object { $cats[$_ - 1] })
}

function Read-WeAppChoice {
    $apps = @($script:Catalog.Applications)
    for ($i = 0; $i -lt $apps.Count; $i++) {
        $tag = if ($apps[$i].licenseType -ne 'FOSS') { " [$($apps[$i].licenseType)]" } else { '' }
        Write-Host ('  {0,2}. {1,-40} {2}{3}' -f ($i + 1), $apps[$i].name, $apps[$i].category, $tag)
    }
    $txt = Read-Host 'Select applications (e.g. 1,4,7-9), or blank to cancel'
    if ([string]::IsNullOrWhiteSpace($txt)) { return ,@() }
    $idx = ConvertFrom-WeSelection -Text $txt -Max $apps.Count
    return ,@($idx | ForEach-Object { $apps[$_ - 1].id })
}

function Invoke-WeSelectionDownload {
    param([string[]] $Categories, [string[]] $Apps)
    $sel = Select-WeApps -Categories $Categories -Apps $Apps
    $title = if (-not $Categories -and -not $Apps) { 'ALL-IN-ONE' } else { 'DOWNLOAD' }
    return (Invoke-WeDownloads -Apps @($sel.Apps) -Excluded @($sel.Excluded) -Title $title)
}

function Start-WeMainMenu {
    if (-not $script:UI.Interactive) {
        Write-WeLog 'The menu needs an interactive console. Use command-line options instead (-Help).' 'ERROR'
        $script:ExitCode = $EXIT_USAGE; return
    }
    while ($true) {
        Show-WeBanner
        Write-Host ''
        Write-Host '  1. Download all eligible software (All-in-One)'
        Write-Host '  2. Download by category'
        Write-Host '  3. Download individual software'
        Write-Host '  4. Search software'
        Write-Host '  5. List available software'
        Write-Host '  6. Install downloaded software (optional)'
        Write-Host '  7. View download logs'
        Write-Host '  8. Exit'
        Write-Host ''
        $c = Read-WeChoice -Prompt 'Select an option [1-8]' -Valid @('1', '2', '3', '4', '5', '6', '7', '8')
        try {
            switch ($c) {
                '1' { $null = Invoke-WeSelectionDownload }
                '2' { $cats = Read-WeCategoryChoice; if (@($cats).Count) { $null = Invoke-WeSelectionDownload -Categories $cats } }
                '3' { $ids = Read-WeAppChoice; if (@($ids).Count) { $null = Invoke-WeSelectionDownload -Apps $ids } }
                '4' { $q = Read-Host 'Search for'; if ($q -and $q.Trim()) { Show-WeSearch -Text $q.Trim() } }
                '5' { Show-WeList }
                '6' { Start-WeInstallMenu }
                '7' { Show-WeLogs }
                default { return }
            }
        } catch { Write-WeLog $_.Exception.Message 'ERROR' }
        Write-Host ''
        $null = Read-Host 'Press Enter to return to the menu'
    }
}

function Show-WeHelp {
    Write-Host @"

WindowsEssentials $($script:ToolVersion) - official-source software downloader for Windows
FOSS-first. Download-only by default. Nothing is installed unless you ask for it.

USAGE
  WindowsEssentials.bat [options]          (no options = interactive menu)
  .\Download-WindowsEssentials.ps1 [options]

FINDING SOFTWARE
  -List                    List all applications and categories.
  -List -Category <names>  List applications in the given categories.
  -Search <text>           Search by name, id, description, tag, publisher or licence.

DOWNLOADING (default action)
  -All                     All-in-One: download every eligible application for this PC
                           (FOSS only unless -IncludeFreeware). Manual-only, web-installer-
                           only and unsupported-architecture entries are skipped and
                           reported. Same as running the .ps1 with no selection.
  -Category <names>        Download the FOSS applications of one or more categories.
  -App <names>             Download specific applications (comma separated). Naming an
                           application explicitly includes it even if it is not FOSS.
  -IncludeFreeware         Also include Freeware, Trial, SourceAvailable and
                           Commercial licence types in -All / -Category downloads.
  -AllowWebInstaller       Also download web installers (bootstrappers).
  -Force                   Re-download even if a valid file already exists.
  -Destination <path>      Absolute folder instead of %USERPROFILE%\Downloads\WindowsEssentials.
  -DownloadOnly, -NoInstall  Accepted for clarity: downloading never installs anything.

CHECKING SOURCES
  -ResolveOnly             Resolve and check download URLs without downloading.
  -ReportPath <file.csv>   With -ResolveOnly: write the results to a CSV file.

OPTIONAL INSTALLATION (explicit opt-in)
  -Install                 Open the installation menu for downloaded installers. Every
                           installation needs confirmation. Never combined with downloading.

GITHUB TOKEN (recommended for -All; ~30 entries use the GitHub API)
  -GitHubTokenHelp         Show how to create a free GitHub token (no permissions needed).
  -SetGitHubToken          Paste a token (hidden input); it is checked with GitHub and saved
                           encrypted for your Windows user in %APPDATA%\WindowsEssentials\
                           WindowsEssentials.properties.
  -RemoveGitHubToken       Delete the saved token.
  Lookup order: GITHUB_TOKEN environment variable, then GITHUB_TOKEN_PROTECTED or
  GITHUB_TOKEN in %APPDATA%\WindowsEssentials\WindowsEssentials.properties, then in
  WindowsEssentials.properties next to the script. The token is never logged.

BROWSER UI
  -WebUI                   Open the browser interface (same as WindowsEssentials.bat -UI).
                           Runs a local server that only this PC can reach.

OTHER
  -Menu                    Interactive menu.
  -ShowLogs                Show recent download and installation log entries.
  -Help                    This help.

EXAMPLES
  WindowsEssentials.bat -All
  WindowsEssentials.bat -All -IncludeFreeware
  WindowsEssentials.bat -All -Force
  WindowsEssentials.bat -All -Destination "D:\Software"
  WindowsEssentials.bat -List
  WindowsEssentials.bat -List -Category "Java Development"
  WindowsEssentials.bat -Search java
  WindowsEssentials.bat -App Firefox
  WindowsEssentials.bat -Category Security
  WindowsEssentials.bat -Category Browsers -IncludeFreeware
  WindowsEssentials.bat -App Git -DownloadOnly
  WindowsEssentials.bat -App 7zip -Destination "D:\Software"
  WindowsEssentials.bat -App Rust -AllowWebInstaller
  WindowsEssentials.bat -ResolveOnly -IncludeFreeware -ReportPath sources.csv

Category names may be written without spaces (JavaDevelopment) and some have short
aliases: Development/Runtimes -> Languages and Runtimes, Java -> Java Development,
Utilities/Admin -> Windows Administration, RemoteAccess -> Networking, API -> API Tools.

EXIT CODES
  0 success (skipped, manual-only, unsupported and licence-excluded items are not errors)
  1 one or more downloads failed     2 invalid arguments
  3 no internet connection (at start or lost during the run)
  4 unsupported OS   5 unexpected error
  6 run stopped: destination full or not writable

ENVIRONMENT
  GITHUB_TOKEN   Optional; overrides the saved token for this window.

"@
}

# ======================================================================================
#  Main
# ======================================================================================
function Invoke-WeMain {
    if ($Help) { Show-WeHelp; return $EXIT_OK }
    if ($WebUI) {
        $uiScript = Join-Path $script:ScriptRoot 'WindowsEssentialsUI.ps1'
        if (-not (Test-Path -LiteralPath $uiScript)) { Write-Host "WindowsEssentialsUI.ps1 was not found next to this script." -ForegroundColor Red; return $EXIT_FATAL }
        & $uiScript
        return $LASTEXITCODE
    }
    if ($ProgressFile) {
        if (-not [IO.Path]::IsPathRooted($ProgressFile) -or -not (Test-Path -LiteralPath (Split-Path -Parent $ProgressFile) -PathType Container)) {
            Write-Host '-ProgressFile must be an absolute path in an existing folder.' -ForegroundColor Red; return $EXIT_USAGE
        }
        $script:EventFile = $ProgressFile
    }
    if ($InstallApp -and ($All -or $App -or $Category -or $Search -or $List -or $ResolveOnly -or $Install -or $Menu -or $ShowLogs)) {
        Write-Host '-InstallApp installs downloaded applications; it cannot be combined with download, list or menu options.' -ForegroundColor Red
        return $EXIT_USAGE
    }
    if (($InstallSilent -or $AllowUnverified -or $SkipNonSilent) -and -not $InstallApp) {
        Write-Host '-InstallSilent, -SkipNonSilent and -AllowUnverified are only used with -InstallApp.' -ForegroundColor Red; return $EXIT_USAGE
    }
    if ($GitHubTokenHelp) { Show-WeGitHubTokenHelp; return $EXIT_OK }
    if ($SetGitHubToken -or $RemoveGitHubToken) {
        if (-not (Test-WeIsWindows)) { Write-Host 'Saving a token requires Windows.' -ForegroundColor Red; return $EXIT_UNSUPPORTED }
        $script:UI = Get-WeUiCapabilities
        if ($SetGitHubToken) { return (Set-WeGitHubToken) }
        return (Remove-WeGitHubToken)
    }

    try { $script:Catalog = Import-WeCatalog }
    catch { Write-Host "Catalogue error: $($_.Exception.Message)" -ForegroundColor Red; return $EXIT_FATAL }

    if ($Install -and ($DownloadOnly -or $NoInstall)) {
        Write-Host '-Install cannot be combined with -DownloadOnly or -NoInstall.' -ForegroundColor Red; return $EXIT_USAGE
    }
    if ($Install -and ($App -or $Category -or $Search -or $List -or $ResolveOnly)) {
        Write-Host '-Install only opens the installation menu for files that are already downloaded. Download first, then run -Install.' -ForegroundColor Red
        return $EXIT_USAGE
    }
    if ($All -and ($App -or $Category)) {
        Write-Host '-All downloads every eligible application; it cannot be combined with -App or -Category.' -ForegroundColor Red
        return $EXIT_USAGE
    }
    if ($All -and ($Search -or $List -or $Install -or $Menu -or $ShowLogs)) {
        Write-Host '-All cannot be combined with -Search, -List, -Install, -Menu or -ShowLogs.' -ForegroundColor Red
        return $EXIT_USAGE
    }
    if ($Search -and $Search.Length -gt 60) { Write-Host 'Search text is too long.' -ForegroundColor Red; return $EXIT_USAGE }
    if ($ReportPath -and -not $ResolveOnly) { Write-Host '-ReportPath is only used with -ResolveOnly.' -ForegroundColor Red; return $EXIT_USAGE }

    # Listing and searching work without touching the disk or network.
    $script:UI = Get-WeUiCapabilities
    if ($script:EventFile) { $script:UI.Interactive = $false; $script:UI.ProgressBar = $false }
    if (Test-WeIsWindows) { $script:Sys = Get-WeSystemInfo }
    if ($List)   { try { Show-WeList -Categories $Category } catch { Write-Host $_.Exception.Message -ForegroundColor Red; return $EXIT_USAGE }; return $EXIT_OK }
    if ($Search) { Show-WeSearch -Text $Search; return $EXIT_OK }

    if (-not (Test-WeIsWindows)) { Write-Host 'Downloading requires Windows 10 or Windows 11.' -ForegroundColor Red; return $EXIT_UNSUPPORTED }
    if ($script:Sys.Build -lt 10240) { Write-Host 'Windows 10 or Windows 11 is required.' -ForegroundColor Red; return $EXIT_UNSUPPORTED }

    $selection = $null
    if (-not $Menu -and -not $Install -and -not $ShowLogs -and -not $InstallApp) {
        try { $selection = Select-WeApps -Categories $Category -Apps $App } catch { Write-Host $_.Exception.Message -ForegroundColor Red; return $EXIT_USAGE }
    }
    try { $root = Resolve-WeDestination -Requested $Destination } catch { Write-Host $_.Exception.Message -ForegroundColor Red; return $EXIT_USAGE }

    $script:Paths = Initialize-WeFolders -Root $root
    $script:TextLog = Join-Path $script:Paths.Logs ("WindowsEssentials-{0}.log" -f $script:RunId)
    Write-WeLog ("Start {0} {1}; {2} build {3} {4}; PowerShell {5} {6}; admin={7}; destination={8}; args: {9}" -f
        $script:ToolName, $script:ToolVersion, $script:Sys.Family, $script:Sys.Build, $script:Sys.Architecture,
        $script:Sys.PSVersion, $script:Sys.PSEdition, $script:Sys.IsAdmin, $root, $script:BoundArgs) 'INFO' -NoConsole
    $mode = if ($InstallApp) { 'install' } elseif ($ResolveOnly) { 'resolve' } elseif ($Menu -or $Install -or $ShowLogs) { 'console' } else { 'download' }
    Write-WeEvent 'start' ([ordered]@{ runId = $script:RunId; version = $script:ToolVersion; mode = $mode; log = $script:TextLog; destination = $root })
    if ($InstallApp) {
        $ids = @()
        foreach ($n in (Split-WeListArgument $InstallApp)) {
            $a = Find-WeApp $n
            if (-not $a) { Write-Host "Unknown application '$n'." -ForegroundColor Red; return $EXIT_USAGE }
            if ($ids -notcontains $a.id) { $ids += $a.id }
        }
        return (Invoke-WeInstallFromUi -Ids $ids)
    }

    Initialize-WeHttp
    if ($ShowLogs) { Show-WeLogs; return $EXIT_OK }
    if ($Menu)     { Start-WeMainMenu; return $script:ExitCode }
    if ($Install)  { Start-WeInstallMenu; return $script:ExitCode }

    if ($ResolveOnly) {
        $null = Invoke-WeResolveOnly -Apps @($selection.Apps)
        return $script:ExitCode
    }

    # -All and a run without -App/-Category are the same all-in-one operation: every
    # catalogue entry, filtered by licence policy, packaging and architecture.
    $allInOne = ($All -or (-not $App -and -not $Category))
    Show-WeBanner
    if ($allInOne) { Write-Host '  All-in-One: every eligible catalogue application for this PC' -ForegroundColor DarkGray }
    Write-Host ("  Selected: {0} application(s) by licence policy, {1} excluded by licence" -f @($selection.Apps).Count, @($selection.Excluded).Count) -ForegroundColor DarkGray
    $null = Invoke-WeDownloads -Apps @($selection.Apps) -Excluded @($selection.Excluded) -Title $(if ($allInOne) { 'ALL-IN-ONE' } else { 'DOWNLOAD' })
    if ($script:ExitCode -notin $EXIT_OFFLINE, $EXIT_ABORTED) {
        Write-Host '  To install downloaded installers later (optional): WindowsEssentials.bat -Install' -ForegroundColor DarkGray
    }
    return $script:ExitCode
}

# Dot-sourcing (". .\Download-WindowsEssentials.ps1") only loads the functions; used by the tests.
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    $code = Invoke-WeMain
    if ($null -eq $code) { $code = $script:ExitCode }
    if ($script:TextLog) { Write-WeLog "Finished with exit code $code" 'INFO' -NoConsole }
    Write-WeEvent 'end' ([ordered]@{ exitCode = [int]@($code)[-1] })
    exit ([int]@($code)[-1])
} catch {
    Write-Host "Unexpected error: $($_.Exception.Message)" -ForegroundColor Red
    Write-WeEvent 'end' ([ordered]@{ exitCode = $EXIT_FATAL; error = $_.Exception.Message })
    if ($script:TextLog) {
        Write-WeLog "Fatal: $($_.Exception.Message)" 'ERROR' -NoConsole
        Write-WeLog ($_.ScriptStackTrace) 'ERROR' -NoConsole
    }
    exit $EXIT_FATAL
} finally {
    if ($script:Http) { $script:Http.Dispose() }
}
