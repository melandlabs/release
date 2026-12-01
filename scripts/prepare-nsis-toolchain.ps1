# Put the NSIS toolchain where Tauri's Windows bundler expects it.
#
# Tauri fetches nsis-3.11.zip from GitHub's release CDN in one shot, right
# before it packages the installer -- which is after the seven minutes of
# Rust and Next.js compilation the job spends before it. The download is
# checksum-verified and nothing retries it, so one truncated response fails
# the whole build: "failed to bundle project hash mismatch of downloaded
# file" (2026-12-01, run 46654350040).
#
# Fetch the same pinned archive here, with retries and the same SHA1 Tauri
# checks, and leave it in the directory Tauri looks at. Tauri then finds a
# complete toolchain and skips its own download entirely.
#
# A failure here is not fatal. Tauri falls back to downloading the toolchain
# itself, so this step can only make the build more robust, never break it.
param(
  # How many times to retry a download before giving up.
  [int]$MaxAttempts = 5
)

$ErrorActionPreference = 'Stop'

$NsisVersion = '3.11'
$NsisUrl = "https://github.com/tauri-apps/binary-releases/releases/download/nsis-$NsisVersion/nsis-$NsisVersion.zip"
# The SHA1 tauri-bundler 2.8.0 (the bundler inside @tauri-apps/cli 2.10.0)
# pins for that archive.
$NsisSha1 = 'ef7ff767e5cbd9edd22add3a32c9b8f4500bb10d'
# The NSIS plugin Tauri downloads separately: it is not part of the archive.
$PluginUrl = 'https://github.com/tauri-apps/nsis-tauri-utils/releases/download/nsis_tauri_utils-v0.5.3/nsis_tauri_utils.dll'
$PluginSha1 = '75197fee3c6a814fe035788d1c34ead39349b860'
$PluginRelativePath = 'Plugins\x86-unicode\additional\nsis_tauri_utils.dll'

# Tauri keeps the toolchain in its cache directory: dirs::cache_dir() is
# %LOCALAPPDATA% on Windows and the bundle namespace below it is "tauri".
$toolsPath = Join-Path $env:LOCALAPPDATA 'tauri'
$toolsetPath = Join-Path $toolsPath 'NSIS'

# The files Tauri checks for before it skips its own download.
$requiredFiles = @(
  'makensis.exe',
  'Bin\makensis.exe',
  'Stubs\lzma-x86-unicode',
  'Stubs\lzma_solid-x86-unicode',
  'Include\MUI2.nsh',
  'Include\FileFunc.nsh',
  'Include\x64.nsh',
  'Include\nsDialogs.nsh',
  'Include\WinMessages.nsh',
  'Include\Win\Propkey.nsh',
  'Include\Win\RestartManager.nsh',
  $PluginRelativePath
)

function Get-Sha1 {
  param([string]$Path)
  return (Get-FileHash -Path $Path -Algorithm SHA1).Hash.ToLowerInvariant()
}

function Test-Toolset {
  if (!(Test-Path $toolsetPath)) { return $false }
  $missing = @($requiredFiles | Where-Object { !(Test-Path (Join-Path $toolsetPath $_)) })
  return $missing.Count -eq 0
}

function Invoke-VerifiedDownload {
  param(
    [string]$Url,
    [string]$Destination,
    [string]$ExpectedSha1
  )
  for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
    try {
      Invoke-WebRequest -Uri $Url -OutFile $Destination -UseBasicParsing -TimeoutSec 120
      $actual = Get-Sha1 $Destination
      if ($actual -eq $ExpectedSha1) {
        # Write-Host, not Write-Output: the progress line must not end up
        # in the function's return value, which the caller reads as a
        # boolean.
        Write-Host "downloaded $Url (sha1 $actual)"
        return $true
      }
      Write-Host "attempt ${attempt}: checksum mismatch for $Url (expected $ExpectedSha1, got $actual)"
      Remove-Item $Destination -Force -ErrorAction SilentlyContinue
    } catch {
      Write-Host "attempt ${attempt}: $Url failed: $($_.Exception.Message)"
      Remove-Item $Destination -Force -ErrorAction SilentlyContinue
    }
    if ($attempt -lt $MaxAttempts) { Start-Sleep -Seconds (5 * $attempt) }
  }
  return $false
}

try {
  if (Test-Toolset) {
    Write-Output "NSIS toolchain already present at $toolsetPath"
    exit 0
  }

  $temp = $env:RUNNER_TEMP
  if (!$temp) { $temp = [System.IO.Path]::GetTempPath() }
  New-Item -ItemType Directory -Force $temp | Out-Null

  $archive = Join-Path $temp "nsis-$NsisVersion.zip"
  if (!(Invoke-VerifiedDownload -Url $NsisUrl -Destination $archive -ExpectedSha1 $NsisSha1)) {
    Write-Output "no valid NSIS archive; Tauri will download the toolchain itself"
    exit 0
  }

  New-Item -ItemType Directory -Force $toolsPath | Out-Null
  $stagingPath = Join-Path $toolsPath "nsis-$NsisVersion"
  if (Test-Path $stagingPath) { Remove-Item $stagingPath -Recurse -Force }
  Expand-Archive -Path $archive -DestinationPath $toolsPath -Force
  if (Test-Path $toolsetPath) { Remove-Item $toolsetPath -Recurse -Force }
  Move-Item -Path $stagingPath -Destination $toolsetPath

  $pluginSource = Join-Path $temp 'nsis_tauri_utils.dll'
  if (Invoke-VerifiedDownload -Url $PluginUrl -Destination $pluginSource -ExpectedSha1 $PluginSha1) {
    $pluginPath = Join-Path $toolsetPath $PluginRelativePath
    New-Item -ItemType Directory -Force (Split-Path $pluginPath) | Out-Null
    Copy-Item $pluginSource $pluginPath -Force
  } else {
    Write-Output 'no valid nsis_tauri_utils.dll; Tauri will download the plugin itself'
  }

  if (Test-Toolset) {
    Write-Output "NSIS toolchain ready at $toolsetPath"
  } else {
    Write-Output "NSIS toolchain incomplete at $toolsetPath; Tauri will download it itself"
  }
} catch {
  Write-Output "could not prepare the NSIS toolchain: $($_.Exception.Message)"
  Write-Output 'Tauri will download the toolchain itself'
}
exit 0
