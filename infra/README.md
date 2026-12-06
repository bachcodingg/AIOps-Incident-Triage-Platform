# infra/

Infrastructure as code. Three environments share one workflow, and only one of
them costs money. A fourth, the AKS port, is the plan's stretch goal.

| Path | What |
|---|---|
| [`kind/cluster.yaml`](kind/cluster.yaml) | local kind cluster, used by `make up` and by the `dev` environment |
| [`modules/aws/`](modules/aws/) | `state`, `network`, `cluster`, `registry`, `iam`, `budget`, `ci` |
| [`modules/azure/`](modules/azure/) | `state`, `network`, `cluster`, `iam`, `budget`, `ci`: the [AKS port](#the-aks-port) |
| [`modules/oci/`](modules/oci/) | `state`, `k3s` (one Always Free Ampere A1 VM) |
| [`modules/kind/`](modules/kind/) | wraps the kind CLI for the `dev` environment |
| [`live/`](live/) | Terragrunt units: `dev` (kind), `aws` (EKS, recorded sessions only), `oci` (always-on demo), `azure` (AKS port) |

## Module boundaries

```mermaid
flowchart LR
  state[state<br/>S3 + DynamoDB] -.->|backend for| all((all other units))
  network --> cluster[cluster<br/>EKS, spot nodes, OIDC]
  cluster --> iam[iam<br/>IRSA roles]
  ci[ci<br/>GitHub OIDC plan role]
  budget
  registry[registry<br/>ECR]
```

Each boundary is a lifecycle: `network` and `cluster` come and go with every
session, `state`, `budget` and `ci` stay. That is why `make destroy` can leave
the last three alone.

## What was verified, and what was not

| Check | Status |
|---|---|
| `terraform validate`, `terraform test` on mocked providers | passes offline, in CI ([`infra.yml`](../.github/workflows/infra.yml)) |
| `terraform fmt`, `tflint`, `checkov` | passes in CI; every checkov skip has its reason next to it in the code |
| `terragrunt hcl validate`, rendering each unit | passes in CI |
| `terraform apply` on AWS, OCI or Azure | **not run yet**: it needs a credit-funded session |
| "builds from zero in under 25 minutes, destroys cleanly" | **not measured yet** |

Mocked tests prove the logic of the modules: who can assume which role, which
ports are open, that nodes are spot. They cannot prove that AWS accepts a
combination of settings. Only a real apply does, so the timing claim stays open
until a recorded run exists.

## Offline checks

```bash
make infra-test    # terraform validate and test for every module
make infra-lint    # fmt, tflint, checkov
```

No credentials and no cloud account needed.

## An AWS session

The cloud cluster exists only while you use it, about 1 EUR per hour all in.

```bash
export ADMIN_CIDR="$(curl -fsS https://checkip.amazonaws.com)/32"
export BUDGET_ALERT_EMAIL=you@example.com

make cloud-bootstrap   # once per account: state, budget alerts, CI role
make cloud-plan        # look before you spend
make cloud             # EKS plus ArgoCD
make destroy           # always, and it proves nothing billable is left
```

`make destroy` removes what Kubernetes created first (load balancers, volumes),
because Terraform does not know about them and they would keep the VPC alive.
It then asks AWS directly through `scripts/verify-destroyed.sh`, and fails if an
EKS cluster, instance, NAT gateway, elastic IP, load balancer, tagged volume or
secret remains. Run that check alone with `make verify-destroyed`.

Budget alerts fire at 20 and 50 USD of actual spend. A budget alerts, it does
not stop anything.

## Real plans on pull requests

`infra.yml` comments on every infra pull request. By default the comment holds
the offline results. For a real `terraform plan`, after `make cloud-bootstrap`:

```bash
cd infra/live/aws/ci && terragrunt output -raw plan_role_arn
gh variable set AWS_PLAN_ROLE_ARN --body '<that ARN>'
```

The role is reached through GitHub OIDC, so no access keys are stored. It can
read the account and take the state lock, and it cannot change anything.

## The OCI demo

```bash
export ADMIN_CIDR="$(curl -fsS https://checkip.amazonaws.com)/32"
export OCI_COMPARTMENT_OCID=ocid1.compartment.oc1..xxx
export OCI_NAMESPACE=your-namespace
export SSH_PUBLIC_KEY="$(cat ~/.ssh/id_ed25519.pub)"

(cd infra/live/oci/state && terragrunt run -- apply)
(cd infra/live/oci/k3s && terragrunt run -- apply)
```

Authentication comes from `~/.oci/config`. A1 capacity is sometimes unavailable
in busy regions, in which case `apply` fails and has to be retried.

## The AKS port

The plan lists "the same Terraform on AKS" as an optional stretch, first on the
list of scope cuts. It is here as code with the same checks as the AWS modules:
`terraform validate` and `terraform test` on a mocked provider, `fmt`,
`tflint` with the azurerm ruleset, `checkov` with a reason for every skip, and
`terragrunt hcl validate`. Nothing has been applied to a real subscription.

```bash
az login
az aks install-cli                 # kubelogin: the cluster takes Entra ID sign-in only
export ADMIN_CIDR="$(curl -fsS https://checkip.amazonaws.com)/32"
export BUDGET_ALERT_EMAIL=you@example.com

make aks-bootstrap   # once per subscription: state account, budget alerts, CI identity
make aks-plan        # look before you spend
make aks             # AKS plus ArgoCD, with gitops/apps/values-azure.yaml
make aks-destroy     # always, and it proves nothing billable is left
```

```mermaid
flowchart LR
  state[state<br/>storage account, blob lease lock] -.->|backend for| all((all other units))
  network[network<br/>resource group, VNet] --> cluster[cluster<br/>AKS, OIDC issuer, logs]
  network --> iam
  cluster --> iam[iam<br/>workload identities, Key Vault, Loki storage]
  ci[ci<br/>GitHub OIDC plan identity]
  budget
```

| | EKS | AKS |
|---|---|---|
| State lock | DynamoDB table | blob lease, built into the azurerm backend |
| Who may use the cluster | access entries; the creator is admin | Entra ID only, local accounts off; Azure RBAC, the creator gets *RBAC Cluster Admin* |
| Pods to cloud APIs | IRSA roles | workload identities with one federated credential per service account |
| Loki's chunks | S3 bucket | blob container ([how](../gitops/README.md#loki-on-object-storage)) |
| Secrets | Secrets Manager | Key Vault ([how](../gitops/README.md#secrets)) |
| Nodes | 2 spot nodes from 4 instance types | 2 on-demand D2as_v5 nodes (2 vCPU, 8 GiB) |
| Outbound traffic | one NAT gateway | the cluster's Standard load balancer, no NAT gateway |
| Control plane logs | CloudWatch, 7 days | Log Analytics, 30 days (the minimum) and 0.5 GB a day at most |
| What Kubernetes creates | load balancers and volumes outside Terraform, cleaned up before `destroy` | all in the `incidentlens-nodes` group, which AKS deletes with the cluster |
| Leftover check | `make verify-destroyed` | `make aks-verify-destroyed`: no cluster, neither resource group |

Decisions:

- **On-demand nodes, not spot.** AKS taints every spot pool with
  `kubernetes.azure.com/scalesetpriority=spot:NoSchedule`, and the taint cannot
  be removed. Every chart in `gitops/` would need a toleration, or a mutating
  policy would have to add one, for a saving of a few cents per session hour.
- **One node pool.** A separate system pool is the AKS recommendation, and it
  would add a third node to every session.
- **A user-assigned control plane identity.** It needs *Network Contributor*
  on the node subnet before the cluster exists, which a system-assigned
  identity cannot have.
- **No Container Insights.** Loki already holds the container logs; a second
  copy would be billed per GB. Only control plane logs go to Log Analytics.
- **No shared keys.** Both storage accounts accept Entra ID tokens only, so
  state access is a role assignment that can be audited and revoked.
- **Global names from the subscription.** Storage account and Key Vault names
  are global; six characters of the subscription ID's hash keep them unique and
  stable across sessions, without a random provider.
- **Budgets in the billing currency.** Azure budgets have no currency of their
  own, and their thresholds are percentages: 20 and 50 become 40 % and 100 % of
  50. Some sponsored and student offers have no Cost Management budgets; they
  have a hard spending limit instead, and the `budget` unit can be skipped there.

For a real `terraform plan` on pull requests, after `make aks-bootstrap`:

```bash
cd infra/live/azure/ci
gh variable set AZURE_PLAN_CLIENT_ID --body "$(terragrunt output -raw client_id)"
gh variable set AZURE_TENANT_ID --body "$(terragrunt output -raw tenant_id)"
gh variable set AZURE_SUBSCRIPTION_ID --body "$(az account show --query id --output tsv)"
```

The identity is reached through GitHub OIDC, so no client secret is stored. It
can read the subscription and the state blobs, and it cannot change anything.

## Decisions worth defending

- **Own modules, not `terraform-aws-modules`.** The point of the project is to
  be able to explain every resource.
- **Single NAT gateway and spot nodes.** Cost over availability, acceptable for
  a cluster that exists for hours.
- **DynamoDB locks.** Terraform 1.11+ offers S3-native locking (`use_lockfile`)
  and marks `dynamodb_table` as deprecated. The plan names DynamoDB, and it
  still works, but this is the first thing to modernise.
- **Log group created by Terraform.** Left to EKS, it never expires and it
  survives `destroy`, a small permanent bill.
- **Access entries, not `aws-auth`.** The ConfigMap is the legacy path.
- **`AWS_ACCOUNT_ID` from the environment.** Terragrunt's `get_aws_account_id()`
  calls STS while parsing, so even `hcl validate` would need credentials.
