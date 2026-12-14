$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

. (Join-Path $scriptDir "setup_windows_2008.ps1")
. (Join-Path $scriptDir "build_windows_2008.ps1")
