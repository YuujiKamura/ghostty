<#
.SYNOPSIS
    Download the latest prebuilt Ghostty WinUI3 binary from GitHub Releases (winui3-latest)
    without running a local Zig build.
.EXAMPLE
    pwsh -File tools/update-winui3.ps1
#>
param(
    [string]$Repo = "YuujiKamura/ghostty",
    [string]$Tag = "winui3-latest",
    [string]$Asset = "ghostty-winui3-x64.zip",
    [string]$TargetDir = ""
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($TargetDir)) {
    $TargetDir = Join-Path $repoRoot "zig-out-winui3"
}

$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("ghostty-winui3-update-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null

try {
    $zipPath = Join-Path $tmpDir $Asset
    Write-Host "[update-winui3] Downloading $Asset from $Repo ($Tag)..."
    gh release download $Tag --repo $Repo --pattern $Asset --output $zipPath --clobber
    if ($LASTEXITCODE -ne 0) {
        throw "gh release download failed with exit code $LASTEXITCODE"
    }

    $extractDir = Join-Path $tmpDir "extracted"
    Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force

    $destExe = Join-Path $TargetDir "bin\ghostty.exe"
    $locked = $false
    if (Test-Path $destExe) {
        try {
            $fs = [System.IO.File]::Open($destExe, 'Open', 'ReadWrite', 'None')
            $fs.Close()
        } catch {
            $locked = $true
        }
    }

    $finalDir = if ($locked) {
        $staging = "${TargetDir}-staging"
        Write-Warning "[update-winui3] $destExe is currently running (locked). Installing into $staging instead."
        $staging
    } else {
        $TargetDir
    }

    New-Item -ItemType Directory -Path $finalDir -Force | Out-Null
    Copy-Item -Path (Join-Path $extractDir "*") -Destination $finalDir -Recurse -Force
    Write-Host "[update-winui3] Updated: $(Join-Path $finalDir 'bin\ghostty.exe')"
} finally {
    if (Test-Path $tmpDir) {
        Remove-Item -Recurse -Force $tmpDir -ErrorAction SilentlyContinue
    }
}
