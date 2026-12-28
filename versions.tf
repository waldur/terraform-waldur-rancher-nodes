terraform {
  required_version = ">= 1.10.0"

  required_providers {
    waldur = {
      source = "waldur/waldur"
      # 8.1.5-dev.1: awaits terminations, adopts a create whose order wait timed out,
      # keeps the configured user_data (Waldur trims it) and marks it sensitive
      # (waldur/terraform-provider-waldur-generator!21). A pre-release is only
      # selected when named exactly; move to ~> 8.1.5 once 8.1.5 is released.
      version = "8.1.5-dev.1"
    }
    vault = {
      source  = "hashicorp/vault"
      version = ">= 4.0, < 6.0"
    }
  }
}
