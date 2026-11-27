#!/usr/bin/env bash
# Copia fuera del servidor (spec 105): corre en la computadora del desarrollador
# y JALA los respaldos del servidor. El servidor no necesita credenciales de
# ningún destino y un fallo de su disco no se lleva también los respaldos.
#
#   pull_backups.sh
#
# Los dumps son inmutables: solo se traen los que faltan. Tras copiar compara el
# tamaño con el del servidor. La retención local nunca deja menos de
# BACKUP_LOCAL_MIN_KEEP archivos, aunque sean viejos (si el servidor deja de
# respaldar, los últimos buenos se conservan).
#
# Variables (con sus valores por defecto):
#   BACKUP_REMOTE=root@185.28.22.216
#   BACKUP_REMOTE_DIR=/root/backups
#   BACKUP_LOCAL_DIR=$HOME/Documents/Projects/youngsters/backups
#   BACKUP_LOCAL_RETENTION_DAYS=30
#   BACKUP_LOCAL_MIN_KEEP=5
#   BACKUP_MAX_AGE_HOURS=36       aviso si el respaldo más reciente es más viejo
set -euo pipefail

REMOTE="${BACKUP_REMOTE:-root@185.28.22.216}"
REMOTE_DIR="${BACKUP_REMOTE_DIR:-/root/backups}"
LOCAL_DIR="${BACKUP_LOCAL_DIR:-$HOME/Documents/Projects/youngsters/backups}"
RETENTION_DAYS="${BACKUP_LOCAL_RETENTION_DAYS:-30}"
MIN_KEEP="${BACKUP_LOCAL_MIN_KEEP:-5}"
MAX_AGE_HOURS="${BACKUP_MAX_AGE_HOURS:-36}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15)

log() { echo "[pull $(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

mkdir -p "$LOCAL_DIR"

rsync -a --ignore-existing --partial-dir=.partial \
  --include='training_db_*.dump' --exclude='*' \
  -e "ssh ${SSH_OPTS[*]}" "$REMOTE:$REMOTE_DIR/" "$LOCAL_DIR/" \
  || fail "no se pudo copiar desde $REMOTE (¿sin red o servidor caído?)"

# Verificación: cada dump del servidor existe aquí con el mismo tamaño.
remote_list="$(ssh "${SSH_OPTS[@]}" "$REMOTE" "cd '$REMOTE_DIR' && stat -c '%s %n' training_db_*.dump 2>/dev/null" || true)"
[[ -n "$remote_list" ]] || fail "el servidor no tiene ningún respaldo en $REMOTE_DIR"
while read -r size name; do
  local_size="$(stat -c %s "$LOCAL_DIR/$name" 2>/dev/null || echo 0)"
  [[ "$local_size" == "$size" ]] || fail "$name: $local_size bytes aquí, $size en el servidor"
done <<< "$remote_list"

newest="$(ls -1t "$LOCAL_DIR"/training_db_*.dump | head -n 1)"
age_hours=$(( ( $(date +%s) - $(stat -c %Y "$newest") ) / 3600 ))
log "OK: $(wc -l <<< "$remote_list") respaldo(s) del servidor verificados; el más reciente es $(basename "$newest") (${age_hours} h)"

# Retención local: por antigüedad, pero conservando siempre los MIN_KEEP más recientes.
ls -1t "$LOCAL_DIR"/training_db_*.dump | tail -n +"$(( MIN_KEEP + 1 ))" | while read -r old; do
  if [[ -n "$(find "$old" -mtime +"$RETENTION_DAYS" -print)" ]]; then
    rm -f "$old" && log "retirado por antigüedad: $(basename "$old")"
  fi
done

if (( age_hours > MAX_AGE_HOURS )); then
  fail "el respaldo más reciente tiene ${age_hours} h (> ${MAX_AGE_HOURS}): el cron del servidor no está respaldando"
fi
