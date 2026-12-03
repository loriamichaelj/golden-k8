# Application architectures

One parameter file per application shape. Each runs end to end on a local kind
cluster; they use the bundled reference service as a stand-in for your own code
(`build.context: reference`), so they work without a registry.

| File | Shape | What it shows |
|---|---|---|
| [`monolith.yaml`](environments/monolith.yaml) | one service + Postgres | the smallest useful app: route, metrics, database credentials injected |
| [`three-tier.yaml`](environments/three-tier.yaml) | web → api → Postgres | only the web tier is published; each tier reaches only the next |
| [`microservices.yaml`](environments/microservices.yaml) | storefront, orders, catalog, Postgres, Redis | one hostname routed by path, per-service autoscaling, service-to-service calls |
| [`event-driven.yaml`](environments/event-driven.yaml) | intake → NATS → workers, cron job, Postgres | workers with no Service, JetStream, a scheduled job |
| [`combined.yaml`](environments/combined.yaml) | two applications side by side | separate namespaces, quotas and network boundaries on one platform |

## Try one

```sh
make up ENV=examples/architectures/environments/microservices.yaml
make smoke ENV=examples/architectures/environments/microservices.yaml

curl -H 'Host: shop.localtest.me' http://localhost/chain              # storefront
curl -H 'Host: shop.localtest.me' http://localhost/api/orders/chain   # orders → catalog

make down ENV=examples/architectures/environments/microservices.yaml
```

`/chain` is the reference service's way to show a path: it answers with its own
name and whatever its `UPSTREAM_URL` answered. A call between components that
is not listed in `uses` times out, which is the point.

## Use it for your own app

1. Put a parameter file in your repository (copy one of these, or start from
   [`examples/consumer/`](../consumer/)).
2. Replace each component's `build` with your source (`context: services/api`) or
   an `image` from your registry, and set `expose.host`.
3. `make up ENV=environments/dev.yaml` locally, or call the reusable workflow
   from your repository's CI (see the consumer example): it builds your images,
   creates a kind cluster, deploys, smoke-tests and tears it down.

## Components

Every component has a `name` (unique in the application; it is also the Service
name other components use as a host) and a `type`.

| Type | What it creates | Needs |
|---|---|---|
| `service` | Deployment, Service, optional HTTPRoute, HPA, PDB, ServiceMonitor | `image` or `build` |
| `worker` | Deployment (no Service, no route), optional PodMonitor | `image` or `build` |
| `cronjob` | CronJob (no overlap, history kept short) | `image` or `build`, `schedule` |
| `postgres`, `redis`, `nats` | StatefulSet with a volume, Service, generated credentials | nothing |

| Field | Applies to | Meaning |
|---|---|---|
| `image` / `build` | service, worker, cronjob | a registry reference, or `build: {context, dockerfile}` to build locally (local and existing clusters only) |
| `command`, `args`, `env` | service, worker, cronjob | as in a container spec; `env` is plain values |
| `envFromSecrets` | service, worker, cronjob | Secrets in the application's namespace to load as environment |
| `runAsUser` | service, worker, cronjob | for images whose `USER` is a name: golden-k8 refuses to run as root |
| `resources` | all | `small` (default), `medium`, `large` |
| `port`, `replicas`, `health`, `autoscaling` | service (`replicas` also worker) | container port (8080), replica count, probe paths (`/`), CPU autoscaling |
| `expose` | service | `host`, `path` (`/`), `stripPrefix`, `smokePath`: an HTTPRoute on the shared Gateway |
| `metrics` | service, worker | `path` (and `port`, required for workers): scraped by Prometheus inside the cluster; on an exposed service's own port the Gateway answers 404 for it |
| `uses` | service, worker, cronjob | components this one connects to |
| `internetEgress` | service, worker, cronjob | allow outbound internet (never private ranges) |
| `schedule` | cronjob | five-field cron expression |
| `storage`, `database` | postgres, redis, nats (`database`: postgres) | volume size (`1Gi`), database name |

Editors validate and complete all of this from the schema named on the first
line of each file.

### What `uses` does

- **Network.** Every application namespace starts with deny-all. `uses: [api]` opens
  exactly that component → `api`'s port, and nothing else. Components never get
  a path to another application's namespace.
- **Settings.** The consumer gets environment variables named after the target
  (`orders-db` → `ORDERS_DB_`): `_URL` for services (`http://api:8080`) and NATS;
  `_HOST`, `_PORT`, `_NAME`, `_USER`, `_PASSWORD` and `_URL` for Postgres;
  `_HOST`, `_PORT`, `_PASSWORD` and `_URL` for Redis. Passwords come from a Secret
  (`<name>-credentials`) that golden-k8 generates once in the cluster and never
  writes anywhere else. Your own `env` entries win over injected ones.

### What every application gets

- Its own namespace (the application's `name`) with a ResourceQuota (2 CPU and
  4 GiB requested, 4 CPU and 8 GiB limits, 20 pods), default limits, the
  `restricted` Pod Security level and default-deny network policies. `make render`
  fails with the numbers if the components do not fit.
- Containers that run as non-root with a read-only root filesystem (`/tmp` is a
  writable volume), no privilege escalation, no capabilities, no service account
  token, and a startup probe so slow starts do not trip the liveness probe.
- Replicas spread over nodes and, on the cloud providers, over zones.
- A PodDisruptionBudget for anything with more than one replica.

### Images

- **Registry images** (`image: ghcr.io/…`) are pulled by the cluster. Pin a digest
  for anything that matters.
- **Local builds** (`build`) are built with Docker, loaded into the kind cluster
  and never pushed. Rebuilding rolls the Deployment; an unchanged image changes
  nothing. In CI the build contexts come from the repository that calls the
  workflow.
- A cloud provider environment is rendered, never applied, so it cannot build:
  there you set `image`.

### Limits

- Backing services (`postgres`, `redis`, `nats`) are for development and tests:
  one replica, no backups, no tuning. In production, point your components at a
  managed service instead (put its address in `env` and its credentials in a
  Secret listed in `envFromSecrets`).
- `uses` connects components of one application. Calls between applications are
  not opened.
- Secrets are not created from the parameter file. Create them in the
  application's namespace yourself, or with your secrets tooling, and list them in
  `envFromSecrets`.
- Removing a component from the file deletes what golden-k8 created for it, but
  keeps its volumes and credentials. Removing an application takes it off the
  Gateway (its routes are deleted and its namespace may no longer attach any) and
  keeps its namespace with everything else in it, workloads and data included
  (`kubectl delete namespace <name>` when you are sure).
