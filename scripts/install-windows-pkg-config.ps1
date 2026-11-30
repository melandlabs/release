# Put a pkg-config.exe on PATH that cargo's pkg-config crate can run.
#
# The Windows build compiles the private meeting media runtime, and its
# glib-sys build script shells out to pkg-config. Chocolatey used to supply
# it, but the community feed 504s often enough to break the build (2026-11-30:
# "Response status code does not indicate success: 504 (Gateway Timeout)"),
# and Chocolatey reports that as "installed 0/0 packages" without failing the
# step. The build then died minutes later inside glib-sys with "The pkg-config
# command could not be found", which points at the SDK rather than at the
# package that was never installed.
#
# Take the pinned vendor archive from a GitHub release asset instead, the
# same channel the GStreamer SDK already uses, verify its SHA256, and check
# the binary with the exact query cargo runs. Chocolatey stays as a fallback
# for the case where the asset cannot be fetched.
param(
  # Directory holding the GStreamer SDK's .pc files. The query below only
  # proves the binary works when it can see them.
  [string]$SdkPkgConfigPath = ''
)

$ErrorActionPreference = 'Stop'

$Tag = 'pkg-config-lite-0.28.0'
$Asset = 'pkg-config-lite-0.28-1_bin-win32.zip'
$Checksum = '2038c49d23b5ca19e2218ca89f06df18fe6d870b4c6b54c0498548ef88771f6f'
$Repository = 'melandlabs/release'

function Get-PkgConfig {
  $command = Get-Command pkg-config.exe -ErrorAction SilentlyContinue
  if (!$command) { return $null }
  return $command.Source
}

function Test-PkgConfig {
  $path = Get-PkgConfig
  if (!$path) { return $false }
  try {
    & $path --version *> $null
  } catch {
    return $false
  }
  return ($LASTEXITCODE -eq 0)
}

# The query cargo's pkg-config crate runs for glib-sys, with the environment
# the meeting media build sets up. A binary that cannot answer it would fail
# the build later, so check it here where the message can say what is wrong.
function Test-GlibQuery {
  if (!$SdkPkgConfigPath) { return $false }
  if (!(Test-Path $SdkPkgConfigPath)) { return $false }
  $path = Get-PkgConfig
  if (!$path) { return $false }
  $env:PKG_CONFIG_PATH = $SdkPkgConfigPath
  $env:PKG_CONFIG_ALLOW_SYSTEM_CFLAGS = '1'
  try {
    & $path --libs --cflags glib-2.0 'glib-2.0 >= 2.56' *> $null
  } catch {
    return $false
  }
  return ($LASTEXITCODE -eq 0)
}

$temp = $env:RUNNER_TEMP
if (!$temp) { $temp = [System.IO.Path]::GetTempPath() }
$archive = Join-Path $temp $Asset
$bin = Join-Path $temp 'pkg-config-bin'

try {
  gh release download $Tag --repo $Repository --pattern $Asset --dir $temp
} catch {
  Write-Output "Could not fetch $Asset from ${Repository}@${Tag}: $($_.Exception.Message)"
}

if (Test-Path $archive) {
  $actual = (Get-FileHash $archive -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($actual -ne $Checksum) {
    throw "pkg-config archive checksum mismatch: $archive (expected $Checksum, got $actual)"
  }
  $expanded = Join-Path $temp 'pkg-config-lite'
  Expand-Archive -Path $archive -DestinationPath $expanded -Force
  $exe = Get-ChildItem -Path $expanded -Recurse -Filter 'pkg-config.exe' |
    Select-Object -First 1
  if ($exe) {
    New-Item -ItemType Directory -Force $bin | Out-Null
    Copy-Item $exe.FullName (Join-Path $bin 'pkg-config.exe') -Force
    # Ahead of everything else so the crate cannot pick up a different
    # pkg-config that happens to sit on PATH.
    $env:PATH = "$bin;$env:PATH"
    "$bin" >> $env:GITHUB_PATH
  }
}

if (!(Test-PkgConfig)) {
  # Fallback: Chocolatey. Retry, because the community feed 504s.
  Write-Output 'Falling back to Chocolatey for pkg-config'
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    try {
      choco install -y --no-progress pkgconfiglite
    } catch {
      Write-Output "Chocolatey attempt $attempt failed: $($_.Exception.Message)"
    }
    if (Test-PkgConfig) { break }
    Write-Output "pkg-config still unavailable after attempt $attempt"
    Start-Sleep -Seconds 20
  }
}

if (!(Test-PkgConfig)) {
  throw 'pkg-config is unavailable; the meeting media build cannot link glib'
}
try {
  & (Get-PkgConfig) --version
} catch {
  throw "pkg-config cannot run: $($_.Exception.Message)"
}

if ($SdkPkgConfigPath -and !(Test-GlibQuery)) {
  throw "pkg-config cannot resolve glib-2.0 from $SdkPkgConfigPath"
}
Write-Output "pkg-config ready: $(Get-PkgConfig)"
