#!/bin/sh
# mqtt_archive.sh - RAM live DB <-> long-term archive DB maintenance.
#
# The collector (mqtt_to_sqlite) writes into a tmpfs DB (RAM DB,
# journal_mode=MEMORY) holding the recent window (MQTT_RAM_RETENTION_HOURS,
# default 50 h). This helper:
#   restore  - on boot: (re)create the RAM DB and copy the last RAM window from
#              the newest archive year file into it, preserving ids.
#   flush    - every MQTT_FLUSH_INTERVAL_S: append rows with id > watermark
#              from the RAM DB into the current year archive file, then prune
#              the RAM DB to the last RAM window.
#   migrate  - one-time: import a legacy single-file mqtt_messages.db into the
#              per-year archive files.
#   run      - flusher loop (spawned by rc.esp32c3).
#   status   - print current state.
#
# All sqlite3 work runs here, never in the collector, so a missing or
# unwritable stick only makes flush fail; the collector and dashboard keep
# working from the RAM DB and the next cycle retries.
#
# Configuration comes from the environment (exported by rc.esp32c3 from
# /mod/etc/conf/esp32c3.cfg); the same defaults apply when run standalone:
#   RAM_DB          MQTT_DB_PATH                  /var/mqtt/mqtt_messages.db
#   ARCHIVE_DIR     MQTT_ARCHIVE_DIR              /var/media/ftp/FLASH/mqtt_archive
#   RETENTION_H     MQTT_RAM_RETENTION_HOURS      50
#   ARCHIVE_DAYS    MQTT_ARCHIVE_RETENTION_DAYS   730
#   FLUSH_S         MQTT_FLUSH_INTERVAL_S         900
#   LEGACY_DB       MQTT_LEGACY_DB                <ARCHIVE_DIR>/../mqtt_messages.db

PATH=/usr/bin:/bin:/usr/sbin:/sbin
SQ=/usr/bin/sqlite3
LOCKDIR="${MQTT_ARCHIVE_LOCK:-/var/run/mqtt_archive.lock}"
WATERMARK="${MQTT_ARCHIVE_STATE:-/var/run/mqtt_archive.state}"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [mqtt_archive:${ACTION:-}] $*" >&2
}

is_uint() {
  case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
}

# sqlite string literal for a shell value (doubles single quotes)
sql_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"
}

# --- configuration ---------------------------------------------------------

load_env() {
  RAM_DB="${MQTT_DB_PATH:-/var/mqtt/mqtt_messages.db}"
  ARCHIVE_DIR="${MQTT_ARCHIVE_DIR:-/var/media/ftp/FLASH/mqtt_archive}"
  RETENTION_H="${MQTT_RAM_RETENTION_HOURS:-50}"
  ARCHIVE_DAYS="${MQTT_ARCHIVE_RETENTION_DAYS:-730}"
  FLUSH_S="${MQTT_FLUSH_INTERVAL_S:-900}"

  case "$RAM_DB" in
    /*) ;;
    *) log "MQTT_DB_PATH must be absolute: $RAM_DB"; exit 1 ;;
  esac
  case "$ARCHIVE_DIR" in
    /*) ;;
    *) log "MQTT_ARCHIVE_DIR must be absolute: $ARCHIVE_DIR"; exit 1 ;;
  esac
  ARCHIVE_DIR="${ARCHIVE_DIR%/}"
  is_uint "$RETENTION_H" || RETENTION_H=50
  is_uint "$ARCHIVE_DAYS" || ARCHIVE_DAYS=730
  is_uint "$FLUSH_S" || FLUSH_S=900
  [ "$FLUSH_S" -ge 60 ] || FLUSH_S=900
  # Only paths below /var/media/ftp/<volume>/ need a mount check.
  ARCHIVE_VOLUME=""
  case "$ARCHIVE_DIR" in
    /var/media/ftp/*/*) _v="${ARCHIVE_DIR#/var/media/ftp/}"; ARCHIVE_VOLUME="${_v%%/*}" ;;
  esac
}

ram_dir()  { dirname "$RAM_DB"; }
arch_year() { date -u +%Y; }
arch_file() { echo "$ARCHIVE_DIR/mqtt_$(arch_year).db"; }

schema_sql() {
  cat <<'SQL'
CREATE TABLE IF NOT EXISTS messages (
  id       INTEGER PRIMARY KEY AUTOINCREMENT,
  ts       INTEGER NOT NULL,
  topic    TEXT    NOT NULL,
  payload  TEXT    NOT NULL,
  qos      INTEGER NOT NULL,
  retain   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_messages_ts ON messages(ts);
CREATE INDEX IF NOT EXISTS idx_messages_topic ON messages(topic);
SQL
}

ensure_ram() {
  mkdir -p "$(ram_dir)" || { log "cannot create $(ram_dir)"; return 1; }
  "$SQ" "$RAM_DB" "PRAGMA journal_mode=MEMORY; PRAGMA synchronous=NORMAL; PRAGMA temp_store=MEMORY;" >/dev/null 2>&1
  "$SQ" "$RAM_DB" "$(schema_sql)" || { log "cannot create RAM DB schema at $RAM_DB"; return 1; }
  return 0
}

# A /var/media/ftp/<VOL> path is only usable when that volume is mounted right
# now; otherwise writing would fall through into the FRITZ!Box internal
# /var/media/ftp (ubifs).
volume_ready() {
  [ -n "$ARCHIVE_VOLUME" ] || return 0
  while read -r _dev mp _rest; do
    [ "$mp" = "/var/media/ftp/$ARCHIVE_VOLUME" ] && return 0
  done < /proc/mounts
  return 1
}

# Archive files, newest year first, one per line.
archive_files() {
  [ -d "$ARCHIVE_DIR" ] || return 0
  ls -1 "$ARCHIVE_DIR"/mqtt_[0-9]*.db 2>/dev/null | sort -r
}

newest_archive() {
  archive_files | head -n 1
}

# One mutually exclusive instance (restore/flush/migrate must never overlap).
lock() {
  _n=0
  mkdir -p "$(dirname "$LOCKDIR")" 2>/dev/null
  while ! mkdir "$LOCKDIR" 2>/dev/null; do
    _n=$((_n + 1))
    [ "$_n" -ge 30 ] && { log "another mqtt_archive instance holds $LOCKDIR"; return 1; }
    sleep 1
  done
  echo $$ > "$LOCKDIR/pid"
}
unlock() { rm -rf "$LOCKDIR"; }

read_watermark() {
  _wm=0
  [ -s "$WATERMARK" ] && _wm="$(cat "$WATERMARK" 2>/dev/null)"
  is_uint "$_wm" || _wm=0
  echo "$_wm"
}

# ==========================================================================
# restore: boot - (re)create RAM DB from the newest archive, last window only
# ==========================================================================
cmd_restore() {
  load_env
  lock || return 1
  mkdir -p "$(ram_dir)" || { unlock; log "cannot create $(ram_dir)"; return 1; }
  # Replace the RAM DB completely: it is tmpfs and rebuilt from the archive.
  rm -f "$RAM_DB" "$RAM_DB-journal" "$RAM_DB-wal" "$RAM_DB-shm" "$WATERMARK"
  ensure_ram || { unlock; return 1; }

  if ! volume_ready; then
    log "archive volume not mounted, starting with empty RAM DB"
    unlock; return 0
  fi
  _file="$(newest_archive)"
  if [ -z "$_file" ]; then
    log "no archive file yet in $ARCHIVE_DIR, starting with empty RAM DB"
    unlock; return 0
  fi
  _check="$("$SQ" "$_file" 'PRAGMA quick_check;' 2>&1)"
  if [ "$_check" != "ok" ]; then
    log "archive $_file failed integrity check: $_check"
    unlock; return 1
  fi
  _min="$(( $(date +%s) - RETENTION_H * 3600 ))"

  # Copy the last window from the archive into the RAM DB, preserving ids and
  # the AUTOINCREMENT sequence.
  "$SQ" "$RAM_DB" <<SQL
.timeout 5000
ATTACH $(sql_quote "$_file") AS arch;
BEGIN;
INSERT INTO main.messages (id, ts, topic, payload, qos, retain)
  SELECT id, ts, topic, payload, qos, retain FROM arch.messages
  WHERE ts >= $_min ORDER BY id;
UPDATE sqlite_sequence SET seq = (SELECT COALESCE(MAX(id), 0) FROM main.messages)
  WHERE name = 'messages';
COMMIT;
DETACH arch;
SQL
  _rc=$?
  if [ $_rc -ne 0 ]; then
    log "restore from $_file failed (sqlite rc=$_rc)"
    unlock; return 1
  fi
  # Watermark = archive MAX(id): everything up to it is already archived.
  _w="$("$SQ" "$_file" 'SELECT COALESCE(MAX(id), 0) FROM messages;')"
  is_uint "$_w" || _w=0
  echo "$_w" > "$WATERMARK"
  _rows="$("$SQ" "$RAM_DB" 'SELECT count(*) FROM messages;')"
  unlock
  log "restored last ${RETENTION_H}h from $_file into RAM DB ($_rows rows, watermark=$_w)"
  return 0
}

# ==========================================================================
# flush: append new rows to the archive, prune RAM
# ==========================================================================
cmd_flush() {
  load_env
  if ! volume_ready; then
    log "archive volume not mounted, skipping flush"
    return 1
  fi
  if [ ! -f "$RAM_DB" ]; then
    log "RAM DB $RAM_DB missing, skipping flush"
    return 0
  fi
  ensure_ram || return 1
  mkdir -p "$ARCHIVE_DIR" || { log "cannot create $ARCHIVE_DIR"; return 1; }

  _file="$(arch_file)"
  # Create/verify the current year's archive file with the archive-friendly
  # journal mode (DELETE: no -wal/-shm held open between flushes, so the stick
  # can sleep and be unmounted).
  if [ ! -f "$_file" ]; then
    "$SQ" "$_file" "PRAGMA journal_mode=DELETE; PRAGMA synchronous=NORMAL; $(schema_sql)" >/dev/null 2>&1 \
      || { log "cannot create archive $_file"; return 1; }
  fi
  "$SQ" "$_file" "PRAGMA journal_mode=DELETE;" >/dev/null 2>&1 \
    || { log "cannot set DELETE journal mode on $_file"; return 1; }

  # Watermark: rows with id <= watermark are already in the archive. It is
  # written by restore/flush; if it went missing (running without boot),
  # recompute it from the archive instead of re-inserting history.
  _wm="$(read_watermark)"
  if [ "$_wm" -eq 0 ]; then
    _wm="$("$SQ" "$_file" 'SELECT COALESCE(MAX(id), 0) FROM messages;' 2>/dev/null)"
    is_uint "$_wm" || _wm=0
    log "watermark missing, recomputed from archive: $_wm"
  fi

  _pending="$("$SQ" "$RAM_DB" "SELECT count(*) FROM messages WHERE id > $_wm;")"
  if is_uint "$_pending" && [ "$_pending" -gt 0 ]; then
    # journal_mode was already set to DELETE above; re-issuing it here would
    # only echo "delete" on stdout.
    "$SQ" "$_file" <<SQL
.timeout 5000
PRAGMA synchronous=NORMAL;
BEGIN IMMEDIATE;
ATTACH $(sql_quote "$RAM_DB") AS ram;
INSERT INTO main.messages (id, ts, topic, payload, qos, retain)
  SELECT id, ts, topic, payload, qos, retain FROM ram.messages
  WHERE id > $_wm ORDER BY id;
COMMIT;
DETACH ram;
SQL
    _rc=$?
    if [ $_rc -ne 0 ]; then
      log "flush: insert of $_pending rows into $_file failed (sqlite rc=$_rc)"
      return 1
    fi
    _newwm="$("$SQ" "$_file" 'SELECT COALESCE(MAX(id), 0) FROM messages;')"
    is_uint "$_newwm" || _newwm="$_wm"
    echo "$_newwm" > "$WATERMARK"
    log "appended $_pending rows to $_file (watermark $_wm -> $_newwm)"
  else
    _newwm="$_wm"
  fi

  # Prune the RAM DB to the last RETENTION_H hours. Only rows already archived
  # (id <= watermark) are pruned, so an unflushed backlog survives even when
  # it is older than the RAM window — archive failure means loud logs, not
  # data loss.
  _now="$(date +%s)"
  _min="$((_now - RETENTION_H * 3600))"
  _old="$("$SQ" "$RAM_DB" "SELECT count(*) FROM messages WHERE ts < $_min AND id <= $_newwm;")"
  if is_uint "$_old" && [ "$_old" -gt 0 ]; then
    "$SQ" "$RAM_DB" "DELETE FROM messages WHERE ts < $_min AND id <= $_newwm;" \
      || { log "RAM prune failed"; return 1; }
    log "pruned $_old rows older than ${RETENTION_H}h from RAM DB"
  fi
  prune_archive
  return 0
}

# Drop archive files whose newest record is older than ARCHIVE_DAYS (newest
# file is never dropped). Per-year files make this O(1) — no VACUUM needed.
prune_archive() {
  [ "$ARCHIVE_DAYS" -ge 1 ] || return 0
  _cutoff="$(( $(date +%s) - ARCHIVE_DAYS * 86400 ))"
  _newest="$(newest_archive)"
  for _f in $(archive_files); do
    [ "$_f" = "$_newest" ] && continue
    _maxts="$("$SQ" "$_f" 'SELECT COALESCE(MAX(ts), 0) FROM messages;' 2>/dev/null)"
    is_uint "$_maxts" || continue
    [ "$_maxts" -gt 0 ] || continue
    if [ "$_maxts" -lt "$_cutoff" ]; then
      rm -f "$_f" "$_f-journal" "$_f-wal" "$_f-shm" \
        && log "dropped expired archive $_f (newest record $(( ( $(date +%s) - _maxts ) / 86400 )) days old)"
    fi
  done
}

# ==========================================================================
# migrate: one-time import of the legacy single-file DB into the archive
# ==========================================================================
cmd_migrate() {
  load_env
  LEGACY_DB="${MQTT_LEGACY_DB:-$(dirname "$ARCHIVE_DIR")/mqtt_messages.db}"
  if [ ! -f "$LEGACY_DB" ]; then
    log "legacy DB $LEGACY_DB not found, nothing to migrate"
    return 0
  fi
  if ! volume_ready; then
    log "archive volume not mounted, cannot migrate"
    return 1
  fi
  _check="$("$SQ" "$LEGACY_DB" 'PRAGMA quick_check;' 2>&1)"
  [ "$_check" = "ok" ] || { log "legacy DB failed check: $_check"; return 1; }

  # Fold its WAL into the main file before copying (collector must be stopped).
  "$SQ" "$LEGACY_DB" 'PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;' >/dev/null 2>&1

  mkdir -p "$ARCHIVE_DIR" || { log "cannot create $ARCHIVE_DIR"; return 1; }
  # Split by year: rows from each year go into that year's file. INSERT OR
  # IGNORE on the primary key makes a re-run idempotent.
  _years="$("$SQ" "$LEGACY_DB" "SELECT DISTINCT strftime('%Y', ts, 'unixepoch') FROM messages WHERE ts >= 1000000 ORDER BY 1;")"
  for _y in $_years; do
    case "$_y" in 19*|20*) ;; *) continue ;; esac
    _file="$ARCHIVE_DIR/mqtt_$_y.db"
    # The schema above is created through $(schema_sql); this line only makes
    # sure the cycle is valid without re-running CREATE (idempotent anyway).
    "$SQ" "$_file" "PRAGMA journal_mode=DELETE; $(schema_sql)" >/dev/null 2>&1 || { log "cannot prepare $_file"; return 1; }
    "$SQ" "$_file" <<SQL
.timeout 5000
PRAGMA synchronous=NORMAL;
BEGIN IMMEDIATE;
ATTACH $(sql_quote "$LEGACY_DB") AS old;
INSERT OR IGNORE INTO main.messages (id, ts, topic, payload, qos, retain)
  SELECT id, ts, topic, payload, qos, retain FROM old.messages
  WHERE ts >= 1000000 AND strftime('%Y', ts, 'unixepoch') = '$_y' ORDER BY id;
COMMIT;
DETACH old;
SQL
    [ $? -eq 0 ] || { log "migration into $_file failed"; return 1; }
    _c="$("$SQ" "$_file" 'SELECT count(*) FROM messages;')"
    log "migrated year $_y into $_file ($_c rows)"
  done
  _tot="$(for _f in $(archive_files); do "$SQ" "$_f" 'SELECT count(*) FROM messages;' 2>/dev/null; done | awk '{s+=$1} END {print s+0}')"
  log "archive now holds $_tot rows in $(archive_files | tr '\n' ' ')"
  return 0
}

# ==========================================================================
# status
# ==========================================================================
cmd_status() {
  load_env
  echo "RAM_DB=$RAM_DB"
  echo "ARCHIVE_DIR=$ARCHIVE_DIR"
  echo "RETENTION_H=$RETENTION_H ARCHIVE_DAYS=$ARCHIVE_DAYS FLUSH_S=$FLUSH_S"
  [ -n "$ARCHIVE_VOLUME" ] && echo "ARCHIVE_VOLUME=/var/media/ftp/$ARCHIVE_VOLUME mounted=$(volume_ready && echo yes || echo no)"
  if [ -f "$RAM_DB" ]; then
    "$SQ" "$RAM_DB" "SELECT 'ram rows='||count(*)||' min_ts='||COALESCE(min(ts),0)||' max_ts='||COALESCE(max(ts),0)||' max_id='||COALESCE(max(id),0)||' journal='||(SELECT * FROM pragma_journal_mode) FROM messages;" 2>&1
  else
    echo "ram: no DB"
  fi
  echo "watermark=$(read_watermark)"
  for _f in $(archive_files); do
    echo "archive $_f: $("$SQ" "$_f" "SELECT count(*)||' rows, max_id='||COALESCE(max(id),0)||', max_ts='||COALESCE(max(ts),0) FROM messages;" 2>&1)"
  done
}

# ==========================================================================
# run: flush loop (restart-safe via lock + state file)
# ==========================================================================
cmd_run() {
  load_env
  trap 'log "flusher stopping"; exit 0' TERM INT
  # Give boot restore a moment to (re)create the RAM DB before the first flush.
  sleep 5
  while :; do
    lock
    cmd_flush
    _rc=$?
    unlock
    [ $_rc -eq 0 ] || log "flush cycle failed (rc=$_rc); will retry in ${FLUSH_S}s"
    sleep "$FLUSH_S" &
    wait $!
  done
}

ACTION="${1:-status}"
case "$ACTION" in
  restore) cmd_restore ;;
  flush)   lock && { cmd_flush; _rc=$?; unlock; exit $_rc; } ;;
  migrate) lock && { cmd_migrate; _rc=$?; unlock; exit $_rc; } ;;
  run)     cmd_run ;;
  status)  cmd_status ;;
  reset-ram) rm -f "$WATERMARK" ;;
  *) echo "Usage: $0 {restore|flush|migrate|run|status}" >&2; exit 1 ;;
esac
exit $?
