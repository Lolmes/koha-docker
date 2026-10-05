# Koha (`koha/koha`)

Official Docker image for [Koha](https://koha-community.org/), the open-source
integrated library system (ILS).

This image is designed to be as close as possible to a Debian **packages
install**. It ships Koha and all of its dependencies via the docker-oriented
`koha-core` metapackage, and runs **exactly one foreground process per
container** — the process is chosen at runtime by the `KOHA_SERVICE`
environment variable. The same image is reused for every Koha service (app
server, Apache proxy, background workers, search indexer, SIP2, Z39.50, cron).

- **Source & full docs:** https://gitlab.com/koha-community/docker/koha-docker
- **Architectures:** `linux/amd64`, `linux/arm64`

## Supported tags

Tags follow the Koha community release convention. From a release
`XX.YY.ZZ-N`:

| Tag            | Example      | Nature    | Notes                                  |
|----------------|--------------|-----------|----------------------------------------|
| `XX.YY.ZZ-N`   | `26.05.03-1` | immutable | exact release + packaging revision     |
| `XX.YY.ZZ`     | `26.05.03`   | rolling   | latest revision of that patch release  |
| `XX.YY`        | `26.05`      | rolling   | latest patch of that minor series      |
| `stable`       | `stable`     | rolling   | tracks the current stable minor series |

Maintained minor series:

| Series | Role         |
|--------|--------------|
| 26.05  | stable       |
| 25.11  | oldstable    |
| 25.05  | oldoldstable |
| 24.11  | maintained   |

Pin the immutable `XX.YY.ZZ-N` tag for reproducible deployments.

## Quick start

Pull the image (multi-arch: amd64 + arm64):

```bash
docker pull koha/koha:26.05      # or 25.11, 25.05, 24.11, or `stable`
```

Koha is a multi-service application (app server + database + search + Apache
proxy + workers). The recommended way to run it is with the Compose stack from
the project repository, which wires all the services together (the Compose
file references `koha/koha:${KOHA_VERSION}`, so set `KOHA_VERSION` to the tag
you want):

```bash
git clone https://gitlab.com/koha-community/docker/koha-docker.git --depth 1 --branch main
cd koha-docker

# Elasticsearch (default search backend)
docker compose --profile es up -d

# ...or Zebra instead
docker compose --profile zebra up -d
```

The one-shot `init` service creates the instance (database, `koha-create`,
languages) the first time you bring the stack up; every runtime service waits
for it to finish before starting.

Optional services are behind Compose profiles and can be combined:

```bash
docker compose --profile es --profile sip --profile z3950 up -d
```

## Service roles (`KOHA_SERVICE`)

Each container runs one process, selected by `KOHA_SERVICE`. In the Compose
file this is set per service, so you normally don't set it by hand.

| Role            | Process                                    | Runs as        |
|-----------------|--------------------------------------------|----------------|
| `init`          | one-shot instance bootstrap, then exits 0  | root           |
| `plack`         | Starman/Plack application server           | instance user  |
| `apache`        | Apache2 reverse proxy (publishes ports)    | root (mpm-itk) |
| `cron`          | cron daemon                                | root           |
| `worker`        | background jobs worker for one queue       | instance user  |
| `es-indexer`    | Elasticsearch indexer daemon               | instance user  |
| `zebra`         | Zebra search server (`zebrasrv`)           | instance user  |
| `zebra-indexer` | Zebra incremental indexer                  | instance user  |
| `sip`           | SIP2 server                                | instance user  |
| `z3950`         | Z39.50 / SRU responder                     | instance user  |

Only `init` and `apache` run as root; every other role runs as the instance
user `<instance>-koha`.

### Search backend

Select the backend with the `OVERRIDE_SYSPREF_SearchEngine` variable and the
matching Compose profile:

- **Elasticsearch** (default): `--profile es` (enables `es-indexer`).
- **Zebra**: `--profile zebra` (enables `zebra` + `zebra-indexer`).

### Background jobs workers

Koha has two generic job queues, `default` and `long_tasks`. The Compose file
runs one worker container per queue so a large batch job cannot starve
interactive jobs. Per-worker concurrency is set with `WORKER_MAX_PROCESSES`.

## Configuration

Configuration is entirely environment-variable driven. Common variables:

| Variable                          | Default                | Purpose                                             |
|-----------------------------------|------------------------|-----------------------------------------------------|
| `KOHA_INSTANCE`                   | `kohadev`              | Koha instance name                                  |
| `KOHA_DOMAIN`                     | `.myDNSname.org`       | DNS domain suffix for the instance                  |
| `KOHA_USER` / `KOHA_PASS`         | `koha` / `koha`        | Koha admin (superlibrarian) credentials             |
| `KOHA_OPAC_PORT`                  | `8080`                 | OPAC port exposed by the `apache` role              |
| `KOHA_INTRANET_PORT`              | `8081`                 | Staff interface port exposed by the `apache` role   |
| `KOHA_MARC_FLAVOUR`               | `marc21`               | MARC flavour (`marc21`, `unimarc`, ...)             |
| `KOHA_LANGS`                      | (none)                 | Extra languages to install (e.g. `es-ES fr-FR`)     |
| `OVERRIDE_SYSPREF_SearchEngine`   | `Elasticsearch`        | Search backend (`Elasticsearch` or `Zebra`)         |
| `ELASTICSEARCH_SERVER`            | `es:9200`              | Elasticsearch host:port written into `koha-conf.xml`|
| `TIMEZONE`                        | (none)                 | Timezone written into `koha-conf.xml` (e.g. `America/New_York`); empty = Koha default |
| `DB_SERVER`                       | `db`                   | Database host (backend-agnostic)                    |
| `DB_NAME`                         | `koha_kohadev`         | Database name                                       |
| `DB_USER` / `DB_PASSWORD`         | `koha_kohadev` / ...   | Database credentials                                |
| `DB_ROOT_USER` / `DB_ROOT_PASSWORD` | `root` / ...         | Privileged credentials used to create the instance DB |
| `WORKER_MAX_PROCESSES`            | `1`                    | Per-worker background job concurrency               |

Any Koha system preference can be seeded at instance creation with an
`OVERRIDE_SYSPREF_<PrefName>` variable.

Database configuration is **backend-agnostic**: the `DB_*` variables above are
mapped to the database image's own native variables (`MARIADB_*` / `MYSQL_*`)
only at the `db` service in `docker-compose.yml`, so switching the DB image does
not change the stack's env contract.

See the
[default environment file](https://gitlab.com/koha-community/docker/koha-docker/-/raw/main/env/defaults.env)
for the complete, documented list (including all SIP2 account/library options).

> **Security note:** the defaults above are development values. Always override
> credentials (`KOHA_PASS`, `DB_*`) before exposing an instance.

## Notes on the image

- Installs Koha via **`koha-core`**, not `koha-common`, so RabbitMQ, memcached,
  a bundled MariaDB and Elasticsearch are **not** dragged in as hard
  dependencies — each of those runs as its own service (or not at all). The
  background jobs worker falls back to the DB/polling queue when no message
  broker is configured.
- One process per container gives clean signal handling, correct Docker
  `restart:` semantics, independent scaling and logs straight to `docker logs`.

## License & support

Koha is distributed under the GPLv3. For issues with the image, use the
[project issue tracker](https://gitlab.com/koha-community/docker/koha-docker/-/issues).
For help with Koha itself, see the
[Koha community](https://koha-community.org/get-involved/).
