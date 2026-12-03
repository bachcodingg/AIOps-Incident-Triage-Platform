#!/usr/bin/env bash
# Tears down the AKS environment and proves nothing billable is left.
#
# Unlike EKS, nothing has to be cleaned out of Kubernetes first: the load
# balancer, its public IPs and every disk a PersistentVolumeClaim created live
# in the node resource group, which AKS deletes together with the cluster.
# State, budget and the CI identity stay: they cost nothing or cents.
set -euo pipefail

TERRAGRUNT="${TERRAGRUNT:-terragrunt}"

cd "$(dirname "$0")/.."

: "${ARM_SUBSCRIPTION_ID:?run through make aks-destroy, or export ARM_SUBSCRIPTION_ID}"

echo "==> terragrunt destroy"
(cd infra/live/azure && "$TERRAGRUNT" run --all --non-interactive \
  --filter '!./state' --filter '!./budget' --filter '!./ci' \
  -- destroy)

scripts/aks-verify-destroyed.sh
