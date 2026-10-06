# koha-docker

Docker implementation of Koha

## Design considerations

This container image is designed to be as close as possible to a packages install. What service is
run in the container depends on environment variables being set.

Each container runs **exactly one foreground process** as PID 1 — there is no
`supervisord`. The process is selected by the `KOHA_SERVICE` environment
variable (the "role"). Running one process per container gives clean signal
handling, correct Docker `restart:` semantics, independent scaling, and log
streaming straight to `docker logs`.

### Service roles

`KOHA_SERVICE` (set per service in `docker-compose.yml`) selects the process:

| Role            | Process                                   | Runs as |
|-----------------|-------------------------------------------|---------|
| `init`          | one-shot instance bootstrap, then exits 0 | root    |
| `plack`         | Starman/Plack application server          | instance user |
| `apache`        | Apache2 reverse proxy (publishes ports)   | root (mpm-itk) |
| `cron`          | cron daemon                               | root    |
| `worker`        | background jobs worker for one queue       | instance user |
| `es-indexer`    | Elasticsearch indexer daemon               | instance user |
| `zebra`         | Zebra search server (`zebrasrv`)          | instance user |
| `zebra-indexer` | Zebra incremental indexer                 | instance user |
| `sip`           | SIP2 server                               | instance user |
| `z3950`         | Z39.50 / SRU responder                    | instance user |

The `init` service is a one-shot: it creates the instance (database,
`koha-create`, languages), writes a shared bootstrap-complete marker
(`/var/lib/koha/<instance>-bootstrapped`) and exits. Every runtime service
waits for `init` to complete successfully (`depends_on:
service_completed_successfully`) before starting, so instance creation never
races across containers.

Only `init` and `apache` run as root (they need to create users/DB or use
mpm-itk). Every other role runs as the instance user `<instance>-koha`: `plack`
drops via Starman's `--user`/`--group`, and the rest are wrapped in `koha-shell`.

### Background jobs workers

Koha has two generic job queues, `default` and `long_tasks`. The compose file
runs **one worker container per queue** (`worker-default`, `worker-long-tasks`)
so a large batch job does not starve interactive jobs. Per-worker concurrency is
controlled with `WORKER_MAX_PROCESSES`. The `elastic_index` queue is handled
separately by the `es-indexer` role, not by a generic worker.

### Search engine

Pick the backend that matches `OVERRIDE_SYSPREF_SearchEngine` using compose
profiles:

* **Elasticsearch** (default): enable the `es-indexer` service — `--profile es`.
* **Zebra**: enable the `zebra` and `zebra-indexer` services — `--profile zebra`.

The `sip` and `z3950` roles are likewise optional (`--profile sip`,
`--profile z3950`).

### Backward compatibility

The legacy `USE_BACKEND` / `USE_APACHE2` / `USE_CRON` / `USE_Z3950` / `USE_SIP`
flags still work: if `KOHA_SERVICE` is unset, the first enabled flag is mapped to
a single role (`USE_BACKEND`→`plack`, `USE_APACHE2`→`apache`, etc.). Note that
`USE_BACKEND` used to start several processes at once under supervisord; that is
now split across the `plack`, `zebra`/`zebra-indexer`, `worker` and `es-indexer`
services. Prefer `KOHA_SERVICE`.

### `koha-core` instead of `koha-common`

The image installs Koha through the **`koha-core`** metapackage rather than `koha-common`.

`koha-core` is the docker-oriented Koha package: it ships Koha, all of its Perl
dependencies and the full set of `koha-*` admin scripts (`koha-create`,
`koha-plack`, `koha-zebra`, `koha-indexer`, …), but it deliberately **excludes
the bundled third-party services** that `koha-common` pulls in as hard
dependencies:

| Service          | `koha-common` | `koha-core` |
|------------------|:-------------:|:-----------:|
| `rabbitmq-server`| dependency    | —           |
| `memcached`      | dependency    | —           |
| `apache2`        | dependency    | —           |
| `idzebra-2.0`    | dependency    | —           |
| `mariadb-server` | (client only) | (client only) |

The main win is that **RabbitMQ is no longer dragged in**. The background jobs
worker falls back to the database/polling queue when no message broker is
configured, which is exactly what this multi-container setup wants (each broker,
cache and DB is its own service — or simply not used).

Because `koha-core` no longer pulls them in, the image installs only the pieces
it actually runs in its different roles: `apache2` (+ `libapache2-mpm-itk`) for
the OPAC/staff reverse proxy, and `idzebra-2.0` + `yaz` for the Zebra search
backend. `memcached`, MariaDB and Elasticsearch run as their own stock-image
services in `docker-compose.yml`.

## Maintained Koha versions

Official images are published for every maintained Koha version. Each build is
driven by a release tag `vXX.YY.ZZ-N`; the minor version (`XX.YY`) maps to a
component in the [Koha APT repository](https://debian.koha-community.org/koha/dists/):

| Version | Role         |
|---------|--------------|
| 26.05   | stable       |
| 25.11   | oldstable    |
| 25.05   | oldoldstable |
| 24.11   | maintained   |

The `stable` image tag always tracks the current stable version (26.05, set as
`STABLE_VERSION` in the CI). See [Continuous integration](#continuous-integration)
for the tag scheme and how images are published.

## Building

Building the image is fairly simple. For example, if you wanted to build an image for Koha v26.05.05, you would run:

```shell
export KOHA_VERSION=26.05
export FULL_KOHA_VERSION=26.05.05
docker build --build-arg KOHA_VERSION=$KOHA_VERSION -t koha/koha:$FULL_KOHA_VERSION .
```

The build process will set the Debian repository and pull the latest packages from the `$KOHA_VERSION`
component.

The base image can be overridden (for example to build on Debian trixie) with the
`BASE_IMAGE` build argument, which defaults to `debian:bookworm`:

```shell
docker build \
    --build-arg KOHA_VERSION=26.05 \
    --build-arg BASE_IMAGE=debian:trixie \
    -t koha/koha:26.05-trixie .
```

You can specify a URL pointing to your own `koha-core` package, by using `$KOHA_COMMON_DEB_URL` variable
like this:


```bash
export KOHA_COMMON_DEB_URL="https://custom.repo/koha/montgomery-v26.05.05-03/koha-core_26.05.05.montgomery.03-1_all.deb"
export KOHA_VERSION=26.05
export FULL_KOHA_VERSION="26.05.05.montgomery.03"
docker build --build-arg KOHA_VERSION=$KOHA_VERSION -t koha/koha:$FULL_KOHA_VERSION .
```

### OPTIONAL: Only use custom packages

The above process would dowload all required `koha*.deb` packages from the community repository
and  *optionally* use a custom `koha-core` package from a URL.

If you are building a pipeline and prefer to provide all the packages locally, all you need to do is
create a `debs/` directory in the project's root, and put the `.deb` packages there.

```bash
mkdir -p debs/
cp some/path/*.deb debs/
export KOHA_VERSION=26.05
export FULL_KOHA_VERSION=26.05.05
docker build --build-arg KOHA_VERSION=$KOHA_VERSION -t koha/koha:$FULL_KOHA_VERSION .
```

## Continuous integration

The GitLab pipeline (`.gitlab-ci.yml`) builds **multi-architecture** images
(`linux/amd64` + `linux/arm64`), following the same approach as
[koha-testing-docker](https://gitlab.com/koha-community/koha-testing-docker):
instead of relying on slow QEMU emulation, each architecture is built natively
on its own GitLab SaaS runner (`saas-linux-medium-amd64` /
`saas-linux-medium-arm64`) and pushed with an arch-specific staging tag. A final
`manifest` stage stitches the per-arch tags into a single multi-arch manifest,
published to Docker Hub as **`koha/koha`**.

The pipeline is driven by a Koha release tag of the form `vXX.YY.ZZ-N` (passed
as `$KOHA_TAG`, defaulting to `$CI_COMMIT_TAG`), from which it derives three
tags, following the community release convention:

| Derived value        | Example      | Docker Hub tag | Nature    |
|----------------------|--------------|----------------|-----------|
| `KOHA_VERSION_FULL`  | `26.05.03-1` | `26.05.03-1`   | immutable |
| `KOHA_VERSION_PATCH` | `26.05.03`   | `26.05.03`     | rolling   |
| `KOHA_VERSION`       | `26.05`      | `26.05`        | rolling   |

Koha uses the `-N` revision for post-release patches (`26.05.03-1`,
`26.05.03-2`, ...), so the full tag is the reproducible, immutable one, while
the patch and minor tags are rolling aliases. The build for the current stable
release (`STABLE_VERSION` in the CI file) also updates the `stable` tag.

The pipeline has two stages:

1. **build** — `build-amd64` and `build-arm64` build each architecture natively
   and push a per-arch staging tag to the GitLab registry.
2. **manifest** — `manifest` pulls both arch images and publishes the
   `koha/koha` multi-arch manifests (`26.05.03-1`, `26.05.03`, `26.05`, and
   `stable` for the current stable release).

By default the image installs `koha-core` from the Koha apt repository for the
minor version. The Dockerfile also supports a local `debs/` directory (see
[Building](#building)); that path is available for the release pipeline to
supply exact packages without changing this CI.

The following CI/CD variables are expected:

* `GITLAB_REGISTRY_USER` / `GITLAB_REGISTRY_TOKEN` — push to the GitLab registry.
* `REGISTRY_USER` / `REGISTRY_PASSWORD` — push to Docker Hub (`koha/koha`).

## How to use

```bash
git clone https://gitlab.com/koha-community/docker/koha-docker.git --depth 1 --branch main
cd koha-docker

# Elasticsearch (default) — enable the es-indexer service
docker compose --profile es up -d

# ...or Zebra instead
docker compose --profile zebra up -d
```

Optional services are behind profiles too, and can be combined:

```bash
docker compose --profile es --profile sip --profile z3950 up -d
```

The one-shot `init` service creates the instance the first time you bring the
stack up; the runtime services wait for it to finish before starting.

## Reverse proxy / local testing

Two optional overlays put the stack behind a Traefik reverse proxy and route the
OPAC and staff interface by hostname. They both use `.env.local`, which defines
a `test` instance served at `test.koha.localhost` (OPAC) and
`test-intra.koha.localhost` (staff).

### Self-contained reference (`docker-compose.traefik.yml`)

Runs its own Traefik (plus a read-only Docker socket proxy) with no external
dependencies. Intended as a **reference** for deploying Koha in containers
behind Traefik.

```bash
docker compose \
    -f docker-compose.yml -f docker-compose.traefik.yml \
    --env-file .env.local --profile es up -d
```

Traefik listens on host port `8888` by default (override with
`TRAEFIK_HTTP_PORT`):

* OPAC: http://test.koha.localhost:8888
* Staff: http://test-intra.koha.localhost:8888
* Dashboard: http://localhost:8090

### Shared KTD proxy (`docker-compose.ktd-proxy.yml`)

For **local testing** alongside [koha-testing-docker](https://gitlab.com/koha-community/koha-testing-docker):
it does not run its own Traefik, but attaches the `apache` service to KTD's
shared `proxy` network with routing labels — the same pattern as KTD's own
`compose/proxy.yml`. Start the shared proxy once (needs a KTD checkout with
`$KTD_HOME` set), then bring up koha-docker attached to it:

```bash
ktd_proxy --start
docker compose \
    -f docker-compose.yml -f docker-compose.ktd-proxy.yml \
    --env-file .env.local --profile es up -d
```

The shared proxy listens on host `:80`:

* OPAC: http://test.koha.localhost
* Staff: http://test-intra.koha.localhost
* Dashboard: http://proxy.localhost

## Configure

See the default [environment file](https://gitlab.com/koha-community/docker/koha-docker/-/raw/main/env/defaults.env?ref_type=heads)
for configuration options.
