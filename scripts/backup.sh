#!/usr/bin/env bash
# Respaldo de la base de producción (spec 105, Fase 0). Corre EN EL HOST, por
# cron y antes de cada despliegue del pipeline.
#
#   backup.sh [etiqueta]        etiqueta opcional en el nombre (p. ej. "predeploy")
#
# Hace el dump en formato custom, COMPRUEBA que se pueda leer (un dump que no se
# verifica no es un respaldo), aplica la retención y, si está configurada, copia
# el archivo fuera del servidor. Sale con código distinto de 0 si cualquier paso
# falla, y no borra respaldos anteriores cuando el nuevo no es válido.
#
# Variables (con sus valores por defecto):
#   PG_CONTAINER=plataforma_entrenamientos_postgres-postgres-1
#   BACKUP_DIR=/root/backups
#   BACKUP_RETENTION_DAYS=14
#   BACKUP_MIN_TABLES=15          mínimo de tablas con datos para darlo por bueno
#   BACKUP_MIN_BYTES=1048576      tamaño mínimo del dump
#   BACKUP_OFFSITE_CMD=           comando que recibe la ruta del dump como $1
#                                 (p. ej. 'rclone copy "$1" remoto:youngsters-backups')
set -euo pipefail

PG_CONTAINER="${PG_CONTAINER:-plataforma_entrenamientos_postgres-postgres-1}"
BACKUP_DIR="${BACKUP_DIR:-/root/backups}"
RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-14}"
MIN_TABLES="${BACKUP_MIN_TABLES:-15}"
MIN_BYTES="${BACKUP_MIN_BYTES:-1048576}"
OFFSITE_CMD="${BACKUP_OFFSITE_CMD:-}"
label="${1:-}"

log() { echo "[backup $(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

mkdir -p "$BACKUP_DIR"
name="training_db_$(date -u +%Y%m%d_%H%M%S)${label:+_$label}.dump"
tmp="$BACKUP_DIR/.$name.partial"
final="$BACKUP_DIR/$name"
trap 'rm -f "$tmp"' EXIT

docker exec "$PG_CONTAINER" sh -c 'pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB"' > "$tmp" \
  || fail "pg_dump falló"

bytes="$(stat -c %s "$tmp")"
(( bytes >= MIN_BYTES )) || fail "el dump pesa $bytes bytes (< $MIN_BYTES)"

tables="$(docker exec -i "$PG_CONTAINER" pg_restore --list < "$tmp" | grep -c 'TABLE DATA' || true)"
(( tables >= MIN_TABLES )) || fail "el dump solo trae $tables tablas con datos (< $MIN_TABLES)"

mv "$tmp" "$final"
trap - EXIT
log "OK $final ($bytes bytes, $tables tablas)"

if [[ -n "$OFFSITE_CMD" ]]; then
  bash -c "$OFFSITE_CMD" _ "$final" || fail "la copia fuera del servidor falló ($final se conserva en el host)"
  log "copia fuera del servidor hecha"
else
  log "AVISO: BACKUP_OFFSITE_CMD sin definir; el respaldo solo existe en este servidor"
fi

# Retención: solo después de tener un respaldo nuevo y válido.
find "$BACKUP_DIR" -maxdepth 1 -name 'training_db_*.dump' -mtime +"$RETENTION_DAYS" -print -delete \
  | sed 's/^/[backup] retirado por antigüedad: /' || true

echo "$final"
