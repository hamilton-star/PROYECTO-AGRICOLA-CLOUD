locals {
  name       = "${var.project_name}-${var.environment}"
  vpc_id     = var.vpc_id != null ? var.vpc_id : data.aws_vpc.default[0].id
  subnet_ids = length(var.db_subnet_ids) > 0 ? var.db_subnet_ids : data.aws_subnets.vpc[0].ids
}

# ---------------------------------------------------------------------------
# Red existente
# ---------------------------------------------------------------------------
data "aws_vpc" "default" {
  count   = var.vpc_id == null ? 1 : 0
  default = true
}

data "aws_subnets" "vpc" {
  count = length(var.db_subnet_ids) == 0 ? 1 : 0

  filter {
    name   = "vpc-id"
    values = [local.vpc_id]
  }
}

resource "aws_db_subnet_group" "this" {
  name        = "${local.name}-postgres"
  description = "Subnets de la base de datos de los microservicios"
  subnet_ids  = local.subnet_ids

  lifecycle {
    precondition {
      condition     = length(local.subnet_ids) >= 2
      error_message = "El DB Subnet Group necesita al menos 2 subnets en zonas de disponibilidad distintas."
    }
  }
}

# ---------------------------------------------------------------------------
# Security Group: solo PostgreSQL y solo desde los orígenes autorizados
# ---------------------------------------------------------------------------
resource "aws_security_group" "rds" {
  name        = "${local.name}-rds-postgres"
  description = "Acceso a RDS PostgreSQL solo desde los microservicios autorizados"
  vpc_id      = local.vpc_id

  # Sin reglas de salida: RDS no necesita iniciar conexiones.
  tags = { Name = "${local.name}-rds-postgres" }
}

resource "aws_vpc_security_group_ingress_rule" "from_apps" {
  for_each = toset(var.app_security_group_ids)

  security_group_id            = aws_security_group.rds.id
  description                  = "PostgreSQL desde Security Group de microservicios"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = each.value
}

resource "aws_vpc_security_group_ingress_rule" "from_cidr" {
  for_each = toset(var.allowed_cidr_blocks)

  security_group_id = aws_security_group.rds.id
  description       = "PostgreSQL desde rango privado autorizado"
  ip_protocol       = "tcp"
  from_port         = 5432
  to_port           = 5432
  cidr_ipv4         = each.value
}

# ---------------------------------------------------------------------------
# Parámetros del motor
# ---------------------------------------------------------------------------
resource "aws_db_parameter_group" "this" {
  name        = "${local.name}-${var.parameter_group_family}"
  family      = var.parameter_group_family
  description = "Parametros PostgreSQL de ${local.name}"

  # Rechaza cualquier conexión sin TLS (explícito aunque sea el valor por defecto en PG >= 15).
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }

  # Registra consultas lentas (> 1 s) para diagnóstico.
  parameter {
    name  = "log_min_duration_statement"
    value = "1000"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# ---------------------------------------------------------------------------
# Instancia Amazon RDS for PostgreSQL (una instancia, una BD por microservicio)
# ---------------------------------------------------------------------------
resource "aws_db_instance" "postgres" {
  identifier     = "${local.name}-postgres"
  engine         = "postgres"
  engine_version = var.engine_version
  instance_class = var.instance_class

  # Almacenamiento cifrado gp3 con autoescalado acotado
  storage_type          = "gp3"
  allocated_storage     = var.allocated_storage
  max_allocated_storage = var.max_allocated_storage > 0 ? var.max_allocated_storage : null
  storage_encrypted     = true

  # Credenciales: RDS genera la contraseña maestra y la guarda en Secrets Manager.
  # No hay contraseñas en el código ni en el estado de Terraform.
  username                    = var.master_username
  manage_master_user_password = true
  port                        = 5432

  # Red privada
  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.rds.id]
  publicly_accessible    = false
  multi_az               = var.multi_az
  parameter_group_name   = aws_db_parameter_group.this.name
  ca_cert_identifier     = "rds-ca-rsa2048-g1"

  # Backups y mantenimiento
  backup_retention_period    = var.backup_retention_period
  backup_window              = var.backup_window
  maintenance_window         = var.maintenance_window
  copy_tags_to_snapshot      = true
  auto_minor_version_upgrade = true
  deletion_protection        = var.deletion_protection
  skip_final_snapshot        = var.skip_final_snapshot
  final_snapshot_identifier  = var.skip_final_snapshot ? null : "${local.name}-postgres-final"
  apply_immediately          = var.apply_immediately

  # Observabilidad mínima sin costo adicional
  performance_insights_enabled    = false
  enabled_cloudwatch_logs_exports = var.cloudwatch_logs_exports

  tags = { Name = "${local.name}-postgres" }
}
