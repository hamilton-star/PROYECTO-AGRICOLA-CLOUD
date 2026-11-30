output "db_address" {
  description = "Hostname de RDS: valor de RDS_HOST / DB_HOST para los microservicios."
  value       = aws_db_instance.postgres.address
}

output "db_port" {
  description = "Puerto de PostgreSQL (DB_PORT)."
  value       = aws_db_instance.postgres.port
}

output "db_endpoint" {
  description = "Endpoint completo host:puerto."
  value       = aws_db_instance.postgres.endpoint
}

output "db_instance_identifier" {
  description = "Identificador de la instancia RDS."
  value       = aws_db_instance.postgres.identifier
}

output "db_engine_version_actual" {
  description = "Versión exacta de PostgreSQL desplegada."
  value       = aws_db_instance.postgres.engine_version_actual
}

output "db_security_group_id" {
  description = "Security Group de RDS."
  value       = aws_security_group.rds.id
}

output "master_username" {
  description = "Usuario maestro (solo para administración, no para los microservicios)."
  value       = aws_db_instance.postgres.username
}

output "master_user_secret_arn" {
  description = "ARN del secreto de Secrets Manager con la contraseña maestra (RDS_MASTER_SECRET_ARN)."
  value       = aws_db_instance.postgres.master_user_secret[0].secret_arn
}
