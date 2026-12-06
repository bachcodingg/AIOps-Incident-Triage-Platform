# gitops/

Everything the cluster runs is declared here. After `scripts/bootstrap-gitops.sh`
installs ArgoCD and one root Application, nothing is applied by hand.

| Path | What |
|---|---|
| [`bootstrap/`](bootstrap/) | ArgoCD values: the one install that cannot come from ArgoCD |
| [`apps/`](apps/) | app-of-apps chart, plus `values-{kind,aws,azure,oci}.yaml` per environment |
| [`charts/`](charts/) | one Helm chart per service, built on the shared `service-lib` library chart |
| [`observability/`](observability/) | SLOs (Sloth), static-threshold rules, alert routing and the Grafana dashboards |
| [`secrets/`](secrets/) | what External Secrets copies from the cloud's secret store (EKS and AKS only) |
| [`policies/`](policies/) | Kyverno admission policies and their tests |
| [`aiops/`](aiops/) | the `aiops` service account: read-only, and blind to the chaos namespace |

## From commit to production

```mermaid
flowchart LR
  commit[merge to main] --> ci[release.yml<br/>test, build, Trivy,<br/>SBOM, push, cosign]
  ci --> pr[bump pull request<br/>tag + digest in values.yaml]
  pr --> argo[ArgoCD syncs]
  argo --> kyverno{Kyverno<br/>signed? limits?}
  kyverno -->|no| blocked[pod rejected]
  kyverno -->|yes| canary[Rollout<br/>10% / 30% / 100%]
  canary --> analysis{Prometheus<br/>analysis}
  analysis -->|worse| abort[automatic abort,<br/>stable keeps serving]
  analysis -->|fine| done[promoted]
```

A broken image can be stopped at four points:

| Problem | Stopped by |
|---|---|
| critical CVE with a fix available | Trivy, the release fails |
| image not signed by `release.yml` on `main` | Kyverno, the pod is rejected |
| crash loop (F01) | `progressDeadlineAbort`, the rollout aborts after 5 minutes |
| errors or latency worse than the stable release (F02, F03) | canary analysis, the rollout aborts |

## Sync order

The root Application creates child Applications in waves, and each wave waits for
the previous one to be healthy. Argo CD dropped the health check that makes this
work for Applications, so [`bootstrap/argocd-values.yaml`](bootstrap/argocd-values.yaml)
adds it back.

| Wave | What | Why this early |
|---|---|---|
| -5 | external-secrets (EKS and AKS) | its CRDs; it fetches the secrets of the next wave |
| -4 | secrets (EKS and AKS), the `gp3` StorageClass (EKS only) | Grafana needs its password to start; Prometheus, Loki and Tempo claim volumes in the next waves |
| -3 | kube-prometheus-stack, argo-rollouts, cloudnative-pg, metrics-server, cert-manager | their CRDs and APIs; cert-manager issues Chaos Mesh's certificates |
| -2 | kyverno, loki, tempo, otel-agent, otel-gateway, sloth, chaos-mesh | admission control and the telemetry backends, before anything sends to them; Chaos Mesh for [chaos/](../chaos/) |
| -1 | policies, observability | policies before any workload pod; SLOs and dashboards before the first request |
| 0 | redis, postgres | services need them |
| 1 | catalog | owns the schema |
| 2 | search-api, indexer, gateway | depend on catalog |
| 3 | loadgen, aiops | canary analysis needs traffic; the aiops RoleBindings go into the workload namespace |

## Canary analysis

Every Rollout runs an AnalysisTemplate from the library chart. Prometheus tells
canary and stable apart through the `rollouts_pod_template_hash` label: the chart
hands each pod its own hash through the downward API, the SDK sends it as an
OpenTelemetry resource attribute, and Prometheus keeps it as a label. For HTTP
services a release fails on:

| Metric | Fails when | Catches |
|---|---|---|
| `traffic` | the canary serves no requests | pods that are up but unreachable |
| `error-rate-increase` | canary 5xx share is over 1 point above stable | F02 |
| `p95-latency` | canary p95 is above 300 ms | an SLO breach |
| `p95-latency-increase` | canary p95 is over 100 ms above stable | F03 |

The last one exists because F03 adds 250 ms, which on a 5 ms service still fits
under the SLO. An absolute threshold alone would promote that release.

The indexer has no request stream, so it fails when it does not report
`indexer_ready` and when it dead-letters events. Metrics are pushed, so there is
no `up` series to check.

### Known limits

- **The weights are nominal.** There is no ingress controller or service mesh, so
  Argo Rollouts splits traffic by replica count: `setWeight: 10` on one replica
  means one canary pod beside one stable pod, about 50%. A real 10% needs a
  traffic router, which the plan rules out (no new tools).
- **An aborted release stays in Git.** The stable pods keep serving, but
  `values.yaml` still names the bad image and ArgoCD shows it as Degraded until
  someone reverts. The remediator automates that in week 9.
- **The first deploy skips analysis.** There is no stable release to compare to.
- **The gateway pins connections to its upstreams,** so `loadgen` also calls
  search-api and catalog directly and disables connection reuse. Without that, a
  healthy canary would look like it had no traffic.
- **`release.yml` merges its own bump pull request.** Pull requests opened with
  `GITHUB_TOKEN` do not trigger other workflows, and the digests already passed
  tests, scan and signing, so the canary is the next gate.

## Policies

Enforced in the `shopsearch` namespace:

| Policy | Rule |
|---|---|
| `require-limits` | every container sets CPU and memory limits |
| `disallow-latest` | images have a tag, and it is not `latest` |
| `restrict-registries` | images come from a short allow-list |
| `verify-signatures` | our images are signed by `release.yml` on `main` |

`verify-signatures` only covers our own images, which is why
`restrict-registries` exists: without it, any other registry would skip the check.
`make up` builds images locally, so the kind environment alone also allows the
`incidentlens/` prefix.

The policies use Kyverno's CEL policy types (`policies.kyverno.io/v1`): three
`ValidatingPolicy` resources and one `ImageValidatingPolicy`. Kyverno 1.19
deprecates `ClusterPolicy`, so they moved in week 7. Each one matches pods in
`shopsearch` through a namespace selector, and a denial names what failed
(the image without a tag, the container without limits), not just the rule.
There is no autogen for
Deployments: every workload here, Argo Rollouts and the CloudNativePG pods
included, reaches the policies as a pod, which `ClusterPolicy` autogen never
covered for Rollouts anyway.

`kyverno test` checks the three validating policies against
[tests/pods.yaml](policies/tests/pods.yaml) with no cluster;
[tests/values.yaml](policies/tests/values.yaml) stands in for the namespace
labels. `verify-signatures` needs the registry, so `make canary-test` checks it
on a running cluster.

## Checks

```bash
make gitops-lint    # helm lint, kubeconform, kyverno test; no cluster needed
make canary-test    # on a running cluster: promotion, abort, admission
```

Both run in [CI](../.github/workflows/ci.yml) on every pull request.

## Observability

```mermaid
flowchart LR
  svc[gateway, search-api,<br/>catalog, indexer] -->|OTLP/HTTP| agent[otel-agent<br/>DaemonSet]
  logs[(container stdout<br/>on the node)] -->|file_log| agent
  agent -->|OTLP| gw[otel-gateway]
  gw --> prom[(Prometheus<br/>OTLP receiver)]
  gw --> tempo[(Tempo)]
  gw --> loki[(Loki)]
  tempo -->|service graph| prom
  prom --> grafana[Grafana]
  tempo --> grafana
  loki --> grafana
```

| Signal | From the service | Stored in | Kept |
|---|---|---|---|
| traces | OTel SDK, OTLP to the node's agent | Tempo | 7 days |
| metrics | OTel SDK, OTLP, every 15 s | Prometheus, through its OTLP receiver | 7 days, 4 GB |
| logs | JSON lines on stdout, read from the node | Loki, with `trace_id` as structured metadata; on its volume, or in S3 or Azure Blob storage on the clouds ([below](#loki-on-object-storage)) | 7 days |
| service graph | derived from traces | Prometheus (`traces_service_graph_*`) | 7 days |

The agent runs on every node, so a pod always sends to its own node
(`internalTrafficPolicy: Local`). It also tails the containers' stdout, parses
the JSON, sets severity and trace context, and names the stream after the
container. The gateway collector batches and fans out to the three backends.

### Following a request

Grafana is at http://localhost:3000 on kind (`make grafana` prints the admin
password; anonymous users can view). The **ShopSearch / Service RED**
dashboard has rate, errors and latency per route for one service, then
**Slow requests** (a Tempo query for server spans over a threshold) and the
service's logs. Open a slow trace and expand it: gateway, then catalog, then
the PostgreSQL statement, or search-api and its Redis calls. Each span links
to its logs, and each log line links back to its trace. Latency panels for
search-api and catalog also carry exemplars.

`make obs-test` checks this path end to end, and runs in CI.

### SLOs and alerts

[`observability/files/slos.yaml`](observability/files/slos.yaml) defines four
SLOs at the gateway (availability and latency for search and product lookups).
Sloth turns them into recording rules and multiwindow burn-rate alerts with
`severity: page` or `ticket`. Alertmanager sends those to a Discord or Slack
webhook:

```bash
make alert-webhook URL=https://discord.com/api/webhooks/...
```

Without a webhook the route is rejected and alerts stay visible in Alertmanager
and on the **ShopSearch / SLOs** dashboard. kube-prometheus-stack's own
platform alerts (crash loops, full volumes, and so on) go to the default `null`
receiver.

The static thresholds of baseline B0 (error rate above 5%, CPU above 80% of the
limit, restarts, unready pods, and so on) are separate rules in
[`observability/files/static-rules.yaml`](observability/files/static-rules.yaml),
unit tested with `promtool test rules` in `make gitops-lint`. They carry
`severity: baseline` and are routed nowhere: they exist to be compared with the
burn-rate alerts, not to page anyone. Every rule of either kind carries a
`detector` label (`static` or `burn-rate`) and a component, which is how the
correlator ([aiops/](../aiops/)) reads them back.

### The aiops service account

[`aiops/`](aiops/) creates the identity the AIOps layer uses. Its read access is
granted per namespace with RoleBindings (shopsearch, kube-system), plus nodes,
ArgoCD Applications, and Prometheus, Loki and Tempo through the service proxy
by name. There is no ClusterRoleBinding to a read role, so the `chaos` and
`chaos-mesh` namespaces and every Chaos Mesh resource are out of reach by
construction; secrets, pod logs, exec and every write verb are too. `make
detect-test` (in CI) checks each of these with `kubectl auth can-i`.

### Dashboards

| Dashboard | What |
|---|---|
| ShopSearch / Service RED | rate, errors, latency per route, slow traces, service graph, logs, pod CPU and memory, indexer |
| ShopSearch / SLOs | objective, SLI, error budget left, burn rate per window, firing alerts |
| IncidentLens / Cost estimate | requested vs used CPU and memory per namespace, priced at AWS list prices |

They are JSON files in [`observability/files/dashboards/`](observability/files/dashboards/),
loaded by Grafana's sidecar. Grafana does not allow saving changes to them:
export the edited dashboard as JSON and commit it.

### Loki on object storage

On kind and OCI, Loki keeps chunks and index on its volume. On EKS and AKS it
uses the bucket or blob container that the `iam` module creates, reached through
an identity bound to Loki's service account (`monitoring/loki`), with no key
anywhere:

| | EKS | AKS |
|---|---|---|
| Store | S3 bucket `incidentlens-loki-*`, chunks expire after 14 days | blob container `chunks`, same expiry |
| Identity | IRSA role `incidentlens-loki`, annotated on the service account | workload identity `incidentlens-loki`, client id annotated on the service account, pod label `azure.workload.identity/use` |

The names come from Terraform, not Git. `make cloud` and `make aks` read the
`iam` unit's outputs and pass them to the root Application as `logStorage.*`
parameters (`scripts/bootstrap-gitops.sh`); `values-aws.yaml` and
`values-azure.yaml` only choose the type. `templates/_helpers.tpl` then turns
Loki's storage, schema and compactor to that store. Every session starts from
an empty cluster, so the schema period is switched in place rather than
followed by a new one. The volume stays: Loki keeps its write-ahead log and
index cache there.

### Secrets

The platform has two secrets of its own, both in `monitoring`: `grafana-admin`
and, if you set `ALERT_WEBHOOK_URL`, `alert-webhook`. On kind and OCI the
bootstrap script creates them in the cluster. On EKS and AKS it runs
`scripts/store-secrets.sh`, which puts them into the cloud's secret store, and
External Secrets copies them from there:

| | EKS | AKS |
|---|---|---|
| Store | Secrets Manager, names under `incidentlens/` | the `iam` module's Key Vault |
| Identity | IRSA role `incidentlens-external-secrets`, reads that prefix only | workload identity `incidentlens-external-secrets`, *Key Vault Secrets User* on that vault only |
| Who writes | whoever runs `make cloud` | whoever runs `make aks`, through *Key Vault Secrets Officer* |

No value is in Git, in Terraform's state or in an Application's parameters:
Terraform creates the empty secrets and the vault, so that `make destroy` and
`make aks-destroy` remove them, and the script fills them in. Grafana's password
is made once and kept. To add or change the webhook later, run `make cloud` or
`make aks` again with `ALERT_WEBHOOK_URL` set; External Secrets refreshes hourly.

### Not tested on a real cloud yet

- **Loki on object storage** ([above](#loki-on-object-storage)) and **External
  Secrets** ([above](#secrets)). Both render and are linted in CI; the first EKS
  or AKS session is their test.
