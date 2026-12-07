<#
.SYNOPSIS
  Updates an ORA ITSM installation without git (installed from a ZIP), keeping ALL data.
  - uses the folder of the ORA-ITSM scheduled task (or -AppDir)
  - pauses the watchdog and stops the application, THEN backs up data\ (database + WAL + attachments) and .env
  - downloads the new version and replaces ONLY the code (data, .env, logs, backups, node_modules are never touched)
  - reinstalls dependencies, restarts the application and the watchdog

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File update-from-zip.ps1 -AppDir C:\ora-itsm

.NOTES
  Run in PowerShell opened with "Run as administrator".
#>
param(
  [string]$AppDir = '',
  [string]$Branch = 'claude/hopeful-noether-0x7j42'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
function Step([string]$m) { Write-Host "`n==> $m" -ForegroundColor Cyan }

$identity = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Please run this script in PowerShell opened with "Run as administrator".'
}

# ---------- 1. Installation folder ----------
Step 'ORA ITSM installation'
$appTask = Get-ScheduledTask -TaskName 'ORA-ITSM' -ErrorAction SilentlyContinue
if (-not $AppDir -and $appTask) { $AppDir = $appTask.Actions[0].WorkingDirectory }
if (-not $AppDir) { throw 'Installation folder unknown. Run again with -AppDir "C:\ora-itsm".' }
$AppDir = (Resolve-Path $AppDir).Path
if (-not (Test-Path (Join-Path $AppDir 'server\index.js'))) { throw "$AppDir is not an ORA ITSM folder." }
Write-Host "Folder: $AppDir" -ForegroundColor Yellow
Get-ChildItem (Join-Path $AppDir 'data') -Filter 'ora-itsm.db*' -ErrorAction SilentlyContinue |
  ForEach-Object { Write-Host ("  {0,-18} {1,8} KB  {2:dd/MM/yyyy HH:mm}" -f $_.Name, [math]::Round($_.Length / 1KB), $_.LastWriteTime) }
$answer = Read-Host 'Update this installation? Type Y then Enter'
if ($answer -notmatch '^[YyOo]') { throw 'Cancelled.' }

$watchdog = Get-ScheduledTask -TaskName 'ORA-ITSM-Watchdog' -ErrorAction SilentlyContinue
$watchdogWasEnabled = $watchdog -and $watchdog.State -ne 'Disabled'
$serverScript = Join-Path $AppDir 'server\index.js'
$backup = "C:\ora-backup-$(Get-Date -Format yyyyMMdd-HHmmss)"

try {
  # ---------- 2. Stop (the watchdog is paused so it does not restart the app during the update) ----------
  Step 'Stopping ORA ITSM'
  if ($watchdogWasEnabled) { Disable-ScheduledTask -TaskName 'ORA-ITSM-Watchdog' | Out-Null; Write-Host '  watchdog paused' }
  if ($appTask) { Stop-ScheduledTask -TaskName 'ORA-ITSM' -ErrorAction SilentlyContinue }
  Start-Sleep -Seconds 1
  Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and ($_.CommandLine.IndexOf($serverScript, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
      ($_.CommandLine -match 'server[\\/]index\.js' -and -not $appTask)) } |
    ForEach-Object { Write-Host "  stopping node.exe (PID $($_.ProcessId))"; Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Seconds 3

  # ---------- 3. Backup (app stopped: database, WAL and attachments are consistent) ----------
  Step 'Backing up the data'
  New-Item -ItemType Directory -Force $backup | Out-Null
  Copy-Item (Join-Path $AppDir 'data') (Join-Path $backup 'data') -Recurse -Force
  if (Test-Path (Join-Path $AppDir '.env')) { Copy-Item (Join-Path $AppDir '.env') $backup -Force }
  Write-Host "  backup: $backup"

  # ---------- 4. Download and replace the code ----------
  Step "Downloading the new version ($Branch)"
  $tmp = Join-Path $env:TEMP "ora-update-$(Get-Date -Format yyyyMMddHHmmss)"
  New-Item -ItemType Directory -Force $tmp | Out-Null
  $zip = Join-Path $tmp 'ora.zip'
  Invoke-WebRequest "https://github.com/medfer/ORA-ITSM/archive/refs/heads/$Branch.zip" -OutFile $zip -UseBasicParsing
  Expand-Archive $zip (Join-Path $tmp 'src') -Force
  $src = (Get-ChildItem (Join-Path $tmp 'src') -Directory | Select-Object -First 1).FullName

  Step 'Replacing the code (data, .env, logs, backups and node_modules are kept)'
  robocopy $src $AppDir /E /XD data node_modules backups logs .git /XF .env /NFL /NDL /NJH /NJS /NP | Out-Null
  if ($LASTEXITCODE -ge 8) { throw "File copy failed (robocopy code $LASTEXITCODE)" }
  Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue

  # ---------- 5. Dependencies ----------
  Step 'Installing dependencies'
  Push-Location $AppDir
  $ErrorActionPreference = 'Continue'   # npm writes notices on stderr
  & npm.cmd install --omit=dev --no-audit --no-fund --loglevel=error 2>&1 | ForEach-Object { Write-Host "  $_" }
  $npmCode = $LASTEXITCODE
  $ErrorActionPreference = 'Stop'
  Pop-Location
  if ($npmCode -ne 0) { throw 'npm install failed' }
} finally {
  # ---------- 6. Restart, even if something above failed ----------
  Step 'Starting ORA ITSM'
  if ($appTask) { Start-ScheduledTask -TaskName 'ORA-ITSM' }
  else { Start-Process -FilePath (Join-Path $AppDir 'start-windows.bat') -WorkingDirectory $AppDir }
  if ($watchdogWasEnabled) { Enable-ScheduledTask -TaskName 'ORA-ITSM-Watchdog' | Out-Null; Write-Host '  watchdog re-enabled' }
  $ok = $false
  for ($i = 0; $i -lt 45 -and -not $ok; $i++) {
    Start-Sleep -Seconds 1
    try { $ok = (Invoke-WebRequest 'http://127.0.0.1:8080/api/health' -UseBasicParsing -TimeoutSec 2).StatusCode -eq 200 } catch { }
  }
  if ($ok) { Write-Host 'ORA ITSM is online.' -ForegroundColor Green }
  else { Write-Host "ORA ITSM is not answering yet - check the newest files in $AppDir\logs" -ForegroundColor Red }
  if (Test-Path $backup) { Write-Host "Backup of your data: $backup" -ForegroundColor Green }
}
Write-Host "`nDone. Open https://ora-itsm.duckdns.org and press Ctrl+F5." -ForegroundColor Green
