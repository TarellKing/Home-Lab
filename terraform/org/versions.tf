terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  # No backend block, same reasoning as terraform/bootstrap: this layer runs
  # rarely, by hand, with management-account credentials, and it is the thing
  # that creates the account the other layers live in. Local state, gitignored.
}
