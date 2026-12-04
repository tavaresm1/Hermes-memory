#!/usr/bin/env bash
# Nightly logical backup of every non-template database, custom format (-Fc)
# so single tables can be restored selectively. Managed by Hermes.
set -uo pipefail
DEST=/var/backups/postgresql
KEEP_DAYS=14
TS=$(date -u +%Y%m%dT%H%M%SZ)
LOG=/var/log/pg-backup.log
rc=0

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >>"$LOG"; }

install -d -m 0750 -o postgres -g postgres "$DEST"
log "START backup $TS"

if ! pg_dumpall --globals-only > "$DEST/globals_${TS}.sql" 2>>"$LOG"; then
  log "ERROR pg_dumpall globals failed"; rc=1
fi

for db in $(psql -X -tAc "select datname from pg_database where not datistemplate and datallowconn"); do
  f="$DEST/${db}_${TS}.dump"
  if pg_dump -Fc --compress=9 -d "$db" -f "$f" 2>>"$LOG"; then
    # prove the archive is readable, not just that pg_dump exited 0
    if n=$(pg_restore -l "$f" 2>/dev/null | grep -cE '^[0-9]+;'); then
      log "OK   $db -> $(basename "$f") ($(stat -c%s "$f") bytes, $n TOC entries)"
    else
      log "ERROR $db dump is not readable by pg_restore"; rc=1
    fi
  else
    log "ERROR pg_dump failed for $db"; rc=1
  fi
done

find "$DEST" -maxdepth 1 -type f \( -name '*.dump' -o -name 'globals_*.sql' \) \
     -mtime +${KEEP_DAYS} -print -delete 2>/dev/null | while read -r old; do
  log "PRUNE $(basename "$old")"
done

log "END   backup $TS rc=$rc"
exit $rc
