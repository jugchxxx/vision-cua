$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$PluginDir = Join-Path $env:USERPROFILE ".gemini\config\plugins\vision-cua"
$BinDir = Join-Path $PluginDir "bin"
$BinPath = Join-Path $BinDir "vision-cua.exe"

Write-Host "==> Building VisionCUA (Windows native .NET 8 single-file exe)..."
Push-Location (Join-Path $RepoRoot "windows")
try {
    $rid = if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq [System.Runtime.InteropServices.Architecture]::Arm64) { "win-arm64" } else { "win-x64" }
    dotnet publish -c Release -r $rid --self-contained true -p:PublishSingleFile=true -o $BinDir
} finally {
    Pop-Location
}

New-Item -ItemType Directory -Force -Path (Join-Path $PluginDir "rules"), (Join-Path $PluginDir "agents"), (Join-Path $PluginDir "assets") | Out-Null
Copy-Item (Join-Path $RepoRoot "plugin\plugin.json") (Join-Path $PluginDir "plugin.json") -Force
Copy-Item (Join-Path $RepoRoot "plugin\rules\AGENTS.md") (Join-Path $PluginDir "rules\AGENTS.md") -Force
Copy-Item (Join-Path $RepoRoot "plugin\agents\desktop-cua.md") (Join-Path $PluginDir "agents\desktop-cua.md") -Force
Copy-Item (Join-Path $RepoRoot "plugin\policy.example.json") (Join-Path $PluginDir "policy.example.json") -Force
$PolicyPath = Join-Path $PluginDir "policy.json"
if (-not (Test-Path $PolicyPath)) {
    Copy-Item (Join-Path $RepoRoot "plugin\policy.example.json") $PolicyPath -Force
    Write-Host "Created default safety policy: $PolicyPath (denies password managers; terminals and IDE/editor terminal hosts are read-only)"
}
Copy-Item (Join-Path $RepoRoot "assets\cursor.svg") (Join-Path $PluginDir "assets\cursor.svg") -Force

$EscapedBin = $BinPath.Replace("\", "\\")
$Template = Get-Content (Join-Path $RepoRoot "plugin\mcp_config.template.json") -Raw
$Template.Replace("__BIN_PATH__", $EscapedBin) | Set-Content (Join-Path $PluginDir "mcp_config.json") -Encoding UTF8

Write-Host ""
Write-Host "Installed VisionCUA plugin to: $PluginDir"
Write-Host "Binary: $BinPath"
Write-Host "Restart Antigravity (or your MCP client) to load VisionCUA."
