#!/bin/bash
#
# koha-docker role dispatcher.
#
# This image runs exactly ONE foreground process per container. The process is
# selected by the KOHA_SERVICE environment variable (the "role"). There is no
# supervisord anymore: each role ends in `exec`, so the chosen process becomes
# PID 1 and receives signals directly (clean shutdown, correct `restart:`
# semantics).
#
# Roles:
#   init          one-shot: create the instance (DB, koha-create, languages,
#                 config), write /healthy, then exit 0. Other roles wait for it.
#   plack         Starman/Plack app server (the OPAC/staff backend)
#   zebra         Zebra search server (zebrasrv)
#   zebra-indexer Zebra incremental indexer (rebuild_zebra.pl -daemon)
#   worker        background jobs worker for a single queue ($WORKER_QUEUE)
#   es-indexer    Elasticsearch indexer daemon
#   apache        Apache2 reverse proxy in front of Plack
#   cron          cron daemon
#   sip           SIP2 server
#   z3950         Z39.50 / SRU responder
#
# Privilege model: the init/bootstrap role and apache run as root (init needs
# to create users/DB; apache uses mpm-itk which drops per-vhost). Every other
# service role runs as the instance user (${KOHA_INSTANCE}-koha) -- plack drops
# via starman's --user/--group, and the remaining roles are wrapped in
# `koha-shell`, which switches to the instance user and sets KOHA_CONF/PERL5LIB.
# cron runs the system cron daemon as root; the Koha crontab entries themselves
# run as the instance user.
#
# Back-compat: if KOHA_SERVICE is unset, the legacy USE_* flags are mapped to a
# single role (USE_BACKEND -> plack, USE_APACHE2 -> apache, USE_CRON -> cron,
# USE_Z3950 -> z3950, USE_SIP -> sip). Note that under supervisord USE_BACKEND
# used to run several processes at once; that is now split across the plack,
# zebra, zebra-indexer, worker and es-indexer roles (see docker-compose.yml).

set -euo pipefail

ts() { date -Ins; }
log() { echo "$(ts) $*"; }
logerr() { echo "$(ts) $*" >&2; }
die() { logerr "FATAL: $*"; exit 1; }

# ---------------------------------------------------------------------------
# Boot banner: ASCII-art Koha logo + key runtime facts. Printed once per
# container start (see dispatch), for every role. Best-effort: every field
# falls back gracefully so the banner never aborts startup (set -e is on).
# ---------------------------------------------------------------------------
print_banner() {
    local role="${1:-unknown}"
    local koha_version os_name arch search_engine

    koha_version=$(dpkg-query -W -f='${Version}' koha-core 2>/dev/null || true)
    [ -n "${koha_version}" ] || koha_version="unknown"

    if [ -r /etc/os-release ]; then
        # shellcheck disable=SC1091
        os_name=$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-}")
    fi
    [ -n "${os_name:-}" ] || os_name="unknown"

    arch=$(dpkg --print-architecture 2>/dev/null || uname -m 2>/dev/null || echo "unknown")
    search_engine="${SEARCH_ENGINE:-Zebra}"

    log "Booting Koha container"
    # Logo raster printed via a single-quoted heredoc so none of the
    # @ % * $ \ ` characters are interpreted by the shell.
    cat <<'LOGO'

...........-*%%@@@%%+.............:--.................................:-:...........................
.........+%@@@@@@@@@@@+.......:=+@@@=.............................:=+@@@-...........................
.......=@@@@@@@@@@@@@@@*........-@@%................................:@@#............................
......#@@@@@@@@@@@@@@@@@-.......*@@-................................*@@-............................
....:@@@@@@@@@@@@@@@@@@@+......:@@#................................:@@#.............................
...:%@@@@@@@@@@@@@@@@@@@*......*@@-....+%%#.......=#%#*#*-.........*@@-.=#%%%+.........=#%%%*:.=**..
...%@@@@@@@@@@@@@@@@@@@@+.....:@@#..:*%%@@@:....+@@+:...*@*.......:@@#+#=:.-@@=......=%@*:..=%=@@#..
..+@@@@@@@@@@@@@@@@@@@@@-.....*@@-:*#-..--:...:#@@-.....-@@=......*@@@+....+@@=.....*@@+.....*@@@:..
..@@@@@@%%@@@@@@@@@@@@@#.....-@@%*#-..........#@@=......-@@*.....:@@@+....:%@%.....=@@*......+@@*...
.-@@%=......=#@@@@@@@@@-.....#@@@@%:.........=@@#.......+@@+.....*@@+.....*@@-.....@@@:......#@@:...
.=@=..........-@@@@@@@+.....-@@*=@@%:........*@@=.......%@@-....:@@#.....=@@*.....-@@#......-@@#....
.=*............*@@@@@+......#@@:.=@@%:.......*@@-......+@@*.....*@@-....:%@%......=@@+......#@@:....
.:=...........:%@@@@=......-@@*...=@@%:..*=..-@@-.....=@@*.....:@@#.....*@@-.:%...:@@+.....*@@#..+*.
........+-::-+@@@@#:.......#@@:....=@@@*%*....=@#:..:*@%=......*@@-.....*@@-=%-....=@@=::=#=*@#:+*..
........:#@@@@@%#:.........==-.......*%#-.......+###*+:........===.......*##+.......:*##*=...*##-...
LOGO
    cat <<BANNER
    ------------------------------------------------------------
    Koha ILS in Docker
    Koha version : ${koha_version}
    Base image   : ${os_name} (${arch})
    Instance     : ${KOHA_INSTANCE}
    Role         : ${role}
    Search engine: ${search_engine} (configured)
    ("koha" is Māori for "gift")
    ------------------------------------------------------------
BANNER
}

# ---------------------------------------------------------------------------
# Common environment
# ---------------------------------------------------------------------------
export KOHA_INSTANCE=${KOHA_INSTANCE:-kohadev}
export KOHA_INTRANET_PORT=${KOHA_INTRANET_PORT:-8081}
export KOHA_OPAC_PORT=${KOHA_OPAC_PORT:-8080}
# Memcached config. These are deliberately NOT exported into the process
# environment: Koha (Koha/Cache.pm) reads $ENV{MEMCACHED_SERVERS} /
# $ENV{MEMCACHED_NAMESPACE} with precedence over koha-conf.xml, which makes
# about.pl warn that the config is read from "ENV and koha-conf.xml". The
# authoritative place is koha-conf.xml, populated by koha-create via the
# generated koha-sites.conf. We only need these values for that envsubst
# render (write_koha_local_config), so keep them as plain shell vars and
# export them inline for that single command. See issue #35.
USE_MEMCACHED=${USE_MEMCACHED:-yes}
MEMCACHED_SERVERS=${MEMCACHED_SERVERS:-memcached:11211}

# ---------------------------------------------------------------------------
# Database configuration (backend-agnostic).
#
# Our configuration contract uses backend-neutral DB_* variables so the compose
# config is not tied to a specific engine's env names (MariaDB and MySQL images,
# and other projects, diverge: MYSQL_*, MARIADB_*, ...). The mapping to the DB
# image's own native variables happens only at the `db` service boundary in
# docker-compose.yml, not here.
export DB_SERVER=${DB_SERVER:-db}
export DB_PASSWORD=${DB_PASSWORD:-$(pwgen -s 15 1)}
export DB_ROOT_USER=${DB_ROOT_USER:-root}
export DB_ROOT_PASSWORD=${DB_ROOT_PASSWORD:-}
# The instance DB name/user are always derived from the instance name
# (koha_<instance>), but expose DB_NAME/DB_USER for completeness/overrides and
# for the healthcheck/aliases to reference a single canonical source.
export DB_NAME=${DB_NAME:-koha_${KOHA_INSTANCE}}
export DB_USER=${DB_USER:-koha_${KOHA_INSTANCE}}
export ZEBRA_MARC_FORMAT=${ZEBRA_MARC_FORMAT:-marc21}
export KOHA_LIB_SHARE=${KOHA_LIB_SHARE:-/tmp/libshare}
export KOHA_PLACK_NAME=${KOHA_PLACK_NAME:-koha}
export KOHA_ES_NAME=${KOHA_ES_NAME:-es}
# Elasticsearch server written into koha-conf.xml. Defaults to the bundled `es`
# service, but can be pointed at an external cluster (host:port).
export ELASTICSEARCH_SERVER=${ELASTICSEARCH_SERVER:-${KOHA_ES_NAME}:9200}
# Timezone written into koha-conf.xml by koha-create (--timezone). Olson name,
# e.g. "America/Argentina/Cordoba". Empty keeps Koha's default ("local"). Not
# exported into the process environment on purpose: koha-conf.xml is the single
# source of truth, and Koha treats $ENV{TZ} as the "wrong place" (about.pl
# flags it, like the memcached ENV case). It is only read in the init role's
# koha-create call. See issue #36.
TIMEZONE=${TIMEZONE:-}
export PLACK_MAX_REQUESTS=${PLACK_MAX_REQUESTS:-50}
export PLACK_WORKERS=${PLACK_WORKERS:-2}
# Worker tuning
export WORKER_QUEUE=${WORKER_QUEUE:-default}
export WORKER_MAX_PROCESSES=${WORKER_MAX_PROCESSES:-1}

export KOHA_CONF="/etc/koha/sites/${KOHA_INSTANCE}/koha-conf.xml"
export PERL5LIB=${PERL5LIB:-/usr/share/koha/lib}
export KOHA_HOME=${KOHA_HOME:-/usr/share/koha}

# Bootstrap-complete marker: lives on the shared instance volume
# (/var/lib/koha) so that the one-shot `init` container and the runtime role
# containers all see the same file. (A file under / would be private to each
# container.) It means "init finished successfully", NOT "the instance is
# healthy / the Koha schema is installed" -- runtime roles additionally gate on
# the Version syspref via wait_for_db_installed. HEALTHY_MARKER is accepted as
# an alternate override of the marker path.
export BOOTSTRAP_COMPLETE=${BOOTSTRAP_COMPLETE:-${HEALTHY_MARKER:-/var/lib/koha/${KOHA_INSTANCE}-bootstrapped}}

if [ ! -f "/usr/share/koha/bin/koha-functions.sh" ]; then
    logerr "koha-functions.sh should be present"
    exit 1
fi
# shellcheck disable=SC1091
source /usr/share/koha/bin/koha-functions.sh

# ---------------------------------------------------------------------------
# Role resolution (KOHA_SERVICE, with USE_* back-compat)
# ---------------------------------------------------------------------------
is_true() { [ "$1" = "1" ] || [ "$1" = "true" ]; }

resolve_role() {
    if [ -n "${KOHA_SERVICE:-}" ]; then
        echo "${KOHA_SERVICE}"
        return
    fi
    # Legacy USE_* flags -> single role
    if is_true "${USE_BACKEND:-}"; then echo "plack"; return; fi
    if is_true "${USE_APACHE2:-}"; then echo "apache"; return; fi
    if is_true "${USE_CRON:-}";    then echo "cron"; return; fi
    if is_true "${USE_Z3950:-}";   then echo "z3950"; return; fi
    if is_true "${USE_SIP:-}";     then echo "sip"; return; fi
    echo ""
}

wait_for_instance() {
    while ! is_instance "${KOHA_INSTANCE}"; do
        log "Waiting for instance ${KOHA_INSTANCE} to be created..."
        sleep 5
    done
}

wait_for_bootstrap() {
    while [ ! -f "${BOOTSTRAP_COMPLETE}" ]; do
        log "Waiting for instance ${KOHA_INSTANCE} bootstrap to complete..."
        sleep 5
    done
}

# ---------------------------------------------------------------------------
# "Instance installed" gating for DB-backed roles.
#
# Koha instance creation has two stages:
#   1. `koha-create` (the init role) writes the config files and an EMPTY
#      database.
#   2. the operator completes the Koha web installer / onboarding wizard, which
#      loads the schema and data.
#
# Until stage 2 is done the `systempreferences` table does not exist, so every
# DB-backed daemon (workers, es-indexer, zebra-indexer, SIP, ...) would start
# against an empty DB and crash-loop on "Table '...systempreferences' doesn't
# exist". This image follows the manual-onboarding model, so those roles WAIT
# for the install to complete instead of erroring.
#
# Two conditions are deliberately kept distinct (they look identical to a naive
# "can I read a syspref?" check, but mean very different things):
#   - db_reachable        : the database server answers at all. If it does not,
#                           the problem is infrastructure (DB down / wrong
#                           creds / network), NOT a missing install.
#   - db_schema_installed : the DB is reachable AND the Koha installer has run
#                           (the `Version` syspref -- Koha's own "installer
#                           finished" flag -- is present).
# Separating them lets us log the right reason and avoid telling the operator to
# "complete the web installer" when the DB is simply unreachable.

# The instance DB is reachable with the instance credentials. A short
# connect-timeout keeps the wait loop responsive: against a down/unresolvable
# host the mysql client would otherwise block on DNS/TCP for ~30s per attempt.
db_reachable() {
    mysql --connect-timeout=3 \
          --user="koha_${KOHA_INSTANCE}" \
          --password="${DB_PASSWORD}" \
          --host="${DB_SERVER}" \
          "koha_${KOHA_INSTANCE}" \
          -N -B -e "SELECT 1;" > /dev/null 2>&1
}

# The database SERVER answers using the privileged (root) credentials. Used by
# the init role before the instance DB/user exist: a connection failure here is
# "server not ready", which must not be confused with "the instance DB does not
# exist yet" (that distinction is why the create path cannot use the mere
# success/failure of a SELECT as its signal). Short connect-timeout keeps the
# wait loop responsive.
db_server_reachable() {
    mysql --connect-timeout=3 \
          --user="${DB_ROOT_USER}" \
          --password="${DB_ROOT_PASSWORD}" \
          --host="${DB_SERVER}" \
          -N -B -e "SELECT 1;" > /dev/null 2>&1
}

# Block until the database server is reachable with the root credentials, so
# the init role never mistakes "server still starting" for "instance DB absent".
wait_for_db_server() {
    local waited=0
    while ! db_server_reachable; do
        if [ "${waited}" -eq 0 ]; then
            log "Waiting for the database server (${DB_SERVER}) to become reachable..."
        elif [ $((waited % 60)) -eq 0 ]; then
            log "Still waiting for the database server (${DB_SERVER}, ${waited}s elapsed)..."
        fi
        sleep 5
        waited=$((waited + 5))
    done
}

# The Koha web installer has completed: the `Version` syspref is set. Implies
# the schema (incl. systempreferences) exists.
db_schema_installed() {
    local v
    v=$(mysql --connect-timeout=3 \
              --user="koha_${KOHA_INSTANCE}" \
              --password="${DB_PASSWORD}" \
              --host="${DB_SERVER}" \
              "koha_${KOHA_INSTANCE}" \
              -N -B -e \
              "SELECT value FROM systempreferences WHERE variable='Version';" \
              2>/dev/null) || return 1
    [ -n "${v}" ]
}

# Marker for one-shot post-install syspref overrides. Lives on the shared
# instance volume so every role/container sees the same file.
SYSPREFS_APPLIED_MARKER="/var/lib/koha/${KOHA_INSTANCE}-sysprefs-applied"

# Apply environment-driven system preference overrides to the DB. Runs once
# after the web installer completes (gated by a marker so restarts and
# additional roles do not re-clobber later manual changes).
#
# Current overrides:
#   SEARCH_ENGINE -> SearchEngine  (Elasticsearch | Zebra)
#   JobsNotificationMethod -> 'polling' (temporary: Koha ships STOMP as default
#       until bug 42077 is pushed and backported; drop this line once every
#       maintained release defaults to polling in sysprefs.sql)
apply_post_install_sysprefs() {
    [ -f "${SYSPREFS_APPLIED_MARKER}" ] && return 0

    log "Applying post-install system preference overrides for ${KOHA_INSTANCE}"

    local mysql_cmd="mysql --connect-timeout=3 \
        --user=koha_${KOHA_INSTANCE} \
        --password=${DB_PASSWORD} \
        --host=${DB_SERVER} \
        koha_${KOHA_INSTANCE}"

    # SearchEngine: match the configured SEARCH_ENGINE (default: Elasticsearch).
    local engine="${SEARCH_ENGINE:-Elasticsearch}"
    ${mysql_cmd} -e \
        "UPDATE systempreferences SET value='${engine}' WHERE variable='SearchEngine';" \
        && log "SearchEngine set to '${engine}'" \
        || log "WARNING: failed to set SearchEngine; continuing"

    # JobsNotificationMethod: force polling. RabbitMQ is not part of this stack
    # and Koha defaults to STOMP until bug 42077 lands in all maintained
    # releases. Remove this override once sysprefs.sql ships 'polling'.
    ${mysql_cmd} -e \
        "UPDATE systempreferences SET value='polling' WHERE variable='JobsNotificationMethod';" \
        && log "JobsNotificationMethod set to 'polling'" \
        || log "WARNING: failed to set JobsNotificationMethod; continuing"

    touch "${SYSPREFS_APPLIED_MARKER}"
}

# Block until the instance DB is reachable AND the web installer has completed.
# Distinguishes "DB unreachable" (infra) from "not installed yet" (operator must
# run the wizard) in the logs, and only prints each state once (plus a periodic
# heartbeat) so `docker logs` stays readable.
wait_for_db_installed() {
    local waited=0 last_state=""
    while true; do
        local state
        if ! db_reachable; then
            state="db_unreachable"
        elif ! db_schema_installed; then
            state="not_installed"
        else
            break
        fi

        if [ "${state}" != "${last_state}" ]; then
            case "${state}" in
                db_unreachable)
                    log "Database for ${KOHA_INSTANCE} is not reachable yet; waiting before starting role '${ROLE:-?}' (check the db service / credentials if this persists)." ;;
                not_installed)
                    log "Instance ${KOHA_INSTANCE} is reachable but not installed yet (Koha web installer not completed)."
                    log "Waiting before starting role '${ROLE:-?}'. Complete the web installer via the staff interface." ;;
            esac
            last_state="${state}"
        fi

        sleep 10
        waited=$((waited + 10))
        if [ $((waited % 60)) -eq 0 ]; then
            log "Still waiting for ${KOHA_INSTANCE} (${state}, ${waited}s elapsed)..."
        fi
    done
    apply_post_install_sysprefs
    log "Instance ${KOHA_INSTANCE} DB is reachable and installed; continuing startup of role '${ROLE:-?}'."
}

ensure_koha_user() {
    local username="${KOHA_INSTANCE}-koha"
    if ! getent passwd "${username}" > /dev/null; then
        adduser --no-create-home --disabled-password \
            --gecos "Koha instance ${username}" \
            --home "/var/lib/koha/${KOHA_INSTANCE}" \
            --quiet "${username}"
        log "User ${username} created"
    fi
}

# /etc/koha (except sites/) is not shared between containers, so each role that
# needs koha-create/koha-plack must (re)generate koha-sites.conf and the passwd
# entry locally from the environment.
write_koha_local_config() {
    # Export the memcached vars for this envsubst only (they are intentionally
    # not in the global environment -- see the MEMCACHED_* definitions above and
    # issue #35). koha-create then writes them into koha-conf.xml, the single
    # authoritative source, so Koha never reads them from %ENV at runtime.
    USE_MEMCACHED="${USE_MEMCACHED}" MEMCACHED_SERVERS="${MEMCACHED_SERVERS}" \
        envsubst < ./templates/koha-sites.conf > /etc/koha/koha-sites.conf
    echo -n "${KOHA_INSTANCE}:koha_${KOHA_INSTANCE}:${DB_PASSWORD}:koha_${KOHA_INSTANCE}:${DB_SERVER}" \
        > /etc/koha/passwd
}

# Install/remove Koha UI translations to match KOHA_LANGS (space-separated list
# of locale codes, e.g. "es-ES fr-FR"; empty means keep only the always-present
# `en`).
#
# IMPORTANT: koha-translate installs the compiled templates under the *package*
# path (/usr/share/koha/.../opac-tmpl, .../intranet-tmpl), which is NOT on a
# shared volume. The init container therefore cannot install languages "once"
# for everyone -- its /usr/share/koha is thrown away when it exits, so init
# does not run this at all. The UI is rendered by the plack container from its
# own image copy of those paths, so the language install must run *there* for
# the OPAC/staff language selector to show anything.
#
# Best-effort throughout: koha-translate runs under its own `set -e` and `die`s
# on any error, and `-i` even reaches into the instance DB via flush_cache. We
# are under `set -euo pipefail`, so an *unguarded* `$(koha-translate ...)`
# substitution would abort the caller with no clear message. Every call is
# guarded; `en` is always present, so at worst extra localisation is skipped.
manage_languages() {
    # $1 = code; succeeds if $1 is exactly one of the KOHA_LANGS tokens.
    # Match codes exactly: a substring/word match would treat `es` as matching
    # `es-ES` (the hyphen is a word boundary), so use exact token comparison.
    lang_requested() {
        case " ${KOHA_LANGS:-} " in *" $1 "*) return 0 ;; *) return 1 ;; esac
    }

    local installed available
    installed=$(koha-translate -l 2>/dev/null || true)
    available=$(koha-translate -l -a 2>/dev/null || true)

    if [ -z "${available}" ]; then
        log "WARNING: could not read available languages from koha-translate; skipping language management."
        return 0
    fi

    # Remove any installed language that is no longer requested (keep `en`).
    for i in ${installed}; do
        if [ "$i" != "en" ] && ! lang_requested "$i"; then
            log "Removing language $i"
            koha-translate -r "$i" || log "WARNING: failed to remove language '$i'; continuing"
        fi
    done

    # Install any requested language that is valid and not already present.
    for i in ${KOHA_LANGS:-}; do
        if echo "${installed}" | grep -Fxq "$i"; then
            continue
        fi
        if ! echo "${available}" | grep -Fxq "$i"; then
            log "WARNING: language '$i' is not a valid Koha language code (expected e.g. es-ES); skipping. Available: $(echo ${available} | tr '\n' ' ')"
            continue
        fi
        log "Installing language $i"
        koha-translate -i "$i" || log "WARNING: failed to install language '$i'; continuing"
    done
}

# Shared startup for instance-backed roles: wait for the instance to exist and
# for init to have completed bootstrap, ensure the instance user is present, and
# (re)create the per-instance directory tree. koha-create-dirs is idempotent
# and, importantly, recreates the /var/lock and /var/run trees, which live on
# tmpfs (/run) and so do not survive from the init container into the runtime ones.
prepare_runtime() {
    wait_for_instance
    wait_for_bootstrap
    ensure_koha_user
    koha-create-dirs "${KOHA_INSTANCE}" || true
}

# ---------------------------------------------------------------------------
# init role: one-time instance bootstrap. Idempotent. Writes the
# bootstrap-complete marker only after all essential steps have succeeded.
# ---------------------------------------------------------------------------
role_init() {
    log "Initialising koha instance ${KOHA_INSTANCE}"

    # Clear any stale marker from a previous (possibly failed) attempt, so the
    # marker only ever reflects THIS run's success. set -e aborts the role on a
    # genuine failure before we reach the touch at the end.
    rm -f "${BOOTSTRAP_COMPLETE}"

    [ -d "${KOHA_LIB_SHARE}" ] && [ ! "$(ls -A "${KOHA_LIB_SHARE}")" ] \
        && cp -r /usr/share/koha/lib/* "${KOHA_LIB_SHARE}"

    write_koha_local_config

    # The instance user is needed by koha-create-dirs (both branches below).
    # On a fresh create koha-create produces it; on a re-run the init
    # container is ephemeral and the user only exists in /etc/passwd on the
    # host, so ensure it here.
    ensure_koha_user

    # Do not run any SQL until the database server actually answers. Without
    # this, a not-yet-ready server makes the "does the instance DB exist?"
    # probe below fail and we would wrongly try to create it.
    wait_for_db_server

    # Create the database/user if needed
    if ! is_instance "${KOHA_INSTANCE}" || [ ! -f "${KOHA_CONF}" ]; then
        log "Creating instance ${KOHA_INSTANCE}"
        if ! mysql --user="${DB_ROOT_USER}" --password="${DB_ROOT_PASSWORD}" --host="${DB_SERVER}" "koha_${KOHA_INSTANCE}" -e "select 1" > /dev/null 2>&1; then
            log "Creating database koha_${KOHA_INSTANCE}"
            mysql --user="${DB_ROOT_USER}" --password="${DB_ROOT_PASSWORD}" --host="${DB_SERVER}" \
                -e "CREATE DATABASE \`koha_${KOHA_INSTANCE}\`;" \
                || die "Failed to create database koha_${KOHA_INSTANCE}"
        fi

        if ! mysql --user="koha_${KOHA_INSTANCE}" --password="${DB_PASSWORD}" --host="${DB_SERVER}" "koha_${KOHA_INSTANCE}" -e "select 1" > /dev/null 2>&1; then
            log "Creating user koha_${KOHA_INSTANCE}"
            mysql --user="${DB_ROOT_USER}" --password="${DB_ROOT_PASSWORD}" --host="${DB_SERVER}" mysql <<EOF || die "Failed to create user koha_${KOHA_INSTANCE}"
CREATE USER \`koha_${KOHA_INSTANCE}\`@'%' IDENTIFIED BY '${DB_PASSWORD}';
GRANT ALL PRIVILEGES ON \`koha_${KOHA_INSTANCE}\`.* TO \`koha_${KOHA_INSTANCE}\`@'%';
FLUSH PRIVILEGES;
EOF
        fi
    fi

    if ! is_instance "${KOHA_INSTANCE}" || [ ! -f "${KOHA_CONF}" ]; then
        log "Executing koha-create for instance ${KOHA_INSTANCE}"
        # Point the generated koha-conf.xml at the configured Elasticsearch
        # server (defaults to the bundled `es` service; override with
        # ELASTICSEARCH_SERVER for an external cluster).
        #
        # Pass TIMEZONE explicitly (--timezone) only when set, so koha-create
        # writes it into koha-conf.xml. Empty = keep Koha's default ("local").
        tz_opt=""
        if [ -n "${TIMEZONE}" ]; then
            log "Setting instance timezone to ${TIMEZONE}"
            tz_opt="--timezone ${TIMEZONE}"
        fi
        # shellcheck disable=SC2086  # tz_opt is an intentional word-split arg pair
        koha-create --use-db --elasticsearch-server "${ELASTICSEARCH_SERVER}" ${tz_opt} "${KOHA_INSTANCE}" \
            || die "koha-create failed for instance ${KOHA_INSTANCE}"
        [ -f "${KOHA_CONF}" ] \
            || die "koha-create did not produce ${KOHA_CONF}"
    else
        log "Ensuring directory structure"
        koha-create-dirs "${KOHA_INSTANCE}" || die "koha-create-dirs failed for ${KOHA_INSTANCE}"
    fi

    # koha-create writes the Apache vhost (/etc/apache2/sites-available) and the
    # per-instance log dir (/var/log/koha). Those paths are on shared volumes, so
    # enabling Plack and the site here makes them available to the apache role.
    # Keeping generation in koha-create means the vhost stays sourced from Koha's
    # own apache-site.conf.in, with no copy maintained in koha-docker.
    # koha-plack --enable returns 1 when Plack is already enabled on both OPAC
    # and Intranet, which is the expected state on a re-run. Tolerate it.
    koha-plack --enable "${KOHA_INSTANCE}" || true
    a2enmod proxy proxy_http > /dev/null 2>&1 || true
    a2ensite "${KOHA_INSTANCE}" > /dev/null 2>&1 || a2ensite "${KOHA_INSTANCE}.conf" > /dev/null 2>&1 || true
    a2dissite 000-default > /dev/null 2>&1 || true

    # Ensure the per-instance directory tree (cache, logs, ...) exists on the
    # shared volumes with correct ownership. koha-create-dirs is idempotent and
    # keeps this sourced from Koha's own tooling.
    koha-create-dirs "${KOHA_INSTANCE}" || die "koha-create-dirs failed for ${KOHA_INSTANCE}"

    # NB: translations are intentionally NOT installed here. koha-translate
    # writes compiled templates under the package path (/usr/share/koha/...),
    # which is not on a shared volume, so anything init installs is thrown away
    # when it exits. Languages are installed by the role that actually renders
    # the UI from those templates -- see role_plack / manage_languages().

    # Make sure no init.d/packaged daemons are lingering (we run them ourselves)
    koha-indexer --stop "${KOHA_INSTANCE}" 2>/dev/null || true
    koha-zebra --stop "${KOHA_INSTANCE}" 2>/dev/null || true

    # All essential steps above succeeded (set -e would have aborted the role
    # otherwise), so record bootstrap completion for the runtime roles to gate on.
    touch "${BOOTSTRAP_COMPLETE}"
    log "Instance ${KOHA_INSTANCE} initialised."
}

# ---------------------------------------------------------------------------
# Runtime roles: each ends in `exec` (one foreground process = PID 1)
# ---------------------------------------------------------------------------
role_plack() {
    prepare_runtime
    # The OPAC/staff UI is rendered here, from this container's own copy of the
    # package template tree (/usr/share/koha/.../*-tmpl), which is not shared
    # with the init container. Install the requested languages locally so the
    # language selector actually offers them. Best-effort (see manage_languages).
    manage_languages
    log "Starting Plack (starman) for ${KOHA_INSTANCE}"
    exec /usr/bin/starman -M FindBin \
        --max-requests "${PLACK_MAX_REQUESTS}" \
        --workers "${PLACK_WORKERS}" \
        -E deployment \
        --user="${KOHA_INSTANCE}-koha" --group="${KOHA_INSTANCE}-koha" \
        --listen 0.0.0.0:5000 \
        --access-log /dev/stdout --error-log /dev/stdout \
        "/etc/koha/plack.psgi"
}

role_zebra() {
    prepare_runtime
    wait_for_db_installed
    log "Starting Zebra server for ${KOHA_INSTANCE} (as ${KOHA_INSTANCE}-koha)"
    exec koha-shell "${KOHA_INSTANCE}" -c \
        "/usr/bin/zebrasrv -v 1 -f ${KOHA_CONF}"
}

role_zebra_indexer() {
    prepare_runtime
    wait_for_db_installed
    log "Starting Zebra indexer for ${KOHA_INSTANCE} (as ${KOHA_INSTANCE}-koha)"
    exec koha-shell "${KOHA_INSTANCE}" -c \
        "/usr/bin/perl /usr/share/koha/bin/migration_tools/rebuild_zebra.pl -daemon -sleep 5"
}

role_worker() {
    prepare_runtime
    wait_for_db_installed
    log "Starting background jobs worker (queue=${WORKER_QUEUE}, max-processes=${WORKER_MAX_PROCESSES})"
    exec koha-shell "${KOHA_INSTANCE}" -c \
        "/usr/share/koha/bin/workers/background_jobs_worker.pl --queue ${WORKER_QUEUE} --max-processes ${WORKER_MAX_PROCESSES}"
}

role_es_indexer() {
    prepare_runtime
    wait_for_db_installed
    log "Starting Elasticsearch indexer daemon for ${KOHA_INSTANCE}"
    exec koha-shell "${KOHA_INSTANCE}" -c \
        "/usr/share/koha/bin/workers/es_indexer_daemon.pl"
}

role_apache() {
    prepare_runtime
    log "Starting Apache2 for ${KOHA_INSTANCE}"
    # The instance vhost is generated by koha-create and enabled by the `init`
    # role; both /etc/apache2/sites-{available,enabled} and /var/log/koha are on
    # shared volumes, so nothing to generate here -- just run Apache. This keeps
    # the vhost sourced from Koha's own apache-site.conf.in (patched upstream in
    # koha-create), with no copy maintained in koha-docker.
    a2enmod proxy proxy_http > /dev/null 2>&1 || true
    # /etc/apache2/envvars references unset vars; don't let `set -u` abort.
    set +u
    # shellcheck disable=SC1091
    source /etc/apache2/envvars
    set -u
    exec apachectl -D FOREGROUND -k start
}

role_cron() {
    log "Starting cron"
    exec /usr/sbin/cron -f -L 5
}

role_sip() {
    prepare_runtime
    wait_for_db_installed
    generate_sip_config
    log "Starting SIP2 server for ${KOHA_INSTANCE}"
    exec koha-shell "${KOHA_INSTANCE}" -c \
        "/usr/bin/perl /usr/share/koha/lib/C4/SIP/SIPServer.pm /etc/koha/sites/${KOHA_INSTANCE}/SIPconfig.xml"
}

role_z3950() {
    prepare_runtime
    wait_for_db_installed
    koha-z3950-responder --enable "${KOHA_INSTANCE}" || true
    log "Starting Z39.50 responder for ${KOHA_INSTANCE} (as ${KOHA_INSTANCE}-koha)"
    exec koha-shell "${KOHA_INSTANCE}" -c \
        "perl /usr/share/koha/bin/z3950_responder.pl"
}

# ---------------------------------------------------------------------------
# SIP config generation (from env), reused by the sip role.
# ---------------------------------------------------------------------------
generate_sip_config() {
    log "Generating SIP configuration"
    SIP_CONF_ACCOUNTS=''
    for ac in ${SIP_ACCOUNTS:-}; do
        SIP_PWD="SIP_${ac}_PWD"; SIP_DLTR="SIP_${ac}_DLTR"
        SIP_ERR="SIP_${ac}_ERR"; SIP_LIB="SIP_${ac}_LIB"
        SIP_CONF_ACCOUNTS=$(cat <<EOF
        ${SIP_CONF_ACCOUNTS}
        <login  id="${ac}" password="${!SIP_PWD:-}"
                delimiter="${!SIP_DLTR:-|}" error-detect="${!SIP_ERR:-enabled}"
                institution="${!SIP_LIB:-}"
        />
EOF
)
    done
    export SIP_CONF_ACCOUNTS

    SIP_CONF_LIBS=''
    for lib in ${SIP_LIBS:-}; do
        SIP_IMPL="SIP_${lib}_IMPL"; SIP_PARAMS="SIP_${lib}_PARAMS"
        SIP_CI="SIP_${lib}_CI"; SIP_RNW="SIP_${lib}_RNW"; SIP_CO="SIP_${lib}_CO"
        SIP_SU="SIP_${lib}_SU"; SIP_OL="SIP_${lib}_OL"; SIP_TO="SIP_${lib}_TO"
        SIP_RET="SIP_${lib}_RET"
        SIP_CONF_LIBS=$(cat <<EOF
        ${SIP_CONF_LIBS}
        <institution id="${lib}" implementation="${!SIP_IMPL:-ILS}" parms="${!SIP_PARAMS:-}">
         <policy checkin="${!SIP_CI:-true}" renewal="${!SIP_RNW:-true}" checkout="${!SIP_CO:-true}"
                 status_update="${!SIP_SU:-false}" offline="${!SIP_OL:-false}"
                 timeout="${!SIP_TO:-100}"
                 retries="${!SIP_RET:-5}" />
        </institution>
EOF
)
    done
    export SIP_CONF_LIBS

    envsubst < ./templates/SIPconfig.xml > "/etc/koha/sites/${KOHA_INSTANCE}/SIPconfig.xml"
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
ROLE="$(resolve_role)"

print_banner "${ROLE:-none}"

case "${ROLE}" in
    init)          role_init ;;
    plack|backend) role_plack ;;
    zebra)         role_zebra ;;
    zebra-indexer) role_zebra_indexer ;;
    worker)        role_worker ;;
    es-indexer)    role_es_indexer ;;
    apache|apache2)role_apache ;;
    cron)          role_cron ;;
    sip)           role_sip ;;
    z3950)         role_z3950 ;;
    "")
        logerr "No role selected. Set KOHA_SERVICE (init|plack|zebra|zebra-indexer|worker|es-indexer|apache|cron|sip|z3950) or a legacy USE_* flag."
        exit 1
        ;;
    *)
        logerr "Unknown KOHA_SERVICE role: ${ROLE}"
        exit 1
        ;;
esac
