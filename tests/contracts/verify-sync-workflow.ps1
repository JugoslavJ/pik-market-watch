#requires -Version 7
param(
  [ValidateSet('success', 'build-failure', 'scrape-failure', 'dump-failure', 'restore-failure', 'stale-dependencies', 'attached-dependencies', 'running-dependencies', 'delta', 'delta-rejected', 'database-stopped', 'history-loss', 'pull', 'pull-failure')]
  [string]$Scenario
)
$ErrorActionPreference = 'Stop'

# Execute the real sync workflow in a disposable checkout. Replace only the
# external Docker command and SSH transport; no engine or host is contacted.
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$fixtureRoot = Join-Path $tempRoot ('olx-sync-test-' + [Guid]::NewGuid().ToString('N'))
$originalLocation = Get-Location
$global:SyncVerificationCommands = [Collections.Generic.List[string]]::new()
$global:SyncVerificationScenario = $Scenario
$global:SyncVerificationRoot = $fixtureRoot

function global:docker {
  # A simple function preserves native CLI flags such as -d and -T; an
  # advanced function would bind them as PowerShell common parameters.
  [string[]]$DockerArguments = $args
  $global:LASTEXITCODE = 0
  $command = $DockerArguments -join ' '
  $global:SyncVerificationCommands.Add($command)
  if ($command -eq 'info --format ok') { return 'ok' }
  if ($command -like 'compose --profile scrape ps -aq *') {
    if ($global:SyncVerificationScenario -like '*-dependencies') { return ('fixture-' + $DockerArguments[-1]) }
    return
  }
  if ($DockerArguments[0] -eq 'inspect') {
    if ($DockerArguments[2] -eq '{{.State.Status}}') {
      if ($global:SyncVerificationScenario -eq 'running-dependencies') { return 'running' }
      return 'exited'
    }
    if ($global:SyncVerificationScenario -eq 'attached-dependencies') { return '{"backend":{"NetworkID":"live-network"}}' }
    return '{"backend":{"NetworkID":""}}'
  }
  if ($command -like 'rm -f fixture-*') { return }
  if ($command -eq 'compose ps --status running -q db') {
    if ($global:SyncVerificationScenario -eq 'database-stopped') { return }
    return 'fixture-db'
  }
  if ($command -like 'compose exec -T db bash -s create *') {
    $backups = Join-Path $global:SyncVerificationRoot 'backups'
    [IO.File]::WriteAllText((Join-Path $backups 'olx-sync-state.next.tsv'), 'next')
    if ($global:SyncVerificationScenario -like 'delta*' -or $global:SyncVerificationScenario -eq 'history-loss') {
      [IO.File]::WriteAllText((Join-Path $backups 'olx-sync-delta.tsv'), 'delta')
    }
    return
  }
  if ($command -eq 'compose --profile scrape ps --status running -q scraper') {
    return 'fixture-scraper'
  }
  if ($command -eq 'compose --profile scrape build scraper' -and
      $global:SyncVerificationScenario -eq 'build-failure') {
    $global:LASTEXITCODE = 7
    return
  }
  if ($command -eq 'compose --profile scrape run --rm scraper node src/index.js --once' -and
      $global:SyncVerificationScenario -eq 'scrape-failure') {
    $global:LASTEXITCODE = 8
    return
  }
  if ($command -like 'compose exec -T db bash -s replace /backups/olx-pull-*.dump') { return }
  if ($command.Contains('pg_dump')) {
    if ($global:SyncVerificationScenario -eq 'dump-failure') {
      $global:LASTEXITCODE = 9
      return
    }
    $dumpFile = Join-Path $global:SyncVerificationRoot ('backups/' + [IO.Path]::GetFileName($DockerArguments[-1]))
    [IO.File]::WriteAllBytes($dumpFile, [byte[]]::new(30000))
    return
  }
  if ($command -notin @(
      'compose up -d --wait db',
      'compose exec -T db bash /docker-entrypoint-initdb.d/zz-database-roles.sh',
      'compose stop db',
      'compose --profile scrape build scraper',
      'compose --profile scrape stop scraper',
      'compose --profile scrape run --rm scraper node src/index.js --once',
      'compose --profile scrape start scraper'
    )) { throw "Unexpected Docker command: $command" }
}

function Assert-Condition([bool]$condition, [string]$message) {
  if (-not $condition) { throw $message }
}

try {
  New-Item -ItemType Directory -Path (Join-Path $fixtureRoot 'scripts') -Force | Out-Null
  New-Item -ItemType Directory -Path (Join-Path $fixtureRoot 'backups') -Force | Out-Null
  New-Item -ItemType Directory -Path (Join-Path $fixtureRoot 'db') -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $repoRoot 'db/sync-delta.sh') -Destination (Join-Path $fixtureRoot 'db')
  $sourceFile = Join-Path $repoRoot 'scripts/sync-to-instance.ps1'
  $tokens = $null
  $parseErrors = $null
  $ast = [Management.Automation.Language.Parser]::ParseFile($sourceFile, [ref]$tokens, [ref]$parseErrors)
  Assert-Condition ($parseErrors.Count -eq 0) 'Sync script has PowerShell syntax errors'
  $mocks = @{ 'Invoke-SshRestore' = @'
function Invoke-SshRestore([string]$uploadPath) {
  if ($uploadPath -like '*olx-sync-delta.tsv') {
    $global:SyncVerificationCommands.Add('ssh-delta')
    if ($global:SyncVerificationScenario -eq 'delta-rejected') { throw 'mock delta rejected' }
    if ($global:SyncVerificationScenario -eq 'history-loss') { throw 'HISTORY_LOSS: mock' }
    return 'RESTORE_OK'
  }
  $global:SyncVerificationCommands.Add('ssh-restore')
  if ((Get-Item -LiteralPath $uploadPath).Length -ne 30000) { throw 'Unexpected dump upload' }
  if ($global:SyncVerificationScenario -eq 'restore-failure') { throw 'mock restore failed' }
  return 'RESTORE_STAGE dashboard-query-check 2s', 'Checked sync chart: fixture', 'RESTORE_OK'
}
'@; 'Receive-SshDump' = @'
function Receive-SshDump([string]$downloadPath) {
  $global:SyncVerificationCommands.Add('ssh-pull')
  if ($global:SyncVerificationScenario -eq 'pull-failure') { throw 'mock download failed' }
  [IO.File]::WriteAllBytes($downloadPath, [byte[]]::new(30000))
}
'@ }
  $source = [IO.File]::ReadAllText($sourceFile)
  # Replace from the end so earlier offsets stay valid.
  $transports = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $mocks.ContainsKey($node.Name)
  }, $true) | Sort-Object { $_.Extent.StartOffset } -Descending)
  Assert-Condition ($transports.Count -eq 2) 'SSH transport functions were not found'
  foreach ($transport in $transports) {
    $source = $source.Substring(0, $transport.Extent.StartOffset) + $mocks[$transport.Name] +
      $source.Substring($transport.Extent.EndOffset)
  }
  $fixtureScript = Join-Path $fixtureRoot 'scripts/sync-to-instance.ps1'
  [IO.File]::WriteAllText($fixtureScript, $source)
  $env:OLX_INSTANCE_HOST = 'fixture.invalid'
  $env:OLX_SSH_USER = 'fixture-user'
  $env:OLX_SYNC_KEY = Join-Path $fixtureRoot 'fixture-key'
  $env:OLX_KNOWN_HOSTS_FILE = ''
  [IO.File]::WriteAllText($env:OLX_SYNC_KEY, 'fixture-key')
  $failure = $null
  $options = if ($Scenario -like 'pull*') { @{ Pull = $true } } else { @{} }
  try { & $fixtureScript @options | Out-Null } catch { $failure = $_ }

  $commands = $global:SyncVerificationCommands
  $buildAt = $commands.IndexOf('compose --profile scrape build scraper')
  $stopAt = $commands.IndexOf('compose --profile scrape stop scraper')
  $scrapeAt = $commands.IndexOf('compose --profile scrape run --rm scraper node src/index.js --once')
  $resumeAt = $commands.IndexOf('compose --profile scrape start scraper')
  $restoreAt = $commands.IndexOf('ssh-restore')
  $deltaAt = $commands.IndexOf('ssh-delta')
  $dumps = @($commands | Where-Object { $_.Contains('pg_dump') }).Count
  $stateFile = Join-Path $fixtureRoot 'backups/olx-sync-state.tsv'
  $log = @(Get-Content -LiteralPath (Join-Path $fixtureRoot 'logs/sync.log'))
  # Only a sync that started the database stops it, and only once finished.
  $stopDbAt = $commands.IndexOf('compose stop db')
  Assert-Condition (($stopDbAt -ge 0) -eq ($Scenario -eq 'database-stopped')) 'Database was not left as it was found'
  if ($stopDbAt -ge 0) { Assert-Condition ($stopDbAt -eq $commands.Count - 1) 'Database stopped before the sync ended' }
  # The next sync may only build on a state the instance confirmed.
  Assert-Condition ((Test-Path -LiteralPath $stateFile) -eq ($null -eq $failure)) 'Synced state does not match the outcome'
  if ($failure) {
    Assert-Condition (@($log | Where-Object { $_ -match 'sync failed: ' }).Count -eq 1) 'Failure reason was not logged'
  }
  if ($Scenario -like 'pull*') {
    Assert-Condition ($buildAt -eq -1 -and $scrapeAt -eq -1 -and $restoreAt -eq -1 -and $deltaAt -eq -1) 'Pull must not scrape or send anything'
    $pullAt = $commands.IndexOf('ssh-pull')
    $backupAt = $commands.FindIndex([Predicate[string]] { param($c) $c.Contains('pg_dump') -and $c.Contains('olx-before-pull-') })
    $replaceAt = $commands.FindIndex([Predicate[string]] { param($c) $c.Contains('bash -s replace') })
    Assert-Condition ($stopAt -ge 0 -and $stopAt -lt $pullAt -and $pullAt -lt $resumeAt) 'Scraper was not paused around the pull'
    if ($Scenario -eq 'pull') {
      Assert-Condition ($null -eq $failure) "Pull failed: $failure"
      Assert-Condition ($pullAt -lt $backupAt -and $backupAt -lt $replaceAt) 'Local database must be backed up before it is replaced'
    } else {
      Assert-Condition ($null -ne $failure -and $replaceAt -eq -1) 'Failed download replaced the local database'
    }
    Assert-Condition (@(Get-ChildItem (Join-Path $fixtureRoot 'backups') -Filter 'olx-pull-*').Count -eq 0) 'Downloaded dump was not removed'
    Write-Output "Sync workflow verified: $Scenario"
    return
  }
  Assert-Condition ($buildAt -ge 0) 'Images were not rebuilt'
  if ($Scenario -eq 'build-failure') {
    Assert-Condition ($failure.Exception.Message -match 'image build failed') 'Build failure was not propagated'
    Assert-Condition ($stopAt -eq -1 -and $scrapeAt -eq -1 -and $restoreAt -eq -1) 'Failed build continued the sync'
  } else {
    $readyAt = $commands.IndexOf('compose up -d --wait db')
    $ownershipAt = $commands.IndexOf('compose exec -T db bash /docker-entrypoint-initdb.d/zz-database-roles.sh')
    Assert-Condition ($buildAt -lt $readyAt -and $readyAt -lt $ownershipAt -and $ownershipAt -lt $stopAt) "Build/database/ownership order changed: $($commands -join '; '); failure=$failure"
    Assert-Condition ($stopAt -lt $scrapeAt -and $scrapeAt -lt $resumeAt) 'Scraper was not paused and restored around sync'
    Assert-Condition (($commands | Where-Object { $_ -eq 'compose --profile scrape start scraper' }).Count -eq 1) 'Scraper must resume exactly once'
    if ($Scenario -eq 'delta') {
      Assert-Condition ($null -eq $failure) "Incremental sync failed: $failure"
      Assert-Condition ($scrapeAt -lt $deltaAt -and $deltaAt -lt $resumeAt) 'Delta ran outside the paused snapshot window'
      Assert-Condition ($dumps -eq 0 -and $restoreAt -eq -1) 'Incremental sync also sent a full dump'
    } elseif ($Scenario -in @('success', 'delta-rejected', 'database-stopped') -or $Scenario -like '*-dependencies') {
      Assert-Condition ($null -eq $failure) "Successful sync failed: $failure"
      Assert-Condition ($scrapeAt -lt $restoreAt -and $restoreAt -lt $resumeAt) 'Restore ran outside the paused snapshot window'
      if ($Scenario -eq 'delta-rejected') { Assert-Condition ($deltaAt -ge 0 -and $deltaAt -lt $restoreAt) 'Rejected delta must be retried as a full dump' }
      Assert-Condition (($log | Where-Object { $_ -match 'remote: RESTORE_STAGE dashboard-query-check 2s' }).Count -eq 1) 'Remote timings were not logged exactly once'
      Assert-Condition (($log | Where-Object { $_ -match 'remote: Checked sync chart: fixture' }).Count -eq 1) 'Remote chart output was lost'
      Assert-Condition (($log | Where-Object { $_ -match 'remote: RESTORE_OK' }).Count -eq 1) 'Restore protocol was not saved'
      if ($Scenario -eq 'stale-dependencies') {
        foreach ($service in 'db', 'migrator') {
          $removeAt = $commands.IndexOf("rm -f fixture-$service")
          Assert-Condition ($removeAt -ge 0 -and $removeAt -lt $buildAt) 'Stale dependency must be removed before rebuilding'
        }
      } else {
        Assert-Condition (($commands | Where-Object { $_ -like 'rm -f fixture-*' }).Count -eq 0) 'Attached or running dependencies must be preserved'
      }
    } else {
      Assert-Condition ($null -ne $failure) 'Failure did not abort sync'
      if ($Scenario -eq 'history-loss') {
        Assert-Condition ($deltaAt -ge 0 -and $dumps -eq 0 -and $restoreAt -eq -1) 'Refused history loss must not be retried as a full dump'
        Assert-Condition (@($log | Where-Object { $_ -match '-Pull' }).Count -eq 1) 'Refusal did not explain how to recover'
      } elseif ($Scenario -in @('scrape-failure', 'dump-failure')) {
        Assert-Condition ($restoreAt -eq -1) 'Failed local collection or dump contacted the instance'
      } else {
        Assert-Condition ($restoreAt -ge 0 -and $restoreAt -lt $resumeAt) 'Remote failure did not resume the scraper'
      }
    }
  }
  Write-Output "Sync workflow verified: $Scenario"
} finally {
  Set-Location $originalLocation
  $resolvedFixture = [IO.Path]::GetFullPath($fixtureRoot)
  if (-not $resolvedFixture.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -or
      [IO.Path]::GetFileName($resolvedFixture) -notlike 'olx-sync-test-*') {
    throw 'Unexpected fixture cleanup path'
  }
  if (Test-Path -LiteralPath $resolvedFixture) {
    Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
  }
  Remove-Item -LiteralPath 'Function:\docker' -ErrorAction SilentlyContinue
}
