# LocalStack integration test root.
#
# Applies the network module (the full 3-tier VPC layout: public/app/db
# subnets, IGW, NAT, route tables) against LocalStack Community and lets CI
# verify the resulting resources through the real AWS API surface.
#
# Scope note: ALB, ECS and RDS resources require LocalStack Pro, so this test
# intentionally covers only the Community-supported slice (EC2/VPC). The
# remaining modules are still exercised in CI via `terraform plan` of
# envs/dev pointed at LocalStack (see .github/workflows/localstack.yml).

terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region     = "us-east-1"
  access_key = "test"
  secret_key = "test"

  # Point every API call at LocalStack; never at real AWS.
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true

  endpoints {
    ec2  = "http://localhost:4566"
    sts  = "http://localhost:4566"
    iam  = "http://localhost:4566"
    logs = "http://localhost:4566"
  }
}

module "network" {
  source = "../../modules/network"

  name     = "t3t-ls"
  vpc_cidr = "10.20.0.0/16"
  az_count = 2

  # NAT and flow logs enabled on purpose: exercises the EIP/NAT/route and
  # flow-log code paths that dev (enable_nat = false) skips.
  enable_nat         = true
  single_nat_gateway = true
  enable_flow_logs   = true

  tags = {
    Test = "localstack"
  }
}

output "vpc_id" {
  value = module.network.vpc_id
}

output "public_subnet_ids" {
  value = module.network.public_subnet_ids
}

output "app_subnet_ids" {
  value = module.network.app_subnet_ids
}

output "db_subnet_ids" {
  value = module.network.db_subnet_ids
}
