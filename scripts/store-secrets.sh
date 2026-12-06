#!/usr/bin/env bash
# Puts the platform's secrets into AWS Secrets Manager or Azure Key Vault, where
# External Secrets reads them (gitops/secrets). bootstrap-gitops.sh calls it.
# The values never reach Git, Terraform's state or a command line.
#
#   ENVIRONMENT        aws | azure
#   SECRETS_REGION     AWS region
#   SECRETS_PREFIX     in front of every name (AWS)
#   SECRETS_VAULT      Azure Key Vault URI
#   ALERT_WEBHOOK_URL  optional Discord or Slack webhook for SLO alerts
#
# Grafana's password is made once and then kept. Prints true or false: whether
# the store holds an alert webhook. Everything else goes to stderr.
set -euo pipefail

cd "$(dirname "$0")/.."

# A relative path: aws and az on Windows do not understand Git Bash's /tmp.
mkdir -p .bin
file=$(mktemp .bin/secret.XXXXXX)
trap 'rm -f "$file"' EXIT

case "$ENVIRONMENT" in
  aws)
    # Terraform creates the secrets empty (infra/modules/aws/iam).
    stored() {
      local n
      n=$(aws secretsmanager list-secret-version-ids --region "$SECRETS_REGION" --output json \
        --secret-id "$SECRETS_PREFIX$1" --query 'length(Versions || `[]`)' | tr -d '\r') || return 1
      ((n > 0)) && echo true || echo false
    }
    store() {
      aws secretsmanager put-secret-value --region "$SECRETS_REGION" \
        --secret-id "$SECRETS_PREFIX$1" --secret-string "file://$file" >/dev/null
    }
    ;;
  azure)
    vault=${SECRETS_VAULT#https://}
    vault=${vault%%.*}
    stored() {
      local n
      n=$(az keyvault secret list --vault-name "$vault" --query "length([?name=='$1'])" --output tsv | tr -d '\r') || return 1
      ((n > 0)) && echo true || echo false
    }
    store() {
      az keyvault secret set --vault-name "$vault" --name "$1" --file "$file" --encoding utf-8 --output none
    }
    # A new role assignment takes a few minutes to reach the vault.
    for attempt in $(seq 1 30); do
      az keyvault secret list --vault-name "$vault" --output none 2>/dev/null && break
      ((attempt > 1)) || echo "waiting for access to $vault" >&2
      sleep "${RETRY_SECONDS:-10}"
    done
    ;;
  *)
    echo "ENVIRONMENT must be aws or azure, not '$ENVIRONMENT'" >&2
    exit 1
    ;;
esac

# Assignments, not conditions, and `|| return 1` above: a failing lookup has to
# stop the script, not read as "not stored yet" and replace a password in use.
have_password=$(stored grafana-admin)
if [[ $have_password == false ]]; then
  password=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24 || true)
  printf '{"admin-user":"admin","admin-password":"%s"}' "$password" >"$file"
  store grafana-admin
  echo "stored grafana-admin" >&2
fi

if [[ -n "${ALERT_WEBHOOK_URL:-}" ]]; then
  printf '{"url":"%s"}' "$ALERT_WEBHOOK_URL" >"$file"
  store alert-webhook
  echo "stored alert-webhook" >&2
fi
have_webhook=$(stored alert-webhook)
echo "$have_webhook"
