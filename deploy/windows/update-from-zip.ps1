<#
.SYNOPSIS
  Updates an ORA ITSM installation that was installed from a ZIP (no git), keeping ALL data.
  - finds the installation (the folder whose data\ora-itsm.db is the real database), or uses -AppDir
  - backs up the data folder (database + attachments) and .env
  - stops the running application
  - downloads the new version and replaces ONLY the code (data, .env, node_modules are never touched)
  - reinstalls dependencies and restarts the application

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File update-from-zip.ps1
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

# ---------- 1. Find the installation ----------
Step 'Looking for the ORA ITSM installation'
if (-not $AppDir) {
  # Size and last write include the -wal file (recent changes live there until SQLite checkpoints them)
  $dbs = Get-ChildItem -Path C:\ -Recurse -Filter ora-itsm.db -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Directory.Name -eq 'data' -and $_.FullName -notlike 'C:\ora-backup-*' -and (Test-Path (Join-Path $_.Directory.Parent.FullName 'server\index.js')) } |
    ForEach-Object {
      $wal = Get-Item ($_.FullName + '-wal') -ErrorAction SilentlyContinue
      $last = if ($wal -and $wal.LastWriteTime -gt $_.LastWriteTime) { $wal.LastWriteTime } else { $_.LastWriteTime }
      [pscustomobject]@{ File = $_; Size = $_.Length + $(if ($wal) { $wal.Length } else { 0 }); Last = $last }
    } | Sort-Object Last, Size -Descending
  if (-not $dbs) { throw 'No installation found. Run again with -AppDir "C:\path\to\ora-itsm".' }
  Write-Host 'Databases found (most recently used first):'
  $dbs | ForEach-Object { Write-Host ("  {0,8} KB  {1:dd/MM/yyyy HH:mm}  {2}" -f [math]::Round($_.Size / 1KB), $_.Last, $_.File.FullName) }
  $taskDir = (Get-ScheduledTask -TaskName 'ORA-ITSM' -ErrorAction SilentlyContinue).Actions.WorkingDirectory
  if ($taskDir) { Write-Host "Folder started automatically by the ORA-ITSM scheduled task: $taskDir" }
  $dbs = @($dbs | ForEach-Object { $_.File })
  $AppDir = $dbs[0].Directory.Parent.FullName
}
$AppDir = (Resolve-Path $AppDir).Path
if (-not (Test-Path (Join-Path $AppDir 'server\index.js'))) { throw "$AppDir is not an ORA ITSM folder." }
Write-Host "`nInstallation to update: $AppDir" -ForegroundColor Yellow
$answer = Read-Host 'Is this the folder with your real data? Type Y then Enter (N to cancel)'
if ($answer -notmatch '^[YyOo]') { throw 'Cancelled. Run again with -AppDir "C:\path\to\ora-itsm".' }

# ---------- 2. Backup ----------
Step 'Backing up the data'
$backup = "C:\ora-backup-$(Get-Date -Format yyyyMMdd-HHmmss)"
New-Item -ItemType Directory -Force $backup | Out-Null
if (Test-Path (Join-Path $AppDir 'data')) { Copy-Item (Join-Path $AppDir 'data') (Join-Path $backup 'data') -Recurse -Force }
if (Test-Path (Join-Path $AppDir '.env')) { Copy-Item (Join-Path $AppDir '.env') $backup -Force }
Write-Host "Backup: $backup"

# ---------- 3. Stop the application ----------
Step 'Stopping ORA ITSM'
$task = Get-ScheduledTask -TaskName 'ORA-ITSM' -ErrorAction SilentlyContinue
if ($task) { Stop-ScheduledTask -TaskName 'ORA-ITSM' }
Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" |
  Where-Object { $_.CommandLine -match 'server[\\/]index\.js' } |
  ForEach-Object { Write-Host "  stopping node (PID $($_.ProcessId))"; Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep -Seconds 2

# ---------- 4. Download and replace the code ----------
Step "Downloading the new version ($Branch)"
$tmp = Join-Path $env:TEMP "ora-update-$(Get-Date -Format yyyyMMddHHmmss)"
New-Item -ItemType Directory -Force $tmp | Out-Null
$zip = Join-Path $tmp 'ora.zip'
Invoke-WebRequest "https://github.com/medfer/ORA-ITSM/archive/refs/heads/$Branch.zip" -OutFile $zip -UseBasicParsing
Expand-Archive $zip (Join-Path $tmp 'src') -Force
$src = (Get-ChildItem (Join-Path $tmp 'src') -Directory | Select-Object -First 1).FullName

Step 'Replacing the code (data, .env and node_modules are kept)'
robocopy $src $AppDir /E /XD data node_modules backups /XF .env /NFL /NDL /NJH /NP | Out-Null
if ($LASTEXITCODE -ge 8) { throw "File copy failed (robocopy code $LASTEXITCODE). Your data is safe in $backup" }
Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue

# ---------- 5. Dependencies ----------
Step 'Installing dependencies'
Push-Location $AppDir
& npm.cmd install --omit=dev --no-audit --no-fund
$npmCode = $LASTEXITCODE
Pop-Location
if ($npmCode -ne 0) { throw 'npm install failed' }

# ---------- 6. Restart ----------
Step 'Starting ORA ITSM'
if ($task) {
  Start-ScheduledTask -TaskName 'ORA-ITSM'
} else {
  Start-Process -FilePath (Join-Path $AppDir 'start-windows.bat') -WorkingDirectory $AppDir
}
Start-Sleep -Seconds 6
try {
  $r = Invoke-WebRequest 'http://localhost:8080/api/meta' -UseBasicParsing -TimeoutSec 10
  Write-Host "Application is running (HTTP $($r.StatusCode))." -ForegroundColor Green
} catch {
  if ($_.Exception.Response) { Write-Host 'Application is running.' -ForegroundColor Green }
  else { Write-Host 'The application did not answer on http://localhost:8080 yet. Check its window for errors.' -ForegroundColor Yellow }
}
Write-Host "`nDone. Backup of your data: $backup" -ForegroundColor Green
Write-Host 'Open https://ora-itsm.duckdns.org and press Ctrl+F5.'
