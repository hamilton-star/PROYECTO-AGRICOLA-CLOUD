#!/usr/bin/env bash
# =============================================================================
# Inicializa Amazon RDS for PostgreSQL para los microservicios:
#   1) crea una base de datos y un usuario por microservicio (usuario maestro);
#   2) carga el init.sql de cada microservicio con SU propio usuario.
#
# Debe ejecutarse desde un equipo con acceso de red a RDS (la instancia es
# privada): por ejemplo, una EC2 en la misma VPC conectada con SSM Session
# Manager, o AWS CloudShell en modo VPC. Requisitos: bash, psql >= 15 y,
# opcionalmente, aws CLI v2 + jq para leer el secreto del usuario maestro.
#
# Variables de entorno:
#   RDS_HOST                 endpoint (terraform output -raw db_address)   [obligatoria]
#   RDS_PORT                 por defecto 5432
#   RDS_CA_BUNDLE            ruta al global-bundle.pem de AWS              [obligatoria]
#   RDS_MASTER_SECRET_ARN    ARN del secreto gestionado por RDS (terraform output -raw master_user_secret_arn)
#     o bien RDS_MASTER_USER + RDS_MASTER_PASSWORD
#   USUARIOS_DB_PASSWORD, PRODUCTORES_DB_PASSWORD, COMPRADORES_DB_PASSWORD,
#   PRODUCTOS_DB_PASSWORD, PEDIDOS_DB_PASSWORD, NOTIFICACIONES_DB_PASSWORD
#
# Uso:  ./infra/rds/scripts/inicializar-rds.sh [--solo-usuarios | --solo-esquemas]
# Las contraseñas nunca se pasan como argumentos (no aparecen en `ps`).
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
MS_DIR="$REPO_ROOT/microservicios"
MODO="${1:-todo}"

: "${RDS_HOST:?Define RDS_HOST con el endpoint de RDS}"
: "${RDS_CA_BUNDLE:?Define RDS_CA_BUNDLE con la ruta al global-bundle.pem}"
RDS_PORT="${RDS_PORT:-5432}"
[[ -r "$RDS_CA_BUNDLE" ]] || { echo "No se puede leer RDS_CA_BUNDLE=$RDS_CA_BUNDLE" >&2; exit 1; }

conn() { # conn <base> <usuario>
  printf 'host=%s port=%s dbname=%s user=%s sslmode=verify-full sslrootcert=%s connect_timeout=10' \
    "$RDS_HOST" "$RDS_PORT" "$1" "$2" "$RDS_CA_BUNDLE"
}

cargar_maestro() {
  if [[ -n "${RDS_MASTER_SECRET_ARN:-}" ]]; then
    command -v aws >/dev/null && command -v jq >/dev/null || { echo "Se necesitan aws CLI y jq" >&2; exit 1; }
    local secreto
    secreto="$(aws secretsmanager get-secret-value --secret-id "$RDS_MASTER_SECRET_ARN" --query SecretString --output text)"
    RDS_MASTER_USER="$(jq -r .username <<<"$secreto")"
    RDS_MASTER_PASSWORD="$(jq -r .password <<<"$secreto")"
  fi
  : "${RDS_MASTER_USER:?Define RDS_MASTER_SECRET_ARN o RDS_MASTER_USER/RDS_MASTER_PASSWORD}"
  : "${RDS_MASTER_PASSWORD:?Define RDS_MASTER_SECRET_ARN o RDS_MASTER_USER/RDS_MASTER_PASSWORD}"
}

crear_bases_y_usuarios() {
  cargar_maestro
  echo "==> Creando bases de datos y usuarios en $RDS_HOST"
  PGPASSWORD="$RDS_MASTER_PASSWORD" psql "$(conn postgres "$RDS_MASTER_USER")" \
    -v ON_ERROR_STOP=1 -f "$REPO_ROOT/infra/rds/sql/01_bases_y_usuarios.sql"
}

# carpeta | base | usuario | variable con la contraseña
SERVICIOS=(
  "usuarios|usuarios_db|usuarios_user|USUARIOS_DB_PASSWORD"
  "productores|productores_db|productores_user|PRODUCTORES_DB_PASSWORD"
  "compradores|compradores_db|compradores_user|COMPRADORES_DB_PASSWORD"
  "productos-catalogo|productos_db|productos_user|PRODUCTOS_DB_PASSWORD"
  "pedidos|pedidos_db|pedidos_user|PEDIDOS_DB_PASSWORD"
  "notificaciones|notificaciones_db|notificaciones_user|NOTIFICACIONES_DB_PASSWORD"
)

cargar_esquemas() {
  for entrada in "${SERVICIOS[@]}"; do
    IFS='|' read -r carpeta base usuario var_pw <<<"$entrada"
    local pw="${!var_pw:-}"
    [[ -n "$pw" ]] || { echo "Falta la variable $var_pw" >&2; exit 1; }
    local existe
    existe="$(PGPASSWORD="$pw" psql "$(conn "$base" "$usuario")" -tAc \
      "SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public'")"
    if [[ "$existe" != "0" ]]; then
      echo "==> $base ya tiene tablas: se omite $carpeta/init.sql"
      continue
    fi
    echo "==> Cargando $carpeta/init.sql en $base como $usuario"
    PGPASSWORD="$pw" psql "$(conn "$base" "$usuario")" -v ON_ERROR_STOP=1 -q \
      -f "$MS_DIR/$carpeta/init.sql" >/dev/null
  done
}

case "$MODO" in
  --solo-usuarios) crear_bases_y_usuarios ;;
  --solo-esquemas) cargar_esquemas ;;
  todo) crear_bases_y_usuarios; cargar_esquemas ;;
  *) echo "Uso: $0 [--solo-usuarios | --solo-esquemas]" >&2; exit 2 ;;
esac
echo "==> Listo."
