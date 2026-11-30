# Amazon RDS for PostgreSQL — PROYECTO-AGRICOLA-CLOUD

Este documento describe la integración de **Amazon RDS for PostgreSQL** con los microservicios de la plataforma de comercialización agrícola de Cusco: la arquitectura, la configuración, el despliegue, las pruebas y la eliminación de recursos.

> **Estado de verificación.** El código, los scripts SQL y las pruebas se ejecutaron contra un PostgreSQL 16 local con TLS y verificación de certificado (`verify-full`), que imita la conexión a RDS. **La conexión contra una instancia real de Amazon RDS no se ha probado**, porque no se contaba con credenciales de AWS. Terraform se revisó a nivel de sintaxis HCL, pero no se ejecutó `terraform validate` ni `plan`: el job de CI `validar-infraestructura-rds` lo hace en GitHub Actions.

---

## 1. Arquitectura implementada

Los seis microservicios ya usaban PostgreSQL 16 con el patrón **database-per-service**, una base de datos por servicio. En AWS se mantiene ese patrón dentro de **una sola instancia RDS**:

- Cada microservicio tiene **su propia base de datos** y **su propio usuario** dentro de la instancia.
- Ningún usuario puede conectarse a la base de datos de otro servicio (`REVOKE CONNECT ... FROM PUBLIC`).
- La instancia está en subnets privadas, sin IP pública. Solo acepta conexiones al puerto 5432 desde los Security Groups de los microservicios.
- Todas las conexiones usan TLS (`rds.force_ssl = 1`). Los servicios validan el certificado con el bundle de CA de AWS.

```mermaid
flowchart LR
    subgraph VPC["VPC (subnets privadas)"]
        subgraph APP["Cómputo de microservicios (EC2 / ECS)<br/>SG: sg-microservicios"]
            U[usuarios]
            PR[productores]
            C[compradores]
            PC[productos-catalogo]
            PE[pedidos]
            N[notificaciones]
        end

        SG{{"Security Group RDS<br/>entrada TCP 5432<br/>solo desde sg-microservicios"}}

        subgraph RDS["Amazon RDS for PostgreSQL 16 (db.t4g.micro, cifrado, privado)"]
            DBU[(usuarios_db)]
            DBPR[(productores_db)]
            DBC[(compradores_db)]
            DBPC[(productos_db)]
            DBPE[(pedidos_db)]
            DBN[(notificaciones_db)]
        end
    end

    SM[(AWS Secrets Manager<br/>contraseña maestra y<br/>contraseñas por servicio)]

    U -- "TLS verify-full" --> SG
    PR --> SG
    C --> SG
    PC --> SG
    PE --> SG
    N --> SG
    SG --> DBU & DBPR & DBC & DBPC & DBPE & DBN
    SM -. "inyección de DB_PASSWORD" .-> APP
```

Flujo simplificado: **Microservicio → Security Group → Amazon RDS**.

### Por qué una instancia con varias bases de datos y no seis instancias

| Opción | Independencia de datos | Costo en desarrollo | Operación |
|---|---|---|---|
| 6 instancias RDS | Total (también de recursos) | ~6× | 6 backups, 6 parches |
| **1 instancia, 6 bases y 6 usuarios** (elegida) | Lógica: cada servicio solo ve su base | 1× | Un solo punto de gestión |
| 1 base compartida | Ninguna (monolito de datos) | 1× | Rompe los microservicios |

La opción elegida mantiene el contrato *database-per-service*. Si un servicio necesita aislamiento de recursos en producción, basta con desplegar otra instancia con el mismo módulo Terraform y cambiar su `DB_HOST`. El código no cambia.

## 2. Justificación del motor

- **El motor ya era PostgreSQL 16.** `docker-compose.yml` usa `postgres:16` y `postgres:16-alpine`, y los seis servicios usan el driver `pg`.
- Los esquemas (`init.sql`) usan `SERIAL`, `pg_get_serial_sequence`, `setval` y `ON CONFLICT`, que son propios de PostgreSQL.
- Pedidos y notificaciones usan transacciones explícitas (`BEGIN/COMMIT/ROLLBACK`), que RDS for PostgreSQL soporta sin cambios.
- Cambiar de motor no aportaba nada y obligaba a reescribir SQL. Por eso RDS usa `engine_version = "16"`, la misma versión mayor que en local.

## 3. Microservicios conectados

| Microservicio | Base de datos | Usuario | Puerto app | Variable de contraseña |
|---|---|---|---|---|
| usuarios | `usuarios_db` | `usuarios_user` | 3003 | `USUARIOS_DB_PASSWORD` |
| productores | `productores_db` | `productores_user` | 3004 | `PRODUCTORES_DB_PASSWORD` |
| compradores | `compradores_db` | `compradores_user` | 3001 | `COMPRADORES_DB_PASSWORD` |
| productos-catalogo | `productos_db` | `productos_user` | 3002 | `PRODUCTOS_DB_PASSWORD` |
| pedidos | `pedidos_db` | `pedidos_user` | 3005 | `PEDIDOS_DB_PASSWORD` |
| notificaciones | `notificaciones_db` | `notificaciones_user` | 3006 | `NOTIFICACIONES_DB_PASSWORD` |

Los nombres coinciden con los del entorno local, así que `DB_NAME` y `DB_USER` no cambian entre local y RDS.

## 4. Diseño de la base de datos

- **Esquemas:** son los `init.sql` existentes de cada servicio, sin modificaciones. `infra/rds/scripts/inicializar-rds.sh` los carga **con el usuario de cada servicio**, de modo que cada servicio es propietario de sus tablas.
- **Usuarios** (`infra/rds/sql/01_bases_y_usuarios.sql`):
  - `LOGIN` sin `SUPERUSER`, `CREATEDB`, `CREATEROLE` ni `REPLICATION`.
  - `CONNECTION LIMIT 20` por usuario, para que un servicio no agote las conexiones de la instancia.
  - `CONNECT` y `TEMPORARY` solo sobre su propia base. Al resto se le revoca el acceso a `PUBLIC`.
- **Usuario maestro** (`agricola_admin`): solo para administración. Ningún microservicio lo usa.

> Mejora para producción: separar en cada servicio un rol *propietario* (migraciones) y un rol de *aplicación* con solo `SELECT/INSERT/UPDATE/DELETE`.

## 5. Configuración de Amazon RDS (Terraform)

Archivos en `infra/terraform/rds/`:

| Parámetro | Valor por defecto | Motivo |
|---|---|---|
| Motor / versión | `postgres` / `16` | Igual que en local; RDS elige la versión menor por defecto y aplica parches menores automáticamente |
| Clase | `db.t4g.micro` | La de menor costo, suficiente para desarrollo |
| Almacenamiento | 20 GiB `gp3`, autoescalado hasta 50 GiB | Mínimo de gp3, con un tope para controlar el costo |
| Cifrado en reposo | `storage_encrypted = true` (clave KMS administrada por AWS) | Sin costo adicional de KMS |
| Disponibilidad | `multi_az = false` | Multi-AZ duplica el costo; activar en producción |
| Backups | 7 días; ventana 08:00-09:00 UTC (03:00-04:00 hora de Perú) | Recuperación a un punto en el tiempo |
| Mantenimiento | Domingo 09:30-10:30 UTC | No se solapa con el backup |
| Credencial maestra | `manage_master_user_password = true` | RDS genera la contraseña y la guarda en Secrets Manager; no aparece en el código ni en el estado de Terraform |
| Acceso público | `publicly_accessible = false` | La base de datos no se expone a Internet |
| Parameter group | `rds.force_ssl = 1`, `log_min_duration_statement = 1000` | TLS obligatorio y registro de consultas lentas |
| Certificado | `rds-ca-rsa2048-g1` | La CA debe estar en el `global-bundle.pem` |
| Protección contra borrado | `false` (dev) | Usar `true` y `skip_final_snapshot = false` en producción |
| Performance Insights / logs a CloudWatch | Desactivados | Evitan costos; se activan con variables |

**Outputs:** `db_address`, `db_port`, `db_endpoint`, `db_instance_identifier`, `db_engine_version_actual`, `db_security_group_id`, `master_username` y `master_user_secret_arn`.

### Valores que debe proporcionar el administrador

| Variable Terraform | Qué es | Cómo obtenerla |
|---|---|---|
| `aws_region` | Región | Elegida por el equipo |
| `vpc_id` | VPC existente (o `null` para la VPC por defecto, solo en dev) | `aws ec2 describe-vpcs` |
| `db_subnet_ids` | 2 o más subnets **privadas** en AZ distintas | `aws ec2 describe-subnets --filters Name=vpc-id,Values=<vpc>` |
| `app_security_group_ids` | SG de la EC2/ECS donde corren los microservicios | Consola EC2 → Security Groups |
| `allowed_cidr_blocks` | Opcional: rango privado de una VPN | Equipo de red |

> Si `db_subnet_ids` se deja vacío, se usan **todas** las subnets de la VPC, incluidas las públicas. Aun así, la instancia no tiene IP pública y el Security Group limita el acceso. Para producción, indicar subnets privadas de forma explícita.

## 6. Configuración de red

- **VPC:** se reutiliza una existente. No se crean VPC ni NAT Gateway, que tienen costo por hora.
- **DB Subnet Group:** `${project}-${env}-postgres`, con al menos 2 AZ (lo exige RDS y lo comprueba una `precondition`).
- **Security Group de RDS** (`${project}-${env}-rds-postgres`):
  - Entrada: TCP 5432 **solo** desde los SG de `app_security_group_ids` (referencia entre SG, sin IPs fijas) y desde los CIDR privados opcionales. Hay una validación que rechaza `0.0.0.0/0`.
  - Salida: ninguna regla, porque RDS no necesita iniciar conexiones.
- **Resolución por DNS:** los servicios usan el endpoint DNS de RDS (`DB_HOST`), nunca una IP. El endpoint no cambia tras un failover o un reinicio.

## 7. Variables de entorno

Módulo común: `microservicios/<servicio>/src/config/database.js` (idéntico en los seis servicios).

| Variable | Obligatoria | Por defecto | Descripción |
|---|---|---|---|
| `DB_HOST` | No | `localhost` | Host de PostgreSQL (local: `<servicio>-db`; AWS: endpoint de RDS) |
| `DB_PORT` | No | `5432` | Puerto |
| `DB_NAME` | No* | Nombre de la base de cada servicio | Base de datos |
| `DB_USER` | No* | Usuario de cada servicio | Usuario |
| `DB_PASSWORD` | **Sí** | — | Contraseña. Ya no hay contraseñas por defecto en el código |
| `DB_SSL` | No | `false` | `true` para RDS |
| `DB_SSL_REJECT_UNAUTHORIZED` | No | `true` | Valida el certificado del servidor. Poner `false` solo para diagnóstico |
| `DB_SSL_CA_PATH` | Con RDS | — | Ruta al `global-bundle.pem` (en Compose: `/certs/global-bundle.pem`) |
| `DB_POOL_MIN` | No | `0` | Conexiones mínimas del pool |
| `DB_POOL_MAX` | No | `10` (`5` en el override de RDS) | Conexiones máximas del pool |
| `DB_POOL_IDLE_TIMEOUT_MS` | No | `30000` | Tiempo tras el que se cierra una conexión inactiva |
| `DB_CONNECTION_TIMEOUT_MS` | No | `5000` | Tiempo máximo para obtener una conexión |
| `DB_STATEMENT_TIMEOUT_MS` | No | `15000` | Tiempo máximo por consulta |
| `DB_APPLICATION_NAME` | No | `ms-<servicio>` | Aparece en `pg_stat_activity` |

\* Cada `db.js` aporta valores por defecto no secretos.

Para Docker Compose con RDS hay que copiar `microservicios/.env.rds.example` a `.env.rds` y completar `RDS_HOST`, `RDS_PORT` y las seis variables `*_DB_PASSWORD`.

> Dimensionamiento: 6 servicios × `DB_POOL_MAX` deben quedar por debajo del `max_connections` de la instancia y respetar el `CONNECTION LIMIT 20` de cada usuario. Con `DB_POOL_MAX=5` se usan como máximo 30 conexiones en total (5 por servicio) por cada réplica desplegada.

## 8. Cambios en el módulo de conexión

- **Un único pool por proceso** (`src/db.js`). Se mantiene la misma interfaz `module.exports = pool`, así que `app.js` y las pruebas existentes no cambian.
- **Validación al arrancar:** si faltan variables o tienen valores inválidos, el error enumera las variables pero nunca muestra sus valores.
- **TLS** con verificación de certificado y CA configurable.
- **Manejador `pool.on('error')`:** un reinicio o failover de RDS ya no hace caer el proceso.
- **Verificación al iniciar:** se ejecuta `SELECT 1` con reintentos y se registra host, base, usuario, modo SSL y tamaño del pool, **sin la contraseña**.
- **Cierre controlado:** ante `SIGTERM` o `SIGINT` se cierra el servidor HTTP y después el pool, con un límite de 10 s. Los Dockerfiles ejecutan `node src/server.js` en lugar de `npm start` para que la señal llegue al proceso.
- **SQL parametrizado:** la auditoría confirmó que todas las consultas existentes usan `$1..$n`. El módulo nuevo también lo hace, y hay una prueba que comprueba que una cadena con inyección SQL se guarda como texto literal.
- **`.dockerignore`** en todos los servicios: evita copiar `.env`, `node_modules` o certificados a las imágenes.

## 9. Pasos para desplegar

### Requisitos

- AWS CLI v2 configurada con permisos sobre RDS, EC2 (SG y subnets) y Secrets Manager.
- Terraform 1.5 o superior.
- En el equipo que inicializa la base de datos: `psql` 15 o superior, `jq` y acceso de red a la VPC.

### Paso 1 — Crear la infraestructura

```bash
cd infra/terraform/rds
cp terraform.tfvars.example terraform.tfvars    # completar vpc_id, subnets, SG de la app
terraform init
terraform plan -out rds.tfplan
terraform apply rds.tfplan                       # tarda ~10-15 minutos
```

### Paso 2 — Obtener el endpoint de RDS

```bash
terraform output -raw db_address              # → RDS_HOST / DB_HOST
terraform output -raw db_port                 # → 5432
terraform output -raw master_user_secret_arn  # → RDS_MASTER_SECRET_ARN
```

También se puede ver en la consola: RDS → Databases → `agricola-cloud-dev-postgres` → *Connectivity & security* → *Endpoint*.

### Paso 3 — Generar las contraseñas por servicio y guardarlas en Secrets Manager

```bash
for s in usuarios productores compradores productos pedidos notificaciones; do
  aws secretsmanager create-secret \
    --name "agricola-cloud/dev/db/$s" \
    --secret-string "$(openssl rand -base64 32 | tr -d '/+=' | cut -c1-32)"
done
```

### Paso 4 — Inicializar bases de datos, usuarios y esquemas

RDS es privado, así que este paso se hace desde un equipo dentro de la VPC: una EC2 conectada por **SSM Session Manager**, AWS CloudShell en modo VPC o la propia EC2 de los microservicios. Ese equipo debe estar en un SG incluido en `app_security_group_ids`.

```bash
git clone https://github.com/hamilton-star/PROYECTO-AGRICOLA-CLOUD.git && cd PROYECTO-AGRICOLA-CLOUD
./infra/rds/scripts/descargar-ca-rds.sh             # → microservicios/certs/global-bundle.pem

export RDS_HOST="<db_address>"
export RDS_CA_BUNDLE="$PWD/microservicios/certs/global-bundle.pem"
export RDS_MASTER_SECRET_ARN="<master_user_secret_arn>"
leer() { aws secretsmanager get-secret-value --secret-id "agricola-cloud/dev/db/$1" --query SecretString --output text; }
export USUARIOS_DB_PASSWORD="$(leer usuarios)"       PRODUCTORES_DB_PASSWORD="$(leer productores)"
export COMPRADORES_DB_PASSWORD="$(leer compradores)" PRODUCTOS_DB_PASSWORD="$(leer productos)"
export PEDIDOS_DB_PASSWORD="$(leer pedidos)"         NOTIFICACIONES_DB_PASSWORD="$(leer notificaciones)"

./infra/rds/scripts/inicializar-rds.sh    # idempotente; --solo-usuarios / --solo-esquemas
```

Si una base de datos ya tiene tablas, el script no vuelve a cargar su `init.sql`, porque los de usuarios y productores no son idempotentes. Volver a ejecutar el script también sirve para **rotar contraseñas**.

### Paso 5 — Conectar los microservicios

**Opción A: Docker Compose en una EC2 dentro de la VPC.**

```bash
cd microservicios
cp .env.rds.example .env.rds         # completar RDS_HOST y las 6 contraseñas
docker compose --env-file .env.rds -f docker-compose.yml -f docker-compose.rds.yml up -d --build
```

El override `docker-compose.rds.yml` hace lo siguiente:

- Mueve los contenedores `*-db` al perfil `local-db`, así que no se inician.
- Quita la dependencia de los servicios hacia esas bases locales.
- Configura `DB_SSL=true` y monta `certs/global-bundle.pem` en modo solo lectura.

**Opción B: ECS u otro orquestador.** Definir las mismas variables de la sección 7. Inyectar `DB_PASSWORD` desde Secrets Manager (en ECS, con `secrets` en la task definition) y añadir el SG de las tareas a `app_security_group_ids`. El bundle de CA se puede copiar en la imagen o montar como volumen.

### Paso 6 — Verificar

```bash
docker compose logs | grep "\[db\]"
#  [db] Conexión verificada (host=<endpoint> ... ssl=activado (verificando certificado con CA propia) ...)
curl http://localhost:3015/health && curl http://localhost:3003/usuarios
```

Comprobación de TLS desde `psql`:

```sql
SELECT usename, ssl, version FROM pg_stat_ssl JOIN pg_stat_activity USING (pid) WHERE datname LIKE '%_db';
```

## 10. Cómo ejecutar las pruebas

**Entorno local (sin AWS), el mismo que usa CI:**

```bash
cd microservicios
docker compose up -d --build
docker compose exec -T pedidos-app npm test     # repetir por servicio
```

**Contra RDS** (desde un equipo dentro de la VPC, con la CA descargada):

```bash
cd microservicios/pedidos && npm ci
DB_HOST=<endpoint> DB_NAME=pedidos_db DB_USER=pedidos_user DB_PASSWORD=... \
DB_SSL=true DB_SSL_CA_PATH=../certs/global-bundle.pem npm test
```

`tests/database.test.js` (nuevo en cada servicio) cubre:

| Prueba | Qué valida |
|---|---|
| Configuración (6 casos, sin base de datos) | Variables obligatorias, rangos del pool y el puerto, TLS y CA, que la contraseña nunca aparezca en mensajes ni logs |
| Conexión y consultas | El pool del servicio conecta y ejecuta `SELECT` |
| Inserción y recuperación | Tabla temporal, `INSERT ... RETURNING` y `SELECT` parametrizados; la cadena con inyección SQL se guarda literal |
| Pool | 6 consultas concurrentes con `max=2`: nunca más de 2 conexiones, cola vacía al final, cierre idempotente |
| Errores de conexión | Puerto cerrado → `ECONNREFUSED` controlado; `verifyConnection` devuelve `false` sin detener el proceso |

### Resultados obtenidos (30/11/2026)

Entorno: PostgreSQL 16.15 local con certificado propio (CN=localhost); bases y usuarios creados con los scripts de `infra/rds`, igual que se hará en RDS.

| Servicio | Con TLS `verify-full` | Sin TLS (modo CI) |
|---|---|---|
| usuarios | 15/15 ✔ | 15/15 ✔ |
| productores | 15/15 ✔ | 15/15 ✔ |
| compradores | 13/13 ✔ | 13/13 ✔ |
| productos-catalogo | 13/13 ✔ | 13/13 ✔ |
| pedidos | 26/26 ✔ | 26/26 ✔ |
| notificaciones | 22/22 ✔ | 22/22 ✔ |

Comprobaciones adicionales:

- `pg_stat_ssl` mostró `ssl=true, TLSv1.3`.
- Con una CA incorrecta, la conexión se rechazó (`UNABLE_TO_VERIFY_LEAF_SIGNATURE`).
- `SIGTERM` cerró el servidor y el pool, con código de salida 0.
- `pedidos_user` no pudo conectarse a `usuarios_db` (`permission denied`).
- `docker compose config` resolvió correctamente con y sin el override de RDS.
- El override falla con un mensaje claro si faltan variables.

**Pendiente o no verificado en este entorno:**

- Conexión a RDS real.
- `terraform validate`, `plan` y `apply`: el registro de Terraform no era accesible; lo cubre el job de CI.
- `docker compose up` completo: Docker Hub no era accesible; lo cubre el job de CI existente.
- Descarga real de `global-bundle.pem`.

## 11. Consideraciones de seguridad

- **Sin credenciales en el repositorio.** Se eliminaron las contraseñas por defecto de `db.js`. Los archivos `.env`, `.env.*`, `terraform.tfvars`, `*.tfstate` y `certs/*.pem` están en `.gitignore`; solo se versionan las plantillas `*.example`. Las contraseñas de `docker-compose.yml` son de las bases locales de desarrollo y ya existían.
- **Contraseña maestra** gestionada por RDS en Secrets Manager. Las contraseñas de los servicios también se guardan en Secrets Manager y se pasan a `psql` por variable de entorno (`\getenv`), nunca como argumentos visibles en `ps`.
- **Red:** RDS sin IP pública; SG con una sola regla de entrada (5432) desde los SG autorizados; prohibido `0.0.0.0/0`.
- **TLS** obligatorio en el servidor (`rds.force_ssl=1`) y validación `verify-full` en el cliente con el bundle de CA de AWS. Si `DB_SSL_REJECT_UNAUTHORIZED=false`, el servicio emite una advertencia.
- **Mínimo privilegio:** un usuario por servicio, sin privilegios administrativos, limitado a su base y con límite de conexiones.
- **Logs:** el módulo solo registra host, puerto, base, usuario, modo SSL y código de error. Hay pruebas que verifican que la contraseña no aparece.
- **Cifrado en reposo** y backups automáticos con 7 días de retención.
- **Imágenes:** `.dockerignore` excluye `.env`, `.env.*` y `certs/`.

## 12. Cómo eliminar los recursos de AWS para evitar costos

```bash
# 1. Detener los microservicios que usan RDS
docker compose --env-file .env.rds -f docker-compose.yml -f docker-compose.rds.yml down

# 2. Destruir RDS, el parameter group, el subnet group y el SG.
#    El secreto maestro que gestiona RDS se elimina junto con la instancia.
cd infra/terraform/rds
terraform destroy

# 3. Borrar los secretos de los servicios (PERMANENTE: no se pueden recuperar)
for s in usuarios productores compradores productos pedidos notificaciones; do
  aws secretsmanager delete-secret --secret-id "agricola-cloud/dev/db/$s" --force-delete-without-recovery
done

# 4. Comprobar que no quedan snapshots manuales ni instancias
aws rds describe-db-snapshots --snapshot-type manual --query "DBSnapshots[?starts_with(DBSnapshotIdentifier, 'agricola-cloud')]"
aws rds describe-db-instances --query "DBInstances[].DBInstanceIdentifier"
```

Si se cambió `deletion_protection = true`, primero hay que ponerlo en `false` y ejecutar `terraform apply`. Si `skip_final_snapshot = false`, se crea `agricola-cloud-dev-postgres-final`, que genera costo de almacenamiento hasta que se borre.

## 13. Archivos creados y modificados

**Creados**

- `docs/AMAZON_RDS.md`
- `infra/terraform/rds/{versions,variables,main,outputs}.tf`, `terraform.tfvars.example`, `.gitignore`
- `infra/rds/sql/01_bases_y_usuarios.sql`
- `infra/rds/scripts/inicializar-rds.sh`, `infra/rds/scripts/descargar-ca-rds.sh`
- `microservicios/docker-compose.rds.yml`, `microservicios/.env.rds.example`, `microservicios/certs/README.md`
- `microservicios/<servicio>/src/config/database.js` (×6)
- `microservicios/<servicio>/tests/database.test.js` (×6)
- `microservicios/{compradores,productos-catalogo,pedidos,notificaciones}/.dockerignore`

**Modificados**

- `microservicios/<servicio>/src/db.js` (×6): usa el módulo común, sin contraseñas por defecto.
- `microservicios/<servicio>/src/server.js` (×6): verifica la conexión y hace un cierre controlado.
- `microservicios/<servicio>/Dockerfile` (×6): `CMD ["node", "src/server.js"]`.
- `microservicios/{usuarios,productores}/.dockerignore`: excluyen `.env.*` y `certs/`.
- `.gitignore`: añade `.env.*`, certificados y archivos de Terraform.
- `.github/workflows/ci.yml`: nuevo job `validar-infraestructura-rds`; el job existente no cambia.

**Sin cambios:** `docker-compose.yml`, `app.js`, `init.sql` y `package.json` de todos los servicios, es decir, la lógica de negocio y las dependencias.
