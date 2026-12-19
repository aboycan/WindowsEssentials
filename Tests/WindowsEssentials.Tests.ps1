#Requires -Version 5.1
<#
    Pester 5 unit tests for the pure functions of Download-WindowsEssentials.ps1.
    No network access. The selection/architecture tests run on any OS; the file-header
    tests only write temporary files.

    Run:  Invoke-Pester -Path .\Tests\WindowsEssentials.Tests.ps1 -Output Detailed
    (Install Pester 5 once with: Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser)
#>

BeforeAll {
    $root = Split-Path -Parent $PSScriptRoot
    . (Join-Path $root 'Download-WindowsEssentials.ps1')
    Set-StrictMode -Off
    $ErrorActionPreference = 'Stop'
    $script:Catalog = Import-WeCatalog -Path (Join-Path $root 'SoftwareCatalog.json')
    function New-Sys([string] $Arch, [int] $Build) { [pscustomobject]@{ Architecture = $Arch; Build = $Build } }
    $script:ScriptFile = Join-Path $root 'Download-WindowsEssentials.ps1'
    $script:PsExe = (Get-Process -Id $PID).Path
}

Describe 'Catalogue' {
    It 'loads and validates' {
        $script:Catalog.Applications.Count | Should -BeGreaterThan 50
        $script:Catalog.Categories.Count | Should -Be 15
    }
    It 'reports no errors for the shipped catalogue (regression: nested empty error array)' {
        $raw = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'SoftwareCatalog.json') -Raw | ConvertFrom-Json
        $errs = Test-WeCatalogData -Data (ConvertTo-WeHashtable $raw)
        @($errs).Count | Should -Be 0
    }
    It 'has unique ids' {
        $ids = $script:Catalog.Applications | ForEach-Object { $_.id.ToLowerInvariant() }
        ($ids | Select-Object -Unique).Count | Should -Be $ids.Count
    }
    It 'resolves category names and aliases' {
        Get-WeCategoryName 'java development' | Should -Be 'Java Development'
        Get-WeCategoryName 'JavaDevelopment'  | Should -Be 'Java Development'
        Get-WeCategoryName 'Development'      | Should -Be 'Languages and Runtimes'
        Get-WeCategoryName 'RemoteAccess'     | Should -Be 'Networking'
        Get-WeCategoryName 'nope'             | Should -BeNullOrEmpty
    }
    It 'finds applications by id and alias, case-insensitively' {
        (Find-WeApp 'notepad++').id | Should -Be 'NotepadPlusPlus'
        (Find-WeApp '7-zip').id     | Should -Be '7Zip'
        (Find-WeApp 'GH').id        | Should -Be 'GitHubCLI'
    }
}

Describe 'FOSS-first selection' {
    It 'excludes non-FOSS applications from category selections by default' {
        $sel = Select-WeApps -Categories @('Browsers')
        @($sel.Apps | ForEach-Object { $_.id }) | Should -Contain 'Firefox'
        @($sel.Apps | ForEach-Object { $_.id }) | Should -Not -Contain 'Chrome'
        @($sel.Excluded | ForEach-Object { $_.id }) | Should -Contain 'Chrome'
    }
    It 'includes a non-FOSS application when it is named explicitly' {
        $sel = Select-WeApps -Apps @('Chrome')
        @($sel.Apps | ForEach-Object { $_.id }) | Should -Be @('Chrome')
    }
    It 'accepts comma-separated values' {
        $sel = Select-WeApps -Apps @('Git,Python')
        @($sel.Apps).Count | Should -Be 2
    }
    It 'rejects unknown applications and categories' {
        { Select-WeApps -Apps @('DoesNotExist') } | Should -Throw
        { Select-WeApps -Categories @('Nope') } | Should -Throw
    }
    It 'rejects suspicious input' {
        { Split-WeListArgument @('a|b') } | Should -Throw
        { Split-WeListArgument @('..\..\x') } | Should -Throw
    }
}

Describe 'Search' {
    It 'finds Java tools' {
        $ids = @(Search-WeApps -Text 'java' | ForEach-Object { $_.id })
        $ids | Should -Contain 'TemurinJDK'
        $ids | Should -Contain 'Maven'
    }
    It 'requires all terms to match' {
        @(Search-WeApps -Text 'password manager').id | Should -Contain 'KeePassXC'
        @(Search-WeApps -Text 'zzzz-no-such-thing').Count | Should -Be 0
    }
}

Describe 'Architecture selection' {
    It 'prefers native x64 then x86 on x64' {
        $script:Sys = New-Sys 'x64' 22631
        (Get-WeArchCandidates -AppDef (Find-WeApp 'Firefox')) | Should -Be @('x64', 'x86')
    }
    It 'falls back to x64 emulation on Windows 11 ARM64' {
        $script:Sys = New-Sys 'ARM64' 26100
        (Get-WeArchCandidates -AppDef (Find-WeApp 'Everything')) | Should -Be @('x64', 'x86')
        (Get-WeArchCandidates -AppDef (Find-WeApp 'Git')) | Should -Be @('ARM64', 'x64', 'x86')
    }
    It 'does not offer x64 on Windows 10 ARM64' {
        $script:Sys = New-Sys 'ARM64' 19045
        (Get-WeArchCandidates -AppDef (Find-WeApp 'Everything')) | Should -Be @('x86')
    }
    It 'reports no build for x86 when the vendor has none' {
        $script:Sys = New-Sys 'x86' 19045
        @(Get-WeArchCandidates -AppDef (Find-WeApp 'VSCodium') | ForEach-Object { $_ }).Count | Should -Be 0
    }
    It 'honours archPreference (VC++ x64 package on ARM64)' {
        $script:Sys = New-Sys 'ARM64' 26100
        (Get-WeArchCandidates -AppDef (Find-WeApp 'VCRedist'))[0] | Should -Be 'x64'
    }
    It 'honours forceArch' {
        $script:Sys = New-Sys 'x64' 22631
        (Get-WeArchCandidates -AppDef (Find-WeApp 'VCRedistX86')) | Should -Be @('x86')
    }
    It 'returns Any for architecture-neutral packages' {
        $script:Sys = New-Sys 'ARM64' 26100
        (Get-WeArchCandidates -AppDef (Find-WeApp 'WinSCP')) | Should -Be @('Any')
    }
}

Describe 'Versions and templates' {
    It 'parses versions' {
        ConvertTo-WeVersion '2.47.1.windows.2' | Should -Be ([version]'2.47.1.2')
        ConvertTo-WeVersion 'v1.34.1' | Should -Be ([version]'1.34.1')
        ConvertTo-WeVersion '' | Should -Be ([version]'0.0')
    }
    It 'formats WinRAR versions' {
        Format-WeVersion '713' 'WinRAR' | Should -Be '7.13'
        Format-WeVersion '1001' 'WinRAR' | Should -Be '10.01'
    }
    It 'expands templates and rejects unknown placeholders' {
        Expand-WeTemplate 'https://x/{tag}/a-{version}.zip' @{ version = '1.2'; tag = 'v1.2' } | Should -Be 'https://x/v1.2/a-1.2.zip'
        { Expand-WeTemplate 'https://x/{nope}' @{} } | Should -Throw
    }
}

Describe 'Checksum file parsing' {
    BeforeAll {
        $h1 = 'a' * 64; $h2 = 'b' * 64; $h5 = 'c' * 128
    }
    It 'reads sha256sum format' {
        Get-WeChecksumFromText -Text "$h1  other.zip`n$h2  helm-v3.16.0-windows-amd64.zip" -FileName 'helm-v3.16.0-windows-amd64.zip' | Should -Be $h2
    }
    It 'reads binary-mode (*) entries' {
        Get-WeChecksumFromText -Text "$h1 *ideaIU-2025.3.exe" -FileName 'ideaIU-2025.3.exe' | Should -Be $h1
    }
    It 'requires an exact path when the name contains a directory' {
        $t = "$h1  partner-repacks/x/win64/en-US/Firefox Setup 1.0.exe`n$h2  win64/en-US/Firefox Setup 1.0.exe"
        Get-WeChecksumFromText -Text $t -FileName 'win64/en-US/Firefox Setup 1.0.exe' | Should -Be $h2
    }
    It 'reads OpenSSL style' {
        Get-WeChecksumFromText -Text "SHA256(Wireshark-4.4.2-x64.exe)=$h1" -FileName 'Wireshark-4.4.2-x64.exe' | Should -Be $h1
    }
    It 'reads grouped Nmap digests' {
        $grouped = (($h2.ToUpperInvariant() -split '(.{8})' | Where-Object { $_ }) -join ' ')
        Get-WeChecksumFromText -Text "nmap-7.95-setup.exe: MD5 = 0000`nSHA256 = $grouped" -FileName 'nmap-7.95-setup.exe' | Should -Be $h2
    }
    It 'reads a single-hash file' {
        Get-WeChecksumFromText -Text "$h1`n" -FileName 'kubectl.exe' | Should -Be $h1
        Get-WeChecksumFromText -Text "$h5 apache-maven-3.9.9-bin.zip" -FileName 'apache-maven-3.9.9-bin.zip' -Algorithm SHA512 | Should -Be $h5
    }
    It 'returns nothing when the file is not listed and the list is ambiguous' {
        Get-WeChecksumFromText -Text "$h1  a.zip`n$h2  b.zip" -FileName 'c.zip' | Should -BeNullOrEmpty
    }
}

Describe 'Security helpers' {
    It 'matches allowed hosts exactly or by sub-domain only' {
        Test-WeHostAllowed 'release-assets.githubusercontent.com' @('*.githubusercontent.com') | Should -BeTrue
        Test-WeHostAllowed 'githubusercontent.com.evil.com' @('*.githubusercontent.com') | Should -BeFalse
        Test-WeHostAllowed 'evil-github.com' @('github.com') | Should -BeFalse
        Test-WeHostAllowed 'GitHub.com' @('github.com') | Should -BeTrue
    }
    It 'produces safe file names' {
        Get-WeSafeFileName '..\..\evil?.exe' | Should -Not -Match '[\\/:\*\?]'
        Get-WeSafeFileName 'Firefox_133.0_x64.exe' | Should -Be 'Firefox_133.0_x64.exe'
        Get-WeSafeFileName 'API Tools' -AllowSpaces | Should -Be 'API Tools'
    }
    It 'blocks paths outside the target folder' {
        $base = [IO.Path]::GetTempPath()
        { Assert-WePathWithin -Path (Join-Path $base '..\x.exe') -Root (Join-Path $base 'we') } | Should -Throw
    }
    It 'parses install selections' {
        (ConvertFrom-WeSelection '1,3,5-7' 9) | Should -Be @(1, 3, 5, 6, 7)
        { ConvertFrom-WeSelection '0' 5 } | Should -Throw
        { ConvertFrom-WeSelection '1;rm' 5 } | Should -Throw
    }
}

Describe 'File header validation' {
    BeforeAll {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ('we-tests-' + [guid]::NewGuid())
        $null = New-Item -ItemType Directory -Path $dir
        $exe = Join-Path $dir 'a.exe'; [IO.File]::WriteAllBytes($exe, [byte[]](0x4D, 0x5A) + (New-Object byte[] 100))
        $msi = Join-Path $dir 'a.msi'; [IO.File]::WriteAllBytes($msi, [byte[]](0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1) + (New-Object byte[] 100))
        $zip = Join-Path $dir 'a.zip'; [IO.File]::WriteAllBytes($zip, [byte[]](0x50, 0x4B, 0x03, 0x04) + (New-Object byte[] 100))
        $html = Join-Path $dir 'b.exe'; [IO.File]::WriteAllText($html, '<!DOCTYPE html><html><body>Not found</body></html>')
    }
    AfterAll { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    It 'accepts real headers' {
        Test-WeFileHeader -Path $exe -Extension 'exe' | Should -BeNullOrEmpty
        Test-WeFileHeader -Path $msi -Extension 'msi' | Should -BeNullOrEmpty
        Test-WeFileHeader -Path $zip -Extension 'zip' | Should -BeNullOrEmpty
    }
    It 'rejects HTML error pages and wrong types' {
        Test-WeFileHeader -Path $html -Extension 'exe' | Should -Match 'HTML'
        Test-WeFileHeader -Path $exe -Extension 'msi' | Should -Match 'MSI'
        Test-WeFileHeader -Path $exe -Extension 'zip' | Should -Match 'ZIP'
    }
}

Describe 'All-in-One plan (-All)' {
    BeforeEach { $IncludeFreeware = $false; $AllowWebInstaller = $false }

    It 'selects only FOSS applications by default and reports the rest as licence-excluded' {
        $script:Sys = New-Sys 'x64' 26100
        $sel  = Select-WeApps
        $plan = New-WeDownloadPlan -Apps $sel.Apps -Excluded $sel.Excluded
        @($plan.Eligible | Where-Object { $_.licenseType -ne 'FOSS' }).Count | Should -Be 0
        $lic = @($plan.Skipped | Where-Object { $_.Status -eq 'ExcludedByLicence' })
        $lic.Count | Should -Be @($script:Catalog.Applications | Where-Object { $_.licenseType -ne 'FOSS' }).Count
        @($lic | ForEach-Object { $_.AppId }) | Should -Contain 'Chrome'
        @($lic | ForEach-Object { $_.AppId }) | Should -Contain 'WinRAR'
        @($lic | ForEach-Object { $_.AppId }) | Should -Contain 'Terraform'
    }
    It 'accounts for every catalogue entry exactly once' {
        $script:Sys = New-Sys 'x64' 26100
        $sel  = Select-WeApps
        $plan = New-WeDownloadPlan -Apps $sel.Apps -Excluded $sel.Excluded
        (@($plan.Eligible).Count + @($plan.Skipped).Count) | Should -Be $script:Catalog.Applications.Count
    }
    It 'skips manual-only entries' {
        $script:Sys = New-Sys 'x64' 26100
        $sel  = Select-WeApps
        $plan = New-WeDownloadPlan -Apps $sel.Apps -Excluded $sel.Excluded
        $manual = @($plan.Skipped | Where-Object { $_.Status -eq 'ManualOnly' } | ForEach-Object { $_.AppId })
        $manual | Should -Contain 'PostgreSQL'
        $manual | Should -Contain 'EclipseIDE'
        @($plan.Eligible | ForEach-Object { $_.id }) | Should -Not -Contain 'PostgreSQL'
    }
    It 'does not substitute a web installer unless -AllowWebInstaller is given' {
        $script:Sys = New-Sys 'x64' 26100
        $plan = New-WeDownloadPlan -Apps @(Find-WeApp 'Rust') -Excluded @()
        $plan.Skipped[0].Status | Should -Be 'WebInstallerOnly'
        $AllowWebInstaller = $true
        $plan = New-WeDownloadPlan -Apps @(Find-WeApp 'Rust') -Excluded @()
        @($plan.Eligible).Count | Should -Be 1
    }
    It 'skips applications without a build for the architecture' {
        $script:Sys = New-Sys 'x86' 19045
        $plan = New-WeDownloadPlan -Apps @((Find-WeApp 'VSCodium'), (Find-WeApp 'Firefox')) -Excluded @()
        @($plan.Skipped | ForEach-Object { $_.Status }) | Should -Be @('Incompatible')
        @($plan.Eligible | ForEach-Object { $_.id }) | Should -Be @('Firefox')
    }
    It 'includes exactly the opt-in licence types with -IncludeFreeware' {
        $script:Sys = New-Sys 'x64' 26100
        $IncludeFreeware = $true
        $sel = Select-WeApps
        @($sel.Excluded).Count | Should -Be 0
        $types = @($sel.Apps | ForEach-Object { $_.licenseType } | Select-Object -Unique)
        foreach ($t in $types) { @('FOSS') + $script:OptInLicenseTypes | Should -Contain $t }
        Get-WeLicencePolicyText | Should -Match 'Freeware, Trial, SourceAvailable, Commercial'
    }
    It 'never reclassifies licence types' {
        (Find-WeApp 'WinRAR').licenseType | Should -Be 'Trial'
        (Find-WeApp 'Terraform').licenseType | Should -Be 'SourceAvailable'
        (Find-WeApp 'DockerDesktop').licenseType | Should -Be 'Commercial'
    }
}

Describe 'Stop-run classification' {
    It 'stops for a full or unwritable destination' {
        Get-WeStopReason ([pscustomobject]@{ Error = 'Download failed: There is not enough space on the disk.' }) | Should -Be 'Destination'
        Get-WeStopReason ([pscustomobject]@{ Error = "Unexpected error: Access to the path 'D:\x' is denied." }) | Should -Be 'Destination'
    }
    It 'treats connectivity errors as network failures' {
        Get-WeStopReason ([pscustomobject]@{ Error = 'Download failed: Network error contacting github.com: No such host is known.' }) | Should -Be 'Network'
        Get-WeStopReason ([pscustomobject]@{ Error = 'Download failed: Download stalled (no data for 60 seconds).' }) | Should -Be 'Network'
    }
    It 'does not stop the run for an application-specific failure' {
        Get-WeStopReason ([pscustomobject]@{ Error = 'Validation failed: Checksum mismatch: expected a, got b.' }) | Should -BeNullOrEmpty
        Get-WeStopReason ([pscustomobject]@{ Error = 'Download failed: HTTP 404 Not Found from example.org' }) | Should -BeNullOrEmpty
    }
}

Describe 'GitHub token property' {
    BeforeEach {
        $script:SavedEnvToken = $env:GITHUB_TOKEN
        $env:GITHUB_TOKEN = $null
        $script:SavedAppData = $env:APPDATA
        $script:TmpDir = Join-Path ([IO.Path]::GetTempPath()) ('we-props-' + [guid]::NewGuid())
        $null = New-Item -ItemType Directory -Path $script:TmpDir
        $env:APPDATA = $script:TmpDir
        $script:SavedRoot = $script:ScriptRoot
        $script:ScriptRoot = $script:TmpDir
        $script:GitHubAuth = $null
    }
    AfterEach {
        $env:GITHUB_TOKEN = $script:SavedEnvToken
        $env:APPDATA = $script:SavedAppData
        $script:ScriptRoot = $script:SavedRoot
        $script:GitHubAuth = $null
        Remove-Item -LiteralPath $script:TmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    It 'parses key=value lines and ignores comments' {
        $p = Join-Path $script:TmpDir 'a.properties'
        Set-Content -LiteralPath $p -Value @('# comment', '', 'GITHUB_TOKEN = "github_pat_abcdefghijklmnopqrstuvwxyz"', 'bad line') -Encoding UTF8
        $props = Read-WeProperties -Path $p
        $props['GITHUB_TOKEN'] | Should -Be 'github_pat_abcdefghijklmnopqrstuvwxyz'
        $props.Count | Should -Be 1
    }
    It 'recognises token formats' {
        Test-WeGitHubTokenFormat 'github_pat_abcdefghijklmnopqrstuvwxyz' | Should -BeTrue
        Test-WeGitHubTokenFormat 'ghp_abcdefghijklmnopqrstuvwxyz0123' | Should -BeTrue
        Test-WeGitHubTokenFormat '<your token>' | Should -BeFalse
        Test-WeGitHubTokenFormat '' | Should -BeFalse
    }
    It 'reads the token from the properties file next to the script' {
        Set-Content -LiteralPath (Join-Path $script:TmpDir 'WindowsEssentials.properties') -Value 'GITHUB_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123' -Encoding UTF8
        $a = Resolve-WeGitHubAuth
        $a.Token | Should -Be 'ghp_abcdefghijklmnopqrstuvwxyz0123'
    }
    It 'prefers the environment variable' {
        Set-Content -LiteralPath (Join-Path $script:TmpDir 'WindowsEssentials.properties') -Value 'GITHUB_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123' -Encoding UTF8
        $env:GITHUB_TOKEN = 'github_pat_fromenvironmentvariable01'
        (Resolve-WeGitHubAuth).Source | Should -Be 'GITHUB_TOKEN environment variable'
    }
    It 'round-trips an encrypted token (Windows only)' -Skip:(-not (Test-WeIsWindows)) {
        $secure = ConvertTo-SecureString 'github_pat_encryptedtokenvalue0001' -AsPlainText -Force
        $dir = Join-Path $script:TmpDir 'WindowsEssentials'
        $null = New-Item -ItemType Directory -Path $dir -Force
        Set-Content -LiteralPath (Join-Path $dir 'WindowsEssentials.properties') -Value ('GITHUB_TOKEN_PROTECTED=' + (Protect-WeSecret $secure)) -Encoding UTF8
        (Resolve-WeGitHubAuth).Token | Should -Be 'github_pat_encryptedtokenvalue0001'
    }
    It 'returns no token when none is configured' {
        (Resolve-WeGitHubAuth).Token | Should -BeNullOrEmpty
    }
}

Describe 'Progress events for the browser UI' {
    BeforeEach { $script:EventFile = Join-Path ([IO.Path]::GetTempPath()) ('we-ev-' + [guid]::NewGuid() + '.jsonl') }
    AfterEach  { Remove-Item -LiteralPath $script:EventFile -Force -ErrorAction SilentlyContinue; $script:EventFile = $null }
    It 'writes one JSON object per line' {
        Write-WeEvent 'app-start' ([ordered]@{ id = 'Firefox'; index = 1; count = 2 })
        Write-WeEvent 'end' ([ordered]@{ exitCode = 0 })
        $lines = @(Get-Content -LiteralPath $script:EventFile)
        $lines.Count | Should -Be 2
        $e = $lines[0] | ConvertFrom-Json
        $e.type | Should -Be 'app-start'
        $e.id | Should -Be 'Firefox'
    }
    It 'does nothing without a progress file' {
        $f = $script:EventFile; $script:EventFile = $null
        Write-WeEvent 'end' ([ordered]@{ exitCode = 0 })
        Test-Path -LiteralPath $f | Should -BeFalse
    }
    It 'keeps only the record fields the UI needs' {
        $rec = [pscustomobject]@{ AppId = 'Git'; Status = 'Downloaded'; Version = '2.50.0'; Sha256 = 'abc'; RunId = 'x' }
        $o = ConvertTo-WeEventRecord $rec
        $o.Keys | Should -Contain 'AppId'
        $o.Keys | Should -Not -Contain 'Sha256'
        $o['Version'] | Should -Be '2.50.0'
    }
}

Describe 'Download-only guarantee (static)' {
    It 'starts processes only inside the opt-in installer function' {
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptFile, [ref]$tokens, [ref]$errs)
        $errs.Count | Should -Be 0
        $risky = $ast.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and
            @('Start-Process', 'Invoke-Item', 'Invoke-Expression', 'iex', 'saps', 'start', 'ii') -contains $n.GetCommandName()
        }, $true)
        foreach ($c in $risky) {
            $fn = $c.Parent
            while ($fn -and $fn -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = $fn.Parent }
            $fn.Name | Should -Be 'Invoke-WeInstallItem'
        }
        # The install function is reachable only from the explicit installation menu
        # (-Install) and from the browser UI's confirmed single install (-InstallApp).
        $calls = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-WeInstallItem' }, $true)
        foreach ($c in $calls) {
            $fn = $c.Parent
            while ($fn -and $fn -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = $fn.Parent }
            @('Start-WeInstallMenu', 'Invoke-WeInstallFromUi') | Should -Contain $fn.Name
        }
        $ui = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-WeInstallFromUi' }, $true)
        foreach ($c in $ui) {
            $fn = $c.Parent
            while ($fn -and $fn -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = $fn.Parent }
            $fn.Name | Should -Be 'Invoke-WeMain'
        }
    }

    It 'the browser UI server never starts installers itself' {
        $uiFile = Join-Path (Split-Path -Parent $script:ScriptFile) 'WindowsEssentialsUI.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($uiFile, [ref]$tokens, [ref]$errs)
        $errs.Count | Should -Be 0
        $calls = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and
            @('Invoke-WeInstallItem', 'Invoke-WeInstallFromUi', 'Invoke-Item', 'Invoke-Expression', 'iex') -contains $n.GetCommandName() }, $true)
        @($calls).Count | Should -Be 0
        # Start-Process is used only to open the browser and Explorer.
        $sp = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Start-Process' }, $true)
        foreach ($c in $sp) { $c.Extent.Text | Should -Match 'explorer\.exe|Start-Process \$url' }
    }
}

Describe 'Command-line validation (no network)' {
    It 'rejects <CliArgs>' -TestCases @(
        @{ CliArgs = @('-All', '-App', 'Firefox') },
        @{ CliArgs = @('-All', '-Category', 'Browsers') },
        @{ CliArgs = @('-All', '-Install') },
        @{ CliArgs = @('-All', '-List') },
        @{ CliArgs = @('-App', 'DoesNotExist') },
        @{ CliArgs = @('-InstallApp', 'Firefox', '-All') },
        @{ CliArgs = @('-InstallSilent') },
        @{ CliArgs = @('-SkipNonSilent') },
        @{ CliArgs = @('-InstallApp', 'Firefox,DoesNotExist') },
        @{ CliArgs = @('-App', 'Firefox', '-ProgressFile', 'relative.jsonl') }
    ) {
        & $script:PsExe -NoProfile -ExecutionPolicy Bypass -File $script:ScriptFile @CliArgs *> $null
        $LASTEXITCODE | Should -Be 2
    }
    It 'shows help for -Help' {
        $out = & $script:PsExe -NoProfile -ExecutionPolicy Bypass -File $script:ScriptFile -Help 6>&1 | Out-String
        $out | Should -Match '-All'
        $LASTEXITCODE | Should -Be 0
    }
}
