$ErrorActionPreference = "Stop"

function Find-FirstExistingPath {
    param([string[]]$Candidates)
    foreach ($path in $Candidates) {
        if ($path -and (Test-Path -LiteralPath $path)) {
            return (Resolve-Path -LiteralPath $path).Path
        }
    }
    return $null
}

function Find-FirstFileRecursive {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string[]]$Patterns
    )
    foreach ($pattern in $Patterns) {
        $item = Get-ChildItem -LiteralPath $Root -Recurse -File -Filter $pattern -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($item) {
            return $item.FullName
        }
    }
    return $null
}

function Test-LibraryOnLibPath {
    param([Parameter(Mandatory = $true)][string]$LibraryName)
    if (-not $env:LIB) {
        return $false
    }
    foreach ($dir in ($env:LIB -split ';')) {
        if (-not $dir) {
            continue
        }
        $candidate = Join-Path $dir $LibraryName
        if (Test-Path -LiteralPath $candidate) {
            return $true
        }
    }
    return $false
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$clientRoot = (Resolve-Path (Join-Path $scriptDir "..")).Path
$repoRoot = (Resolve-Path (Join-Path $scriptDir "..\..")).Path

$defaultVcvars = @(
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\BuildTools\VC\Auxiliary\Build\vcvars64.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\BuildTools\VC\Auxiliary\Build\vcvars32.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\BuildTools\VC\Auxiliary\Build\vcvarsall.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\BuildTools\Common7\Tools\VsDevCmd.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\Community\VC\Auxiliary\Build\vcvars64.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\Community\VC\Auxiliary\Build\vcvars32.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\Community\VC\Auxiliary\Build\vcvarsall.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\Community\Common7\Tools\VsDevCmd.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\Professional\VC\Auxiliary\Build\vcvars64.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\Professional\VC\Auxiliary\Build\vcvars32.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\Professional\VC\Auxiliary\Build\vcvarsall.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\Professional\Common7\Tools\VsDevCmd.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\Enterprise\VC\Auxiliary\Build\vcvars64.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\Enterprise\VC\Auxiliary\Build\vcvars32.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\Enterprise\VC\Auxiliary\Build\vcvarsall.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio\2017\Enterprise\Common7\Tools\VsDevCmd.bat",
    "C:\Program Files (x86)\Microsoft Visual Studio 14.0\VC\vcvarsall.bat"
)

$vcvarCandidates = @()
$vcvarCandidates += $defaultVcvars
if ($env:VCVARSALL_BAT) {
    $vcvarCandidates += $env:VCVARSALL_BAT
}
$vcvarCandidates = $vcvarCandidates | Select-Object -Unique

$defaultRdkafkaRoots = @(
    (Join-Path $clientRoot "deps\librdkafka-2.4.0"),
    (Join-Path $clientRoot "deps\librdkafka"),
    (Join-Path $clientRoot "deps\librdkafka.redist.2.4.0"),
    (Join-Path $repoRoot "deps\librdkafka-2.4.0"),
    (Join-Path $repoRoot "deps\librdkafka"),
    (Join-Path $repoRoot "deps\librdkafka.redist.2.4.0")
)

$cmakeCandidates = @(
    "C:\Program Files\CMake\bin\cmake.exe",
    "C:\Program Files (x86)\CMake\bin\cmake.exe"
)

$vcvarsall = Find-FirstExistingPath -Candidates $vcvarCandidates
if (-not $vcvarsall) {
    throw "[setup] missing vcvarsall.bat. Install VS2017 Build Tools or set VCVARSALL_BAT."
}

$rdkafkaRoot = $null
if ($env:RDKAFKA_ROOT -and (Test-Path -LiteralPath $env:RDKAFKA_ROOT)) {
    $rdkafkaRoot = $env:RDKAFKA_ROOT
} else {
    $rdkafkaRoot = Find-FirstExistingPath -Candidates $defaultRdkafkaRoots
}
if (-not $rdkafkaRoot) {
    throw "[setup] missing RDKAFKA_ROOT. Place librdkafka under '$clientRoot\deps' or '$repoRoot\deps'."
}
$rdkafkaRoot = (Resolve-Path -LiteralPath $rdkafkaRoot).Path

$rdkafkaHeader = Find-FirstFileRecursive -Root $rdkafkaRoot -Patterns @("rdkafka.h")
if (-not $rdkafkaHeader) {
    throw "[setup] missing rdkafka.h under '$rdkafkaRoot'."
}

$headerDir = Split-Path -Parent $rdkafkaHeader
$rdkafkaIncludeDir = Split-Path -Parent $headerDir

$rdkafkaLib = Find-FirstFileRecursive -Root $rdkafkaRoot -Patterns @("rdkafka.lib", "librdkafka.lib")
if (-not $rdkafkaLib) {
    throw "[setup] missing rdkafka import library under '$rdkafkaRoot'."
}

$cmakeCommand = Get-Command cmake -ErrorAction SilentlyContinue
if (-not $cmakeCommand) {
    $cmakeExe = Find-FirstExistingPath -Candidates $cmakeCandidates
    if (-not $cmakeExe) {
        throw "[setup] cmake not found. Install CMake or place it under Program Files."
    }
    $env:PATH = "{0};{1}" -f (Split-Path -Parent $cmakeExe), $env:PATH
    $cmakeCommand = Get-Command cmake -ErrorAction SilentlyContinue
}
if (-not $cmakeCommand) {
    throw "[setup] cmake not available after PATH setup."
}

if (-not $env:BUILD_ARCH) {
    $env:BUILD_ARCH = "x64"
}
if (-not $env:CMAKE_GENERATOR) {
    $env:CMAKE_GENERATOR = "NMake Makefiles"
}

$machinePath = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
$userPath = [System.Environment]::GetEnvironmentVariable("Path", "User")
$basePath = (@($machinePath, $userPath) | Where-Object { $_ -and $_.Trim() -ne "" }) -join ";"
if (-not $basePath) {
    $basePath = $env:PATH
}

$vcvarsTemp = New-TemporaryFile
$vcvarsTempBat = [System.IO.Path]::ChangeExtension($vcvarsTemp.FullName, ".bat")
$vcvarsTempOut = [System.IO.Path]::ChangeExtension($vcvarsTemp.FullName, ".txt")
Move-Item -LiteralPath $vcvarsTemp.FullName -Destination $vcvarsTempBat -Force

@"
@echo off
setlocal
set "PATH=$basePath"
set INCLUDE=
set LIB=
set LIBPATH=
set VSINSTALLDIR=
set VCINSTALLDIR=
set DevEnvDir=
set FrameworkDir=
set FrameworkDIR32=
set FrameworkVersion=
set FrameworkVersion32=
set Framework40Version=
set VSCMD_ARG_app_plat=
set VSCMD_ARG_HOST_ARCH=
set VSCMD_ARG_TGT_ARCH=
set VisualStudioVersion=
set WindowsLibPath=
set "CODEx_VCVARS=%~1"
for %%I in ("%CODEx_VCVARS%") do set "CODEx_VCVARS_NAME=%%~nxI"
if /I "%CODEx_VCVARS_NAME%"=="VsDevCmd.bat" (
  call "%CODEx_VCVARS%" -arch=$env:BUILD_ARCH
) else if /I "%CODEx_VCVARS_NAME%"=="vcvars64.bat" (
  call "%CODEx_VCVARS%"
) else if /I "%CODEx_VCVARS_NAME%"=="vcvars32.bat" (
  call "%CODEx_VCVARS%"
) else (
  call "%CODEx_VCVARS%" $env:BUILD_ARCH
)
if errorlevel 1 exit /b 1
set > "$vcvarsTempOut"
endlocal
"@ | Set-Content -LiteralPath $vcvarsTempBat -Encoding ASCII

& cmd.exe /c "`"$vcvarsTempBat`" `"$vcvarsall`""
if ($LASTEXITCODE -ne 0) {
    Remove-Item -LiteralPath $vcvarsTempBat -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $vcvarsTempOut -Force -ErrorAction SilentlyContinue
    throw "[setup] vcvarsall failed: $vcvarsall"
}

Get-Content -LiteralPath $vcvarsTempOut | ForEach-Object {
    $idx = $_.IndexOf("=")
    if ($idx -gt 0) {
        $name = $_.Substring(0, $idx)
        $value = $_.Substring($idx + 1)
        [System.Environment]::SetEnvironmentVariable($name, $value, "Process")
    }
}

Remove-Item -LiteralPath $vcvarsTempBat -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $vcvarsTempOut -Force -ErrorAction SilentlyContinue

$nmakeCommand = Get-Command nmake.exe -ErrorAction SilentlyContinue
if (-not $nmakeCommand) {
    throw "[setup] nmake not found after vcvarsall."
}

if (-not (Test-LibraryOnLibPath -LibraryName "advapi32.lib")) {
    throw "[setup] advapi32.lib not found in LIB. Visual C++ toolchain install looks incomplete."
}

if (-not (Test-LibraryOnLibPath -LibraryName "urlmon.lib")) {
    throw "[setup] urlmon.lib not found in LIB. Install the Windows SDK (recommended: Windows 8.1 SDK or Desktop C++ x64 components)."
}

$env:VCVARSALL_BAT = $vcvarsall
$env:RDKAFKA_ROOT = $rdkafkaRoot
$env:RDKAFKA_INCLUDE_DIR = $rdkafkaIncludeDir
$env:RDKAFKA_LIB_FILE = $rdkafkaLib
$env:CLIENT_ROOT = $clientRoot
$env:REPO_ROOT = $repoRoot

Write-Host "[setup] Windows build environment ready"
Write-Host "[setup] CLIENT_ROOT=$clientRoot"
Write-Host "[setup] REPO_ROOT=$repoRoot"
Write-Host "[setup] VCVARSALL_BAT=$vcvarsall"
Write-Host "[setup] RDKAFKA_ROOT=$rdkafkaRoot"
Write-Host "[setup] RDKAFKA_INCLUDE_DIR=$rdkafkaIncludeDir"
Write-Host "[setup] RDKAFKA_LIB_FILE=$rdkafkaLib"
Write-Host "[setup] CMAKE=$($cmakeCommand.Source)"
Write-Host "[setup] NMAKE=$($nmakeCommand.Source)"
Write-Host "[setup] CMAKE_GENERATOR=$env:CMAKE_GENERATOR"
Write-Host "[setup] BUILD_ARCH=$env:BUILD_ARCH"
