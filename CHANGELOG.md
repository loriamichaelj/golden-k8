# Changelog

Releases follow semantic versioning. `vX` always points at the newest `vX.Y.Z`.
A breaking change to the parameter file bumps both its `apiVersion` and the
major version.

## v1.1.0 (2026-12-01)

Safety and hardening fixes, faster CI. The parameter file is still
`golden.k8/v1alpha1`.

**Check before upgrading:**

- **Unknown `spec.cluster.providerOverrides` keys now fail validation.** Each
  provider accepts only the keys its adapter reads (see `schema/defaults/`).
  Such keys never had any effect, so a file that fails here has a typo; the
  error lists the valid keys.
- **Grafana is no longer exposed on aws, gcp and azure by default**: the
  shared Gateway is a public, plain-HTTP load balancer there. Opt in with
  `spec.observability.expose.enabled: true`.

**Fixed:**

- **provider existing:** `make up` refuses namespaces golden-k8 would manage
  (`apps`, `monitoring`, `envoy-gateway-system`) when they already exist
  without the `golden-k8/managed=true` label. Previously it took them over and
  `make down` deleted them with everything inside. Teardown deletes only the
  namespaces golden-k8 declares and labels.
- **provider existing:** `make down` no longer skips teardown silently when
  `build/contract.json` is missing; it recreates the contract (no cluster
  contacted) and removes what golden-k8 installed.
- Every step refuses a `build/contract.json` that belongs to another
  environment, and `bootstrap`, `smoke`, `image`, `grafana` and
  `check-observability` re-read the parameter file when `ENV=` is given.
- The sample app's route matches only `/`: `/metrics` and the probes are no
  longer reachable through the Gateway.
- Prometheus keeps its data on a PersistentVolume (it was lost on every
  restart); preflight checks the StorageClass exists.
- Load balancer annotation values are escaped when rendered; Make passes
  `ENV`, `VERSION` and `PROVIDER` safely (paths with spaces work).

**Improved:**

- Cloud renders: two Envoy proxy replicas with a PodDisruptionBudget, spread
  across zones; on AKS the system pool runs only critical add-ons when user
  pools exist, and the autoscaler owns its node count.
- Teardown removes the Helm releases of every observability profile.
- `make render` validates against the environment's Kubernetes version.
- Dependabot waits 14 days after a release before proposing it, and now
  covers Terraform providers and modules and the Ansible lockfile.

**Reusable workflow (`golden-path.yml`):**

- Deploy and render start right after the config job; Terraform checks run
  alongside (a failure still fails the run).
- golden-k8 is always checked out into `.golden-k8`; inputs, outputs and job
  names are unchanged.
- Terraform downloads are retried on transient errors, and providers are
  cached across runs.

## v1.0.0 (2026-11-23)

First release. One parameter file (`golden.k8/v1alpha1`) takes an environment
from network to cluster to observability to a running sample app.

- **Parameter file:** JSON Schema with editor completion, per-provider defaults,
  cross-field rules, normalized into one config by `make config`.
- **Adapters:** `local` (kind, end to end), `existing` (a cluster on this machine,
  behind guardrails), and `aws` (VPC + EKS), `gcp` (VPC + GKE), `azure`
  (VNet + AKS), which are validated and tested against mocked providers and never
  applied. Every adapter emits the same outputs contract, checked by a shared
  parity test. Cloud API endpoints are private unless you list allowed ranges.
- **Platform:** Ansible installs Envoy Gateway (one shared Gateway API entry
  point) and kube-prometheus-stack (`lite` profile under 1.5 GB), idempotently.
- **Sample app:** a Go service with Prometheus metrics, a distroless image under
  20 MB, Kustomize overlays per provider, a Grafana dashboard and smoke tests.
- **Pipeline:** a reusable workflow (`golden-path.yml`) that callers pin with
  `@v1`; `make render` shows what any environment would get, schema-checked.
- **Checks:** lint, config contract, Terraform tests, guardrails, kubeconform,
  Trivy (gating) and Checkov with results in code scanning, and gitleaks.
