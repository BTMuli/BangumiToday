[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$BundlePath,

    [string]$EngineRuntimePath
)

$ErrorActionPreference = 'Stop'

function Resolve-ExistingDirectory {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Description
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "$Description does not exist: $Path"
    }

    return (Resolve-Path -LiteralPath $Path).Path.TrimEnd('\', '/')
}

function Get-RelativeFileMap {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Root
    )

    $result = @{}
    foreach ($file in Get-ChildItem -LiteralPath $Root -Recurse -File) {
        $relativePath = $file.FullName.Substring($Root.Length).TrimStart('\', '/')
        $result[$relativePath.Replace('\', '/')] = $file.FullName
    }
    return $result
}

$bundleRoot = Resolve-ExistingDirectory -Path $BundlePath -Description 'Windows bundle'
if (-not (Test-Path -LiteralPath (Join-Path $bundleRoot 'bangumi_today.exe') -PathType Leaf)) {
    throw "BangumiToday executable is missing from the Windows bundle: $bundleRoot"
}

if (-not (Test-Path -LiteralPath (Join-Path $bundleRoot 'bt_lan/bt_lan.exe') -PathType Leaf)) {
    throw "Bundled bt_lan service is missing from: $bundleRoot"
}

$engineRoot = Join-Path $bundleRoot 'bt_download'
$engineRoot = Resolve-ExistingDirectory -Path $engineRoot -Description 'Bundled bt_download runtime'

$requiredFiles = @(
    'bt_download.exe',
    'torrent-rasterbar.dll',
    'libcurl.dll',
    'z.dll',
    'libcrypto-3-x64.dll',
    'libssl-3-x64.dll',
    'msvcp140.dll',
    'vcruntime140.dll',
    'sbom.spdx.json',
    'THIRD_PARTY_NOTICES.txt',
    'licenses/boost.txt',
    'licenses/curl.txt',
    'licenses/libtorrent.txt',
    'licenses/nlohmann-json.txt',
    'licenses/openssl.txt',
    'licenses/zlib.txt'
)

$missingFiles = @(
    foreach ($relativePath in $requiredFiles) {
        $candidate = Join-Path $engineRoot $relativePath
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            $relativePath
        }
    }
)
if ($missingFiles.Count -gt 0) {
    throw "Bundled bt_download runtime is incomplete. Missing: $($missingFiles -join ', ')"
}

$sbomPath = Join-Path $engineRoot 'sbom.spdx.json'
$sbom = Get-Content -LiteralPath $sbomPath -Raw | ConvertFrom-Json
if ($sbom.spdxVersion -ne 'SPDX-2.3') {
    throw "Unexpected bt_download SBOM version: $($sbom.spdxVersion)"
}

$sbomPackages = @($sbom.packages | ForEach-Object { $_.name })
foreach ($packageName in @('curl', 'zlib')) {
    if ($packageName -notin $sbomPackages) {
        throw "Bundled bt_download SBOM is missing package: $packageName"
    }
}
$sbomFiles = @($sbom.files | ForEach-Object { $_.fileName })
foreach ($fileName in @('./libcurl.dll', './z.dll')) {
    if ($fileName -notin $sbomFiles) {
        throw "Bundled bt_download SBOM is missing file metadata: $fileName"
    }
}

if ($EngineRuntimePath) {
    $sourceRoot = Resolve-ExistingDirectory -Path $EngineRuntimePath -Description 'Source bt_download runtime'
    $sourceFiles = Get-RelativeFileMap -Root $sourceRoot
    $bundledFiles = Get-RelativeFileMap -Root $engineRoot

    $sourceOnly = @($sourceFiles.Keys | Where-Object { -not $bundledFiles.ContainsKey($_) } | Sort-Object)
    $bundleOnly = @($bundledFiles.Keys | Where-Object { -not $sourceFiles.ContainsKey($_) } | Sort-Object)
    if ($sourceOnly.Count -gt 0 -or $bundleOnly.Count -gt 0) {
        $details = @()
        if ($sourceOnly.Count -gt 0) {
            $details += "missing from bundle: $($sourceOnly -join ', ')"
        }
        if ($bundleOnly.Count -gt 0) {
            $details += "unexpected in bundle: $($bundleOnly -join ', ')"
        }
        throw "Bundled bt_download file set differs from the source runtime ($($details -join '; '))"
    }

    $hashMismatches = @(
        foreach ($relativePath in $sourceFiles.Keys) {
            $sourceHash = (Get-FileHash -LiteralPath $sourceFiles[$relativePath] -Algorithm SHA256).Hash
            $bundleHash = (Get-FileHash -LiteralPath $bundledFiles[$relativePath] -Algorithm SHA256).Hash
            if ($sourceHash -ne $bundleHash) {
                $relativePath
            }
        }
    )
    if ($hashMismatches.Count -gt 0) {
        throw "Bundled bt_download files failed SHA-256 comparison: $($hashMismatches -join ', ')"
    }
}

$fileCount = (Get-ChildItem -LiteralPath $engineRoot -Recurse -File).Count
Write-Output "Verified bt_download runtime in '$engineRoot' ($fileCount files, SPDX-2.3 SBOM)."

$inferenceRoot = Join-Path $bundleRoot 'playback_inference'
& (Join-Path $PSScriptRoot 'verify_playback_inference_prerequisites.ps1') -RuntimeDirectory $inferenceRoot
Import-Module (Join-Path $PSScriptRoot 'playback_inference_assets.psm1') -Force
$inferenceLock = Get-PlaybackInferenceLock
foreach ($file in $inferenceLock.files | Where-Object { $_.PSObject.Properties['provider'] -and $_.provider -eq 'vcredist' }) {
    Assert-InferenceFile -Path (Join-Path $bundleRoot $file.source) -Bytes $file.bytes -Sha256 $file.sha256
}
foreach ($binary in @('aji.dll', 'libmpv-2.dll')) {
    $imports = @(Get-InferencePeImports -Path (Join-Path $bundleRoot $binary))
    if ($imports.Count -eq 0) { throw "Bundled playback binary has no imports: $binary" }
}
$configuration = Get-Content -LiteralPath (Join-Path $bundleRoot 'animejanai.conf') -Encoding UTF8
$trtLockPath = Join-Path $PSScriptRoot '../windows/playback/inference/trt-components.lock.json'
$bundledTrtLock = Join-Path $bundleRoot 'tensorrt-components.json'
if ((Get-FileHash -LiteralPath $trtLockPath -Algorithm SHA256).Hash -ne
    (Get-FileHash -LiteralPath $bundledTrtLock -Algorithm SHA256).Hash) {
    throw 'Bundled TensorRT component manifest does not match the pinned lock'
}
if (@($configuration | Where-Object { $_ -match '^\s*backend\s*=' }).Count -ne 1) {
    throw 'Bundled AnimeJaNai configuration must select TensorRT exactly once'
}
foreach ($setting in @('backend=tensorrt', 'runtime_dir=playback_inference', 'model_dir=playback_inference/models', 'default_slot=1')) {
    if ($configuration -notcontains $setting) { throw "Missing AnimeJaNai setting: $setting" }
}
foreach ($slot in @(@{ Number = 1; Id = 'performance' }, @{ Number = 2; Id = 'balanced' })) {
    $model = $inferenceLock.files | Where-Object { $_.id -eq $slot.Id }
    $setting = 'slot' + $slot.Number + '=' + [IO.Path]::GetFileName($model.path)
    if ($configuration -notcontains $setting) { throw "Incorrect AnimeJaNai model slot: $setting" }
}
Write-Output 'Verified bundled AnimeJaNai runtime, model slots, shim and app-local CRT.'
