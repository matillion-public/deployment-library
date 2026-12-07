# Run with: terraform test  (from runner/aws/eks)
#
# cidr_block has no default and must be a valid IPv4 CIDR block. A missing value is a
# "No value for required variable" error that a run block cannot expect, so it is checked
# with terraform plan outside the test. Uses a mock provider, so no AWS credentials or
# resources are needed.

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { names = ["eu-west-1a", "eu-west-1b"] }
  }
}

variables {
  region = "eu-west-1"
  tags   = {}
}

run "rejects_a_value_that_is_not_a_cidr" {
  command = plan

  variables {
    cidr_block = "10.0.0.0"
  }

  expect_failures = [var.cidr_block]
}

run "rejects_an_ipv6_cidr" {
  command = plan

  variables {
    cidr_block = "fd00::/48"
  }

  expect_failures = [var.cidr_block]
}

# A root test cannot reference aws_vpc.main_vpc inside module.deployment, so these runs check
# that the plan succeeds and the value reaches the root unchanged.

run "accepts_the_pre_dpc_59974_default" {
  command = plan

  variables {
    cidr_block = "172.5.0.0/16"
  }

  assert {
    condition     = var.cidr_block == "172.5.0.0/16"
    error_message = "172.5.0.0/16 must be accepted so deployments created with the old default can set it."
  }
}

run "accepts_10_0_0_0_16" {
  command = plan

  variables {
    cidr_block = "10.0.0.0/16"
  }

  assert {
    condition     = var.cidr_block == "10.0.0.0/16"
    error_message = "10.0.0.0/16 must be accepted."
  }
}

run "existing_vpc_still_needs_a_valid_cidr_block" {
  command = plan

  variables {
    use_existing_vpc = true
    existing_vpc_id  = "vpc-0123456789abcdef0"
    cidr_block       = "not-a-cidr"
  }

  expect_failures = [var.cidr_block]
}
