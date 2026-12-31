# Fiesta SQL Server runtime -- recovery model and scheduled backups (Windows).
#
#   backup-sql.ps1 model    set the recovery model (DB_RECOVERY_MODEL)
#   backup-sql.ps1 once     back up every user database now, then clean up
#   backup-sql.ps1 log      back up the transaction logs now (POINT_IN_TIME_DAYS)
#   backup-sql.ps1 loop     back up whenever the newest backup is too old
#   backup-sql.ps1 restore-to <database> "2026-12-30 14:32:07" [<new name>]
#                           copy of the database as it was at that second
#
# setup-sql.ps1 runs `model` and starts `loop`. By hand:
#   docker exec <container> powershell -File C:\backup-sql.ps1 once
#
# Same behaviour as backup-sql.sh. Settings: see "Backups" in README.md.
param(
    [Parameter(Mandatory = $true)][ValidateSet('model', 'once', 'log', 'loop', 'restore-to')][string]$Action,
    [string]$Database, [string]$When, [string]$NewName
)

function Write-Log([string]$text) { Write-Host "[backup] $text" }
function Get-Setting([string]$name, [string]$default) {
    $v = [Environment]::GetEnvironmentVariable($name)
    if ($v) { $v } else { $default }
}
function Get-Number([string]$name, [int]$default) {
    $v = Get-Setting $name "$default"
    if ($v -notmatch '^\d{1,8}$') { Write-Log "ERROR: $name must be a whole number, not '$v'"; exit 2 }
    [int]$v
}

if (-not $env:SA_PASSWORD) { Write-Log 'ERROR: SA_PASSWORD not set'; exit 1 }
$instance = '.\SQLEXPRESS'
$model = (Get-Setting 'DB_RECOVERY_MODEL' 'SIMPLE').ToUpperInvariant()
$interval = Get-Number 'BACKUP_INTERVAL_MINUTES' 60
$keepHours = Get-Number 'BACKUP_KEEP_HOURS' 48
$keepDays = Get-Number 'BACKUP_KEEP_DAYS' 30
$pitDays = Get-Number 'POINT_IN_TIME_DAYS' 0
$logMinutes = Get-Number 'LOG_BACKUP_MINUTES' 5
$outDir = Get-Setting 'BACKUP_OUT_DIR' 'C:\sql-data\auto-backup'
$marker = Join-Path $outDir '.last-success'
$logMarker = Join-Path $outDir '.last-log'
# Point in time restore: log backups every few minutes, kept that many days. It
# needs FULL, and a daily backup from before the oldest moment to start from.
if ($pitDays -gt 0) {
    $model = 'FULL'
    $logMinutes = [Math]::Max($logMinutes, 1)
    if ($interval -eq 0) { $interval = 1440 }
    $keepDays = [Math]::Max($keepDays, $pitDays + 2)
}

# Rows as text, or $null after logging what SQL Server said.
function Invoke-Sql([string]$query) {
    $said = & sqlcmd -S $instance -U sa -P $env:SA_PASSWORD -C -b -h -1 -W -s '|' -Q "SET NOCOUNT ON; $query"
    if ($LASTEXITCODE -ne 0) {
        $script:sqlError = $said | Out-String
        if (-not $script:quiet) { Write-Log "SQL Server: $($script:sqlError)" }
        return $null
    }
    , @($said | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() })
}

# After a start SQL Server answers before all databases can be opened (error 904),
# msdb included. Opens each one; waits up to five minutes.
function Wait-Open {
    for ($i = 1; $i -le 60; $i++) {
        $script:quiet = $true
        $ok = $null -ne (Invoke-Sql ("DECLARE @s nvarchar(max) = N'SELECT TOP 1 1 FROM msdb.dbo.backupset; '; " +
            "SELECT @s += N'SELECT TOP 1 1 FROM ' + QUOTENAME(name) + N'.sys.objects; ' " +
            "FROM sys.databases WHERE database_id > 4 AND state IN (0, 2, 3); EXEC (@s)"))
        $script:quiet = $false
        if ($ok) { return }
        if ($i -eq 1) { Write-Log 'waiting for all databases to open...' }
        Start-Sleep -Seconds 5
    }
    Write-Log 'WARN: not all databases can be opened, going on with the others.'
}

# FULL keeps every change in the log until a LOG backup is made. Without those
# the log grows until the disk is full, so SIMPLE is the default here.
function Set-Model {
    if ($model -eq 'KEEP') { Write-Log 'DB_RECOVERY_MODEL=KEEP -- recovery models left as they are.'; return $true }
    if ($model -notin 'SIMPLE', 'FULL') { Write-Log "ERROR: DB_RECOVERY_MODEL must be SIMPLE, FULL or KEEP, not '$model'"; return $false }
    Wait-Open
    $failed = $false
    $rows = Invoke-Sql ("SELECT d.name, d.recovery_model_desc, " +
        "CASE WHEN EXISTS (SELECT 1 FROM msdb.dbo.backupset b " +
        "JOIN msdb.dbo.backupmediafamily m ON m.media_set_id = b.media_set_id " +
        "WHERE b.database_name = d.name AND b.type = 'L' AND m.physical_device_name NOT LIKE N'%[_]log.trn%' " +
        "AND b.backup_finish_date > DATEADD(day, -30, GETDATE())) THEN 1 ELSE 0 END, " +
        "(SELECT TOP 1 f.name FROM sys.master_files f WHERE f.database_id = d.database_id AND f.type = 1) " +
        "FROM sys.databases d WHERE d.database_id > 4 AND d.state = 0 AND d.source_database_id IS NULL")
    if ($null -eq $rows) { return $false }
    foreach ($row in $rows) {
        $db, $have, $chain, $logName = $row -split '\|'
        if ($have -eq $model) { continue }
        # Somebody else makes log backups of this one (ours are *_log.trn): switching would break their chain.
        if ($model -eq 'SIMPLE' -and $chain -eq '1') {
            Write-Log "'$db' stays ${have}: it had a log backup in the last 30 days."
            continue
        }
        $name = $db.Replace(']', ']]')
        if ($null -eq (Invoke-Sql "ALTER DATABASE [$name] SET RECOVERY $model")) { $failed = $true; continue }
        Write-Log "'$db': recovery model $have -> $model."
        # The old log is not needed any more: give the space back once.
        if ($model -eq 'SIMPLE') {
            $shrink = "CHECKPOINT; DBCC SHRINKFILE(N'$($logName.Replace("'", "''"))', 64) WITH NO_INFOMSGS;"
            if ($null -eq (Invoke-Sql "USE [$name]; $shrink $shrink")) { Write-Log "WARN: could not shrink the log of '$db'." }
        }
    }
    if ($model -eq 'FULL' -and $pitDays -eq 0) {
        Write-Log 'DB_RECOVERY_MODEL=FULL: this image makes NO log backups. Schedule BACKUP LOG yourself or the logs fill the disk.'
    }
    -not $failed
}

# Everything of the last BACKUP_KEEP_HOURS, then the first of each day for
# BACKUP_KEEP_DAYS. Touches only files with our own name pattern, never the newest.
function Remove-OldBackups([string]$db, [string]$dir) {
    $pattern = '^' + [regex]::Escape($db) + '_(\d{8}_\d{6})\.bak$'
    $files = @(Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Name -match $pattern } | Sort-Object Name)
    $lastDay = ''
    $now = Get-Date
    for ($i = 0; $i -lt $files.Count - 1; $i++) {
        $stamp = [regex]::Match($files[$i].Name, $pattern).Groups[1].Value
        $taken = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($stamp, 'yyyyMMdd_HHmmss', [cultureinfo]::InvariantCulture, 'None', [ref]$taken)) { continue }
        $age = $now - $taken
        $day = $stamp.Substring(0, 8)
        if ($day -ne $lastDay) {
            $lastDay = $day
            if ($age.TotalDays -le $keepDays) { continue }
        }
        if ($age.TotalHours -le $keepHours) { continue }
        Remove-Item -LiteralPath $files[$i].FullName -Force
    }
}

# Our files of one kind ('.bak' or '_log.trn') with the time in their name, oldest first.
function Get-Backups([string]$db, [string]$ending) {
    $pattern = '^' + [regex]::Escape($db) + '_(\d{8}_\d{6})' + [regex]::Escape($ending) + '$'
    Get-ChildItem -LiteralPath (Join-Path $outDir $db) -File -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
        $taken = [datetime]::MinValue
        if ($_.Name -match $pattern -and [datetime]::TryParseExact($Matches[1], 'yyyyMMdd_HHmmss', [cultureinfo]::InvariantCulture, 'None', [ref]$taken)) {
            [pscustomobject]@{ Path = $_.FullName; Name = $_.Name; Taken = $taken; Finished = $_.LastWriteTime }
        }
    }
}

# Log files older than the last full backup before the wanted time span.
function Remove-OldLogs([string]$db) {
    $from = (Get-Date).AddDays(-$pitDays)
    $base = Get-Backups $db '.bak' | Where-Object { $_.Taken -le $from } | Select-Object -Last 1
    if (-not $base) { return }
    Get-Backups $db '_log.trn' | Where-Object { $_.Taken -lt $base.Taken } | ForEach-Object { Remove-Item -LiteralPath $_.Path -Force }
}

function Backup-Logs {
    if ($pitDays -eq 0) { Write-Log 'POINT_IN_TIME_DAYS=0 -- no log backups.'; return $true }
    $options = 'INIT, FORMAT, CHECKSUM'
    $edition = Invoke-Sql "SELECT CAST(SERVERPROPERTY('EngineEdition') AS int)"
    if ($null -eq $edition) { return $false }
    if ($edition[0] -ne '4') { $options += ', COMPRESSION' }
    $rows = Invoke-Sql ("SELECT d.name, CASE WHEN r.last_log_backup_lsn IS NULL THEN 0 ELSE 1 END " +
        "FROM sys.databases d JOIN sys.database_recovery_status r ON r.database_id = d.database_id " +
        "WHERE d.database_id > 4 AND d.state = 0 AND d.source_database_id IS NULL AND d.is_read_only = 0 AND d.recovery_model_desc <> 'SIMPLE'")
    if ($null -eq $rows) { return $false }
    $failed = 0
    foreach ($row in $rows) {
        $db, $started = $row -split '\|'
        if ($db -match "[\\/'\]\[:*?<>|]") { continue }
        # No full backup since it became FULL: there is nothing to add logs to yet.
        if ($started -ne '1') { Write-Log "'$db' has no full backup yet, its log follows after that."; continue }
        $dir = Join-Path $outDir $db
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $out = Join-Path $dir ("{0}_{1:yyyyMMdd_HHmmss}_log.trn" -f $db, (Get-Date))
        $tmp = "$out.part"
        $ok = $null -ne (Invoke-Sql "BACKUP LOG [$db] TO DISK = N'$tmp' WITH $options")
        if ($ok) { try { Move-Item -LiteralPath $tmp -Destination $out -ErrorAction Stop } catch { Write-Log "$_"; $ok = $false } }
        # A failed check still keeps the file: the log is already cut, so it is the only copy.
        if ($ok -and $null -eq (Invoke-Sql "RESTORE VERIFYONLY FROM DISK = N'$out' WITH CHECKSUM")) { $ok = $false }
        if ($ok) { Remove-OldLogs $db } else { Write-Log "ERROR: log backup of '$db' failed."; $failed++ }
    }
    if ($failed -eq 0) { Set-Content -LiteralPath $logMarker -Value (Get-Date -Format o) -Encoding ascii }
    $failed -eq 0
}

# Never touches the original: it makes a second database to look at or swap in.
function Restore-To([string]$db, [string]$when, [string]$new) {
    $t = [datetime]::MinValue
    if (-not $db -or -not [datetime]::TryParse($when, [cultureinfo]::InvariantCulture, 'None', [ref]$t)) {
        Write-Log 'usage: backup-sql.ps1 restore-to <database> "YYYY-MM-DD hh:mm:ss" [<new name>]'; return $false
    }
    $at = $t.ToString('yyyy-MM-ddTHH:mm:ss')
    if ($t -gt (Get-Date)) { Write-Log "ERROR: $at is in the future (clock here: $(Get-Date -Format s))."; return $false }
    if (-not $new) { $new = "${db}_$($t.ToString('yyyyMMdd_HHmmss'))" }
    if ("$db$new" -notmatch '^[A-Za-z0-9_-]+$') { Write-Log 'ERROR: only letters, digits, _ and - in the names.'; return $false }
    $there = Invoke-Sql "SELECT COUNT(*) FROM sys.databases WHERE name = N'$new'"
    if ($null -eq $there) { return $false }
    if ($there[0] -ne '0') { Write-Log "ERROR: '$new' exists already."; return $false }
    $base = Get-Backups $db '.bak' | Where-Object { $_.Finished -le $t } | Select-Object -Last 1
    if (-not $base) { Write-Log "ERROR: no full backup of '$db' from before $at."; return $false }
    $logs = @(Get-Backups $db '_log.trn')
    if ($logs.Count -eq 0 -or $logs[-1].Taken -le $t) {
        Write-Log 'that is newer than the last log backup: making one now.'
        Start-Sleep -Milliseconds 1100
        if ($script:pitDays -eq 0) { $script:pitDays = 36500 }
        if (-not (Backup-Logs)) { return $false }
        $logs = @(Get-Backups $db '_log.trn')
        if ($logs.Count -eq 0 -or $logs[-1].Taken -le $t) { Write-Log "ERROR: there are no log backups up to $at."; return $false }
    }
    $main = Invoke-Sql "SELECT physical_name FROM sys.master_files WHERE database_id = DB_ID(N'$db') AND file_id = 1"
    $data = if ($main) { $main[0] -replace '[\\/][^\\/]*$', '' } else { 'C:\sql-data' }
    $files = Invoke-Sql "RESTORE FILELISTONLY FROM DISK = N'$($base.Path)'"
    if (-not $files) { return $false }
    $n = 0; $move = ''
    foreach ($row in $files) {
        $part = $row -split '\|'
        $move += ", MOVE N'$($part[0])' TO N'$data\${new}_$n.$(if ($part[2] -eq 'L') { 'ldf' } else { 'mdf' })'"; $n++
    }
    Write-Log "from $($base.Name)"
    if ($null -eq (Invoke-Sql "RESTORE DATABASE [$new] FROM DISK = N'$($base.Path)' WITH NORECOVERY$move")) { return $false }
    $n = 0
    foreach ($f in $logs) {
        if ($f.Taken -lt $base.Taken) { continue }
        $script:quiet = $true
        $ok = $null -ne (Invoke-Sql "RESTORE LOG [$new] FROM DISK = N'$($f.Path)' WITH NORECOVERY, STOPAT = N'$at'")
        $script:quiet = $false
        if (-not $ok) {
            # 4326: it ends before the full backup does, so that one has it already
            if ($script:sqlError -match 'Msg 4326,') { continue }
            Write-Log "SQL Server: $($script:sqlError)"
            Write-Log "ERROR: $($f.Name) does not fit. Removing the unfinished '$new'."
            Invoke-Sql "DROP DATABASE [$new]" | Out-Null
            return $false
        }
        $n++
        if ($f.Taken -gt $t) { break }      # this one reaches past the moment
    }
    if ($null -eq (Invoke-Sql "RESTORE DATABASE [$new] WITH RECOVERY")) { return $false }
    Write-Log "done: database '$new' is '$db' as of $at, $n log files. '$db' itself is unchanged."
    $true
}

function Backup-All {
    $options = 'COPY_ONLY, INIT, FORMAT, CHECKSUM'
    if ($pitDays -gt 0) {
        $options = 'INIT, FORMAT, CHECKSUM'     # the first one starts the chain of log backups
        Set-Model | Out-Null
        # keeps the many successful log backups out of the error log, and msdb small
        Invoke-Sql 'DBCC TRACEON(3226, -1) WITH NO_INFOMSGS; DECLARE @d datetime = DATEADD(day, -90, GETDATE()); EXEC msdb.dbo.sp_delete_backuphistory @d' | Out-Null
    }
    # Express (edition 4) cannot compress backups
    $edition = Invoke-Sql "SELECT CAST(SERVERPROPERTY('EngineEdition') AS int)"
    if ($null -eq $edition) { return $false }
    if ($edition[0] -ne '4') { $options += ', COMPRESSION' }
    Wait-Open
    $dbs = Invoke-Sql 'SELECT name FROM sys.databases WHERE database_id > 4 AND state = 0 AND source_database_id IS NULL ORDER BY name'
    if ($null -eq $dbs) { return $false }
    $done = 0; $failed = 0
    foreach ($db in $dbs) {
        if ($db -match "[\\/'\]\[:*?<>|]") { Write-Log "WARN: '$db' skipped: unusual name."; continue }
        $dir = Join-Path $outDir $db
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $out = Join-Path $dir ("{0}_{1:yyyyMMdd_HHmmss}.bak" -f $db, (Get-Date))
        $tmp = "$out.part"
        Get-ChildItem -LiteralPath $dir -Filter '*.bak.part' -File | Remove-Item -Force
        # it gets its real name only after it was checked
        $ok = ($null -ne (Invoke-Sql "BACKUP DATABASE [$db] TO DISK = N'$tmp' WITH $options")) -and
              ($null -ne (Invoke-Sql "RESTORE VERIFYONLY FROM DISK = N'$tmp' WITH CHECKSUM"))
        if ($ok) {
            try { Move-Item -LiteralPath $tmp -Destination $out -ErrorAction Stop } catch { Write-Log "$_"; $ok = $false }
        }
        if ($ok) {
            $done++
            Remove-OldBackups $db $dir
        } else {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            Write-Log "ERROR: backup of '$db' failed."
            $failed++
        }
    }
    Write-Log "$done databases backed up to $outDir, $failed failed."
    if ($failed -eq 0) { Set-Content -LiteralPath $marker -Value (Get-Date -Format o) -Encoding ascii }
    $failed -eq 0
}

function Start-BackupLoop {
    if ($interval -eq 0) { Write-Log 'BACKUP_INTERVAL_MINUTES=0 -- scheduled backups are off.'; return }
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    Write-Log "every $interval min to $outDir, kept $keepHours h, then one per day for $keepDays days."
    if ($pitDays -gt 0) { Write-Log "logs every $logMinutes min: any second of the last $pitDays days can be restored." }
    while ($true) {
        # The age of the last good run, not the uptime: a restarting container does not back up each time.
        $age = [timespan]::MaxValue
        if (Test-Path -LiteralPath $marker) { $age = (Get-Date) - (Get-Item -LiteralPath $marker -Force).LastWriteTime }
        if ($age.TotalMinutes -ge $interval -or $age.TotalMinutes -lt 0) {
            if (-not (Backup-All)) { Start-Sleep -Seconds 240 }    # failed: again in five minutes
        }
        if ($pitDays -gt 0) {
            $age = [timespan]::MaxValue
            if (Test-Path -LiteralPath $logMarker) { $age = (Get-Date) - (Get-Item -LiteralPath $logMarker -Force).LastWriteTime }
            # 30 s early: the loop itself takes a moment, five minutes must not become six
            if ($age.TotalSeconds -ge ($logMinutes * 60 - 30) -or $age.TotalSeconds -lt 0) { Backup-Logs | Out-Null }
        }
        Start-Sleep -Seconds 60
    }
}

switch ($Action) {
    'model' { if (-not (Set-Model)) { exit 1 } }
    'once' { if (-not (Backup-All)) { exit 1 } }
    'log' { if (-not (Backup-Logs)) { exit 1 } }
    'loop' { Start-BackupLoop }
    'restore-to' { if (-not (Restore-To $Database $When $NewName)) { exit 1 } }
}
exit 0
