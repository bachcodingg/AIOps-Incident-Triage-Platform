#!/usr/bin/env bash
# Installs ArgoCD and hands the cluster over to Git. This is the only
# `kubectl apply` in the project; everything after it comes from gitops/.
# It also creates the secrets Git must not hold.
#
#   ENVIRONMENT        kind | aws | azure | oci, selects gitops/apps/values-<env>.yaml
#   REVISION           Git branch ArgoCD follows
#   LOCAL_IMAGES       true to run images built on this machine (kind only)
#   ALERT_WEBHOOK_URL  optional Discord or Slack webhook for SLO alerts
#   LOG_BUCKET         Loki's object storage, from Terraform outputs (make cloud,
#   LOG_ACCOUNT        make aks): the S3 bucket or blob container, the Azure
#   LOG_REGION         storage account, the AWS region, and the IRSA role ARN or
#   LOG_IDENTITY       workload identity client id. Unset, Loki stays on its volume.
#   SECRETS_IDENTITY   External Secrets' IRSA role ARN or workload identity client
#   SECRETS_REGION     id, with the AWS region and name prefix, or the Azure Key
#   SECRETS_PREFIX     Vault URI (make cloud, make aks). Unset, this script creates
#   SECRETS_VAULT      the secrets in the cluster itself.
#   LOAD_HOUR_OFFSET   optional, shifts the load's hour of the day from UTC (dataset.yml)
set -euo pipefail

ENVIRONMENT="${ENVIRONMENT:-kind}"
REVISION="${REVISION:-main}"
LOCAL_IMAGES="${LOCAL_IMAGES:-false}"
CONTEXT="${CONTEXT:-kind-incidentlens}"
KUBECTL="${KUBECTL:-kubectl}"
HELM="${HELM:-helm}"
REPO_URL="${REPO_URL:-https://github.com/bachcodingg/AIOps-Incident-Triage-Platform.git}"
ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-10.14.0}"

cd "$(dirname "$0")/.."

# ArgoCD reads the branch from GitHub, not this working tree.
if git rev-parse --verify --quiet "origin/$REVISION" >/dev/null; then
  if [[ -n "$(git log --oneline "origin/$REVISION..HEAD" 2>/dev/null)" ]]; then
    echo "warning: HEAD has commits that are not on origin/$REVISION; ArgoCD will not see them" >&2
  fi
else
  echo "warning: origin/$REVISION does not exist; ArgoCD cannot sync until it is pushed" >&2
fi

# Loading images right before this can stall a small node's API server for a while.
for _ in $(seq 1 30); do
  "$KUBECTL" --context "$CONTEXT" get namespace default --request-timeout=10s >/dev/null 2>&1 && break
  sleep 5
done

# Secrets are never in Git. Grafana's admin password is random, made once per
# cluster (`make grafana` prints it). The alert webhook is optional. On EKS and
# AKS they go to the cloud's secret store, and External Secrets copies them in.
K=("$KUBECTL" --context "$CONTEXT")
alert_webhook=false
if [[ -n "${SECRETS_IDENTITY:-}" ]]; then
  alert_webhook=$(ENVIRONMENT="$ENVIRONMENT" scripts/store-secrets.sh)
fi
"${K[@]}" create namespace monitoring --dry-run=client -o yaml | "${K[@]}" apply -f - >/dev/null
if [[ -z "${SECRETS_IDENTITY:-}" ]] && ! "${K[@]}" -n monitoring get secret grafana-admin >/dev/null 2>&1; then
  password=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24 || true)
  "${K[@]}" -n monitoring create secret generic grafana-admin \
    --from-literal=admin-user=admin --from-literal=admin-password="$password" >/dev/null
  echo "created monitoring/grafana-admin"
fi
if [[ -z "${SECRETS_IDENTITY:-}" && -n "${ALERT_WEBHOOK_URL:-}" ]]; then
  "${K[@]}" -n monitoring create secret generic alert-webhook --from-literal=url="$ALERT_WEBHOOK_URL" \
    --dry-run=client -o yaml | "${K[@]}" apply -f - >/dev/null
  echo "stored the alert webhook in monitoring/alert-webhook"
fi

"$HELM" upgrade --install argocd argo-cd \
  --repo https://argoproj.github.io/argo-helm \
  --version "$ARGOCD_CHART_VERSION" \
  --kube-context "$CONTEXT" \
  --namespace argocd --create-namespace \
  --values gitops/bootstrap/argocd-values.yaml \
  --wait --timeout 5m

load_hour=""
if [[ -n "${LOAD_HOUR_OFFSET:-}" ]]; then
  load_hour="- {name: workload.loadgen.values.curve.hourOffset, value: \"$LOAD_HOUR_OFFSET\"}"
fi

"$KUBECTL" --context "$CONTEXT" apply -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: root
  namespace: argocd
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  destination:
    server: https://kubernetes.default.svc
    namespace: argocd
  source:
    repoURL: $REPO_URL
    targetRevision: $REVISION
    path: gitops/apps
    helm:
      valueFiles:
        - values.yaml
        - values-$ENVIRONMENT.yaml
      parameters:
        - {name: revision, value: "$REVISION"}
        - {name: localImages, value: "$LOCAL_IMAGES"}
        - {name: logStorage.bucket, value: "${LOG_BUCKET:-}"}
        - {name: logStorage.account, value: "${LOG_ACCOUNT:-}"}
        - {name: logStorage.region, value: "${LOG_REGION:-}"}
        - {name: logStorage.identity, value: "${LOG_IDENTITY:-}"}
        - {name: secretStore.identity, value: "${SECRETS_IDENTITY:-}"}
        - {name: secretStore.region, value: "${SECRETS_REGION:-}"}
        - {name: secretStore.prefix, value: "${SECRETS_PREFIX:-}"}
        - {name: secretStore.vaultUri, value: "${SECRETS_VAULT:-}"}
        - {name: secretStore.alertWebhook, value: "$alert_webhook"}
        $load_hour
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    # An app that is briefly Degraded fails the sync that waits for its wave,
    # and ArgoCD does not retry a failed automated sync of the same commit.
    retry:
      limit: 5
      backoff: {duration: 30s, factor: 2, maxDuration: 3m}
EOF
