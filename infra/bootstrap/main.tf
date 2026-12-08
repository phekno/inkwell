# One-shot bootstrap: creates the S3 bucket and DynamoDB lock table that the
# root config in ../ uses as its remote backend.
#
# Apply this with LOCAL state, then move on:
#
#   cd infra/bootstrap
#   terraform init
#   terraform apply
#
# Then `cd ../ && terraform init` will pick up the backend below.

terraform {
  required_version = ">= 1.10.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.49"
    }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project     = var.project
      Environment = "prod"
      ManagedBy   = "opentofu"
      Repo        = "github.com/phekno/inkwell"
    }
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "project" {
  type    = string
  default = "inkwell"
}

variable "github_repo" {
  description = "owner/repo for the GitHub OIDC trust"
  type        = string
  default     = "phekno/inkwell"
}

data "aws_caller_identity" "current" {}

locals {
  bucket_name = "${var.project}-tf-state-${data.aws_caller_identity.current.account_id}"
  table_name  = "${var.project}-tf-locks"
}

resource "aws_s3_bucket" "state" {
  bucket = local.bucket_name

  tags = { Component = "tfstate" }
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_dynamodb_table" "locks" {
  name         = local.table_name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "LockID"

  attribute {
    name = "LockID"
    type = "S"
  }

  tags = { Component = "tfstate" }
}

output "bucket" {
  value = aws_s3_bucket.state.bucket
}

output "lock_table" {
  value = aws_dynamodb_table.locks.name
}

# ---------------------------------------------------------------------------
# GitHub Actions OIDC: provider + deploy role. Lives in the bootstrap so the
# main config in ../ can be applied by CI from the very first push.
# ---------------------------------------------------------------------------

# Account-scoped — reuse the existing GitHub OIDC provider rather than creating
# a duplicate (only one provider per URL is allowed per account).
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

# Two roles, split by where the workflow runs:
#   gh_deploy: pushes to main only. Deploys (PowerUser + IAM).
#   gh_plan:   pull requests only. Read-only plus the state lock, for `tofu plan`.
# A PR branch can change workflow files, so whatever role PRs can assume is
# effectively handed to anyone who can open a same-repo PR. Fork PRs never get
# OIDC tokens. Keep that role read-only.
data "aws_iam_policy_document" "gh_assume" {
  for_each = {
    deploy = "repo:${var.github_repo}:ref:refs/heads/main"
    plan   = "repo:${var.github_repo}:pull_request"
  }

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [each.value]
    }
  }
}

resource "aws_iam_role" "gh_plan" {
  name               = "${var.project}-gh-plan"
  assume_role_policy = data.aws_iam_policy_document.gh_assume["plan"].json

  tags = { Component = "ci" }
}

resource "aws_iam_role_policy_attachment" "gh_plan_readonly" {
  role       = aws_iam_role.gh_plan.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

# `tofu plan` takes the DynamoDB state lock, so read-only isn't quite enough.
resource "aws_iam_role_policy" "gh_plan_lock" {
  name = "${var.project}-gh-plan-lock"
  role = aws_iam_role.gh_plan.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:DeleteItem"]
      Resource = aws_dynamodb_table.locks.arn
    }]
  })
}

output "gh_plan_role_arn" {
  value = aws_iam_role.gh_plan.arn
}

resource "aws_iam_role" "gh_deploy" {
  name               = "${var.project}-gh-deploy"
  assume_role_policy = data.aws_iam_policy_document.gh_assume["deploy"].json

  tags = { Component = "ci" }
}

# Broad managed policy is fine for a personal project; tighten later.
resource "aws_iam_role_policy_attachment" "gh_deploy_power" {
  role       = aws_iam_role.gh_deploy.name
  policy_arn = "arn:aws:iam::aws:policy/PowerUserAccess"
}

# IAM operations (creating/modifying roles for Lambda, etc.) need an extra grant.
resource "aws_iam_role_policy" "gh_deploy_iam" {
  name = "${var.project}-gh-deploy-iam"
  role = aws_iam_role.gh_deploy.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "iam:CreateRole", "iam:DeleteRole", "iam:GetRole", "iam:UpdateRole",
        "iam:PassRole", "iam:TagRole", "iam:UntagRole",
        "iam:AttachRolePolicy", "iam:DetachRolePolicy",
        "iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:GetRolePolicy",
        "iam:ListAttachedRolePolicies", "iam:ListRolePolicies",
      ]
      Resource = "*"
    }]
  })
}

output "gh_deploy_role_arn" {
  value = aws_iam_role.gh_deploy.arn
}
