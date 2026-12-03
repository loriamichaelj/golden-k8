# golden-k8

[![ci](https://github.com/loriamichaelj/golden-k8/actions/workflows/ci.yml/badge.svg)](https://github.com/loriamichaelj/golden-k8/actions/workflows/ci.yml)
[![release](https://img.shields.io/github/v/release/loriamichaelj/golden-k8)](https://github.com/loriamichaelj/golden-k8/releases)

A cloud-agnostic **golden path**: one parameter file takes an environment from nothing to running, observable apps: a monolith, three tiers, microservices, an event-driven system, or a mix.

```
network → Kubernetes cluster → observability → your apps (or the bundled reference service)
```

Built with GitHub Actions, Terraform, Ansible and Kubernetes manifests, for **AWS, GCP, Azure**, a **local kind cluster** or an **existing cluster**.

- **Zero cost.** The full pipeline runs end to end on kind, locally and in CI. Cloud adapters are tested against mocked providers and never applied: no cloud account or credentials needed.
- **Portable.** Only the network and cluster layer is provider-specific. Everything above it (Envoy Gateway, kube-prometheus-stack, your apps) is the same everywhere.
- **Reusable.** Call the workflow from your repository with `@v1`, or create a repository from this template.

## Quick start

Requires [mise](https://mise.jdx.dev) and a Docker engine (Docker Desktop, OrbStack, Colima, …).

```sh
make tools   # pinned tool versions from mise.toml
make up      # kind cluster → images → platform → reference service
make smoke   # end-to-end checks
make down    # destroy the cluster
```

Then open http://reference.localtest.me and http://grafana.localtest.me (`make grafana` prints the login). `make help` lists every target.

## The parameter file

One YAML file per environment, in `environments/`. Only `metadata.name` and `spec.provider` are required (plus `region` for clouds); defaults live in `schema/defaults/`, and editors get completion from the JSON Schema.

```yaml
# yaml-language-server: $schema=../schema/golden.schema.json
apiVersion: golden.k8/v1alpha1
kind: Environment
metadata:
  name: dev
spec:
  provider: local   # local | existing | aws | gcp | azure
```

| Provider | What it does |
|---|---|
| `local` | kind cluster on your Docker engine, end to end (`make up`). |
| `existing` | Installs onto a cluster on this machine, such as OrbStack's (`CONFIRM_EXISTING=yes`). Remote clusters are always refused, and `make down` removes only what golden-k8 installed. |
| `aws` / `gcp` / `azure` | VPC + EKS / GKE / AKS, validated, mock-tested and rendered only. API endpoints are private unless you list allowed ranges. |

`make render ENV=environments/aws-example.yaml` shows everything an environment would get, schema-checked, without a cluster.

## Run your own apps

Describe an application as components in `spec.apps`. Each application gets its own namespace on the shared platform, with a quota, default-deny network policies, the restricted Pod Security level, a route on the shared Gateway and Prometheus scraping.

```yaml
spec:
  apps:
    - name: shop
      components:
        - name: web
          type: service                       # long-running, optionally published on the Gateway
          image: ghcr.io/acme/shop-web:1.4.2  # or build: {context: services/web} on local clusters
          expose: {host: shop.localtest.me}
          uses: [api]                         # opens web → api, nothing else
        - name: api
          type: service
          image: ghcr.io/acme/shop-api:1.4.2
          expose: {host: shop.localtest.me, path: /api, stripPrefix: true}
          uses: [db, events]                  # DB_URL, DB_PASSWORD, ..., EVENTS_URL are injected
        - name: db
          type: postgres                      # also: redis, nats (in-cluster, one replica, for dev and tests)
        - name: events
          type: nats
        - name: processor
          type: worker                        # no Service, no route: consumes events
          image: ghcr.io/acme/shop-processor:1.4.2
          uses: [events, db]
        - name: nightly
          type: cronjob
          image: ghcr.io/acme/shop-report:1.4.2
          schedule: "0 3 * * *"
          uses: [db]
```

| Shape | Components | Example |
|---|---|---|
| Monolith | one `service`, a `postgres` | [`monolith.yaml`](examples/architectures/environments/monolith.yaml) |
| Three tier | web → api → database, only web published | [`three-tier.yaml`](examples/architectures/environments/three-tier.yaml) |
| Microservices | several `service`s on one host by path, each scaling alone | [`microservices.yaml`](examples/architectures/environments/microservices.yaml) |
| Event driven | `service` → `nats` → `worker`s, a `cronjob` | [`event-driven.yaml`](examples/architectures/environments/event-driven.yaml) |
| Several apps | any of the above side by side | [`combined.yaml`](examples/architectures/environments/combined.yaml) |

What you get is the same on kind and in the cloud examples; the parameter file only names the cluster. [`examples/architectures/`](examples/architectures/) has the full field reference, how images reach the cluster, and how to try each shape with `make up`.

## Observability

`spec.observability.profile` picks how much runs in the `monitoring` namespace. Grafana is served on the shared Gateway (`make grafana` prints the login) and every application is scraped by Prometheus.

| Profile | What runs | Memory |
|---|---|---|
| `lite` (default) | Prometheus, Grafana, kube-state-metrics, node-exporter; trimmed rules, no Alertmanager | under 1.5 GB |
| `standard` | adds Alertmanager and the full rule set, logs (Loki, fed by Alloy from every container) and traces (Tempo): applications get `OTEL_EXPORTER_OTLP_ENDPOINT` and may reach Alloy's OTLP ports | under 4 GB |

Applications bring their own Grafana dashboards and alert rules, as files in their repository:

```yaml
    - name: shop
      observability:
        dashboards: [dashboards/shop.json]   # a Grafana folder named shop
        rules: [alerts/shop-rules.yaml]      # a rules file (groups:) or a PrometheusRule
```

## Use it from your repository

```yaml
jobs:
  dev:
    uses: loriamichaelj/golden-k8/.github/workflows/golden-path.yml@v1
    with:
      config-file: environments/dev.yaml
      apply: true   # provider local: runs end to end on kind in the runner
      test-command: make e2e   # optional: your own tests, against the cluster, before it is deleted
      ci-profile: standard     # optional: logs and traces in CI too (default lite)
```

Each run validates the parameter file, runs the Terraform tests, then either deploys to kind with smoke tests (and your `test-command`, with `KUBECONFIG` and `GOLDEN_GATEWAY_URL` set) or renders and schema-checks the manifests, with summaries on the run page. See [`examples/consumer/`](examples/consumer/) for a complete caller repository.

`@v1` follows compatible releases; pin an exact tag (`@v1.3.0`) to control upgrades. Changes are in [`CHANGELOG.md`](CHANGELOG.md).

## Checks

```sh
make validate   # lint, config contract, Terraform (mocked), guardrails, reference service tests, manifests, architecture examples
make security   # Trivy (fails on HIGH/CRITICAL) + Checkov, results in GitHub code scanning
```

## Layout

```
environments/   parameter files
schema/         JSON Schema and defaults
terraform/      provider modules, root stacks, tests
ansible/        bootstrap, smoke and teardown playbooks
k8s/            platform releases and templates, reference service (Kustomize), workload templates for spec.apps
reference/      reference service (Go): the known-good workload that proves the platform
examples/       a caller repository, one parameter file per application architecture
```

Tool versions are pinned in [`mise.toml`](mise.toml) and used both locally and in CI.

## License

[MIT](LICENSE)
