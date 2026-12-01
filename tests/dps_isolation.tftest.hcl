mock_provider "aws" {
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_route_tables" { defaults = { ids = ["rtb-0123456789abcdef0"] } }
  mock_data "aws_route_table" { defaults = { routes = [] } }
  mock_data "aws_subnet" { defaults = { vpc_id = "vpc-0123456789abcdef0", map_public_ip_on_launch = false, cidr_block = "10.4.64.0/24" } }
  mock_resource "aws_security_group" { defaults = { arn = "arn:aws:ec2:us-east-2:123456789012:security-group/sg-0123456789abcdef0" } }
  mock_resource "aws_iam_role" { defaults = { arn = "arn:aws:iam::123456789012:role/sfk-test" } }
  mock_resource "aws_ecs_cluster" { defaults = { arn = "arn:aws:ecs:us-east-2:123456789012:cluster/sfk-devbox-dps" } }
  mock_resource "aws_lb" {
    defaults = {
      arn        = "arn:aws:elasticloadbalancing:us-east-2:123456789012:loadbalancer/net/sfk-test/0000000000000000"
      arn_suffix = "net/sfk-test/0000000000000000"
      zone_id    = "Z0123456789ABCD"
    }
  }
  mock_resource "aws_lb_target_group" {
    defaults = {
      arn        = "arn:aws:elasticloadbalancing:us-east-2:123456789012:targetgroup/sfk-test/0000000000000000"
      arn_suffix = "targetgroup/sfk-test/0000000000000000"
    }
  }
  mock_resource "aws_cloudwatch_log_group" { defaults = { arn = "arn:aws:logs:us-east-2:123456789012:log-group:/sfk-test/dps" } }
}
mock_provider "random" {}
variables {
  vpc_id             = "vpc-0123456789abcdef0"
  subnet_cidrs       = ["10.4.16.0/20"]
  availability_zones = ["us-east-2a"]
  route_table_id     = "rtb-0123456789abcdef0"
  dps_config = {
    ca_pem          = "-----BEGIN CERTIFICATE-----\npublic-test-fixture\n-----END CERTIFICATE-----"
    hostname        = "dps.customer.org.starfolk.io"
    subnet_ids      = ["subnet-0123456789abcdef0"]
    image           = "123456789012.dkr.ecr.us-east-2.amazonaws.com/starfolk/dps@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    tls_secret_arn  = "arn:aws:secretsmanager:us-east-2:123456789012:secret:dps-tls-123456"
    coordinator_url = "https://api.prod.starfolk.io"
    alarm_topic_arn = "arn:aws:sns:us-east-2:123456789012:operations"
  }
}

run "reject_supernet" {
  command = plan
  variables {
    dps_enabled        = true
    isolate_from_cidrs = ["10.4.0.0/16"]
  }
  expect_failures = [data.aws_subnet.dps["subnet-0123456789abcdef0"]]
}

run "reject_subnet" {
  command = plan
  variables {
    dps_enabled        = true
    isolate_from_cidrs = ["10.4.64.128/25"]
  }
  expect_failures = [data.aws_subnet.dps["subnet-0123456789abcdef0"]]
}

run "reject_equal" {
  command = plan
  variables {
    dps_enabled        = true
    isolate_from_cidrs = ["10.4.64.0/24"]
  }
  expect_failures = [data.aws_subnet.dps["subnet-0123456789abcdef0"]]
}

run "reject_host" {
  command = plan
  variables {
    dps_enabled        = true
    isolate_from_cidrs = ["10.4.64.255/32"]
  }
  expect_failures = [data.aws_subnet.dps["subnet-0123456789abcdef0"]]
}

run "reject_one_of_many" {
  command = plan
  variables {
    dps_enabled        = true
    isolate_from_cidrs = ["10.5.0.0/16", "10.4.64.0/24"]
  }
  expect_failures = [data.aws_subnet.dps["subnet-0123456789abcdef0"]]
}

run "allow_adjacent" {
  command = plan
  variables {
    dps_enabled        = true
    isolate_from_cidrs = ["10.4.63.0/24", "10.4.65.0/24"]
  }
}

run "allow_disjoint" {
  command = plan
  variables {
    dps_enabled        = true
    isolate_from_cidrs = ["192.168.0.0/16"]
  }
}
