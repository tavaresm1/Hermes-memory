#!/bin/bash
# Daily Postgres backup from tav-memory -> TrueNAS (NFS mount /mnt/postgres-backups)
# Also notifies the Node-RED Proxmox Health Check flow so failures show up in the
# daily 7am email report (webhook: http://192.168.1.248:1880/pg-backup-status).
set -uo pipefail

BACKUP_ROOT="/mnt/postgres-backups"
DATE=$(date +%Y%m%d_%H%M%S)
TS=$(date +%s)
LOG="/var/log/pg_backup_to_nas.log"
RETENTION_DAYS=14
DBS="mem0db tandoor"
WEBHOOK="http://192.168.1.248:1880/pg-backup-status"
HOST=$(hostname)

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

notify() {
    local db="$1" status="$2" size="$3" err="$4"
    local errjson
    errjson=$(printf '%s' "$err" | tr -d '\n' | sed 's/\\/\\\\/g; s/"/\\"/g')
    curl -s -m10 -X POST "$WEBHOOK" \
        -H 'Content-Type: application/json' \
        -d "{\"db\":\"$db\",\"status\":\"$status\",\"size_bytes\":$size,\"ts\":$TS,\"host\":\"$HOST\",\"error\":\"$errjson\"}" \
        >> "$LOG" 2>&1
    if [ $? -ne 0 ]; then log "WARN: webhook notify failed for $db"; fi
}

log "=== backup run start ==="

if ! mountpoint -q "$BACKUP_ROOT"; then
    log "ERROR: $BACKUP_ROOT is not mounted, aborting"
    notify "mem0db" "failed" 0 "NFS mount $BACKUP_ROOT not available"
    notify "tandoor" "failed" 0 "NFS mount $BACKUP_ROOT not available"
    exit 1
fi

FAIL=0
for DB in $DBS; do
    OUT="$BACKUP_ROOT/${DB}_${DATE}.dump"
    ERRFILE=$(mktemp)
    if sudo -u postgres pg_dump -Fc -f "$OUT" "$DB" 2>"$ERRFILE"; then
        SIZE=$(stat -c%s "$OUT" 2>/dev/null || echo 0)
        log "OK: $DB -> $OUT ($SIZE bytes)"
        notify "$DB" "ok" "$SIZE" ""
    else
        ERRMSG=$(cat "$ERRFILE")
        log "FAILED: $DB dump: $ERRMSG"
        notify "$DB" "failed" 0 "$ERRMSG"
        FAIL=1
        rm -f "$OUT" 2>/dev/null || true
    fi
    rm -f "$ERRFILE"
done

for DB in $DBS; do
    find "$BACKUP_ROOT" -maxdepth 1 -name "${DB}_*.dump" -mtime "+${RETENTION_DAYS}" -print -delete >> "$LOG" 2>&1
done

log "=== backup run end (fail=$FAIL) ==="
exit $FAIL
