#!/bin/bash
# Fiesta SQL Server runtime -- recovery model and scheduled backups (Linux).
#
#   backup-sql.sh model    set the recovery model (DB_RECOVERY_MODEL)
#   backup-sql.sh once     back up every user database now, then clean up
#   backup-sql.sh log      back up the transaction logs now (POINT_IN_TIME_DAYS)
#   backup-sql.sh loop     back up whenever the newest backup is too old
#   backup-sql.sh restore-to <database> "2026-12-30 14:32:07" [<new name>]
#                          copy of the database as it was at that second
#
# setup-sql.sh runs `model` and starts `loop`. By hand:
#   docker exec <container> backup-sql.sh once
#
# Settings: see "Backups" in README.md.
set -uo pipefail

: "${SA_PASSWORD:=${MSSQL_SA_PASSWORD:-}}"
: "${SA_PASSWORD:?SA_PASSWORD not set}"
: "${DB_RECOVERY_MODEL:=SIMPLE}"
: "${BACKUP_INTERVAL_MINUTES:=60}"
: "${BACKUP_KEEP_HOURS:=48}"
: "${BACKUP_KEEP_DAYS:=30}"
: "${POINT_IN_TIME_DAYS:=0}"
: "${LOG_BACKUP_MINUTES:=5}"
: "${BACKUP_OUT_DIR:=/var/opt/mssql/auto-backup}"

SQLCMD="/opt/mssql-tools18/bin/sqlcmd"
[ -x "${SQLCMD}" ] || SQLCMD="/opt/mssql-tools/bin/sqlcmd"

log() { echo "[backup] $*"; }
sql() { "${SQLCMD}" -S localhost -U sa -P "${SA_PASSWORD}" -C -b -h -1 -W -s "|" -Q "SET NOCOUNT ON; $1"; }

for v in BACKUP_INTERVAL_MINUTES BACKUP_KEEP_HOURS BACKUP_KEEP_DAYS POINT_IN_TIME_DAYS LOG_BACKUP_MINUTES; do
    case "${!v}" in ''|*[!0-9]*) log "ERROR: ${v} must be a whole number, not '${!v}'"; exit 2 ;; esac
done

# Point in time restore: log backups every few minutes, kept that many days. It
# needs FULL, and a daily backup from before the oldest moment to start from.
if [ "${POINT_IN_TIME_DAYS}" -gt 0 ]; then
    DB_RECOVERY_MODEL=FULL
    [ "${LOG_BACKUP_MINUTES}" -gt 0 ] || LOG_BACKUP_MINUTES=1
    [ "${BACKUP_INTERVAL_MINUTES}" -gt 0 ] || BACKUP_INTERVAL_MINUTES=1440
    [ "${BACKUP_KEEP_DAYS}" -ge $(( POINT_IN_TIME_DAYS + 2 )) ] || BACKUP_KEEP_DAYS=$(( POINT_IN_TIME_DAYS + 2 ))
fi

# seconds since 1970 from a name like <db>_20261230_143207.bak / ..._log.trn
stamp_of() { local s="${1%.bak}"; s="${s%_log.trn}"; s="${s: -15}"; date -d "${s:0:8} ${s:9:2}:${s:11:2}:${s:13:2}" +%s 2>/dev/null; }

# runs a statement; prints what SQL Server said only when it failed
run_sql() { local said; said="$(sql "$1" 2>&1)" || { log "SQL Server: ${said}"; return 1; }; }

# After a start SQL Server answers before all databases can be opened (error 904),
# msdb included. Opens each one; waits up to five minutes.
wait_open() {
    local i
    for i in $(seq 1 60); do
        sql "DECLARE @s nvarchar(max) = N'SELECT TOP 1 1 FROM msdb.dbo.backupset; ';
             SELECT @s += N'SELECT TOP 1 1 FROM ' + QUOTENAME(name) + N'.sys.objects; '
             FROM sys.databases WHERE database_id > 4 AND state IN (0, 2, 3);
             EXEC (@s)" > /dev/null 2>&1 && return 0
        [ "${i}" -gt 1 ] || log "waiting for all databases to open..."
        sleep 5
    done
    log "WARN: not all databases can be opened, going on with the others."
}

user_dbs() { sql "SELECT name FROM sys.databases WHERE database_id > 4 AND state = 0 AND source_database_id IS NULL ORDER BY name"; }

# FULL keeps every change in the log until a LOG backup is made. Without those
# the log grows until the disk is full, so SIMPLE is the default here.
set_model() {
    local want="${DB_RECOVERY_MODEL^^}" db model chain log_name rows failed=0
    case "${want}" in
        KEEP) log "DB_RECOVERY_MODEL=KEEP -- recovery models left as they are."; return 0 ;;
        SIMPLE|FULL) ;;
        *) log "ERROR: DB_RECOVERY_MODEL must be SIMPLE, FULL or KEEP, not '${DB_RECOVERY_MODEL}'"; return 2 ;;
    esac
    wait_open
    rows="$(sql "SELECT d.name, d.recovery_model_desc,
                    CASE WHEN EXISTS (SELECT 1 FROM msdb.dbo.backupset b
                                      JOIN msdb.dbo.backupmediafamily m ON m.media_set_id = b.media_set_id
                                      WHERE b.database_name = d.name AND b.type = 'L'
                                      AND m.physical_device_name NOT LIKE N'%[_]log.trn%'
                                      AND b.backup_finish_date > DATEADD(day, -30, GETDATE())) THEN 1 ELSE 0 END,
                    (SELECT TOP 1 f.name FROM sys.master_files f WHERE f.database_id = d.database_id AND f.type = 1)
                  FROM sys.databases d WHERE d.database_id > 4 AND d.state = 0 AND d.source_database_id IS NULL")" \
        || { log "ERROR: cannot list the databases: ${rows}"; return 1; }
    while IFS='|' read -r db model chain log_name; do
        [ -n "${db}" ] || continue
        [ "${model}" = "${want}" ] && continue
        # Somebody else makes log backups of this one (ours are *_log.trn): switching would break their chain.
        if [ "${want}" = SIMPLE ] && [ "${chain}" = 1 ]; then
            log "'${db}' stays ${model}: it had a log backup in the last 30 days."
            continue
        fi
        if run_sql "ALTER DATABASE [${db//]/]]}] SET RECOVERY ${want}"; then
            log "'${db}': recovery model ${model} -> ${want}."
        else
            log "WARN: could not set '${db}' to ${want}."
            failed=1
            continue
        fi
        # The old log is not needed any more: give the space back once.
        if [ "${want}" = SIMPLE ]; then
            local shrink="CHECKPOINT; DBCC SHRINKFILE(N'${log_name//\'/\'\'}', 64) WITH NO_INFOMSGS;"
            run_sql "USE [${db//]/]]}]; ${shrink} ${shrink}" || log "WARN: could not shrink the log of '${db}'."
        fi
    done <<< "${rows}"
    [ "${want}" = FULL ] && [ "${POINT_IN_TIME_DAYS}" -eq 0 ] && log "DB_RECOVERY_MODEL=FULL: this image makes NO log backups. Schedule BACKUP LOG yourself or the logs fill the disk."
    return "${failed}"
}

# Everything of the last BACKUP_KEEP_HOURS, then the first of each day for
# BACKUP_KEEP_DAYS. Touches only files with our own name pattern, never the newest.
clean_up() {
    local db="$1" dir="$2" now f stamp day t age last_day="" files=()
    now=$(date +%s)
    shopt -s nullglob
    files=( "${dir}/${db}"_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9].bak )
    shopt -u nullglob
    local newest=$(( ${#files[@]} - 1 )) i
    for i in "${!files[@]}"; do             # the glob is sorted: oldest first
        [ "${i}" -eq "${newest}" ] && break
        f="${files[$i]}"
        stamp="${f%.bak}"; stamp="${stamp: -15}"; day="${stamp:0:8}"
        t=$(date -d "${day} ${stamp:9:2}:${stamp:11:2}:${stamp:13:2}" +%s 2>/dev/null) || continue
        age=$(( now - t ))
        if [ "${day}" != "${last_day}" ]; then
            last_day="${day}"
            [ "${age}" -le $(( BACKUP_KEEP_DAYS * 86400 )) ] && continue
        fi
        [ "${age}" -le $(( BACKUP_KEEP_HOURS * 3600 )) ] && continue
        rm -f -- "${f}"
    done
}

# Log files older than the last full backup before the wanted time span.
clean_up_logs() {
    local db="$1" dir="$2" from f t base=0
    from=$(( $(date +%s) - POINT_IN_TIME_DAYS * 86400 ))
    shopt -s nullglob
    for f in "${dir}/${db}"_[0-9]*_[0-9]*.bak; do
        t=$(stamp_of "${f}") || continue
        if [ "${t}" -le "${from}" ] && [ "${t}" -gt "${base}" ]; then base="${t}"; fi
    done
    for f in "${dir}/${db}"_[0-9]*_[0-9]*_log.trn; do
        t=$(stamp_of "${f}") || continue
        if [ "${t}" -lt "${base}" ]; then rm -f -- "${f}"; fi
    done
    shopt -u nullglob
}

backup_logs() {
    local db started dir out tmp opts="INIT, FORMAT, CHECKSUM" failed=0 done_=0 rows
    if [ "${POINT_IN_TIME_DAYS}" -eq 0 ]; then log "POINT_IN_TIME_DAYS=0 -- no log backups."; return 0; fi
    [ "$(sql "SELECT CAST(SERVERPROPERTY('EngineEdition') AS int)" | tr -d '[:space:]')" = 4 ] || opts+=", COMPRESSION"
    rows="$(sql "SELECT d.name, CASE WHEN r.last_log_backup_lsn IS NULL THEN 0 ELSE 1 END
                 FROM sys.databases d JOIN sys.database_recovery_status r ON r.database_id = d.database_id
                 WHERE d.database_id > 4 AND d.state = 0 AND d.source_database_id IS NULL
                   AND d.is_read_only = 0 AND d.recovery_model_desc <> 'SIMPLE'")" \
        || { log "ERROR: cannot list the databases."; return 1; }
    while IFS='|' read -r db started; do
        [ -n "${db}" ] || continue
        case "${db}" in */*|*\'*|*]*) continue ;; esac
        # No full backup since it became FULL: there is nothing to add logs to yet.
        if [ "${started}" != 1 ]; then log "'${db}' has no full backup yet, its log follows after that."; continue; fi
        dir="${BACKUP_OUT_DIR}/${db}"
        mkdir -p "${dir}" || { failed=$((failed + 1)); continue; }
        out="${dir}/${db}_$(date +%Y%m%d_%H%M%S)_log.trn"; tmp="${out}.part"
        # A failed check still keeps the file: the log is already cut, so it is the only copy.
        if run_sql "BACKUP LOG [${db}] TO DISK = N'${tmp}' WITH ${opts}" && mv -- "${tmp}" "${out}"; then
            if run_sql "RESTORE VERIFYONLY FROM DISK = N'${out}' WITH CHECKSUM"; then done_=$((done_ + 1))
            else log "ERROR: check of ${out} failed."; failed=$((failed + 1)); fi
            clean_up_logs "${db}" "${dir}"
        else
            log "ERROR: log backup of '${db}' failed."
            failed=$((failed + 1))
        fi
    done <<< "${rows}"
    [ "${failed}" -eq 0 ] || { log "log backups: ${done_} good, ${failed} FAILED."; return 1; }
    touch "${BACKUP_OUT_DIR}/.last-log"
}

# Never touches the original: it makes a second database to look at or swap in.
restore_to() {
    local db="${1:-}" when="${2:-}" new="${3:-}" t f s base="" base_t=0 move="" name type n=0 data said last=0 dir
    [ -n "${db}" ] && [ -n "${when}" ] || { log 'usage: backup-sql.sh restore-to <database> "YYYY-MM-DD hh:mm:ss" [<new name>]'; return 2; }
    t=$(date -d "${when}" +%s) || return 2
    when=$(date -d "@${t}" '+%Y-%m-%dT%H:%M:%S')
    [ "${t}" -le "$(date +%s)" ] || { log "ERROR: ${when} is in the future (clock here: $(date '+%F %T %Z'))."; return 2; }
    new="${new:-${db}_$(date -d "@${t}" +%Y%m%d_%H%M%S)}"; dir="${BACKUP_OUT_DIR}/${db}"
    case "${db}${new}" in *[!A-Za-z0-9_-]*) log "ERROR: only letters, digits, _ and - in the names."; return 2 ;; esac
    [ "$(sql "SELECT COUNT(*) FROM sys.databases WHERE name = N'${new}'" | tr -d '[:space:]')" = 0 ] || { log "ERROR: '${new}' exists already."; return 1; }
    shopt -s nullglob
    local fulls=( "${dir}/${db}"_[0-9]*_[0-9]*.bak ) logs
    for f in "${fulls[@]}"; do      # finished before that moment
        if s=$(stamp_of "${f}") && [ "$(stat -c %Y "${f}")" -le "${t}" ] && [ "${s}" -gt "${base_t}" ]; then base="${f}"; base_t="${s}"; fi
    done
    [ -n "${base}" ] || { log "ERROR: no full backup of '${db}' from before ${when}."; return 1; }
    logs=( "${dir}/${db}"_[0-9]*_[0-9]*_log.trn )
    [ "${#logs[@]}" -gt 0 ] && last=$(stamp_of "${logs[-1]}")
    if [ "${last}" -le "${t}" ]; then
        log "that is newer than the last log backup: making one now."
        [ "$(date +%s)" -gt "${t}" ] || sleep 1
        POINT_IN_TIME_DAYS=$(( POINT_IN_TIME_DAYS > 0 ? POINT_IN_TIME_DAYS : 36500 )) backup_logs || return 1
        logs=( "${dir}/${db}"_[0-9]*_[0-9]*_log.trn )
        [ "${#logs[@]}" -gt 0 ] && last=$(stamp_of "${logs[-1]}")
        [ "${last}" -gt "${t}" ] || { log "ERROR: there are no log backups up to ${when}."; return 1; }
    fi
    shopt -u nullglob
    data="$(dirname "$(sql "SELECT physical_name FROM sys.master_files WHERE database_id = DB_ID(N'${db}') AND file_id = 1" | head -1)")"
    [ "${data}" != . ] || data=/var/opt/mssql/data
    while IFS='|' read -r name _ type _; do
        [ -n "${name}" ] || continue
        move+=", MOVE N'${name}' TO N'${data}/${new}_${n}.$([ "${type}" = L ] && echo ldf || echo mdf)'"; n=$((n + 1))
    done < <(sql "RESTORE FILELISTONLY FROM DISK = N'${base}'")
    [ "${n}" -gt 0 ] || { log "ERROR: cannot read ${base}."; return 1; }
    log "from $(basename "${base}")"
    run_sql "RESTORE DATABASE [${new}] FROM DISK = N'${base}' WITH NORECOVERY${move}" || return 1
    n=0
    for f in "${logs[@]}"; do
        s=$(stamp_of "${f}") || continue
        [ "${s}" -ge "${base_t}" ] || continue
        if ! said="$(sql "RESTORE LOG [${new}] FROM DISK = N'${f}' WITH NORECOVERY, STOPAT = N'${when}'" 2>&1)"; then
            # 4326: it ends before the full backup does, so that one has it already
            case "${said}" in *"Msg 4326,"*) continue ;; esac
            log "SQL Server: ${said}"
            log "ERROR: $(basename "${f}") does not fit. Removing the unfinished '${new}'."
            run_sql "DROP DATABASE [${new}]"
            return 1
        fi
        n=$((n + 1))
        [ "${s}" -le "${t}" ] || break      # this one reaches past the moment
    done
    run_sql "RESTORE DATABASE [${new}] WITH RECOVERY" || return 1
    log "done: database '${new}' is '${db}' as of ${when} ($(date +%Z)), ${n} log files. '${db}' itself is unchanged."
}

backup_all() {
    local db dir tmp out opts="COPY_ONLY, INIT, FORMAT, CHECKSUM" failed=0 done_=0 dbs
    if [ "${POINT_IN_TIME_DAYS}" -gt 0 ]; then
        opts="INIT, FORMAT, CHECKSUM"       # the first one starts the chain of log backups
        set_model
        # keeps the many successful log backups out of the error log, and msdb small
        run_sql "DBCC TRACEON(3226, -1) WITH NO_INFOMSGS; DECLARE @d datetime = DATEADD(day, -90, GETDATE()); EXEC msdb.dbo.sp_delete_backuphistory @d"
    fi
    # Express (edition 4) cannot compress backups
    [ "$(sql "SELECT CAST(SERVERPROPERTY('EngineEdition') AS int)" | tr -d '[:space:]')" = 4 ] || opts+=", COMPRESSION"
    wait_open
    dbs="$(user_dbs)" || { log "ERROR: cannot list the databases."; return 1; }
    while IFS= read -r db; do
        [ -n "${db}" ] || continue
        case "${db}" in */*|*\'*|*]*) log "WARN: '${db}' skipped: unusual name."; continue ;; esac
        dir="${BACKUP_OUT_DIR}/${db}"
        mkdir -p "${dir}" || { failed=$((failed + 1)); continue; }
        out="${dir}/${db}_$(date +%Y%m%d_%H%M%S).bak"; tmp="${out}.part"
        rm -f -- "${dir}/${db}"_*.bak.part
        # it gets its real name only after it was checked
        if run_sql "BACKUP DATABASE [${db}] TO DISK = N'${tmp}' WITH ${opts}" \
           && run_sql "RESTORE VERIFYONLY FROM DISK = N'${tmp}' WITH CHECKSUM" \
           && mv -- "${tmp}" "${out}"; then
            done_=$((done_ + 1))
            clean_up "${db}" "${dir}"
        else
            rm -f -- "${tmp}"
            log "ERROR: backup of '${db}' failed."
            failed=$((failed + 1))
        fi
    done <<< "${dbs}"
    log "${done_} databases backed up to ${BACKUP_OUT_DIR}, ${failed} failed."
    if [ "${failed}" -eq 0 ]; then touch "${BACKUP_OUT_DIR}/.last-success"; fi
    [ "${failed}" -eq 0 ]
}

backup_loop() {
    if [ "${BACKUP_INTERVAL_MINUTES}" -eq 0 ]; then
        log "BACKUP_INTERVAL_MINUTES=0 -- scheduled backups are off."
        return 0
    fi
    mkdir -p "${BACKUP_OUT_DIR}"
    log "every ${BACKUP_INTERVAL_MINUTES} min to ${BACKUP_OUT_DIR}, kept ${BACKUP_KEEP_HOURS} h, then one per day for ${BACKUP_KEEP_DAYS} days."
    [ "${POINT_IN_TIME_DAYS}" -eq 0 ] || log "logs every ${LOG_BACKUP_MINUTES} min: any second of the last ${POINT_IN_TIME_DAYS} days can be restored."
    local last age
    while :; do
        # The age of the last good run, not the uptime: a restarting container does not back up each time.
        last=$(stat -c %Y "${BACKUP_OUT_DIR}/.last-success" 2>/dev/null || echo 0)
        age=$(( $(date +%s) - last ))
        if [ "${age}" -ge $(( BACKUP_INTERVAL_MINUTES * 60 )) ] || [ "${age}" -lt 0 ]; then
            backup_all || sleep 240         # failed: again in five minutes
        fi
        if [ "${POINT_IN_TIME_DAYS}" -gt 0 ]; then
            last=$(stat -c %Y "${BACKUP_OUT_DIR}/.last-log" 2>/dev/null || echo 0)
            age=$(( $(date +%s) - last ))
            # 30 s early: the loop itself takes a moment, five minutes must not become six
            if [ "${age}" -ge $(( LOG_BACKUP_MINUTES * 60 - 30 )) ] || [ "${age}" -lt 0 ]; then backup_logs; fi
        fi
        sleep 60
    done
}

case "${1:-}" in
    model) set_model ;;
    once)  backup_all ;;
    log)   backup_logs ;;
    loop)  backup_loop ;;
    restore-to) shift; restore_to "$@" ;;
    *)     echo "usage: backup-sql.sh model|once|log|loop|restore-to"; exit 2 ;;
esac
