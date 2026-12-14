mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { names = ["eu-central-1a", "eu-central-1b", "eu-central-1c"] }
  }
  mock_data "aws_rds_engine_version" {
    defaults = { version_actual = "16.9" }
  }
}

mock_provider "aws" {
  alias = "dr"
  mock_data "aws_availability_zones" {
    defaults = { names = ["eu-west-1a", "eu-west-1b", "eu-west-1c"] }
  }
}

variables {
  master_password = "unused-in-mock-plan"
}

run "regional_plan" {
  command = plan

  assert {
    condition     = toset(keys(module.primary.endpoints)) == var.cities
    error_message = "Каждому городу нужна основная база."
  }

  assert {
    condition = var.environment == "prod" ? (
      length(module.standby) == 1 && toset(keys(module.standby[0].endpoints)) == var.cities
    ) : length(module.standby) == 0
    error_message = "В prod каждому городу нужна резервная база, в dev достаточно одного региона."
  }
}
