$ErrorActionPreference = "Stop"

function Get-RdkafkaRuntimeDlls {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Arch
    )

    $runtimeCandidates = @(
        (Join-Path $Root ("runtimes\win-{0}\native" -f $Arch)),
        (Join-Path $Root ("runtimes\win-{0}" -f $Arch)),
        (Join-Path $Root "bin")
    )

    foreach ($candidate in $runtimeCandidates) {
        if (Test-Path -LiteralPath $candidate) {
            $dlls = Get-ChildItem -LiteralPath $candidate -File -Filter *.dll -ErrorAction SilentlyContinue
            if ($dlls) {
                return $dlls
            }
        }
    }

    return Get-ChildItem -LiteralPath $Root -Recurse -File -Filter *.dll -ErrorAction SilentlyContinue |
        Where-Object {
            $_.FullName -like "*\\win-$Arch\\*" -or
            $_.FullName -like "*\\$Arch\\*"
        } |
        Select-Object -Unique
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$clientRoot = (Resolve-Path (Join-Path $scriptDir "..")).Path
$repoRoot = (Resolve-Path (Join-Path $scriptDir "..\..")).Path
$buildDir = Join-Path $clientRoot "build_win"

. (Join-Path $scriptDir "setup_windows_2008.ps1")

if (Test-Path -LiteralPath $buildDir) {
    Remove-Item -LiteralPath $buildDir -Recurse -Force
}
New-Item -ItemType Directory -Path $buildDir | Out-Null

if (-not $env:CMAKE_BUILD_TYPE) {
    $env:CMAKE_BUILD_TYPE = "Release"
}

Push-Location $buildDir
try {
    & cmake -G $env:CMAKE_GENERATOR `
        "-DCMAKE_BUILD_TYPE=$env:CMAKE_BUILD_TYPE" `
        "-DRDKAFKA_INCLUDE_DIR=$env:RDKAFKA_INCLUDE_DIR" `
        "-DRDKAFKA_LIB=$env:RDKAFKA_LIB_FILE" `
        $clientRoot
    if ($LASTEXITCODE -ne 0) {
        throw "[build] cmake configure failed."
    }

    & cmake --build .
    if ($LASTEXITCODE -ne 0) {
        throw "[build] cmake build failed."
    }

    $libDir = Join-Path $buildDir "lib"
    New-Item -ItemType Directory -Path $libDir -Force | Out-Null
    $runtimeArch = if ($env:BUILD_ARCH -eq "x64") { "x64" } else { "x86" }
    $runtimeDlls = Get-RdkafkaRuntimeDlls -Root $env:RDKAFKA_ROOT -Arch $runtimeArch
    if (-not $runtimeDlls) {
        throw "[build] no matching runtime DLLs found under $env:RDKAFKA_ROOT for arch $runtimeArch"
    }
    $runtimeDlls | Copy-Item -Destination $libDir -Force

    $runBat = Join-Path $buildDir "run_windows.bat"
    @'
@echo off
setlocal
set "BASE_DIR=%~dp0"
set "TARGET_LIB_DIR=%BASE_DIR%lib"
set "PATH=%TARGET_LIB_DIR%;%PATH%"
"%BASE_DIR%agent_consumer.exe" %*
'@ | Set-Content -LiteralPath $runBat -Encoding ASCII
}
finally {
    Pop-Location
}

Write-Host "[build] done: $buildDir\agent_consumer.exe"
Write-Host "[build] generated: $buildDir\run_windows.bat"
Write-Host "[build] CMAKE_BUILD_TYPE=$env:CMAKE_BUILD_TYPE"
Write-Host "[build] CLIENT_ROOT=$clientRoot"
Write-Host "[build] REPO_ROOT=$repoRoot"
