#Requires -Version 5.1
<#
.SYNOPSIS
    Browser interface for WindowsEssentials.

.DESCRIPTION
    Starts a small web server inside this PowerShell process and opens the page in the
    default browser. The server:
      - listens on 127.0.0.1 only (other computers cannot connect);
      - uses a random port and a random session key; every API call must carry the key,
        and requests with a foreign Host or Origin header are refused;
      - serves one self-contained page (ui\index.html) with a strict Content-Security-Policy;
      - never downloads anything itself: each run starts Download-WindowsEssentials.ps1 as a
        separate process, which writes its progress to a JSON-lines file that the page polls.

    Downloads use the same engine, licence policy, validation and logs as the command line.
    Installation is off unless you enable it in the page, and each install is confirmed.

    Usage:  WindowsEssentials.bat -UI
            .\WindowsEssentialsUI.ps1 [-NoBrowser] [-Port 0] [-IdleMinutes 30]

.NOTES
    Project : WindowsEssentials
    License : MIT
#>
[CmdletBinding()]
param(
    [switch] $NoBrowser,
    [ValidateRange(0, 65535)] [int] $Port = 0,
    [ValidateRange(1, 1440)] [int] $IdleMinutes = 30,
    # Accepted (and ignored) so that "WindowsEssentials.bat -UI" can forward its arguments here.
    # Not named $UI / $WebUI: the engine, loaded below, uses those names for its own variables.
    [Alias('UI', 'WebUI')] [switch] $LaunchFlag
)

# Copy the parameters first: dot-sourcing the engine below defines variables of its own.
$UiOptions = @{ NoBrowser = [bool]$NoBrowser; Port = $Port; IdleMinutes = $IdleMinutes }
$UiHere    = Split-Path -Parent $MyInvocation.MyCommand.Path
$UiEngine  = Join-Path $UiHere 'Download-WindowsEssentials.ps1'
$UiPage    = Join-Path (Join-Path $UiHere 'ui') 'index.html'

foreach ($f in @($UiEngine, $UiPage, (Join-Path $UiHere 'SoftwareCatalog.json'))) {
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) {
        Write-Host "[ERROR] Missing file: $f" -ForegroundColor Red
        Write-Host '        Keep the WindowsEssentials folder together (the ui folder included).' -ForegroundColor Red
        exit 2
    }
}

# Load the engine's functions (catalogue, policy, token helpers). Nothing runs on dot-sourcing.
. $UiEngine

if (-not (Test-WeIsWindows)) { Write-Host 'The WindowsEssentials UI requires Windows 10 or 11.' -ForegroundColor Red; exit 4 }

try { $script:Catalog = Import-WeCatalog }
catch { Write-Host "Catalogue error: $($_.Exception.Message)" -ForegroundColor Red; exit 5 }
$script:UI  = Get-WeUiCapabilities
$script:Sys = Get-WeSystemInfo
Initialize-WeHttp

# ======================================================================================
#  Helpers
# ======================================================================================
function New-UiRandom {
    param([int] $Bytes = 24)
    $b = New-Object byte[] $Bytes
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($b) } finally { $rng.Dispose() }
    return (-join ($b | ForEach-Object { $_.ToString('x2') }))
}

function Get-UiVal {
    <# Reads a key from a hashtable or a property from an object without tripping StrictMode. #>
    param($Object, [string] $Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $Default
}

function ConvertTo-UiArg {
    <# Quotes one command-line argument for powershell.exe -File (CommandLineToArgvW rules). #>
    param([string] $Value)
    if ($Value -eq '') { return '""' }
    if ($Value.Contains('"')) { throw 'Quotes are not allowed in arguments.' }
    if ($Value -notmatch '\s') { return $Value }
    $v = $Value
    if ($v.EndsWith('\')) { $v += '\' }   # a backslash before the closing quote must be doubled
    return '"' + $v + '"'
}

function Test-UiPathWithin {
    param([string] $Path, [string] $Root)
    try { $full = [IO.Path]::GetFullPath($Path) } catch { return $false }
    $r = $Root.TrimEnd('\') + '\'
    return $full.StartsWith($r, [StringComparison]::OrdinalIgnoreCase)
}

function Read-UiShared {
    <#
      Reads a file that another process is still writing, from a byte offset.
      -WholeLines returns only complete lines (ending with a newline).
      Returns @{ Text; Next }.
    #>
    param([string] $Path, [long] $Offset, [int] $Max = 262144, [switch] $WholeLines)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{ Text = ''; Next = $Offset } }
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        if ($Offset -lt 0 -or $Offset -gt $fs.Length) { $Offset = 0 }
        $avail = $fs.Length - $Offset
        $len = [int][Math]::Min([long]$Max, $avail)
        if ($len -le 0) { return @{ Text = ''; Next = $Offset } }
        $null = $fs.Seek($Offset, [IO.SeekOrigin]::Begin)
        $buf = New-Object byte[] $len
        $read = 0
        while ($read -lt $len) { $n = $fs.Read($buf, $read, $len - $read); if ($n -le 0) { break }; $read += $n }
        $end = $read
        if ($WholeLines) {
            while ($end -gt 0 -and $buf[$end - 1] -ne 10) { $end-- }
        } elseif ($read -lt $avail) {
            # Do not cut a UTF-8 sequence in half; the rest comes with the next poll.
            while ($end -gt 0 -and ($buf[$end - 1] -band 0xC0) -eq 0x80) { $end-- }
            if ($end -gt 0 -and $buf[$end - 1] -ge 0xC0) { $end-- }
        }
        $start = 0
        if ($Offset -eq 0 -and $end -ge 3 -and $buf[0] -eq 0xEF -and $buf[1] -eq 0xBB -and $buf[2] -eq 0xBF) { $start = 3 }
        $text = [Text.Encoding]::UTF8.GetString($buf, $start, [Math]::Max(0, $end - $start))
        return @{ Text = $text; Next = $Offset + $end }
    } finally { $fs.Dispose() }
}

# ======================================================================================
#  HTTP (loopback only, one request per connection)
# ======================================================================================
$script:UiReasons = @{ 200 = 'OK'; 204 = 'No Content'; 400 = 'Bad Request'; 403 = 'Forbidden'; 404 = 'Not Found'
                       405 = 'Method Not Allowed'; 409 = 'Conflict'; 413 = 'Payload Too Large'; 500 = 'Internal Server Error' }

function Read-UiRequest {
    param([System.IO.Stream] $Stream)
    $ms = New-Object IO.MemoryStream
    $buf = New-Object byte[] 16384
    $headerEnd = -1
    $text = ''
    while ($true) {
        $n = $Stream.Read($buf, 0, $buf.Length)
        if ($n -le 0) { return $null }
        $ms.Write($buf, 0, $n)
        $text = [Text.Encoding]::ASCII.GetString($ms.GetBuffer(), 0, [int]$ms.Length)
        $headerEnd = $text.IndexOf("`r`n`r`n")
        if ($headerEnd -ge 0) { break }
        if ($ms.Length -gt 65536) { throw 'Request header too large.' }
    }
    $lines = $text.Substring(0, $headerEnd) -split "`r`n"
    $parts = $lines[0] -split ' '
    if ($parts.Count -ne 3) { throw 'Bad request line.' }
    $headers = @{}
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $c = $lines[$i].IndexOf(':')
        if ($c -gt 0) { $headers[$lines[$i].Substring(0, $c).Trim().ToLowerInvariant()] = $lines[$i].Substring($c + 1).Trim() }
    }
    $len = 0
    if ($headers.ContainsKey('content-length')) {
        if (-not [int]::TryParse($headers['content-length'], [ref]$len) -or $len -lt 0 -or $len -gt 1048576) { throw 'Bad Content-Length.' }
    }
    $bodyStart = $headerEnd + 4
    while (($ms.Length - $bodyStart) -lt $len) {
        $n = $Stream.Read($buf, 0, $buf.Length)
        if ($n -le 0) { break }
        $ms.Write($buf, 0, $n)
    }
    $body = ''
    if ($len -gt 0) {
        $have = [int][Math]::Min([long]$len, $ms.Length - $bodyStart)
        $body = [Text.Encoding]::UTF8.GetString($ms.GetBuffer(), $bodyStart, $have)
    }
    $target = $parts[1]
    $path = $target
    $query = @{}
    $q = $target.IndexOf('?')
    if ($q -ge 0) {
        $path = $target.Substring(0, $q)
        foreach ($kv in $target.Substring($q + 1).Split('&')) {
            $e = $kv.IndexOf('=')
            if ($e -gt 0) { $query[[Uri]::UnescapeDataString($kv.Substring(0, $e))] = [Uri]::UnescapeDataString($kv.Substring($e + 1).Replace('+', ' ')) }
        }
    }
    return [pscustomobject]@{ Method = $parts[0].ToUpperInvariant(); Path = $path; Query = $query; Headers = $headers; Body = $body }
}

function Send-UiResponse {
    param([System.IO.Stream] $Stream, [int] $Code, [string] $ContentType, $Body, [hashtable] $Extra)
    if ($null -eq $Body) { $bytes = New-Object byte[] 0 }
    elseif ($Body -is [byte[]]) { $bytes = $Body }
    else { $bytes = [Text.Encoding]::UTF8.GetBytes([string]$Body) }
    $reason = 'OK'
    if ($script:UiReasons.ContainsKey($Code)) { $reason = $script:UiReasons[$Code] }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append("HTTP/1.1 $Code $reason`r`n")
    if ($ContentType) { [void]$sb.Append("Content-Type: $ContentType`r`n") }
    [void]$sb.Append("Content-Length: $($bytes.Length)`r`n")
    [void]$sb.Append("Cache-Control: no-store`r`n")
    [void]$sb.Append("X-Content-Type-Options: nosniff`r`n")
    [void]$sb.Append("X-Frame-Options: DENY`r`n")
    [void]$sb.Append("Referrer-Policy: no-referrer`r`n")
    [void]$sb.Append("Cross-Origin-Resource-Policy: same-origin`r`n")
    if ($Extra) { foreach ($k in $Extra.Keys) { [void]$sb.Append("${k}: $($Extra[$k])`r`n") } }
    [void]$sb.Append("Connection: close`r`n`r`n")
    $head = [Text.Encoding]::ASCII.GetBytes($sb.ToString())
    $Stream.Write($head, 0, $head.Length)
    if ($bytes.Length -gt 0) { $Stream.Write($bytes, 0, $bytes.Length) }
    $Stream.Flush()
}

function Send-UiJson {
    param([System.IO.Stream] $Stream, $Object, [int] $Code = 200)
    $json = ConvertTo-Json -InputObject $Object -Depth 8 -Compress
    Send-UiResponse -Stream $Stream -Code $Code -ContentType 'application/json; charset=utf-8' -Body $json
}

function Send-UiError {
    param([System.IO.Stream] $Stream, [int] $Code, [string] $Message)
    Send-UiJson -Stream $Stream -Code $Code -Object ([ordered]@{ ok = $false; error = $Message })
}

# ======================================================================================
#  Application state for the page
# ======================================================================================
function Get-UiPaths {
    param([string] $Root)
    [pscustomobject]@{
        Root        = $Root
        Logs        = Join-Path $Root 'Logs'
        Manifest    = Join-Path $Root 'manifest.json'
        DownloadCsv = Join-Path (Join-Path $Root 'Logs') 'DownloadLog.csv'
        InstallCsv  = Join-Path (Join-Path $Root 'Logs') 'InstallLog.csv'
    }
}

function Resolve-UiDestination {
    <# Returns @{ Root; Error }. An invalid request falls back to the default folder. #>
    param([string] $Requested)
    try { return @{ Root = (Resolve-WeDestination -Requested $Requested); Error = '' } }
    catch { return @{ Root = (Resolve-WeDestination -Requested ''); Error = $_.Exception.Message } }
}

function Get-UiDownloaded {
    <# Files recorded in manifest.json that still exist in the destination. #>
    param([string] $Root)
    $script:Paths = Get-UiPaths -Root $Root
    $result = @{}
    $manifest = @{}
    try { $manifest = Read-WeManifest } catch { }
    foreach ($a in $script:Catalog.Applications) {
        if (-not $manifest.ContainsKey($a.id)) { continue }
        $e = $manifest[$a.id]
        $rel = [string](Get-UiVal $e 'File' '')
        if (-not $rel) { continue }
        $file = Join-Path $Root $rel
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
        $ext = [IO.Path]::GetExtension($file).TrimStart('.').ToLowerInvariant()
        $inst = Get-UiVal $a 'install'
        $silent = $false; $admin = $false; $docs = ''
        if ($inst -is [System.Collections.IDictionary]) {
            $silent = [bool](Get-UiVal $inst 'silentArgs' '')
            $admin  = [bool](Get-UiVal $inst 'requiresAdmin' $false)
            $docs   = [string](Get-UiVal $inst 'docsUrl' '')
        }
        $size = 0
        try { $size = (Get-Item -LiteralPath $file).Length } catch { }
        $result[$a.id] = [ordered]@{
            version      = [string](Get-UiVal $e 'Version' '')
            arch         = [string](Get-UiVal $e 'Arch' '')
            file         = $rel
            sizeBytes    = $size
            checksum     = [string](Get-UiVal $e 'ChecksumStatus' '')
            signature    = [string](Get-UiVal $e 'SignatureStatus' '')
            signer       = [string](Get-UiVal $e 'Signer' '')
            downloadedAt = [string](Get-UiVal $e 'DownloadedAt' '')
            installable  = (($ext -eq 'exe' -or $ext -eq 'msi') -and ($inst -is [System.Collections.IDictionary]))
            silent       = $silent
            requiresAdmin = $admin
            installDocs  = $docs
        }
    }
    return $result
}

function Get-UiState {
    param([string] $Destination)
    $dest = Resolve-UiDestination -Requested $Destination
    $downloaded = Get-UiDownloaded -Root $dest.Root
    $apps = New-Object System.Collections.ArrayList
    foreach ($a in $script:Catalog.Applications) {
        $cands = Get-WeArchCandidates -AppDef $a
        $first = ''
        if (@($cands).Count -gt 0) { $first = [string]@($cands)[0] }
        $d = $null
        if ($downloaded.ContainsKey($a.id)) { $d = $downloaded[$a.id] }
        [void]$apps.Add([ordered]@{
            id             = $a.id
            name           = [string](Get-UiVal $a 'name' $a.id)
            category       = [string](Get-UiVal $a 'category' '')
            description    = [string](Get-UiVal $a 'description' '')
            license        = [string](Get-UiVal $a 'license' '')
            licenseType    = [string](Get-UiVal $a 'licenseType' '')
            publisher      = [string](Get-UiVal $a 'publisher' '')
            homepage       = [string](Get-UiVal $a 'homepage' '')
            downloadSource = [string](Get-UiVal $a 'downloadSource' '')
            distribution   = [string](Get-UiVal $a 'distribution' '')
            packageType    = [string](Get-UiVal $a 'packageType' '')
            architectures  = @(@(Get-UiVal $a 'architectures' @()) | Where-Object { $_ } | ForEach-Object { [string]$_ })
            dependencies   = @(@(Get-UiVal $a 'dependencies' @()) | Where-Object { $_ } | ForEach-Object { [string]$_ })
            tags           = @(@(Get-UiVal $a 'tags' @()) | Where-Object { $_ } | ForEach-Object { [string]$_ })
            notes          = [string](Get-UiVal $a 'notes' '')
            manualLinks    = @(@(Get-UiVal $a 'manualLinks' @()) | Where-Object { $_ -is [System.Collections.IDictionary] } | ForEach-Object { [ordered]@{ label = [string]$_['label']; url = [string]$_['url'] } })
            compatible     = (@($cands).Count -gt 0)
            arch           = $first
            hasInstaller   = ((Get-UiVal $a 'install') -is [System.Collections.IDictionary])
            downloaded     = $d
        })
    }
    $auth = Resolve-WeGitHubAuth
    $run = $null
    if ($script:UiRun) { $run = [ordered]@{ id = $script:UiRun.Id; kind = $script:UiRun.Kind; running = (-not $script:UiRun.Process.HasExited) } }
    return [ordered]@{
        ok          = $true
        version     = $script:ToolVersion
        system      = [ordered]@{
            caption = [string]$script:Sys.Caption; family = [string]$script:Sys.Family; build = [int]$script:Sys.Build
            displayVersion = [string]$script:Sys.DisplayVersion; arch = [string]$script:Sys.Architecture
            powershell = "$($script:Sys.PSVersion) ($($script:Sys.PSEdition))"; isAdmin = [bool]$script:Sys.IsAdmin
            computer = [string]$env:COMPUTERNAME
        }
        destination = [ordered]@{ path = $dest.Root; error = $dest.Error; exists = (Test-Path -LiteralPath $dest.Root -PathType Container)
                                  defaultPath = (Resolve-WeDestination -Requested '') }
        token       = [ordered]@{ present = [bool]$auth.Token; source = [string]$auth.Source; envSet = [bool]$env:GITHUB_TOKEN }
        categories  = @($script:Catalog.Categories | ForEach-Object { [string]$_.name })
        apps        = $apps.ToArray()
        run         = $run
    }
}

# ======================================================================================
#  Runs (each run is a separate engine process)
# ======================================================================================
$script:UiRun = $null
$script:UiRunSeq = 0

function Test-UiRunActive { return ($script:UiRun -and -not $script:UiRun.Process.HasExited) }

function Start-UiRun {
    param([string] $Kind, [string[]] $EngineArgs, [hashtable] $Meta)
    $script:UiRunSeq++
    $id = '{0}-{1}' -f (Get-Date).ToString('yyyyMMdd-HHmmss'), $script:UiRunSeq
    $pf = Join-Path $script:UiTemp ("run-$id.jsonl")
    [IO.File]::WriteAllText($pf, '')
    $all = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $UiEngine) + @($EngineArgs) + @('-ProgressFile', $pf)
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $script:UiPsExe
    $psi.Arguments = (@($all | ForEach-Object { ConvertTo-UiArg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $UiHere
    $p = [Diagnostics.Process]::Start($psi)
    $script:UiRun = @{ Id = $id; Kind = $Kind; Process = $p; ProgressFile = $pf; Started = (Get-Date); Meta = $Meta
                       Cancelled = $false; LogPath = $null }
    Write-Host ("  [{0}] {1} started (process {2})" -f (Get-Date).ToString('HH:mm:ss'), $Kind, $p.Id) -ForegroundColor DarkGray
    return $id
}

function Get-UiRunStatus {
    param([long] $EventOffset, [long] $LogOffset)
    if (-not $script:UiRun) { return '{"ok":true,"run":null}' }
    $r = $script:UiRun
    $exited = $r.Process.HasExited
    $ev = Read-UiShared -Path $r.ProgressFile -Offset $EventOffset -WholeLines
    $lines = @($ev.Text -split "`n" | Where-Object { $_.StartsWith('{') -and $_.TrimEnd().EndsWith('}') } | ForEach-Object { $_.TrimEnd() })
    if (-not $r.LogPath) {
        foreach ($l in $lines) {
            if ($l -match '"type":"start"') { try { $r.LogPath = [string](ConvertFrom-Json $l).log } catch { } }
        }
        if (-not $r.LogPath -and $EventOffset -gt 0) {
            # The client already has the start event; find the log path from the beginning.
            $all = Read-UiShared -Path $r.ProgressFile -Offset 0 -WholeLines -Max 65536
            foreach ($l in ($all.Text -split "`n")) {
                if ($l -match '"type":"start"') { try { $r.LogPath = [string](ConvertFrom-Json $l).log } catch { } }
            }
        }
    }
    $log = Read-UiShared -Path $r.LogPath -Offset $LogOffset
    $exitCode = $null
    if ($exited) { try { $exitCode = $r.Process.ExitCode } catch { } }
    $obj = [ordered]@{
        ok = $true
        run = [ordered]@{
            id = $r.Id; kind = $r.Kind; meta = $r.Meta; running = (-not $exited); exitCode = $exitCode; cancelled = $r.Cancelled
            started = $r.Started.ToString('o'); events = '__WE_EVENTS__'; nextEvent = $ev.Next; log = $log.Text; nextLog = $log.Next
        }
    }
    $json = ConvertTo-Json -InputObject $obj -Depth 6 -Compress
    return $json.Replace('"__WE_EVENTS__"', '[' + ($lines -join ',') + ']')
}

function Stop-UiRun {
    if (-not (Test-UiRunActive)) { return $false }
    $r = $script:UiRun
    $r.Cancelled = $true
    try { & "$env:SystemRoot\System32\taskkill.exe" /PID $r.Process.Id /T /F 2>&1 | Out-Null } catch { }
    if (-not $r.Process.HasExited) { try { $r.Process.Kill() } catch { } }
    Write-Host ("  [{0}] {1} cancelled" -f (Get-Date).ToString('HH:mm:ss'), $r.Kind) -ForegroundColor Yellow
    return $true
}

# ======================================================================================
#  API
# ======================================================================================
function Get-UiBody {
    param($Req)
    if (-not $Req.Body) { return [pscustomobject]@{} }
    try { return (ConvertFrom-Json $Req.Body) } catch { throw 'The request body is not valid JSON.' }
}

function Invoke-UiApi {
    param($Req, [System.IO.Stream] $Stream)
    $m = $Req.Method
    switch ($Req.Path) {
        '/api/state' {
            if ($m -ne 'GET') { Send-UiError $Stream 405 'Use GET.'; return }
            Send-UiJson $Stream (Get-UiState -Destination ([string]$Req.Query['destination'])); return
        }
        '/api/status' {
            if ($m -ne 'GET') { Send-UiError $Stream 405 'Use GET.'; return }
            [long]$eo = 0; [long]$lo = 0
            [void][long]::TryParse([string]$Req.Query['events'], [ref]$eo)
            [void][long]::TryParse([string]$Req.Query['log'], [ref]$lo)
            Send-UiResponse -Stream $Stream -Code 200 -ContentType 'application/json; charset=utf-8' -Body (Get-UiRunStatus -EventOffset $eo -LogOffset $lo)
            return
        }
        '/api/ping' {
            Send-UiJson $Stream ([ordered]@{ ok = $true; running = [bool](Test-UiRunActive) }); return
        }
        '/api/run' {
            if ($m -ne 'POST') { Send-UiError $Stream 405 'Use POST.'; return }
            if (Test-UiRunActive) { Send-UiError $Stream 409 'Another run is still in progress.'; return }
            $b = Get-UiBody $Req
            $mode = [string](Get-UiVal $b 'mode' '')
            if ($mode -ne 'download' -and $mode -ne 'resolve') { Send-UiError $Stream 400 'Unknown mode.'; return }
            $ids = New-Object System.Collections.ArrayList
            foreach ($n in @(Get-UiVal $b 'apps' @())) {
                $a = Find-WeApp ([string]$n)
                if (-not $a) { Send-UiError $Stream 400 "Unknown application '$n'."; return }
                if (-not $ids.Contains($a.id)) { [void]$ids.Add($a.id) }
            }
            if ($ids.Count -eq 0) { Send-UiError $Stream 400 'Select at least one application.'; return }
            try { $root = Resolve-WeDestination -Requested ([string](Get-UiVal $b 'destination' '')) }
            catch { Send-UiError $Stream 400 $_.Exception.Message; return }
            $args2 = @('-App', ($ids.ToArray() -join ','), '-Destination', $root)
            if ($mode -eq 'resolve') {
                $report = Join-Path (Join-Path $root 'Logs') ("SourceCheck-{0}.csv" -f (Get-Date).ToString('yyyyMMdd-HHmmss'))
                $args2 += @('-ResolveOnly', '-ReportPath', $report)
            } else {
                if ([bool](Get-UiVal $b 'force' $false)) { $args2 += '-Force' }
                $report = ''
            }
            if ([bool](Get-UiVal $b 'allowWebInstaller' $false)) { $args2 += '-AllowWebInstaller' }
            $id = Start-UiRun -Kind $mode -EngineArgs $args2 -Meta @{ apps = $ids.ToArray(); destination = $root; report = $report }
            Send-UiJson $Stream ([ordered]@{ ok = $true; id = $id }); return
        }
        '/api/install' {
            # Installs one or several downloaded applications. The page sends the exact list
            # the user confirmed (confirm must repeat the ids) and the chosen mode.
            if ($m -ne 'POST') { Send-UiError $Stream 405 'Use POST.'; return }
            if (Test-UiRunActive) { Send-UiError $Stream 409 'Another run is still in progress.'; return }
            $b = Get-UiBody $Req
            $names = @(Get-UiVal $b 'ids' @())
            if ($names.Count -eq 0 -and (Get-UiVal $b 'id' '')) { $names = @([string](Get-UiVal $b 'id' '')) }
            $ids = New-Object System.Collections.ArrayList
            foreach ($n in $names) {
                $a = Find-WeApp ([string]$n)
                if (-not $a) { Send-UiError $Stream 400 "Unknown application '$n'."; return }
                if (-not $ids.Contains($a.id)) { [void]$ids.Add($a.id) }
            }
            if ($ids.Count -eq 0) { Send-UiError $Stream 400 'Nothing to install.'; return }
            if ($ids.Count -gt 100) { Send-UiError $Stream 400 'Too many applications in one request.'; return }
            if ([string](Get-UiVal $b 'confirm' '') -ne ($ids.ToArray() -join ',')) { Send-UiError $Stream 400 'Installation was not confirmed.'; return }
            try { $root = Resolve-WeDestination -Requested ([string](Get-UiVal $b 'destination' '')) }
            catch { Send-UiError $Stream 400 $_.Exception.Message; return }
            $d = Get-UiDownloaded -Root $root
            foreach ($id in $ids) {
                if (-not $d.ContainsKey($id) -or -not $d[$id].installable) {
                    Send-UiError $Stream 400 "$((Find-WeApp $id).name) has no downloaded installer in $root."; return
                }
            }
            $args2 = @('-InstallApp', ($ids.ToArray() -join ','), '-Destination', $root)
            if ([bool](Get-UiVal $b 'silent' $false)) { $args2 += '-InstallSilent' }
            if ([bool](Get-UiVal $b 'skipNonSilent' $false)) { $args2 += '-SkipNonSilent' }
            if ([bool](Get-UiVal $b 'allowUnverified' $false)) {
                if ($ids.Count -ne 1) { Send-UiError $Stream 400 'Unverified installers can only be confirmed one at a time.'; return }
                $args2 += '-AllowUnverified'
            }
            $id = Start-UiRun -Kind 'install' -EngineArgs $args2 -Meta @{ apps = $ids.ToArray(); destination = $root; report = '' }
            Send-UiJson $Stream ([ordered]@{ ok = $true; id = $id }); return
        }
        '/api/cancel' {
            if ($m -ne 'POST') { Send-UiError $Stream 405 'Use POST.'; return }
            if ($script:UiRun -and $script:UiRun.Kind -eq 'install' -and (Test-UiRunActive)) {
                Send-UiError $Stream 409 'An installer is running; close the installer window to stop it.'; return
            }
            Send-UiJson $Stream ([ordered]@{ ok = $true; cancelled = (Stop-UiRun) }); return
        }
        '/api/token' {
            if ($m -ne 'POST') { Send-UiError $Stream 405 'Use POST.'; return }
            $b = Get-UiBody $Req
            $t = ([string](Get-UiVal $b 'token' '')).Trim()
            if (-not (Test-WeGitHubTokenFormat $t)) { Send-UiError $Stream 400 'That does not look like a GitHub token (expected github_pat_... or ghp_...). Nothing was saved.'; return }
            $script:GitHubLimitedUntil = $null
            $script:GitHubAuth = @{ Token = $t; Source = 'new token' }
            try { $rl = Get-WeJson -GitHub 'https://api.github.com/rate_limit' }
            catch {
                $script:GitHubAuth = $null
                Send-UiError $Stream 400 "GitHub did not accept the token: $($_.Exception.Message) Nothing was saved."; return
            }
            $path = Save-WeGitHubToken -Secure (ConvertTo-SecureString -String $t -AsPlainText -Force)
            $script:GitHubAuth = $null
            $t = $null
            Send-UiJson $Stream ([ordered]@{ ok = $true; path = $path; limit = $rl.resources.core.limit; remaining = $rl.resources.core.remaining
                                             envOverride = [bool]$env:GITHUB_TOKEN })
            return
        }
        '/api/token/remove' {
            if ($m -ne 'POST') { Send-UiError $Stream 405 'Use POST.'; return }
            $null = Remove-WeGitHubToken
            $script:GitHubAuth = $null
            Send-UiJson $Stream ([ordered]@{ ok = $true; envOverride = [bool]$env:GITHUB_TOKEN }); return
        }
        '/api/open' {
            if ($m -ne 'POST') { Send-UiError $Stream 405 'Use POST.'; return }
            $b = Get-UiBody $Req
            try { $root = Resolve-WeDestination -Requested ([string](Get-UiVal $b 'destination' '')) }
            catch { Send-UiError $Stream 400 $_.Exception.Message; return }
            $target = [string](Get-UiVal $b 'target' '')
            $select = $null; $folder = $null
            switch ($target) {
                'destination' { $folder = $root }
                'logs'        { $folder = Join-Path $root 'Logs' }
                'app' {
                    $a = Find-WeApp ([string](Get-UiVal $b 'id' ''))
                    $d = Get-UiDownloaded -Root $root
                    if ($a -and $d.ContainsKey($a.id)) { $select = Join-Path $root $d[$a.id].file }
                }
                'file' {
                    $p = [string](Get-UiVal $b 'path' '')
                    if ($p -and (Test-UiPathWithin -Path $p -Root $root) -and (Test-Path -LiteralPath $p -PathType Leaf)) { $select = [IO.Path]::GetFullPath($p) }
                }
            }
            if ($folder) {
                if (-not (Test-Path -LiteralPath $folder -PathType Container)) { Send-UiError $Stream 404 "The folder does not exist yet: $folder"; return }
                Start-Process -FilePath "$env:SystemRoot\explorer.exe" -ArgumentList ('"{0}"' -f $folder)
            } elseif ($select) {
                Start-Process -FilePath "$env:SystemRoot\explorer.exe" -ArgumentList ('/select,"{0}"' -f $select)
            } else { Send-UiError $Stream 404 'Nothing to open.'; return }
            Send-UiJson $Stream ([ordered]@{ ok = $true }); return
        }
        '/api/text' {
            # Small text files the page shows inline (run summary). Only inside the destination.
            if ($m -ne 'GET') { Send-UiError $Stream 405 'Use GET.'; return }
            try { $root = Resolve-WeDestination -Requested ([string]$Req.Query['destination']) }
            catch { Send-UiError $Stream 400 $_.Exception.Message; return }
            $p = [string]$Req.Query['path']
            if (-not $p -or -not (Test-UiPathWithin -Path $p -Root $root) -or $p -notmatch '\.(txt|csv|log)$' -or -not (Test-Path -LiteralPath $p -PathType Leaf)) {
                Send-UiError $Stream 404 'File not found.'; return
            }
            $t = Read-UiShared -Path $p -Offset 0 -Max 524288
            Send-UiJson $Stream ([ordered]@{ ok = $true; text = $t.Text }); return
        }
        '/api/shutdown' {
            if ($m -ne 'POST') { Send-UiError $Stream 405 'Use POST.'; return }
            $script:UiStop = $true
            Send-UiJson $Stream ([ordered]@{ ok = $true; runStillActive = (Test-UiRunActive) }); return
        }
        default { Send-UiError $Stream 404 'Unknown API.'; return }
    }
}

function Invoke-UiClient {
    param([Net.Sockets.TcpClient] $Client)
    $Client.ReceiveTimeout = 5000
    $Client.SendTimeout = 10000
    $stream = $Client.GetStream()
    $req = Read-UiRequest -Stream $stream
    if (-not $req) { return }

    # Only our own origin: blocks DNS rebinding and requests from other web pages.
    $hostHdr = [string]$req.Headers['host']
    $okHosts = @("127.0.0.1:$($script:UiPort)", "localhost:$($script:UiPort)")
    if ($okHosts -notcontains $hostHdr) { Send-UiResponse $stream 403 'text/plain' 'Forbidden.'; return }
    if ($req.Headers.ContainsKey('origin')) {
        $origin = [string]$req.Headers['origin']
        if (@("http://127.0.0.1:$($script:UiPort)", "http://localhost:$($script:UiPort)") -notcontains $origin) {
            Send-UiResponse $stream 403 'text/plain' 'Forbidden origin.'; return
        }
    }
    $script:UiLastRequest = Get-Date

    if ($req.Path -eq '/' -and $req.Method -eq 'GET') {
        if ([string]$req.Query['k'] -ne $script:UiKey) {
            Send-UiResponse $stream 403 'text/html; charset=utf-8' '<!doctype html><title>WindowsEssentials</title><p>Open the address shown in the WindowsEssentials window (it contains a session key).</p>'
            return
        }
        $nonce = New-UiRandom 16
        $html = [IO.File]::ReadAllText($UiPage, [Text.Encoding]::UTF8)
        $html = $html.Replace('__WE_NONCE__', $nonce).Replace('__WE_KEY__', $script:UiKey).Replace('__WE_VERSION__', $script:ToolVersion)
        $csp = "default-src 'none'; script-src 'nonce-$nonce'; style-src 'nonce-$nonce'; connect-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
        Send-UiResponse $stream 200 'text/html; charset=utf-8' $html @{ 'Content-Security-Policy' = $csp }
        return
    }
    if ($req.Path -eq '/favicon.ico') { Send-UiResponse $stream 204 $null $null; return }
    if ($req.Path.StartsWith('/api/')) {
        if ([string]$req.Headers['x-we-key'] -ne $script:UiKey) { Send-UiError $stream 403 'Missing or wrong session key. Reload the page from the address in the WindowsEssentials window.'; return }
        if ($req.Method -eq 'POST' -and ([string]$req.Headers['content-type']) -notmatch '^application/json') { Send-UiError $stream 400 'Expected JSON.'; return }
        try { Invoke-UiApi -Req $req -Stream $stream }
        catch {
            Write-Host "  API error on $($req.Path): $($_.Exception.Message)" -ForegroundColor DarkYellow
            try { Send-UiError $stream 500 $_.Exception.Message } catch { }
        }
        return
    }
    Send-UiResponse $stream 404 'text/plain' 'Not found.'
}

# ======================================================================================
#  Server loop
# ======================================================================================
$script:UiKey   = New-UiRandom 24
$script:UiPsExe = (Get-Process -Id $PID).Path
$script:UiTemp  = Join-Path ([IO.Path]::GetTempPath()) 'WindowsEssentials-UI'
if (-not (Test-Path -LiteralPath $script:UiTemp)) { $null = New-Item -ItemType Directory -Path $script:UiTemp -Force }
$script:UiStop = $false
$script:UiLastRequest = Get-Date

$listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, $UiOptions.Port)
try { $listener.Start() }
catch { Write-Host "Could not start the local server on port $($UiOptions.Port): $($_.Exception.Message)" -ForegroundColor Red; exit 5 }
$script:UiPort = $listener.LocalEndpoint.Port
$url = "http://127.0.0.1:$($script:UiPort)/?k=$($script:UiKey)"

Write-Host ''
Write-Host "  WindowsEssentials $($script:ToolVersion) - browser UI" -ForegroundColor Cyan
Write-Host "  $($script:Sys.Family) $($script:Sys.DisplayVersion) build $($script:Sys.Build), $($script:Sys.Architecture), PowerShell $($script:Sys.PSVersion)" -ForegroundColor DarkGray
Write-Host ''
Write-Host '  Open this address if the browser does not open by itself:' -ForegroundColor Gray
Write-Host "  $url" -ForegroundColor White
Write-Host ''
Write-Host '  Only this PC can connect. Keep this window open while you use the page.' -ForegroundColor DarkGray
Write-Host "  Stop with Ctrl+C or the Quit button in the page. Stops by itself after $($UiOptions.IdleMinutes) idle minutes." -ForegroundColor DarkGray
Write-Host ''
if (-not $UiOptions.NoBrowser) { try { Start-Process $url } catch { Write-Host '  Could not open the browser; open the address above.' -ForegroundColor Yellow } }

$pending = New-Object System.Collections.ArrayList
try {
    while (-not $script:UiStop) {
        $busy = $false
        while ($listener.Pending()) {
            [void]$pending.Add(@{ Client = $listener.AcceptTcpClient(); At = [DateTime]::UtcNow })
            $busy = $true
        }
        # Browsers open spare connections that may never send a request; serve only
        # connections that have data, and drop idle ones after 15 seconds.
        for ($i = $pending.Count - 1; $i -ge 0; $i--) {
            $p = $pending[$i]
            $ready = $false
            try { $ready = ($p.Client.Available -gt 0) } catch { }
            if ($ready) {
                $pending.RemoveAt($i)
                $busy = $true
                try { Invoke-UiClient -Client $p.Client }
                catch { Write-Host "  Request error: $($_.Exception.Message)" -ForegroundColor DarkGray }
                finally { try { $p.Client.Close() } catch { } }
            } elseif (([DateTime]::UtcNow - $p.At).TotalSeconds -gt 15) {
                $pending.RemoveAt($i)
                try { $p.Client.Close() } catch { }
            }
        }
        if (-not $busy) {
            Start-Sleep -Milliseconds 25
            if (((Get-Date) - $script:UiLastRequest).TotalMinutes -ge $UiOptions.IdleMinutes -and -not (Test-UiRunActive)) {
                Write-Host "  No activity for $($UiOptions.IdleMinutes) minutes; stopping." -ForegroundColor DarkGray
                $script:UiStop = $true
            }
        }
    }
} finally {
    foreach ($p in $pending) { try { $p.Client.Close() } catch { } }
    $listener.Stop()
    if (Test-UiRunActive) {
        Write-Host "  Note: the $($script:UiRun.Kind) run (process $($script:UiRun.Process.Id)) is still running in the background and will finish on its own." -ForegroundColor Yellow
    }
    Write-Host '  WindowsEssentials UI stopped.' -ForegroundColor Cyan
}
exit 0
