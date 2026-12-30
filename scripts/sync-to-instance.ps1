#requires -Version 7
# Scrape locally, then send the rows changed since the last sync to the instance.
# Falls back to a full dump on the first run, after schema changes, or when the
# instance rejects the delta; -Full forces one. Only the database container is used,
# and it is stopped again unless it was already running.
#
# The instance refuses a sync from a database that lacks history it has.
#   -Pull               replace the local database with the instance's copy, without scraping
#   -AllowHistoryLoss   overwrite the instance anyway, with a full dump
# Required user environment: OLX_INSTANCE_HOST, OLX_SSH_USER, OLX_SYNC_KEY.
param([switch]$Full, [switch]$Pull, [switch]$AllowHistoryLoss)
$ErrorActionPreference = 'Stop'
if ($Pull -and ($Full -or $AllowHistoryLoss)) { throw '-Pull cannot be combined with -Full or -AllowHistoryLoss' }
$syncLog = Join-Path (Split-Path -Parent $PSScriptRoot) 'logs\sync.log'
function Write-SyncLog([string[]]$messages) {
  $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
  $lines = @($messages | ForEach-Object { "[$timestamp] $_" })
  Write-Output $lines
  try {   # scheduled runs have no console - keep an on-disk trail too
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $syncLog) | Out-Null
    Add-Content -LiteralPath $syncLog -Value $lines -ErrorAction Stop
  } catch { }
}
function Log([string]$m) { Write-SyncLog @($m) }
# Scheduled runs show no error output, so record why a sync stopped.
trap { Log "sync failed: $($_.Exception.Message)"; break }

foreach ($e in 'OLX_INSTANCE_HOST', 'OLX_SSH_USER', 'OLX_SYNC_KEY') {
  if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($e))) {
    throw "missing config: set the $e user environment variable, e.g. [Environment]::SetEnvironmentVariable('$e', '<value>', 'User')"
  }
}
$InstanceHost = $env:OLX_INSTANCE_HOST
$SshUser      = $env:OLX_SSH_USER
$KeyPath      = $env:OLX_SYNC_KEY
if (-not (Test-Path -LiteralPath $KeyPath)) { throw "sync key not found: $KeyPath" }

# OLX_KNOWN_HOSTS_FILE enables strict host-key checks; otherwise trust the first connection.
$knownHostArgs = @('-o', 'StrictHostKeyChecking=accept-new')
if ($env:OLX_KNOWN_HOSTS_FILE) {
  if (-not (Test-Path -LiteralPath $env:OLX_KNOWN_HOSTS_FILE)) {
    throw "OLX_KNOWN_HOSTS_FILE points to a missing file: $($env:OLX_KNOWN_HOSTS_FILE)"
  }
  $knownHostArgs = @('-o', "UserKnownHostsFile=$($env:OLX_KNOWN_HOSTS_FILE)",
                     '-o', 'StrictHostKeyChecking=yes')
}
$sshArgs = @('-i', $KeyPath, '-o', 'BatchMode=yes') + $knownHostArgs +
           @('-C', '-o', 'ServerAliveInterval=30')

function New-SshProcess([string]$option) {
  $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
  $startInfo.FileName = 'ssh'
  $startInfo.UseShellExecute = $false
  $startInfo.RedirectStandardInput = $true
  $startInfo.RedirectStandardOutput = $true
  $startInfo.RedirectStandardError = $true
  foreach ($arg in $sshArgs) { [void]$startInfo.ArgumentList.Add($arg) }
  [void]$startInfo.ArgumentList.Add("$SshUser@$InstanceHost")
  [void]$startInfo.ArgumentList.Add("./db/remote-restore.sh $option".Trim())
  $ssh = [System.Diagnostics.Process]::new()
  $ssh.StartInfo = $startInfo
  return $ssh
}

# Copy bytes directly; a PowerShell byte pipeline is too slow and corrupts archives.
function Receive-SshDump([string]$downloadPath) {
  $ssh = New-SshProcess '--pull'
  $file = $null
  try {
    if (-not $ssh.Start()) { throw 'could not start ssh' }
    $ssh.StandardInput.Close()
    $stderrTask = $ssh.StandardError.ReadToEndAsync()
    $file = [System.IO.File]::Create($downloadPath)
    $ssh.StandardOutput.BaseStream.CopyTo($file, 1MB)
    $ssh.WaitForExit()
    if ($ssh.ExitCode -ne 0) {
      throw "download failed (ssh exit $($ssh.ExitCode)): $($stderrTask.GetAwaiter().GetResult().Trim())"
    }
  } finally {
    if ($file) { $file.Dispose() }
    $ssh.Dispose()
  }
}

function Invoke-SshRestore([string]$uploadPath) {
  $ssh = New-SshProcess $(if ($AllowHistoryLoss) { '--allow-history-loss' })
  $input = $null
  try {
    if (-not $ssh.Start()) { throw 'could not start ssh' }
    # Drain both output pipes during upload to avoid deadlocking SSH.
    $stdoutTask = $ssh.StandardOutput.ReadToEndAsync()
    $stderrTask = $ssh.StandardError.ReadToEndAsync()
    $input = [System.IO.File]::OpenRead($uploadPath)
    $input.CopyTo($ssh.StandardInput.BaseStream, 1MB)
    $ssh.StandardInput.Close()
    # Status output must not become part of the captured restore protocol.
    Log 'upload complete; waiting for remote validation and restore...' | Out-Host
    $ssh.WaitForExit()
    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $output = @($stdout, $stderr) -join "`n"
    if ($ssh.ExitCode -ne 0) {
      throw "remote restore failed (ssh exit $($ssh.ExitCode)): $($output.Trim())"
    }
    return $output -split "`r?`n" | Where-Object { $_ }
  } finally {
    if ($input) { $input.Dispose() }
    $ssh.Dispose()
  }
}

$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

# Scheduled runs may start before Docker Desktop.
function Test-DockerEngine { docker info --format ok *> $null; return ($LASTEXITCODE -eq 0) }
if (-not (Test-DockerEngine)) {
  Log 'docker engine not reachable - starting Docker Desktop...'
  $dd = @("$env:ProgramFiles\Docker\Docker\Docker Desktop.exe",
          "$env:LOCALAPPDATA\Programs\DockerDesktop\Docker Desktop.exe") |
        Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
  if (-not $dd) { throw 'docker engine is down and Docker Desktop.exe was not found - start it manually once' }
  Start-Process $dd
  $deadline = (Get-Date).AddMinutes(4)
  while (-not (Test-DockerEngine)) {
    if ((Get-Date) -gt $deadline) { throw 'docker engine did not come up within 4 minutes' }
    Start-Sleep -Seconds 5
  }
  Log 'docker engine ready.'
}

# Remove stopped Compose containers whose stale network configuration prevents startup.
function Remove-StaleComposeContainer([string]$service) {
  $id = (& docker compose --profile scrape ps -aq $service 2>$null |
    Select-Object -First 1)
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($id)) { return }
  $id = $id.Trim()

  $status = (& docker inspect --format '{{.State.Status}}' $id 2>$null |
    Select-Object -First 1)
  if ($LASTEXITCODE -ne 0 -or $status.Trim() -notin @('created', 'exited', 'dead')) {
    return
  }

  $networks = (& docker inspect --format '{{json .NetworkSettings.Networks}}' $id 2>$null |
    Select-Object -First 1)
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($networks)) { return }
  try { $networkInfo = $networks.Trim() | ConvertFrom-Json -ErrorAction Stop }
  catch { return }
  $attached = @($networkInfo.PSObject.Properties.Value |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_.NetworkID) })
  if ($attached.Count -gt 0) { return }

  Log "removing stale Compose container $service ($id) with no network endpoint..."
  docker rm -f $id *> $null
  if ($LASTEXITCODE -ne 0) {
    throw "could not remove stale Compose container $service ($id)"
  }
}

# Upload a delta or a dump and require the instance's success line.
function Send-ToInstance([string]$uploadPath) {
  Log ('streaming {0:N0} bytes to the instance and restoring...' -f (Get-Item $uploadPath).Length)
  $remoteTimer = [Diagnostics.Stopwatch]::StartNew()
  $out = Invoke-SshRestore $uploadPath
  Log ('remote processing finished in {0:N1}s' -f $remoteTimer.Elapsed.TotalSeconds)
  Write-SyncLog @($out | ForEach-Object { "remote: $_" })
  if (($out -join "`n") -notmatch 'RESTORE_OK') {
    throw 'remote restore did not report RESTORE_OK - check the instance'
  }
}

# Run db/sync-delta.sh inside the database container.
function Invoke-DatabaseScript {
  Get-Content -Raw -LiteralPath (Join-Path $root 'db/sync-delta.sh') | docker compose exec -T db bash -s @args
}

function Save-LocalDump([string]$name) {
  docker compose exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" -Fc -Z zstd:9 -f "$1" "$POSTGRES_DB"' sh "/backups/$name"
  if ($LASTEXITCODE -ne 0) { throw "pg_dump failed (exit $LASTEXITCODE)" }
}

function Repair-DatabaseRoles {
  docker compose exec -T db bash /docker-entrypoint-initdb.d/zz-database-roles.sh
  if ($LASTEXITCODE -ne 0) { throw "database ownership repair failed (exit $LASTEXITCODE)" }
}

# The state file holds a hash of every row as of the last successful sync.
$state     = Join-Path $root 'backups/olx-sync-state.tsv'
$nextState = Join-Path $root 'backups/olx-sync-state.next.tsv'
$delta     = Join-Path $root 'backups/olx-sync-delta.tsv'
function Compare-Database {
  Invoke-DatabaseScript create /backups/olx-sync-state.tsv /backups/olx-sync-state.next.tsv /backups/olx-sync-delta.tsv
  if ($LASTEXITCODE -ne 0) { throw "could not compare the database (exit $LASTEXITCODE)" }
}

# Replace the local database with the instance's copy; the old one is kept as a dump.
function Update-FromInstance {
  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  $pulled = Join-Path $root "backups/olx-pull-$stamp.dump"
  try {
    Log 'downloading the instance database...'
    Receive-SshDump $pulled
    if ((Get-Item $pulled).Length -lt 20000) { throw 'downloaded dump is suspiciously small - local database unchanged' }
    Log "saving the local database to backups/olx-before-pull-$stamp.dump..."
    Save-LocalDump "olx-before-pull-$stamp.dump"
    Log 'replacing the local database...'
    Invoke-DatabaseScript replace "/backups/olx-pull-$stamp.dump"
    if ($LASTEXITCODE -ne 0) { throw "could not restore the downloaded dump (exit $LASTEXITCODE)" }
    Repair-DatabaseRoles
    # The two copies now match, so the next sync can be incremental.
    Remove-Item -LiteralPath $state -Force -ErrorAction SilentlyContinue
    Compare-Database
    Move-Item -LiteralPath $nextState -Destination $state -Force
  } finally {
    Remove-Item -LiteralPath $pulled -Force -ErrorAction SilentlyContinue
  }
  Log 'pull complete - local database matches the instance.'
}

$runningDb = docker compose ps --status running -q db
if ($LASTEXITCODE -ne 0) { throw "could not inspect the database container (exit $LASTEXITCODE)" }
$dbWasRunning = -not [string]::IsNullOrWhiteSpace($runningDb)

Remove-StaleComposeContainer 'db'
Remove-StaleComposeContainer 'migrator'

if (-not $Pull) {
  # The migrator runs from the same image.
  Log 'building scraper image from current source...'
  docker compose --profile scrape build scraper
  if ($LASTEXITCODE -ne 0) { throw "scraper image build failed (exit $LASTEXITCODE)" }
}

$scraperWasRunning = $false
try {
  Log 'starting database and ensuring migration ownership...'
  docker compose up -d --wait db
  if ($LASTEXITCODE -ne 0) { throw "database failed to become healthy (exit $LASTEXITCODE)" }
  Repair-DatabaseRoles

  # Pause an existing scraper through the snapshot window; restore its state on failure.
  $runningScraper = (& docker compose --profile scrape ps --status running -q scraper 2>$null |
    Select-Object -First 1)
  if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($runningScraper)) {
    Log "pausing running scraper ($($runningScraper.Trim())) for sync..."
    docker compose --profile scrape stop scraper
    if ($LASTEXITCODE -ne 0) { throw "could not stop the running scraper (exit $LASTEXITCODE)" }
    $scraperWasRunning = $true
  }

  if ($Pull) {
    Update-FromInstance
    return
  }

  Log 'scraping (full cycle, all searches)...'
  docker compose --profile scrape run --rm scraper node src/index.js --once 2>&1 |
    Tee-Object -Variable scrapeOutput | Out-Host
  if ($LASTEXITCODE -ne 0) {
    $scrapeExit = $LASTEXITCODE
    Write-SyncLog @($scrapeOutput | Select-Object -Last 10 | ForEach-Object { "scraper: $_" })
    throw "scrape failed (exit $scrapeExit) - instance left untouched; retry later"
  }

  if ($Full -or $AllowHistoryLoss) { Remove-Item -LiteralPath $state -Force -ErrorAction SilentlyContinue }
  Log 'comparing the database with the last synced state...'
  Compare-Database

  $synced = $false
  if (Test-Path -LiteralPath $delta) {
    try {
      Send-ToInstance $delta
      $synced = $true
    } catch {
      # A full dump would lose the same history.
      if ($_.Exception.Message -match 'HISTORY_LOSS') { throw }
      Log "incremental sync failed, sending a full dump instead: $($_.Exception.Message)"
    }
    Remove-Item -LiteralPath $delta -Force
  }

  if (-not $synced) {
    Log 'dumping database...'
    $dumpName = "olx-sync-$(Get-Date -Format 'yyyyMMdd-HHmmss').dump"
    Save-LocalDump $dumpName
    $dump = Join-Path $root "backups/$dumpName"
    if ((Get-Item $dump).Length -lt 20000) { throw "dump suspiciously small - aborting" }
    Send-ToInstance $dump
    # Prune successful dumps; failed runs keep their archives for diagnosis.
    Get-ChildItem (Join-Path $root 'backups') -Filter 'olx-sync-*.dump' |
      Sort-Object Name -Descending | Select-Object -Skip 3 | ForEach-Object {
        Log "pruning superseded local dump: $($_.Name)"
        Remove-Item -LiteralPath $_.FullName -Force
      }
  }

  Move-Item -LiteralPath $nextState -Destination $state -Force
  Log 'sync complete - instance database updated.'
} catch {
  if ($_.Exception.Message -match 'HISTORY_LOSS') {
    Log 'the instance has history this database lacks; run sync-to-instance.ps1 -Pull to start from its copy, or -AllowHistoryLoss to overwrite it'
  }
  throw
} finally {
  if ($scraperWasRunning) {
    Log 'resuming scraper service after sync...'
    docker compose --profile scrape start scraper
    if ($LASTEXITCODE -ne 0) {
      Log "WARNING: could not resume scraper service (exit $LASTEXITCODE)"
    }
  }
  if (-not $dbWasRunning) {
    Log 'stopping the database started for this sync...'
    docker compose stop db
    if ($LASTEXITCODE -ne 0) { Log "WARNING: could not stop the database (exit $LASTEXITCODE)" }
  }
}