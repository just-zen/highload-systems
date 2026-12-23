variable "environment" { type = string }
variable "primary_region" { type = string }
variable "standby_region" { type = string }
variable "zones" { type = number }
variable "nodes_per_zone" { type = number }
variable "node_type" { type = string }
variable "cities" { type = set(string) }
variable "db_class" { type = string }
variable "master_password" {
  type      = string
  sensitive = true
}

provider "aws" { region = var.primary_region }

provider "aws" {
  alias  = "dr"
  region = var.standby_region
}

data "aws_rds_engine_version" "postgres" {
  engine                 = "aurora-postgresql"
  parameter_group_family = "aurora-postgresql16"
  latest                 = true
}

locals {
  prod = var.environment == "prod"
  settings = {
    primary_region = var.primary_region
    environment    = var.environment
    zones          = var.zones
    nodes          = var.nodes_per_zone
    type           = var.node_type
    cities         = var.cities
    db_class       = var.db_class
    version        = data.aws_rds_engine_version.postgres.version_actual
  }
}

resource "aws_rds_global_cluster" "city" {
  for_each                  = local.prod ? var.cities : toset([])
  global_cluster_identifier = "car-prod-${each.key}"
  engine                    = "aurora-postgresql"
  engine_version            = local.settings.version
  storage_encrypted         = true
}

module "primary" {
  source     = "./modules/region"
  settings   = local.settings
  site       = "primary"
  global_ids = { for k, v in aws_rds_global_cluster.city : k => v.id }
  password   = var.master_password
}

module "standby" {
  count      = local.prod ? 1 : 0
  providers  = { aws = aws.dr }
  source     = "./modules/region"
  settings   = local.settings
  site       = "standby"
  global_ids = module.primary.ready_global_ids
  password   = null
}

output "primary_endpoints" { value = module.primary.endpoints }

output "standby_endpoints" { value = module.standby[*].endpoints }

output "primary_instance_hosts" { value = module.primary.instance_hosts }

output "standby_instance_hosts" { value = one(module.standby[*].instance_hosts) }
