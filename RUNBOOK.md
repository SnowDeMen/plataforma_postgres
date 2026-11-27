# RUNBOOK — Mantenimiento de Postgres en producción

Contexto (2026-09-20): `athletes` ocupaba 5.5 GB para 39 MB de datos vivos por sesiones
`idle in transaction` de horas (lock distribuido + jobs) que bloqueaban autovacuum, y Postgres corría
con la configuración por defecto de la imagen (55 % de cache hit). Este runbook cubre la **Fase 0**
del plan de rendimiento: recuperar espacio, aplicar configuración y dejar telemetría. Todo por SSH
(`ssh root@185.28.22.216`).

```bash
PG=plataforma_entrenamientos_postgres-postgres-1
BACK=plataforma_entrenamientos_back
psqlp() { docker exec -i "$PG" sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -P pager=off' "$@"; }
```

## 0. Estado antes (guardar la salida para comparar)

```bash
psqlp <<'SQL'
SELECT pg_size_pretty(pg_database_size(current_database())) db_size;
SELECT relname, pg_size_pretty(pg_total_relation_size(relid)) total, n_live_tup, n_dead_tup
  FROM pg_stat_user_tables WHERE relname IN ('athletes','training_plans','execution_runs','activity_logs') ORDER BY 1;
SELECT count(*) FILTER (WHERE state='idle in transaction') idle_in_tx, count(*) total FROM pg_stat_activity WHERE datname=current_database();
SELECT round(100.0*blks_hit/nullif(blks_hit+blks_read,0),2) cache_hit_pct FROM pg_stat_database WHERE datname=current_database();
SQL
```

## 1. Backup (obligatorio)

```bash
mkdir -p /root/backups
F=/root/backups/training_db_$(date +%Y%m%d_%H%M).dump
docker exec "$PG" sh -c 'pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB"' > "$F"
ls -la "$F" && docker exec -i "$PG" pg_restore --list < "$F" | grep -c 'TABLE DATA'   # esperado: 20
# Copiar fuera del servidor (desde la máquina local):
#   scp root@185.28.22.216:$F ~/Documents/Projects/youngsters/backups/
```

Hecho el 2026-09-20 00:55 UTC: `training_db_20260920_0055.dump` (180 MB), copia local en
`youngsters/backups/`.

## 2. Detener el backend (corta sesiones colgadas y los procesos Chrome fugados)

```bash
docker service scale "$BACK"=0
sleep 10
psqlp -c "SELECT pid, state, client_addr, left(query,60) FROM pg_stat_activity WHERE datname=current_database() AND pid<>pg_backend_pid();"
# Si queda alguna sesión de la app: SELECT pg_terminate_backend(pid) ...
```

## 3. Recuperar espacio (lock exclusivo; backend detenido)

```bash
psqlp <<'SQL'
\timing on
VACUUM (FULL, VERBOSE, ANALYZE) athletes;
VACUUM (FULL, VERBOSE, ANALYZE) training_plans;
VACUUM (FULL, VERBOSE, ANALYZE) execution_runs;
VACUUM (FULL, VERBOSE, ANALYZE) activity_logs;
VACUUM (FULL, ANALYZE) sync_state;
VACUUM (FULL, ANALYZE) alembic_version;
SELECT relname, pg_size_pretty(pg_total_relation_size(relid)) total, n_live_tup, n_dead_tup
  FROM pg_stat_user_tables WHERE relname IN ('athletes','training_plans','execution_runs','activity_logs') ORDER BY 1;
SQL
```

Esperado: `athletes` de 5.5 GB a < 100 MB; `n_dead_tup` cerca de 0.

## 4. Aplicar la configuración de Postgres (requiere recrear/reiniciar el contenedor)

**Ruta A (recomendada, queda en git):** el `docker-compose.yml` de este repo ya trae los flags `-c` y
los recursos. El servicio de EasyPanel despliega la rama **`calendario`**:

```bash
# En la máquina local, desde plataforma_postgres (main ya contiene los cambios):
git push origin main:calendario        # fast-forward
# En EasyPanel → proyecto plataforma_entrenamientos → servicio postgres → Deploy
```

Al recrear, compose conserva el volumen `plataforma_entrenamientos_postgres_postgres-data` y el
nombre `plataforma_entrenamientos_postgres-postgres-1`. Verificar:

```bash
docker ps --filter name=postgres-postgres-1 --format '{{.Names}} {{.Image}} {{.Status}}'
docker inspect "$PG" --format 'Shm={{.HostConfig.ShmSize}} MemRes={{.HostConfig.MemoryReservation}} CpuShares={{.HostConfig.CpuShares}}'
psqlp -c "SELECT name, setting, unit FROM pg_settings WHERE name IN ('shared_buffers','work_mem','effective_cache_size','shared_preload_libraries','idle_in_transaction_session_timeout','log_min_duration_statement','wal_compression');"
docker logs --tail 20 "$PG"
```

**Ruta B (fallback sin tocar EasyPanel):** misma configuración vía `ALTER SYSTEM` (queda en
`postgresql.auto.conf` dentro del volumen) y reinicio del contenedor. No aplica `shm_size` ni recursos.

```bash
psqlp <<'SQL'
ALTER SYSTEM SET shared_buffers = '1GB';
ALTER SYSTEM SET effective_cache_size = '6GB';
ALTER SYSTEM SET work_mem = '16MB';
ALTER SYSTEM SET maintenance_work_mem = '256MB';
ALTER SYSTEM SET random_page_cost = 1.1;
ALTER SYSTEM SET effective_io_concurrency = 200;
ALTER SYSTEM SET wal_compression = on;
ALTER SYSTEM SET checkpoint_timeout = '15min';
ALTER SYSTEM SET max_wal_size = '2GB';
ALTER SYSTEM SET shared_preload_libraries = 'pg_stat_statements';
ALTER SYSTEM SET "pg_stat_statements.track" = 'all';
ALTER SYSTEM SET track_io_timing = on;
ALTER SYSTEM SET log_min_duration_statement = '500ms';
ALTER SYSTEM SET log_lock_waits = on;
ALTER SYSTEM SET idle_in_transaction_session_timeout = '4h';
SQL
docker restart "$PG" && sleep 15 && docker logs --tail 20 "$PG"
```

## 5. Telemetría desde cero

```bash
psqlp <<'SQL'
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
SELECT pg_stat_reset();
SELECT pg_stat_statements_reset();
SQL
```

## 6. Levantar el backend

```bash
docker service scale "$BACK"=1
sleep 60
docker service ps "$BACK" --format '{{.Name}} {{.CurrentState}}'
B=$(docker ps --format '{{.Names}}' | grep -E '_back\.' | head -1)
docker exec "$B" sh -c 'ps -eo stat,comm | awk "\$1 ~ /Z/" | wc -l; ps -eo comm | grep -c chrome'   # zombies y chrome: ~0
```

## 7. Escalonar los crons (los valores viven en `system_settings`, no en código)

Hacerlo **después** de desplegar la Fase 1 del backend si se usan los endpoints admin (hoy cada guardado
reinicia el scheduler y cancela jobs en curso). Por SQL se puede hacer en cualquier momento; el
scheduler toma los valores en el siguiente arranque o `reload`.

> Ojo: el seed histórico escribía `compliance_job_time` (singular) pero el scheduler lee
> `compliance_job_times` (plural), así que esa fila puede no existir: por eso se usa UPSERT.
> Los valores son JSON (strings entre comillas dobles).

```bash
psqlp <<'SQL'
INSERT INTO system_settings (key, value, description) VALUES
  ('airtable_sync_times',               '"06:00, 18:00"', 'Horarios del sync de Airtable (escalonado 2026-09-20)'),
  ('compliance_job_times',              '"07:30"',        'Horario del compliance check (escalonado 2026-09-20)'),
  ('events_sync_times',                 '"08:30"',        'Horario del sync de eventos (escalonado 2026-09-20)'),
  ('athlete_training_gen_times',        '"09:00"',        'Horario de generación periódica (escalonado 2026-09-20)'),
  ('execution_reaper_interval_minutes', '60',             'Intervalo del reaper de ejecuciones colgadas (min)')
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now();
SELECT key, value FROM system_settings WHERE key IN ('airtable_sync_times','compliance_job_times','compliance_job_time','events_sync_times','athlete_training_gen_times','execution_reaper_interval_minutes','telegram_notification_times','history_sync_times') ORDER BY 1;
SQL
```

## 8. Verificación a las 24 h

```bash
psqlp <<'SQL'
SELECT round(100.0*blks_hit/nullif(blks_hit+blks_read,0),2) cache_hit_pct, xact_commit, tup_updated FROM pg_stat_database WHERE datname=current_database();
SELECT count(*) FILTER (WHERE state='idle in transaction') idle_in_tx, max(now()-xact_start) oldest_tx, max(age(backend_xmin)) xmin_age FROM pg_stat_activity WHERE datname=current_database();
SELECT relname, pg_size_pretty(pg_total_relation_size(relid)) total, n_live_tup, n_dead_tup, n_tup_upd, autovacuum_count FROM pg_stat_user_tables WHERE relname IN ('athletes','training_plans','system_settings','activity_logs','execution_runs') ORDER BY 1;
SELECT calls, round(total_exec_time::numeric) total_ms, round(mean_exec_time::numeric,1) mean_ms, rows, left(regexp_replace(query,'\s+',' ','g'),120) q FROM pg_stat_statements ORDER BY total_exec_time DESC LIMIT 15;
SELECT "case", count(*), round(avg(extract(epoch from (finished_at-started_at)))/60) avg_min, count(*) FILTER (WHERE status<>'success') fallos FROM execution_runs WHERE started_at > now()-interval '24 hours' AND finished_at IS NOT NULL GROUP BY 1 ORDER BY 3 DESC;
SQL
uptime; docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.PIDs}}' | grep -E 'back|postgres-postgres'
```

Objetivos: cache hit > 95 %, `idle_in_tx` = 0, `athletes` < 100 MB estable, load del host < 4,
PIDs del backend < 200.

## 9. Rollback

- Configuración: revertir el compose (o `ALTER SYSTEM RESET ALL`) y volver a desplegar/reiniciar.
- Datos: `docker exec -i "$PG" sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists' < /root/backups/<archivo>.dump`
  (con el backend detenido).

## Opcional

- `postgres-dev` corre en el mismo host sin conexiones (281 MB): `docker stop postgres-dev` libera
  RAM y el puerto 127.0.0.1:5432 del host. Confirmar con el equipo antes.
- (Sustituido por la sección 10.)

## 10. Respaldo nocturno y ensayo de restauración (spec 105)

Dos scripts en `scripts/`, pensados para correr **en el host**:

- `backup.sh [etiqueta]`: dump en formato custom, verificación de que se puede leer (mínimo de
  tablas con datos y de tamaño), copia fuera del servidor si `BACKUP_OFFSITE_CMD` está definido y
  retención de 14 días. Sale con código distinto de 0 si algo falla y **no retira respaldos
  anteriores cuando el nuevo no es válido**. Es el mismo script que usará el pipeline antes de
  cada despliegue (`backup.sh predeploy`).
- `restore_drill.sh [dump]`: restaura el respaldo más reciente en una base desechable dentro del
  mismo contenedor, cuenta `athletes`, `training_plans` y `users`, y la borra. No toca la base de
  producción.

- `pull_backups.sh`: corre en la computadora del desarrollador y **jala** los respaldos del
  servidor (rsync, solo los que faltan), verifica el tamaño contra el servidor y avisa con error si
  el más reciente tiene más de 36 h. Retención local de 30 días conservando siempre los 5 últimos.

Instalado el 2026-11-27:

- Servidor: scripts en `/opt/plataforma/scripts/`, cron en `/etc/cron.d/plataforma-backup`
  (respaldo diario 09:30 UTC = 03:30 CDMX; ensayo de restauración los domingos 10:30 UTC), bitácora
  en `/var/log/plataforma-backup.log`. Primer respaldo `training_db_20261127_050623_manual.dump`
  (219 MB) y primer ensayo: 208 atletas, 1325 planes, 4 usuarios, alembic 046, 56 s.
- Computadora del desarrollador: `~/.local/bin/plataforma-pull-backups` y el timer de usuario
  `plataforma-backup-pull.timer` (04:30 hora local, `Persistent=true`), destino
  `~/Documents/Projects/youngsters/backups/`. El servidor no define `BACKUP_OFFSITE_CMD` (la copia
  la jala la computadora), así que `backup.sh` deja su aviso en la bitácora: es esperado.

Reinstalar en el servidor:

```bash
install -d /opt/plataforma/scripts
install -m 0755 scripts/backup.sh scripts/restore_drill.sh /opt/plataforma/scripts/
# /etc/cron.d/plataforma-backup:
#   30 9 * * * root /opt/plataforma/scripts/backup.sh >> /var/log/plataforma-backup.log 2>&1
#   30 10 * * 0 root /opt/plataforma/scripts/restore_drill.sh >> /var/log/plataforma-backup.log 2>&1
/opt/plataforma/scripts/backup.sh manual && /opt/plataforma/scripts/restore_drill.sh
```

La primera corrida retira los dumps de más de 14 días que haya en `/root/backups`.
