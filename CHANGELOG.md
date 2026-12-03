# Changelog

Releases follow semantic versioning. `vX` always points at the newest `vX.Y.Z`.
A breaking change to the parameter file bumps both its `apiVersion` and the
major version.

## v1.4.0 (2026-12-03)

**Added:**

- **`standard` observability profile, complete**: next to Alertmanager and the
  full rule set, logs (Loki, fed by Alloy with every container's output,
  labelled namespace, pod, container and app) and traces (Tempo, through
  Alloy's OTLP receiver), with Grafana datasources linking traces to logs.
  Applications get `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_SERVICE_NAME` and
  `OTEL_RESOURCE_ATTRIBUTES`, and a network policy to Alloy's OTLP ports.
  `make check-observability` also finds pod logs in Loki and a test trace in
  Tempo. Switching back to `lite` uninstalls Loki, Tempo and Alloy (their
  volumes are kept).
- **`spec.apps[].observability`**: `dashboards` (Grafana JSON) and `rules` (a
  Prometheus rules file or a PrometheusRule manifest) from the application's
  repository, installed in its namespace. Dashboards go to a Grafana folder
  named after the application. `make config` checks the files exist and parse;
  `make check-observability` checks Prometheus loaded the rule groups and
  Grafana shows the folders.
- **Reusable workflow `ci-profile` input**: `standard` runs the full profile in
  CI (default `lite`, as before).

**Changed:**

- The `render + schema check` job checks out the caller's repository (for
  `spec.apps[].observability` files), like the deploy job.
- valkey (the `redis` component type) 9.0.7 → 9.1.4.

## v1.3.0 (2026-12-03)

**Added:**

- **`spec.apps[].quota`**: `small`, `standard` (default, as before) or `large`
  (twice standard; the platform maximum) sizes the application namespace's
  ResourceQuota. `make render` checks the components against it.
- **`spec.apps[].secrets`**: Secrets generated once in the application's
  namespace (`{name, generate: [KEY, ...], length}`), with random values that
  never reach the repository, the rendered manifests or the logs. Keys added
  later are generated; existing values never change. Load them with
  `envFromSecrets`. The smoke tests check every key exists.
- **Worker health probes**: `health: {port, readiness, liveness}` on a
  `worker` adds startup, readiness and liveness probes on that port.
- **Reusable workflow `test-command` input**: your own tests, run with bash in
  your checkout after the smoke tests and before the kind cluster is deleted,
  with `KUBECONFIG`, `GOLDEN_GATEWAY_URL`, `GOLDEN_DIR` and golden-k8's pinned
  tools.
- The postgres, redis and nats images are now the `FROM` lines of
  `k8s/workloads/images/<type>/Dockerfile`, so Dependabot proposes their
  updates (after the same 14-day cooldown).

**Fixed:**

- The reference service's graceful-shutdown test no longer uses a fixed port,
  so it passes next to a local port-forward.

## v1.2.2 (2026-12-03)

**Fixed:**

- **Reusable workflow: two environments with the same `metadata.name` in one
  caller run no longer swap configs.** The normalized config was uploaded as an
  artifact named after `metadata.name` only, so a second call (say `dev` on
  local and `dev` on aws) replaced the first one's and the other call rendered or
  deployed the wrong environment. The artifact name now includes a hash of
  `config-file`.
- **`spec.apps`: an application removed from the parameter file is no longer
  served.** Its namespace and everything in it are still kept, but its routes
  are deleted and the namespace is closed to the shared Gateway, so it is no
  longer public and can no longer shadow a new application on the same host and
  path (the older route wins). This also runs when `spec.apps` becomes empty.
  On `existing` clusters, `make down` lists these kept namespaces.
- **`spec.apps`: metrics served on an exposed service's own port are no longer
  public.** The Gateway answers 404 on the metrics path (behind the exposed
  prefix when `stripPrefix` is on); Prometheus still scrapes it inside the
  cluster. The smoke tests check it.
- `schedule` of a `cronjob` no longer accepts `"` or `\`, which broke the
  rendered manifest.
- `scripts/release.sh prepare` turns `## Unreleased` into the release's section
  instead of adding an empty one above it, and `check` (run by the release
  workflow) refuses an empty section, the placeholder text, or changes still
  listed under `## Unreleased`.

**Added:**

- `make config` warns when an aws, gcp or azure environment publishes Grafana:
  the shared Gateway serves plain HTTP, so the admin login would cross the
  network unencrypted.
- `make security` also scans the `spec.apps` manifests rendered for every
  component type (Trivy gates on HIGH/CRITICAL, as for the other targets).

## v1.2.1 (2026-12-02)

**Fixed:**

- **`spec.apps`: a component that needs its database (or anything it `uses`)
  to become ready no longer stalls the bootstrap.** The application manifests
  are now applied in full and then every Deployment and StatefulSet is waited
  for. Before, the apply waited for each resource in file order, so a service
  that checks its database in its readiness probe waited for its own egress
  policy and for the database, both applied after it, until the five-minute
  timeout.

## v1.2.0 (2026-12-02)

Bring your own app: run a monolith, three tiers, microservices, an event-driven
system or a mix on the platform. The parameter file is still
`golden.k8/v1alpha1`; `spec.apps` is optional and new.

**Check before upgrading:**

- **The bundled sample service is now called `reference`** (it was `hello`),
  because it is the known-good workload that proves the platform, not a greeting.
  Its parameter-file field is unchanged (`spec.app`), but the defaults moved:
  image `golden-reference:dev`, host `reference.localtest.me` (`reference.example.com`
  on the clouds), namespace `reference` (was `apps`), metric prefix `reference_`,
  Grafana dashboard `golden-k8-reference`, directories `reference/` and
  `k8s/reference/`, and the root endpoint answers `golden-k8 reference service`.
  Set `spec.app.image` / `spec.app.expose.host` to keep the old values.
  On `existing` clusters the old `apps` namespace is not touched any more:
  `kubectl delete namespace apps` once you no longer need it.
- `scripts/image.sh` writes `build/images.json` (all images built) next to
  `build/image.json` (the reference service).

**Added:**

- **`spec.apps`**: applications described as components (`service`, `worker`,
  `cronjob`, and the in-cluster `postgres`, `redis`, `nats` for development and
  tests). Each application gets its own namespace with quota, default-deny
  network policies, the restricted Pod Security level, Gateway routes (by host
  and path, optional prefix stripping), autoscaling, disruption budgets and
  Prometheus scraping. `uses` opens exactly the declared network paths and
  injects connection settings; credentials for Postgres and Redis are generated
  once in the cluster. `build` builds images locally for kind. Removing a
  component deletes what was created for it (volumes, credentials and namespaces
  are kept).
- `examples/architectures/`: one parameter file per shape (monolith, three tier,
  microservices, event driven, several apps) and the field reference.
- `make test-apps`: renders every example and fixture without a cluster and
  checks the manifests (non-root, no capabilities, ClusterIP only, policies stay
  inside their application, quota fit). CI also runs the microservices and
  event-driven examples end to end on kind.
- The reference service can call another service (`UPSTREAM_URL`, `GET /chain`)
  to show the path a request took through components.
- `golden-path.yml` checks out the caller's repository in the deploy job so
  `build.context` resolves there; smoke tests cover every application.

**Fixed:**

- Ansible collection installs from Galaxy are retried on transient errors
  without the response cache. One failed Galaxy request used to fail the run
  with "Missing expected 'results' in ansible-galaxy cache".

**Dependencies:**

- Google provider 8.12.0 in the gcp stack.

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
