<#
.SYNOPSIS
    Download the latest prebuilt Ghostty WinUI3 binary from GitHub Releases (winui3-latest)
    without running a local Zig build, with 1-generation Blue/Green rollback (`-Rollback`).
.EXAMPLE
    pwsh -File tools/update-winui3.ps1
    pwsh -File tools/update-winui3.ps1 -Rollback
#>
param(
    [string]$Repo = "YuujiKamura/ghostty",
    [string]$Tag = "winui3-latest",
    [string]$Asset = "ghostty-winui3-x64.zip",
    [string]$TargetDir = "",
    [switch]$Rollback
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($TargetDir)) {
    $TargetDir = Join-Path $repoRoot "zig-out-winui3"
}
$prevDir = "${TargetDir}-prev"

function Test-ExeLocked([string]$Dir) {
    $exe = Join-Path $Dir "bin\ghostty.exe"
    if (-not (Test-Path $exe)) { return $false }
    try {
        $fs = [System.IO.File]::Open($exe, 'Open', 'ReadWrite', 'None')
        $fs.Close()
        return $false
    } catch {
        return $true
    }
}

if ($Rollback) {
    if (-not (Test-Path (Join-Path $prevDir "bin\ghostty.exe"))) {
        throw "[update-winui3] Rollback backup not found at $prevDir"
    }
    $dest = if (Test-ExeLocked $TargetDir) {
        $staging = "${TargetDir}-staging"
        Write-Warning "[update-winui3] $TargetDir is locked. Restoring previous generation into $staging."
        $staging
    } else {
        $TargetDir
    }
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Copy-Item -Path (Join-Path $prevDir "*") -Destination $dest -Recurse -Force
    Write-Host "[update-winui3] Rolled back from $prevDir -> $(Join-Path $dest 'bin\ghostty.exe')"
    exit 0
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

    # Backup current known-good generation before overwriting (Blue/Green rollback).
    if (Test-Path (Join-Path $TargetDir "bin\ghostty.exe")) {
        New-Item -ItemType Directory -Path $prevDir -Force | Out-Null
        Copy-Item -Path (Join-Path $TargetDir "*") -Destination $prevDir -Recurse -Force
        Write-Host "[update-winui3] Backed up previous generation to $prevDir"
    }

    $locked = Test-ExeLocked $TargetDir
    $finalDir = if ($locked) {
        $staging = "${TargetDir}-staging"
        Write-Warning "[update-winui3] $TargetDir is currently running (locked). Installing into $staging instead."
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
