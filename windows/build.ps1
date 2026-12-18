$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PluginBinDir = Join-Path $env:USERPROFILE ".gemini\config\plugins\vision-cua\bin"

Push-Location $ScriptDir
try {
    $rid = if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq [System.Runtime.InteropServices.Architecture]::Arm64) { "win-arm64" } else { "win-x64" }
    dotnet publish -c Release -r $rid --self-contained true -p:PublishSingleFile=true -o $PluginBinDir
    Write-Host "Built and installed: $(Join-Path $PluginBinDir 'vision-cua.exe')"
} finally {
    Pop-Location
}
