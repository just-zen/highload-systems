variable "environment" { type = string }
variable "primary_context" { type = string }
variable "standby_context" { type = string }
variable "monitoring_values" { type = string }

provider "helm" {
  kubernetes {
    config_path    = pathexpand("~/.kube/config")
    config_context = var.primary_context
  }
}

provider "helm" {
  alias = "dr"
  kubernetes {
    config_path    = pathexpand("~/.kube/config")
    config_context = var.standby_context
  }
}

module "primary" {
  source      = "./modules/releases"
  environment = var.environment
  monitoring  = file("${path.root}/${var.monitoring_values}")
}

module "standby" {
  count       = var.environment == "prod" ? 1 : 0
  providers   = { helm = helm.dr }
  source      = "./modules/releases"
  environment = var.environment
  monitoring  = file("${path.root}/${var.monitoring_values}")
}
