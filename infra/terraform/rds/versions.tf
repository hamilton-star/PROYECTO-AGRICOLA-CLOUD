terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.40, < 7.0"
    }
  }

  # Estado local por defecto. Para trabajo en equipo, configurar un backend
  # remoto (S3 con bloqueo) — ver docs/AMAZON_RDS.md. El estado no contiene la
  # contraseña maestra porque RDS la gestiona en Secrets Manager.
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Proyecto  = var.project_name
      Entorno   = var.environment
      GestorIaC = "terraform"
      Modulo    = "rds-postgresql"
    }
  }
}
