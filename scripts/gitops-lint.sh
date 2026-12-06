#!/usr/bin/env bash
# Static checks for everything under gitops/. Needs no cluster.
set -euo pipefail

HELM="${HELM:-helm}"
KUBECONFORM="${KUBECONFORM:-kubeconform}"
KYVERNO="${KYVERNO:-kyverno}"
PROMTOOL="${PROMTOOL:-promtool}"
CHARTS="${CHARTS:-gateway search-api catalog indexer redis postgres loadgen}"

cd "$(dirname "$0")/.."

# Rollout, PodMonitor and the like are CRDs, so they need community schemas.
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
conform() { "$KUBECONFORM" -strict -summary -schema-location default -schema-location "$CRD_SCHEMAS"; }

for chart in $CHARTS; do
  echo "==> chart $chart"
  grep -q '^dependencies:' "gitops/charts/$chart/Chart.yaml" && "$HELM" dependency build "gitops/charts/$chart" >/dev/null
  "$HELM" lint --quiet "gitops/charts/$chart"
  "$HELM" template "$chart" "gitops/charts/$chart" --namespace shopsearch | conform
done

for env in kind aws azure oci; do
  echo "==> apps for $env"
  "$HELM" template root gitops/apps -f "gitops/apps/values-$env.yaml" | conform
done

# Loki on object storage, with the parameters `make cloud` and `make aks` pass.
echo "==> apps for aws, Loki on S3"
"$HELM" template root gitops/apps -f gitops/apps/values-aws.yaml \
  --set logStorage.bucket=incidentlens-loki-test,logStorage.region=eu-central-1 \
  --set logStorage.identity=arn:aws:iam::123456789012:role/incidentlens-loki | conform
echo "==> apps for azure, Loki on Blob storage"
"$HELM" template root gitops/apps -f gitops/apps/values-azure.yaml \
  --set logStorage.bucket=chunks,logStorage.account=incidentlenslokiabc123 \
  --set logStorage.identity=00000000-0000-0000-0000-000000000000 | conform
# Without a type, a bucket is a mistake, not a silent fallback to the volume.
if "$HELM" template root gitops/apps -f gitops/apps/values-kind.yaml --set logStorage.bucket=x >/dev/null 2>&1; then
  echo "a bucket without logStorage.type must fail to render" >&2
  exit 1
fi

# External Secrets, the same way: the operator and its Application, then what
# the Application renders. One secret without an alert webhook, two with it.
echo "==> secrets from AWS Secrets Manager"
"$HELM" lint --quiet gitops/secrets --set type=aws,region=eu-central-1
"$HELM" template root gitops/apps -f gitops/apps/values-aws.yaml \
  --set secretStore.region=eu-central-1,secretStore.prefix=incidentlens/ \
  --set secretStore.identity=arn:aws:iam::123456789012:role/incidentlens-external-secrets | conform
"$HELM" template secrets gitops/secrets --namespace monitoring \
  --set type=aws,region=eu-central-1,prefix=incidentlens/,alertWebhook=true | conform
echo "==> secrets from Azure Key Vault"
"$HELM" template root gitops/apps -f gitops/apps/values-azure.yaml \
  --set secretStore.vaultUri=https://incidentlens-abc123.vault.azure.net/ \
  --set secretStore.identity=00000000-0000-0000-0000-000000000000 | conform
"$HELM" template secrets gitops/secrets --namespace monitoring \
  --set type=azure,vaultUri=https://incidentlens-abc123.vault.azure.net/ | conform
for values in kind oci; do
  if "$HELM" template root gitops/apps -f "gitops/apps/values-$values.yaml" | grep external-secrets >/dev/null; then
    echo "External Secrets must not be installed on $values" >&2
    exit 1
  fi
done
if "$HELM" template root gitops/apps -f gitops/apps/values-kind.yaml --set secretStore.identity=x >/dev/null 2>&1; then
  echo "an identity without secretStore.type must fail to render" >&2
  exit 1
fi

echo "==> observability"
"$HELM" lint --quiet gitops/observability
"$HELM" template observability gitops/observability --namespace monitoring | conform
# Every dashboard must be valid JSON with a unique uid.
python3 - gitops/observability/files/dashboards/*.json <<'PY'
import json, sys
uids = [json.load(open(p))["uid"] for p in sys.argv[1:]]
assert len(uids) == len(set(uids)), f"duplicate dashboard uid in {uids}"
print(f"{len(uids)} dashboards: {', '.join(uids)}")
PY

# Detector (a), the static thresholds: valid rules, and unit tests that they
# fire where they should and stay quiet where they should not.
echo "==> alert rules"
"$PROMTOOL" check rules gitops/observability/files/static-rules.yaml
"$PROMTOOL" test rules gitops/observability/tests/*.test.yaml

echo "==> aiops"
"$HELM" lint --quiet gitops/aiops
"$HELM" template aiops gitops/aiops --namespace aiops | conform

echo "==> policies"
"$HELM" lint --quiet gitops/policies
"$HELM" template policies gitops/policies | conform
"$HELM" template policies gitops/policies > gitops/policies/tests/rendered.yaml
"$KYVERNO" test gitops/policies/tests
