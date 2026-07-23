<#
.SYNOPSIS
  Build the playa Windows installer (setup.exe).

.DESCRIPTION
  Publish each RID self-contained and generate a per-user installer with Inno Setup
  (ISCC). Output is dist\playa-setup-<arch>.exe.

  Policy: per-user / no admin required / win-x64 and win-arm64 both / file
  association is left to the in-app Settings tab, not done by the installer.

.PARAMETER Arch
  Build target. x64 / arm64 / both (default: both).

.PARAMETER Config
  Build configuration (default: Release).

.EXAMPLE
  powershell -File packaging\windows\build.ps1                # both x64 + arm64
  powershell -File packaging\windows\build.ps1 -Arch arm64    # arm64 only
#>
[CmdletBinding()]
param(
  [ValidateSet('x64', 'arm64', 'both')]
  [string]$Arch = 'both',
  [string]$Config = 'Release'
)

$ErrorActionPreference = 'Stop'

# Repo root is two levels above this script.
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Set-Location $RepoRoot

# ISCC.exe may be a per-user winget install, so check those locations too.
function Find-ISCC {
  $cmd = Get-Command iscc.exe -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  $candidates = @(
    "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe",
    "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
    "$env:ProgramFiles\Inno Setup 6\ISCC.exe"
  )
  foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
  throw "ISCC.exe not found. Install Inno Setup 6: winget install --id JRSoftware.InnoSetup"
}

$ISCC = Find-ISCC
Write-Host "==> ISCC: $ISCC"

$archs = if ($Arch -eq 'both') { @('x64', 'arm64') } else { @($Arch) }

foreach ($a in $archs) {
  $rid = "win-$a"
  $publishDir = "dist\publish-$rid"

  Write-Host "`n==> publish (self-contained) $rid"
  # self-contained: playa starts without a machine-wide .NET 10 install.
  & dotnet publish -c $Config -r $rid --self-contained true -o $publishDir
  if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed ($rid)" }

  # The installer only ships libvlc\win-<arch>, so fail loudly here rather than
  # producing a setup.exe that installs a player with no playback engine.
  $vlc = Join-Path $publishDir "libvlc\$rid\libvlc.dll"
  if (-not (Test-Path $vlc)) { throw "libvlc missing for ${rid}: expected $vlc" }

  Write-Host "==> ISCC $a"
  & $ISCC "/DArch=$a" "packaging\windows\playa.iss"
  if ($LASTEXITCODE -ne 0) { throw "ISCC failed ($a)" }

  Write-Host "==> done: dist\playa-setup-$a.exe"
}

Write-Host "`nAll architectures done."
Get-ChildItem dist\playa-setup-*.exe | ForEach-Object {
  "  {0}  ({1:N1} MB)" -f $_.Name, ($_.Length / 1MB)
}
