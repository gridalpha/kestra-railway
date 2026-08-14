# Kestra on Railway

Runs [Kestra](https://github.com/kestra-io/kestra) — an open-source workflow
orchestration platform — on Railway as the distributed component topology
upstream documents: a webserver, an executor, a scheduler and a worker, all
built from this one image and told apart by a single variable.

The published `kestra/kestra` image already carries every Kestra plugin. This
repo adds one thing: an entrypoint that renders Kestra's configuration file from
Railway's own variables at boot.

## Why a config file rather than plain variables

Kestra reads YAML. Three of its settings cannot survive the trip through
environment variables:

- **`kestra.plugins.defaults` is a list.** Without it, every script task falls
  back to the Docker task runner, and Railway containers have no Docker socket.
  The entrypoint points shell, Python and Node tasks at the Process runner
  instead, which executes them inside the worker container.
- **The JDBC URL is derived.** Railway hands out a libpq-style `DATABASE_URL`;
  Kestra wants `jdbc:postgresql://host:port/db` with the username and password
  as separate fields.
- **The encryption key is derived.** `kestra.encryption.secret-key` must be a
  base64-encoded AES key, so a random string is not one. The entrypoint computes
  `base64(sha256(KESTRA_SECRET_SEED))`, which every container arrives at
  independently and identically.

## Services

Every service builds this same repo and sets `KESTRA_COMPONENT`:

| `KESTRA_COMPONENT` | Public | `PORT` | Health check | Does |
|---|---|---|---|---|
| `webserver` | yes | 8080 | `/ping` | UI and REST API |
| `executor` | no | 8081 | `/health` | orchestrates executions |
| `scheduler` | no | 8081 | `/health` | evaluates triggers |
| `worker` | no | 8081 | `/health` | runs the tasks |
| `standalone` | yes | 8080 | `/ping` | all of the above in one container |

Kestra serves its API and UI on 8080 and an unauthenticated management port on
8081. Only the webserver gets a public domain, and its domain targets 8080, so
the management port is reachable on the private network only. On the other
components `PORT` is unused by Kestra itself, which frees it to select the port
Railway health-checks.

The `indexer` component exists but is only meaningful behind Kafka and
Elasticsearch, which is Kestra's Enterprise Edition backend.

## Variables

Required:

| Variable | Value |
|---|---|
| `KESTRA_COMPONENT` | one of the components above |
| `DATABASE_URL` | `${{Postgres.DATABASE_URL}}` |
| `KESTRA_BASIC_AUTH_USERNAME` | admin email address |
| `KESTRA_BASIC_AUTH_PASSWORD` | 8+ characters, an uppercase letter and a digit |
| `KESTRA_SECRET_SEED` | any random string, **identical on every service** |

Internal storage — required for a split deployment, since Kestra's components
all read and write it and a Railway volume can only attach to one service:

| Variable | Value |
|---|---|
| `KESTRA_STORAGE_BUCKET` | `${{<bucket>.BUCKET}}` |
| `KESTRA_STORAGE_ENDPOINT` | `${{<bucket>.ENDPOINT}}` |
| `KESTRA_STORAGE_ACCESS_KEY` | `${{<bucket>.ACCESS_KEY_ID}}` |
| `KESTRA_STORAGE_SECRET_KEY` | `${{<bucket>.SECRET_ACCESS_KEY}}` |

Left unset, storage falls back to a local path — only workable for a single
`standalone` service with a volume mounted at `/app/storage`.

Optional, each with a working default:

| Variable | Default | Purpose |
|---|---|---|
| `KESTRA_VERSION` | `v1.3.33` | image tag, applied at build time |
| `KESTRA_URL` | the service's own public domain | base URL used in notification links |
| `KESTRA_DEFAULT_TASK_RUNNER` | `process` | `none` restores Kestra's Docker default |
| `KESTRA_WORKER_THREADS` | Kestra sizes it from the CPU quota | worker thread pool |
| `KESTRA_DB_POOL_SIZE` | `10` | HikariCP connections per component |
| `KESTRA_STORAGE_REGION` | `auto` | S3 signing region |
| `KESTRA_STORAGE_PATH_STYLE` | `true` | path-style bucket addressing |
| `KESTRA_ENCRYPTION_KEY` | derived from the seed | supply your own base64 AES key |
| `KESTRA_JDBC_URL`, `KESTRA_DB_USERNAME`, `KESTRA_DB_PASSWORD` | parsed from `DATABASE_URL` | point Kestra at an external database |
| `KESTRA_HTTP_PORT`, `KESTRA_MANAGEMENT_PORT` | `8080`, `8081` | listen ports |
| `KESTRA_CONFIGURATION` | — | extra YAML, merged last so it overrides everything above |

## Trust model

With the Process task runner, flows execute inside the worker container and can
read its environment. Kestra's own expressions only expose variables prefixed
`ENV_`, but a shell task is a shell. Treat flow authorship as equivalent to
shell access on the worker, which is the usual arrangement for a single-tenant
orchestrator.
