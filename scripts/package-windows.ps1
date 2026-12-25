Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$rootDir = (Resolve-Path (Join-Path $scriptDir "..")).Path
$versionFile = Join-Path $rootDir "VERSION.txt"
if (-not (Test-Path $versionFile)) {
    throw "Version file not found: $versionFile"
}
$version = (Get-Content $versionFile -Raw).Trim()

$windowsArch = if ($env:WINDOWS_ARCH) { $env:WINDOWS_ARCH.ToLowerInvariant() } else { "x64" }
switch ($windowsArch) {
    "x64" {
        $cmakeArch = "x64"
        $rustTarget = if ($env:RUST_TARGET) { $env:RUST_TARGET } else { "x86_64-pc-windows-msvc" }
        $vsToolsComponent = "Microsoft.VisualStudio.Component.VC.Tools.x86.x64"
    }
    "arm64" {
        $cmakeArch = "ARM64"
        $rustTarget = if ($env:RUST_TARGET) { $env:RUST_TARGET } else { "aarch64-pc-windows-msvc" }
        $vsToolsComponent = "Microsoft.VisualStudio.Component.VC.Tools.ARM64"
    }
    default {
        throw "Unsupported WINDOWS_ARCH '$windowsArch'. Expected x64 or arm64."
    }
}

$buildDir = if ($env:BUILD_DIR) { $env:BUILD_DIR } else { Join-Path $rootDir ".work/windows/build-msvc-$windowsArch" }
$stageDir = if ($env:STAGE_DIR) { $env:STAGE_DIR } else { Join-Path $rootDir ".work/windows/stage-msvc-$windowsArch" }
$buildsDir = if ($env:BUILDS_DIR) { $env:BUILDS_DIR } else { Join-Path $rootDir "builds" }
$archivePath = Join-Path $buildsDir "MatrixMediaArchiverQt-$version-windows-$windowsArch.zip"

function Invoke-NativeCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,
        [Parameter(ValueFromRemainingArguments = $true)]
        [object[]]$ArgumentList
    )

    & $FilePath @ArgumentList
    if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
        throw "$FilePath exited with code $LASTEXITCODE"
    }
}

function Get-VsWherePath {
    $command = Get-Command vswhere.exe -ErrorAction SilentlyContinue
    if ($command) {
        return $command.Source
    }

    $programFilesX86 = ${env:ProgramFiles(x86)}
    if ($programFilesX86) {
        $fallback = Join-Path $programFilesX86 "Microsoft Visual Studio\Installer\vswhere.exe"
        if (Test-Path $fallback) {
            return $fallback
        }
    }

    return $null
}

function Get-VisualStudioInstallation {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RequiredComponent
    )

    $vswhere = Get-VsWherePath
    if (-not $vswhere) {
        throw "vswhere.exe was not found; cannot locate a Visual Studio installation."
    }

    $installationPath = & $vswhere -latest -products * -requires $RequiredComponent -property installationPath 2>$null
    $installationVersion = & $vswhere -latest -products * -requires $RequiredComponent -property installationVersion 2>$null
    if (-not $installationPath -or -not $installationVersion) {
        throw "No Visual Studio installation with $RequiredComponent was found."
    }

    return [pscustomobject]@{
        Path = ($installationPath | Select-Object -First 1).ToString().Trim()
        Version = ($installationVersion | Select-Object -First 1).ToString().Trim()
    }
}

function Get-CMakeVisualStudioGenerator {
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallationVersion
    )

    if ($env:CMAKE_GENERATOR) {
        return $env:CMAKE_GENERATOR
    }

    $major = [int]($InstallationVersion.Split(".")[0])
    $generator = switch ($major) {
        18 { "Visual Studio 18 2026" }
        17 { "Visual Studio 17 2022" }
        16 { "Visual Studio 16 2019" }
        default { throw "Unsupported Visual Studio major version $major ($InstallationVersion)." }
    }

    $cmakeHelp = & cmake --help | Out-String
    if ($LASTEXITCODE -ne 0) {
        throw "cmake --help exited with code $LASTEXITCODE"
    }
    if ($cmakeHelp -notmatch [regex]::Escape($generator)) {
        throw "CMake does not support generator '$generator' required by Visual Studio $InstallationVersion. Install CMake 4.2 or newer for Visual Studio 2026."
    }

    return $generator
}

function Get-VcCrtDirectories {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RedistVersionDir,
        [Parameter(Mandatory = $true)]
        [string]$Architecture
    )

    $architectureCandidates = @($Architecture, $Architecture.ToLowerInvariant(), $Architecture.ToUpperInvariant()) |
        Select-Object -Unique
    $directories = New-Object System.Collections.Generic.List[string]

    foreach ($architectureName in $architectureCandidates) {
        $architectureDir = Join-Path $RedistVersionDir $architectureName
        if (-not (Test-Path $architectureDir)) {
            continue
        }

        Get-ChildItem -Path $architectureDir -Directory -Filter "Microsoft.VC*.CRT" -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notmatch "Debug" } |
            Sort-Object Name -Descending |
            ForEach-Object { $directories.Add($_.FullName) }
    }

    return $directories
}

function Get-VcRuntimeDirectory {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Architecture,
        [string]$VisualStudioInstallPath
    )

    $candidatePaths = New-Object System.Collections.Generic.List[string]

    if ($env:VCToolsRedistDir) {
        foreach ($crtDir in (Get-VcCrtDirectories -RedistVersionDir $env:VCToolsRedistDir -Architecture $Architecture)) {
            $candidatePaths.Add($crtDir)
        }
    }

    $redistRoots = New-Object System.Collections.Generic.List[string]
    if ($env:VCINSTALLDIR) {
        $redistRoots.Add((Join-Path $env:VCINSTALLDIR "Redist\MSVC"))
    }
    if ($VisualStudioInstallPath) {
        $redistRoots.Add((Join-Path $VisualStudioInstallPath "VC\Redist\MSVC"))
    }

    foreach ($redistRoot in $redistRoots) {
        if (-not (Test-Path $redistRoot)) {
            continue
        }

        Get-ChildItem -Path $redistRoot -Directory -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending |
            ForEach-Object {
                foreach ($crtDir in (Get-VcCrtDirectories -RedistVersionDir $_.FullName -Architecture $Architecture)) {
                    $candidatePaths.Add($crtDir)
                }
            }
    }

    foreach ($candidatePath in $candidatePaths) {
        if (Test-Path $candidatePath) {
            return (Resolve-Path $candidatePath).Path
        }
    }

    return $null
}

New-Item -ItemType Directory -Force -Path $buildsDir | Out-Null

$visualStudio = Get-VisualStudioInstallation -RequiredComponent $vsToolsComponent
$cmakeGenerator = Get-CMakeVisualStudioGenerator -InstallationVersion $visualStudio.Version
Write-Host "Using Visual Studio $($visualStudio.Version) at $($visualStudio.Path)"
Write-Host "Using CMake generator '$cmakeGenerator' for $cmakeArch"

Invoke-NativeCommand rustup target add $rustTarget

$cmakeConfigureArgs = @(
    "-S", $rootDir,
    "-B", $buildDir,
    "-G", $cmakeGenerator,
    "-A", $cmakeArch,
    "-DMATRIX_MEDIA_ARCHIVER_BACKEND_RUST_TARGET=$rustTarget"
)
if ($env:QT_ROOT_DIR) {
    $cmakeConfigureArgs += "-DCMAKE_PREFIX_PATH=$($env:QT_ROOT_DIR)"
}
Invoke-NativeCommand cmake @cmakeConfigureArgs

$cmakeBuildArgs = @(
    "--build", $buildDir,
    "--config", "Release"
)
Invoke-NativeCommand cmake @cmakeBuildArgs

$ctestArgs = @(
    "--test-dir", $buildDir,
    "--build-config", "Release",
    "--output-on-failure"
)
Invoke-NativeCommand ctest @ctestArgs

$releaseDir = Join-Path $buildDir "Release"
$appExe = Join-Path $releaseDir "MatrixMediaArchiverQt.exe"
$backendExe = Join-Path $releaseDir "matrix_media_archiver_backend.exe"
if (-not (Test-Path $appExe)) {
    throw "Built app not found at $appExe"
}
if (-not (Test-Path $backendExe)) {
    throw "Built Rust backend not found at $backendExe"
}

$windeployqt = (Get-Command windeployqt.exe -ErrorAction Stop).Source
$qtBinDir = Split-Path -Parent $windeployqt

if (Test-Path $stageDir) {
    Remove-Item -Recurse -Force $stageDir
}
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null

Copy-Item $appExe $stageDir
Copy-Item $backendExe $stageDir

Invoke-NativeCommand $windeployqt `
    --release `
    --compiler-runtime `
    --no-translations `
    --dir $stageDir `
    (Join-Path $stageDir "MatrixMediaArchiverQt.exe")

foreach ($dllName in @("D3Dcompiler_47.dll", "opengl32sw.dll", "libEGL.dll", "libGLESv2.dll")) {
    $dllPath = Join-Path $qtBinDir $dllName
    if (Test-Path $dllPath) {
        Copy-Item $dllPath $stageDir -Force
    }
}

$vcRuntimeDir = Get-VcRuntimeDirectory -Architecture $windowsArch -VisualStudioInstallPath $visualStudio.Path
if (-not $vcRuntimeDir) {
    throw "Could not locate the Visual C++ runtime redistributables for $windowsArch."
}

Get-ChildItem -Path $vcRuntimeDir -Filter "*.dll" -File | ForEach-Object {
    Copy-Item $_.FullName $stageDir -Force
}

foreach ($requiredRuntimeDll in @("msvcp140.dll", "vcruntime140.dll")) {
    if (-not (Test-Path (Join-Path $stageDir $requiredRuntimeDll))) {
        throw "Required Visual C++ runtime DLL missing from package: $requiredRuntimeDll"
    }
}

if (Test-Path $archivePath) {
    Remove-Item -Force $archivePath
}

$sevenZip = Get-Command 7z.exe -ErrorAction SilentlyContinue
if ($sevenZip) {
    Push-Location $stageDir
    try {
        Invoke-NativeCommand $sevenZip.Source a -bd -mmt=1 -tzip -mx=9 -mfb=258 -mpass=15 $archivePath *
    } finally {
        Pop-Location
    }
} else {
    Compress-Archive -Path (Join-Path $stageDir "*") -DestinationPath $archivePath -CompressionLevel Optimal
}

Write-Host "Created $archivePath"
