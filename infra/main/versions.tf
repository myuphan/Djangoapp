#infra/bootstrap/main.tf  ──apply──►  creates the bucket: djangoapp-tfstate-501446829039
#infra/main/versions.tf  ── backend "s3" ──────────┘
#save THIS folder's state file in that bucket, at main/terraform.tfstate"


terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  backend "s3" {
    bucket       = "djangoapp-tfstate-501446829039"
    key          = "main/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = var.project
      ManagedBy = "terraform"
    }
  }
}