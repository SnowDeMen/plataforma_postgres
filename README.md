# PostgreSQL - Servicio de Base de Datos

Servicio PostgreSQL independiente para la plataforma de entrenamientos.

## Despliegue en EasyPanel

### 1. Crear el Servicio

1. En EasyPanel, crear nuevo servicio (tipo Compose) desde este repositorio.
2. Configurar las variables de entorno:

```
POSTGRES_USER=training_user
POSTGRES_PASSWORD=<password_seguro>
POSTGRES_DB=training_db
```

> **Rama desplegada.** El servicio de producción (`185.28.22.216`) está configurado sobre la rama
> `calendario`. Al hacer cambios en `main`, hay que llevarlos también a `calendario`
> (`git push origin main:calendario`, es fast-forward) o cambiar la rama del servicio en EasyPanel.
> Verificar en el servidor con `git -C /etc/easypanel/projects/plataforma_entrenamientos/postgres/code branch`.

> **No definir `container_name` ni `ports` en `docker-compose.yml`.** El backend de prod se conecta al
> hostname por defecto de compose (`plataforma_entrenamientos_postgres-postgres-1`) y el puerto 5432
> del host ya está ocupado por otro contenedor en el VPS. Lo local va en `docker-compose.local.yml`.

### 2. Configurar el Backend

En el servicio backend, agregar la variable `DATABASE_URL`:

```
DATABASE_URL=postgresql+asyncpg://training_user:<password>@plataforma_entrenamientos_postgres-postgres-1:5432/training_db
```

### 3. Configuración de rendimiento

`docker-compose.yml` pasa la configuración de Postgres como flags `-c` (memoria, WAL,
`pg_stat_statements`, `idle_in_transaction_session_timeout`) y recursos del contenedor
(`shm_size`, `mem_reservation`, `cpu_shares`, `oom_score_adj`). Cualquier cambio requiere
"Deploy" del servicio (recrea el contenedor; segundos de corte). El procedimiento completo de
mantenimiento está en [RUNBOOK.md](RUNBOOK.md).

## Desarrollo Local

```bash
cd plataforma_postgres

# Copiar variables de entorno y editarlas
cp env.example .env

# Crear la red compartida con el backend (una sola vez)
docker network create easypanel

# Iniciar PostgreSQL con nombre postgres-<ENV> y puerto publicado en 127.0.0.1:<POSTGRES_PORT>
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d

# Ver logs
docker compose logs -f

# Conectarse a la base de datos
docker exec -it postgres-local psql -U training_user -d training_db
```

## Estructura

```
postgres/
├── docker-compose.yml        # Servicio (prod y base local): imagen, flags de Postgres, recursos
├── docker-compose.local.yml  # Override local: container_name y puerto en localhost
├── env.example               # Template de variables
├── README.md                 # Este archivo
├── RUNBOOK.md                # Mantenimiento: backup, VACUUM FULL, cambio de config, verificación
└── init/
    └── 01-init-schema.sql    # Script de inicialización (extensiones)
```

## Backups

### Crear backup manual

```bash
# Local
docker exec postgres-local sh -c 'pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB"' > backup.dump

# Producción (desde el VPS)
docker exec plataforma_entrenamientos_postgres-postgres-1 sh -c 'pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB"' > /root/backups/training_db_$(date +%Y%m%d_%H%M).dump
```

### Restaurar backup

```bash
docker exec -i <contenedor> sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists' < backup.dump
```

## Variables de Entorno

| Variable | Descripción | Valor por defecto |
|----------|-------------|-------------------|
| `POSTGRES_USER` | Usuario de la BD | `training_user` |
| `POSTGRES_PASSWORD` | Password del usuario | (requerido) |
| `POSTGRES_DB` | Nombre de la BD | `training_db` |
| `ENV` | Solo local: sufijo del `container_name` (`postgres-<ENV>`) | `local` |
| `POSTGRES_PORT` | Solo local: puerto publicado en 127.0.0.1 | `5432` |
