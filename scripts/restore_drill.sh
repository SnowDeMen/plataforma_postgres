#!/usr/bin/env bash
# Ensayo de restauración (spec 105, Fase 0): demuestra que el último respaldo
# se puede restaurar, SIN tocar la base de producción. Corre en el host.
#
#   restore_drill.sh [ruta_del_dump]     por defecto, el más reciente de BACKUP_DIR
#
# Restaura el dump en una base desechable dentro del mismo contenedor, cuenta las
# filas de las tablas clave y la borra. Sale con 0 solo si la restauración
# termina sin errores y las tablas clave tienen filas.
set -euo pipefail

PG_CONTAINER="${PG_CONTAINER:-plataforma_entrenamientos_postgres-postgres-1}"
BACKUP_DIR="${BACKUP_DIR:-/root/backups}"
KEY_TABLES="${DRILL_KEY_TABLES:-athletes training_plans users}"

dump="${1:-$(ls -1t "$BACKUP_DIR"/training_db_*.dump 2>/dev/null | head -n 1)}"
[[ -n "$dump" && -f "$dump" ]] || { echo "[drill] ERROR: no hay respaldo que ensayar en $BACKUP_DIR" >&2; exit 1; }

scratch="restore_drill_$(date -u +%Y%m%d%H%M%S)"
pg() { docker exec -i "$PG_CONTAINER" sh -c "$1"; }
cleanup() { pg "dropdb -U \"\$POSTGRES_USER\" --if-exists $scratch" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "[drill] restaurando $(basename "$dump") en la base desechable $scratch"
pg "createdb -U \"\$POSTGRES_USER\" $scratch"
pg "pg_restore -U \"\$POSTGRES_USER\" -d $scratch --no-owner --exit-on-error" < "$dump"

status=0
for table in $KEY_TABLES; do
  rows="$(pg "psql -U \"\$POSTGRES_USER\" -d $scratch -Atc 'SELECT count(*) FROM $table'" 2>/dev/null || echo "error")"
  echo "[drill] $table: $rows filas"
  [[ "$rows" =~ ^[0-9]+$ && "$rows" -gt 0 ]] || status=1
done
revision="$(pg "psql -U \"\$POSTGRES_USER\" -d $scratch -Atc 'SELECT version_num FROM alembic_version'" 2>/dev/null || echo "?")"
echo "[drill] alembic_version: $revision"

(( status == 0 )) && echo "[drill] OK: el respaldo se restaura y las tablas clave tienen datos" \
                  || echo "[drill] ERROR: alguna tabla clave está vacía o no existe" >&2
exit $status
