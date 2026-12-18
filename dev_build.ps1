<#
.SYNOPSIS
Build, verify and install a local Release package on Windows or Apple Silicon macOS.
.PARAMETER EngineRuntimePath
Reuse a complete bt_download runtime for the host platform.
.PARAMETER SkipInstall
Create the MSIX or DMG without installing it or registering a firewall rule.
.PARAMETER SkipFirewallRule
Skip the Windows download engine firewall rule.
.PARAMETER SelectVersion
On Windows, choose the next MSIX version interactively when the installed
version matches .env. By default only the revision is incremented.
#>
[CmdletBinding()]
param(
    [string]$EngineRuntimePath,

    [switch]$SkipInstall,

    [switch]$SkipFirewallRule,

    [switch]$SelectVersion
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-DotEnvValue {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    $line = Get-Content -LiteralPath $Path | Where-Object {
        $_ -match "^\s*$([regex]::Escape($Name))\s*="
    } | Select-Object -Last 1
    if (-not $line) {
        throw "Missing $Name in $Path"
    }

    $value = ($line -replace "^\s*$([regex]::Escape($Name))\s*=", '').Trim()
    if ($value.Length -ge 2 -and
        (($value.StartsWith('"') -and $value.EndsWith('"')) -or
         ($value.StartsWith("'") -and $value.EndsWith("'")))) {
        $value = $value.Substring(1, $value.Length - 2)
    }
    if (-not $value) {
        throw "$Name in $Path must not be empty"
    }
    return $value
}

function Get-DartDefineValue {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    try {
        $config = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
        $value = $config.$Name
    }
    catch {
        throw "Unable to read $Name from ${Path}: $($_.Exception.Message)"
    }
    if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value)) {
        throw "$Name in $Path must not be empty"
    }
    return [string]$value
}

function ConvertTo-MsixVersion {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    if ($Value -notmatch '^\d+\.\d+\.\d+\.\d+$') {
        throw "Invalid MSIX version '$Value'. Expected x.x.x.x."
    }
    return [version]$Value
}

function Set-DotEnvValue {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    $content = [IO.File]::ReadAllText($Path)
    $pattern = "(?m)^[ \t]*$([regex]::Escape($Name))[ \t]*=[^\r\n]*"
    if (-not [regex]::IsMatch($content, $pattern)) {
        throw "Missing $Name in $Path"
    }
    $updated = [regex]::Replace($content, $pattern, "$Name=$Value")
    [IO.File]::WriteAllText(
        $Path,
        $updated,
        [Text.UTF8Encoding]::new($false)
    )
}

function Select-MsixVersionIncrement {
    param(
        [Parameter(Mandatory = $true)]
        [version]$CurrentVersion
    )

    $options = @(
        [version]::new(
            $CurrentVersion.Major,
            $CurrentVersion.Minor,
            $CurrentVersion.Build,
            $CurrentVersion.Revision + 1
        ),
        [version]::new(
            $CurrentVersion.Major,
            $CurrentVersion.Minor,
            $CurrentVersion.Build + 1,
            0
        ),
        [version]::new(
            $CurrentVersion.Major,
            $CurrentVersion.Minor + 1,
            0,
            0
        ),
        [version]::new($CurrentVersion.Major + 1, 0, 0, 0)
    )

    Write-Host "Installed version is already $CurrentVersion."
    Write-Host 'Select the next MSIX version (Up/Down, Enter to confirm, Esc to cancel):'

    $selectedIndex = 0
    $escape = [char]0x1B
    $cursorUp = "${escape}[$($options.Count)A"
    $clearLine = "${escape}[2K`r"
    $hasRendered = $false
    while ($true) {
        if ($hasRendered) {
            Write-Host -NoNewline $cursorUp
        }
        for ($index = 0; $index -lt $options.Count; $index++) {
            $prefix = if ($index -eq $selectedIndex) {
                [char]0x25CF
            } else {
                [char]0x25CB
            }
            $line = " $prefix $($options[$index])"
            Write-Host "$clearLine$line"
        }
        $hasRendered = $true

        $key = [Console]::ReadKey($true)
        switch ($key.Key) {
            'UpArrow' {
                $selectedIndex = ($selectedIndex - 1 + $options.Count) % `
                    $options.Count
            }
            'DownArrow' {
                $selectedIndex = ($selectedIndex + 1) % $options.Count
            }
            'Enter' {
                return $options[$selectedIndex]
            }
            'Escape' {
                return $null
            }
        }
    }
}

function Invoke-NativeCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $true)]
        [string]$Description
    )

    Write-Host $Description
    & $FilePath @Arguments | Out-Host
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        throw "$Description failed with exit code $exitCode"
    }
}

function Get-VisualStudioPath {
    $vsWherePath = Join-Path ${env:ProgramFiles(x86)} `
        'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $vsWherePath -PathType Leaf)) {
        throw 'Visual Studio Installer (vswhere.exe) was not found.'
    }

    $installationPath = & $vsWherePath -latest -products * `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
        -property installationPath
    if ($LASTEXITCODE -ne 0 -or -not $installationPath) {
        throw 'Visual Studio with Desktop development with C++ was not found.'
    }
    return $installationPath.Trim()
}

function Initialize-MsvcEnvironment {
    param(
        [Parameter(Mandatory = $true)]
        [string]$VisualStudioPath
    )

    if (Get-Command cl.exe -ErrorAction SilentlyContinue) {
        return
    }

    $vcVarsPath = Join-Path $VisualStudioPath `
        'VC\Auxiliary\Build\vcvars64.bat'
    if (-not (Test-Path -LiteralPath $vcVarsPath -PathType Leaf)) {
        throw "MSVC environment script was not found: $vcVarsPath"
    }

    $commandLine = "call `"$vcVarsPath`" >nul && set"
    $environmentLines = & "$env:SystemRoot\System32\cmd.exe" `
        /d /s /c $commandLine
    if ($LASTEXITCODE -ne 0) {
        throw 'Failed to initialize the MSVC x64 environment.'
    }
    foreach ($line in $environmentLines) {
        if ($line -match '^([^=]+)=(.*)$') {
            Set-Item -Path "Env:$($matches[1])" -Value $matches[2]
        }
    }
}

function Resolve-BuildTool {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $true)]
        [string]$VisualStudioPath
    )

    $command = Get-Command "$Name.exe" -ErrorAction SilentlyContinue
    if ($command) {
        return $command.Source
    }

    $candidate = Join-Path $VisualStudioPath `
        "Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\$Name.exe"
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        return $candidate
    }
    throw "$Name.exe was not found on PATH or in Visual Studio."
}

function Resolve-VcpkgRoot {
    param(
        [Parameter(Mandatory = $true)]
        [string]$VisualStudioPath
    )

    $candidates = @(
        $env:VCPKG_ROOT,
        $env:VCPKG_INSTALLATION_ROOT,
        (Join-Path $VisualStudioPath 'VC\vcpkg')
    ) | Where-Object { $_ }

    foreach ($candidate in $candidates) {
        $toolchainPath = Join-Path $candidate `
            'scripts\buildsystems\vcpkg.cmake'
        if (Test-Path -LiteralPath $toolchainPath -PathType Leaf) {
            return (Resolve-Path -LiteralPath $candidate).Path
        }
    }
    throw 'vcpkg was not found. Set VCPKG_ROOT to a complete vcpkg installation.'
}

function Build-DownloadEngine {
    param(
        [Parameter(Mandatory = $true)]
        [string]$EngineSourcePath,

        [Parameter(Mandatory = $true)]
        [string]$CMakePath
    )

    Push-Location $EngineSourcePath
    try {
        Invoke-NativeCommand -FilePath $CMakePath `
            -Arguments @('--preset', 'windows-x64-release') `
            -Description 'Configuring bt_download...'
        Invoke-NativeCommand -FilePath $CMakePath `
            -Arguments @('--build', '--preset', 'windows-x64-release') `
            -Description 'Building bt_download...'
        Invoke-NativeCommand -FilePath $CMakePath `
            -Arguments @('--install', 'out/build/windows-x64-release') `
            -Description 'Installing the bt_download runtime...'
    }
    finally {
        Pop-Location
    }

    return (Resolve-Path -LiteralPath (Join-Path $EngineSourcePath `
        'out\install\windows-x64-release')).Path
}

function Register-FirewallRule {
    param(
        [Parameter(Mandatory = $true)]
        [string]$EngineExecutablePath
    )

    $ruleName = 'BangumiToday bt_download engine'
    if (-not (Test-Path -LiteralPath $EngineExecutablePath -PathType Leaf)) {
        throw "Engine executable was not found: $EngineExecutablePath"
    }

    $quotedPath = "'" + $EngineExecutablePath.Replace("'", "''") + "'"
    $rule = Get-NetFirewallRule -DisplayName $ruleName `
        -ErrorAction SilentlyContinue
    if ($null -ne $rule) {
        $program = (Get-NetFirewallApplicationFilter `
            -AssociatedNetFirewallRule $rule |
            Select-Object -First 1).Program
        if ($program -eq $EngineExecutablePath) {
            Write-Output "Firewall rule '$ruleName' already matches '$EngineExecutablePath'."
            return
        }
        Write-Output "Firewall rule '$ruleName' points to '$program'; re-registering for '$EngineExecutablePath'."
    }
    else {
        Write-Output "Registering firewall rule '$ruleName' for '$EngineExecutablePath'..."
    }

    $script = @"
`$ErrorActionPreference = 'Stop'
Get-NetFirewallRule -DisplayName '$ruleName' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
New-NetFirewallRule -DisplayName '$ruleName' -Direction Inbound -Action Allow -Program $quotedPath -Profile Any | Out-Null
Write-Output 'OK'
"@

    $isElevated = ([Security.Principal.WindowsPrincipal] `
        [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)

    if ($isElevated) {
        try {
            & ([scriptblock]::Create($script))
        }
        catch {
            Write-Warning "Firewall rule registration failed: $_"
            return
        }
    }
    else {
        $encoded = [Convert]::ToBase64String(
            [Text.Encoding]::Unicode.GetBytes($script))
        try {
            Start-Process -FilePath 'powershell.exe' -Verb RunAs `
                -WindowStyle Hidden -Wait `
                -ArgumentList @('-NoProfile', '-NonInteractive', `
                    '-EncodedCommand', $encoded)
        }
        catch {
            Write-Warning "Firewall rule registration was cancelled or failed: $_"
            return
        }
    }

    $registeredRule = Get-NetFirewallRule -DisplayName $ruleName `
        -ErrorAction SilentlyContinue
    $registeredProgram = if ($null -ne $registeredRule) {
        (Get-NetFirewallApplicationFilter `
            -AssociatedNetFirewallRule $registeredRule |
            Select-Object -First 1).Program
    }
    if ($registeredProgram -eq $EngineExecutablePath) {
        Write-Output "Verified firewall rule '$ruleName' for '$EngineExecutablePath'."
    }
    else {
        Write-Warning "Firewall rule '$ruleName' could not be verified for '$EngineExecutablePath'."
    }
}

$projectRoot = $PSScriptRoot
$envPath = Join-Path $projectRoot '.env'
$dartInputPath = Join-Path $projectRoot '.dart-define.json'

# Windows PowerShell 5.1 does not define the PowerShell Core platform flags.
if ($PSVersionTable.PSEdition -ne 'Desktop' -and -not $IsWindows) {
    if (-not $IsMacOS) {
        throw 'Local builds require Windows or Apple Silicon macOS.'
    }
    $buildArguments = @((Join-Path $projectRoot 'scripts/build_macos.sh'), '--release')
    if ($EngineRuntimePath) {
        $buildArguments += @('--runtime-dir', $EngineRuntimePath)
    }
    if (-not $SkipInstall) {
        $buildArguments += '--install'
    }
    Invoke-NativeCommand -FilePath '/bin/bash' -Arguments $buildArguments `
        -Description 'Building BangumiToday for macOS...'
    return
}

$engineSourcePath = Join-Path $projectRoot 'repos\bt_download'
$bundlePath = Join-Path $projectRoot 'build\windows\x64\runner\Release'
$verifyScriptPath = Join-Path $projectRoot `
    'scripts\verify_windows_bundle.ps1'
$dartDefinePath = Join-Path $projectRoot 'build_config.json'
$certificatePath = Join-Path $projectRoot 'BTMuli.pfx'

if (-not (Test-Path -LiteralPath $envPath -PathType Leaf)) {
    throw ".env does not exist: $envPath"
}
if (-not (Test-Path -LiteralPath $certificatePath -PathType Leaf)) {
    throw "MSIX certificate does not exist: $certificatePath"
}

$signPassword = Get-DotEnvValue -Path $envPath -Name 'SIGN_SECRET'
$bangumiAppId = if (Test-Path -LiteralPath $dartInputPath -PathType Leaf) {
    Get-DartDefineValue -Path $dartInputPath -Name 'BANGUMI_APP_ID'
} else {
    Get-DotEnvValue -Path $envPath -Name 'BANGUMI_APP_ID'
}
$bangumiAppSecret = if (Test-Path -LiteralPath $dartInputPath -PathType Leaf) {
    Get-DartDefineValue -Path $dartInputPath -Name 'BANGUMI_APP_SECRET'
} else {
    Get-DotEnvValue -Path $envPath -Name 'BANGUMI_APP_SECRET'
}
$version = ConvertTo-MsixVersion (Get-DotEnvValue `
    -Path $envPath -Name 'MSIX_VERSION')

$package = Get-AppxPackage -Name 'BangumiToday'
$installedVersion = if ($package) {
    [version]$package.Version
} else {
    [version]'0.0.0.0'
}

# First check: MSIX_VERSION in .env must not be lower than the installed version
if ($version -lt $installedVersion) {
    Write-Output (
        "MSIX_VERSION $version is lower than the installed version $installedVersion. " +
        'Update MSIX_VERSION in .env before building.'
    )
    exit 1
}

if ($version -eq $installedVersion) {
    $selectedVersion = if ($SelectVersion) {
        Select-MsixVersionIncrement -CurrentVersion $version
    }
    elseif ($version.Revision -ge 65535) {
        throw 'MSIX revision is at its limit. Increase MSIX_VERSION in .env.'
    }
    else {
        [version]::new($version.Major, $version.Minor, $version.Build, $version.Revision + 1)
    }
    if ($null -eq $selectedVersion) {
        Write-Output 'Build cancelled.'
        return
    }

    $version = $selectedVersion
    Set-DotEnvValue -Path $envPath -Name 'MSIX_VERSION' `
        -Value $version.ToString()
    Write-Output "Updated MSIX_VERSION to $version."
}

if ($version -lt $installedVersion) {
    throw "Installed version $installedVersion is newer than build version $version."
}

$msixOutputName = "BangumiToday_dev_$version"
$msixPath = Join-Path $projectRoot "$msixOutputName.msix"

Push-Location $projectRoot
try {
    $dartDefines = [ordered]@{
        BANGUMI_APP_ID = $bangumiAppId
        BANGUMI_APP_SECRET = $bangumiAppSecret
    } | ConvertTo-Json
    [IO.File]::WriteAllText(
        $dartDefinePath,
        $dartDefines,
        [Text.UTF8Encoding]::new($false)
    )

    if ($EngineRuntimePath) {
        $resolvedEngineRuntimePath = (Resolve-Path `
            -LiteralPath $EngineRuntimePath).Path
        Write-Output `
            "Using the existing bt_download runtime: $resolvedEngineRuntimePath"
    }
    else {
        if (-not (Test-Path -LiteralPath `
                (Join-Path $engineSourcePath 'CMakeLists.txt') -PathType Leaf)) {
            throw "bt_download submodule is missing. Run: git submodule update --init --recursive"
        }

        $visualStudioPath = Get-VisualStudioPath
        Initialize-MsvcEnvironment -VisualStudioPath $visualStudioPath
        $cmakePath = Resolve-BuildTool -Name 'cmake' `
            -VisualStudioPath $visualStudioPath
        $env:VCPKG_ROOT = Resolve-VcpkgRoot `
            -VisualStudioPath $visualStudioPath

        $resolvedEngineRuntimePath = Build-DownloadEngine `
            -EngineSourcePath $engineSourcePath `
            -CMakePath $cmakePath
    }

    $env:BT_DOWNLOAD_RUNTIME_DIR = $resolvedEngineRuntimePath
    & (Join-Path $PSScriptRoot 'scripts/prepare_playback_inference.ps1')
    $flutterPath = (Get-Command flutter -ErrorAction Stop).Source
    Invoke-NativeCommand -FilePath $flutterPath `
        -Arguments @(
            'build',
            'windows',
            '--release',
            "--dart-define-from-file=$dartDefinePath"
        ) `
        -Description "Building BangumiToday $version with bt_download..."

    & $verifyScriptPath -BundlePath $bundlePath `
        -EngineRuntimePath $resolvedEngineRuntimePath

    Write-Host "Creating BangumiToday MSIX $version..."
    & (Join-Path $projectRoot 'scripts/package_windows_msix.ps1') `
        -OutputName $msixOutputName -Version $version `
        -CertificatePath $certificatePath -CertificatePassword $signPassword

    if (-not (Test-Path -LiteralPath $msixPath -PathType Leaf)) {
        throw "MSIX output was not created: $msixPath"
    }
    Write-Output "Created MSIX: $msixPath"

    if ($SkipInstall) {
        return
    }

    Write-Output "Installing BangumiToday $version..."
    Add-AppxPackage -Path $msixPath
    $installedPackage = Get-AppxPackage -Name 'BangumiToday'
    if (-not $installedPackage -or [version]$installedPackage.Version -ne $version) {
        throw "Could not verify installation of BangumiToday $version."
    }
    Write-Output "Installed BangumiToday $version."

    if (-not $SkipFirewallRule) {
        $installedEnginePath = Join-Path `
            $installedPackage.InstallLocation 'bt_download\bt_download.exe'
        Register-FirewallRule -EngineExecutablePath $installedEnginePath
    }
}
finally {
    if (Test-Path -LiteralPath $dartDefinePath -PathType Leaf) {
        Remove-Item -LiteralPath $dartDefinePath -Force
    }
    Pop-Location
}
