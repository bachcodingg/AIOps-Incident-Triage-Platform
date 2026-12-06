mock_provider "aws" {}

variables {
  name              = "test"
  oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.eu-central-1.amazonaws.com/id/ABC"
  oidc_issuer       = "oidc.eks.eu-central-1.amazonaws.com/id/ABC"
  aws_region        = "eu-central-1"
  aws_account_id    = "123456789012"
}

run "each_role_trusts_exactly_one_service_account" {
  command = plan

  assert {
    condition = (
      jsondecode(aws_iam_role.irsa["loki"].assume_role_policy).Statement[0].Condition.StringEquals["oidc.eks.eu-central-1.amazonaws.com/id/ABC:sub"]
      == "system:serviceaccount:monitoring:loki"
    )
    error_message = "the loki role must trust only monitoring/loki"
  }

  assert {
    condition = (
      jsondecode(aws_iam_role.irsa["external-secrets"].assume_role_policy).Statement[0].Condition.StringEquals["oidc.eks.eu-central-1.amazonaws.com/id/ABC:sub"]
      == "system:serviceaccount:external-secrets:external-secrets"
    )
    error_message = "the external-secrets role must trust only external-secrets/external-secrets"
  }
}

run "external_secrets_reads_only_its_prefix" {
  command = plan

  assert {
    condition = (
      jsondecode(aws_iam_role_policy.irsa["external-secrets"].policy).Statement[0].Resource
      == "arn:aws:secretsmanager:eu-central-1:123456789012:secret:incidentlens/*"
    )
    error_message = "External Secrets must not be able to read other secrets"
  }
}

run "secrets_are_readable_and_leave_with_the_session" {
  command = plan

  assert {
    condition = alltrue([
      for secret in aws_secretsmanager_secret.this : startswith(secret.name, var.secret_prefix)
    ])
    error_message = "External Secrets can only read secrets under its prefix"
  }

  assert {
    condition = alltrue([
      for secret in aws_secretsmanager_secret.this : secret.recovery_window_in_days == 0
    ])
    error_message = "a recovery window would block the names for the next session"
  }
}

run "the_remediator_has_no_aws_role" {
  command = plan

  assert {
    condition     = toset(keys(aws_iam_role.irsa)) == toset(["external-secrets", "loki"])
    error_message = "only External Secrets and Loki call AWS from inside the cluster"
  }
}
