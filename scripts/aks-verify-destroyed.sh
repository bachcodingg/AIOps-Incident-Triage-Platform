#!/usr/bin/env bash
# Fails if anything that bills by the hour is still there. It asks Azure
# directly rather than trusting Terraform, which only knows what it created.
#
# Every billable session resource lives in one of two resource groups: the
# session group (network, cluster, logs, vault, Loki storage) and the node group
# AKS manages (VMs, disks, load balancer, public IPs). Both must be gone, and
# so must the cluster itself.
set -euo pipefail

CLUSTER="${CLUSTER:-incidentlens}"
found=0

check() {
  local what=$1 result
  shift
  result=$("$@" --output tsv)
  if [[ -n "$result" && "$result" != "false" ]]; then
    printf '  \033[31mLEFT\033[0m %s: %s\n' "$what" "$result"
    found=1
  else
    printf '  \033[32mgone\033[0m %s\n' "$what"
  fi
}

check "AKS cluster" az aks list --query "[?name=='$CLUSTER'].id"
check "resource group $CLUSTER" az group exists --name "$CLUSTER"
check "resource group $CLUSTER-nodes" az group exists --name "$CLUSTER-nodes"

if [[ $found -eq 1 ]]; then
  echo "Something billable is left. Delete it, then run make aks-verify-destroyed again." >&2
  exit 1
fi
echo "Nothing billable left."
