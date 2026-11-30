# ---------------------------------------------------------------------------
# Generales
# ---------------------------------------------------------------------------
variable "aws_region" {
  description = "Región de AWS donde se crea la base de datos."
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Prefijo de nombres de recursos (solo minúsculas, números y guiones)."
  type        = string
  default     = "agricola-cloud"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}$", var.project_name))
    error_message = "project_name debe empezar con letra y contener solo minúsculas, números y guiones."
  }
}

variable "environment" {
  description = "Nombre del entorno (dev, staging, prod)."
  type        = string
  default     = "dev"
}

# ---------------------------------------------------------------------------
# Red: se reutiliza una VPC existente (no se crea VPC ni NAT Gateway)
# ---------------------------------------------------------------------------
variable "vpc_id" {
  description = "ID de la VPC existente. Si es null se usa la VPC por defecto de la cuenta (solo recomendable en desarrollo)."
  type        = string
  default     = null
}

variable "db_subnet_ids" {
  description = "Subnets (idealmente privadas) para el DB Subnet Group; mínimo 2 en zonas de disponibilidad distintas. Si está vacío se usan todas las subnets de la VPC."
  type        = list(string)
  default     = []
}

variable "app_security_group_ids" {
  description = "Security Groups de los microservicios (EC2/ECS/EKS) autorizados a conectarse al puerto de PostgreSQL."
  type        = list(string)
  default     = []
}

variable "allowed_cidr_blocks" {
  description = "Rangos CIDR privados adicionales autorizados (por ejemplo, una VPN). Nunca 0.0.0.0/0."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.allowed_cidr_blocks : can(cidrhost(c, 0)) && c != "0.0.0.0/0"])
    error_message = "allowed_cidr_blocks debe contener CIDR válidos y no puede incluir 0.0.0.0/0."
  }
}

# ---------------------------------------------------------------------------
# Instancia RDS
# ---------------------------------------------------------------------------
variable "engine_version" {
  description = "Versión de PostgreSQL. \"16\" coincide con postgres:16 usado en docker-compose; RDS elige la versión menor por defecto."
  type        = string
  default     = "16"
}

variable "parameter_group_family" {
  description = "Familia del parameter group; debe coincidir con la versión mayor."
  type        = string
  default     = "postgres16"
}

variable "instance_class" {
  description = "Clase de instancia. db.t4g.micro es la opción de menor costo para desarrollo."
  type        = string
  default     = "db.t4g.micro"
}

variable "allocated_storage" {
  description = "Almacenamiento inicial en GiB (gp3, mínimo 20)."
  type        = number
  default     = 20
}

variable "max_allocated_storage" {
  description = "Límite de autoescalado de almacenamiento en GiB (0 lo desactiva)."
  type        = number
  default     = 50
}

variable "master_username" {
  description = "Usuario maestro (administración). La contraseña la genera y guarda RDS en Secrets Manager."
  type        = string
  default     = "agricola_admin"
}

variable "multi_az" {
  description = "Alta disponibilidad Multi-AZ (duplica el costo). false en desarrollo."
  type        = bool
  default     = false
}

variable "backup_retention_period" {
  description = "Días de retención de backups automáticos (0-35). Algunas cuentas del plan gratuito limitan este valor."
  type        = number
  default     = 7
}

variable "backup_window" {
  description = "Ventana diaria de backup en UTC (hh24:mi-hh24:mi). 08:00-09:00 UTC = 03:00-04:00 en Perú."
  type        = string
  default     = "08:00-09:00"
}

variable "maintenance_window" {
  description = "Ventana semanal de mantenimiento en UTC; no debe solaparse con la de backup."
  type        = string
  default     = "sun:09:30-sun:10:30"
}

variable "deletion_protection" {
  description = "Impide borrar la instancia por accidente. Usar true en producción."
  type        = bool
  default     = false
}

variable "skip_final_snapshot" {
  description = "Si es true, al destruir no se crea snapshot final (desarrollo). En producción usar false."
  type        = bool
  default     = true
}

variable "apply_immediately" {
  description = "Aplicar cambios de inmediato en lugar de esperar la ventana de mantenimiento."
  type        = bool
  default     = true
}

variable "cloudwatch_logs_exports" {
  description = "Logs a exportar a CloudWatch (por ejemplo [\"postgresql\"]). Vacío por defecto para evitar costos."
  type        = list(string)
  default     = []
}
