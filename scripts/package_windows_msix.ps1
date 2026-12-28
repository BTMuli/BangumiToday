[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$OutputName,

    [Parameter(Mandatory = $true)]
    [string]$CertificatePath,

    [Parameter(Mandatory = $true)]
    [string]$CertificatePassword,

    [string]$Version
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$projectRoot = Split-Path -Parent $PSScriptRoot
$bundlePath = Join-Path $projectRoot 'build/windows/x64/runner/Release'
if (-not (Test-Path -LiteralPath $bundlePath -PathType Container)) {
    throw "Windows release bundle not found: $bundlePath"
}

$installerDataDir = 'Msix.AppInstaller.Data'
$installerFile = 'MSIXAppInstallerData.xml'
$installerSource = Join-Path $projectRoot "windows/packaging/msix/$installerDataDir/$installerFile"
$installerDataPath = Join-Path $bundlePath $installerDataDir
$stagedInstaller = Join-Path $installerDataPath $installerFile
$stagedInstallerLogo = Join-Path $installerDataPath 'InstallerLogo.png'
$logoSource = Join-Path $projectRoot 'assets/images/logo.png'
$msixArguments = @(
    'run', 'msix:create', '--build-windows', 'false',
    '--output-name', $OutputName,
    '--certificate-path', $CertificatePath,
    '--certificate-password', $CertificatePassword
)
if ($Version) {
    $msixArguments += @('--version', $Version)
}

function New-InstallerLogo {
    param([string]$Source, [string]$Destination)

    Add-Type -AssemblyName System.Drawing
    # The installer uses a dedicated 300 px image: 36 px (12%) on each edge.
    $size = 300
    $inset = 36
    $contentSize = $size - 2 * $inset
    $sourceImage = [Drawing.Image]::FromFile($Source)
    try {
        $image = [Drawing.Bitmap]::new($size, $size, [Drawing.Imaging.PixelFormat]::Format32bppArgb)
        try {
            $graphics = [Drawing.Graphics]::FromImage($image)
            try {
                $graphics.Clear([Drawing.Color]::Transparent)
                $graphics.InterpolationMode = [Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                $graphics.PixelOffsetMode = [Drawing.Drawing2D.PixelOffsetMode]::HighQuality
                $graphics.DrawImage($sourceImage, [Drawing.Rectangle]::new($inset, $inset, $contentSize, $contentSize))
            }
            finally {
                $graphics.Dispose()
            }
            $image.Save($Destination, [Drawing.Imaging.ImageFormat]::Png)
        }
        finally {
            $image.Dispose()
        }
    }
    finally {
        $sourceImage.Dispose()
    }
}

Push-Location $projectRoot
try {
    New-Item -ItemType Directory -Path $installerDataPath -Force | Out-Null
    Copy-Item -LiteralPath $installerSource -Destination $stagedInstaller -Force
    New-InstallerLogo -Source $logoSource -Destination $stagedInstallerLogo
    & dart @msixArguments
    if ($LASTEXITCODE -ne 0) {
        throw "MSIX packaging failed with exit code $LASTEXITCODE."
    }
}
finally {
    Pop-Location
    if (Test-Path -LiteralPath $stagedInstallerLogo -PathType Leaf) {
        Remove-Item -LiteralPath $stagedInstallerLogo -Force
    }
    if (Test-Path -LiteralPath $stagedInstaller -PathType Leaf) {
        Remove-Item -LiteralPath $stagedInstaller -Force
    }
    if ((Test-Path -LiteralPath $installerDataPath -PathType Container) -and
        -not (Get-ChildItem -LiteralPath $installerDataPath -Force)) {
        [IO.Directory]::Delete($installerDataPath)
    }
}
