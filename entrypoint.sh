#!/usr/bin/env bash
#
# Renders /app/confs/railway.yml from Railway's variables, then starts one Kestra
# server component.
#
# Kestra needs a configuration *file* rather than plain environment variables for
# three reasons, each of which is on its own enough:
#
#   1. kestra.plugins.defaults is a YAML list. Environment variables cannot carry
#      one, and without it every script task defaults to the Docker task runner,
#      which has no Docker socket to talk to on Railway.
#   2. The JDBC URL has to be derived from Railway's libpq-style DATABASE_URL,
#      and the username and password have to be split back out of it.
#   3. kestra.encryption.secret-key must be a base64-encoded AES key. A random
#      string is not one, so it is derived here instead of asked for.
#
# Everything below has a working default except the three values a deployer must
# choose: the database, the admin username and the admin password.

set -euo pipefail

log() { printf 'railway-entrypoint: %s\n' "$*" >&2; }
die() { log "FATAL: $*"; exit 1; }

CONF_DIR=/app/confs
CONF_FILE="${CONF_DIR}/railway.yml"
USER_CONF_FILE="${CONF_DIR}/user.yml"
mkdir -p "${CONF_DIR}"

# Quote an arbitrary value as a YAML single-quoted scalar. Single quotes are the
# only style with no escape sequences at all, so a password containing
# backslashes, colons or braces survives verbatim; an embedded ' is doubled.
yq_str() {
    local q="'"
    printf "%s%s%s" "$q" "${1//$q/$q$q}" "$q"
}

# Percent-decoding, for credentials taken out of a URL. Left alone when there is
# nothing encoded, so a password holding a backslash is not mangled by %b.
urldecode() {
    case "$1" in
        *%*) printf '%b' "${1//%/\\x}" ;;
        *)   printf '%s' "$1" ;;
    esac
}

# ---------------------------------------------------------------- component --
# Which server component this container runs. Kept as a variable rather than a
# Railway start command because a start command replaces the image ENTRYPOINT,
# which would skip this script entirely.
COMPONENT="${KESTRA_COMPONENT:-standalone}"
case "${COMPONENT}" in
    standalone|webserver|executor|scheduler|worker|indexer) ;;
    *) die "KESTRA_COMPONENT=${COMPONENT} is not a Kestra server component" ;;
esac

# ----------------------------------------------------------------- database --
DB_URL="${KESTRA_JDBC_URL:-}"
DB_USER="${KESTRA_DB_USERNAME:-}"
DB_PASS="${KESTRA_DB_PASSWORD:-}"

if [[ -z "${DB_URL}" ]]; then
    [[ -n "${DATABASE_URL:-}" ]] || die "set DATABASE_URL to \${{Postgres.DATABASE_URL}} (or set KESTRA_JDBC_URL, KESTRA_DB_USERNAME and KESTRA_DB_PASSWORD yourself)"

    rest="${DATABASE_URL#*://}"
    # Split on the LAST '@' so an unencoded '@' inside the password still works.
    creds="${rest%@*}"
    hostpath="${rest##*@}"
    [[ "${creds}" != "${rest}" ]] || die "DATABASE_URL carries no credentials"

    [[ -n "${DB_USER}" ]] || DB_USER="$(urldecode "${creds%%:*}")"
    [[ -n "${DB_PASS}" ]] || DB_PASS="$(urldecode "${creds#*:}")"

    hostport="${hostpath%%/*}"
    dbname="${hostpath#*/}"
    dbname="${dbname%%\?*}"
    [[ -n "${dbname}" && "${dbname}" != "${hostpath}" ]] || die "DATABASE_URL names no database"

    DB_URL="jdbc:postgresql://${hostport}/${dbname}"
fi

[[ -n "${DB_USER}" ]] || die "no database username; set KESTRA_DB_USERNAME"
[[ -n "${DB_PASS}" ]] || die "no database password; set KESTRA_DB_PASSWORD"

# Kestra's own guidance is ~40 connections for a split-component deployment, so
# the HikariCP default of 10 per component is already the right size. It stays a
# variable because a bigger worker fleet has to be traded against the database's
# max_connections.
DB_POOL_MAX="${KESTRA_DB_POOL_SIZE:-10}"

# --------------------------------------------------------------- encryption --
# kestra.encryption.secret-key protects SECRET inputs and outputs at rest, and it
# must be identical on every component. Deriving it from a shared seed means the
# template can hand out one ordinary random string and every container computes
# the same valid AES-256 key from it.
ENCRYPTION_KEY="${KESTRA_ENCRYPTION_KEY:-}"
if [[ -z "${ENCRYPTION_KEY}" ]]; then
    [[ -n "${KESTRA_SECRET_SEED:-}" ]] || die "set KESTRA_SECRET_SEED (any random string, the same on every Kestra service) or supply a base64 AES key as KESTRA_ENCRYPTION_KEY"
    ENCRYPTION_KEY="$(printf '%s' "${KESTRA_SECRET_SEED}" | openssl dgst -sha256 -binary | openssl base64 -A)"
fi

# ------------------------------------------------------------------- admin ---
# Open-source Kestra always requires basic auth. When no credentials are
# configured it boots into a publicly reachable setup page instead, so refusing
# to start is the safer failure.
ADMIN_USER="${KESTRA_BASIC_AUTH_USERNAME:-}"
ADMIN_PASS="${KESTRA_BASIC_AUTH_PASSWORD:-}"
[[ -n "${ADMIN_USER}" ]] || die "set KESTRA_BASIC_AUTH_USERNAME to the admin email address"
[[ -n "${ADMIN_PASS}" ]] || die "set KESTRA_BASIC_AUTH_PASSWORD (8+ characters, with an uppercase letter and a digit)"

# ------------------------------------------------------------ instance URL ---
# Used for the links Kestra puts in notifications. RAILWAY_PUBLIC_DOMAIN only
# exists on the service that owns the domain, hence the explicit override.
SITE_URL="${KESTRA_URL:-}"
# On a template's very first boot the domain may not exist yet, so a
# `https://${{RAILWAY_PUBLIC_DOMAIN}}/` reference resolves to a bare scheme.
# Treat that as unset rather than writing a hostless URL into the config.
case "${SITE_URL}" in
    http://|https://|http:///|https:///) SITE_URL="" ;;
esac
if [[ -z "${SITE_URL}" && -n "${RAILWAY_PUBLIC_DOMAIN:-}" ]]; then
    SITE_URL="https://${RAILWAY_PUBLIC_DOMAIN}/"
fi

# ---------------------------------------------------------------- storage ----
# Kestra's internal storage holds task outputs and namespace files. Every
# component reads and writes it, and a Railway volume can only ever be attached
# to one service, so a split deployment needs object storage. A single
# standalone container can fall back to a volume.
STORAGE_BUCKET="${KESTRA_STORAGE_BUCKET:-}"

# ------------------------------------------------------------ task runner ----
# Script tasks default to the Docker task runner, which needs a Docker socket
# that Railway does not provide. The Process runner executes them inside the
# worker container instead — the image ships bash, Python and Node.
#   process : run script tasks in the worker container (default here)
#   none    : leave Kestra's own defaults alone
DEFAULT_RUNNER="${KESTRA_DEFAULT_TASK_RUNNER:-process}"

# ------------------------------------------------------- write the config ----
{
    echo "# Generated by railway-entrypoint.sh on every boot. Do not edit."
    echo "micronaut:"
    echo "  server:"
    echo "    port: ${KESTRA_HTTP_PORT:-8080}"
    echo "endpoints:"
    echo "  all:"
    echo "    port: ${KESTRA_MANAGEMENT_PORT:-8081}"
    echo "datasources:"
    echo "  postgres:"
    echo "    url: $(yq_str "${DB_URL}")"
    echo "    driver-class-name: org.postgresql.Driver"
    echo "    username: $(yq_str "${DB_USER}")"
    echo "    password: $(yq_str "${DB_PASS}")"
    echo "    maximum-pool-size: ${DB_POOL_MAX}"
    echo "kestra:"
    echo "  repository:"
    echo "    type: postgres"
    echo "  queue:"
    echo "    type: postgres"
    echo "  encryption:"
    echo "    secret-key: $(yq_str "${ENCRYPTION_KEY}")"
    echo "  server:"
    echo "    basic-auth:"
    echo "      username: $(yq_str "${ADMIN_USER}")"
    echo "      password: $(yq_str "${ADMIN_PASS}")"
    echo "  tasks:"
    echo "    tmp-dir:"
    echo "      path: ${KESTRA_TMP_DIR:-/tmp/kestra-wd/tmp}"

    if [[ -n "${SITE_URL}" ]]; then
        echo "  url: $(yq_str "${SITE_URL}")"
    fi

    echo "  storage:"
    if [[ -n "${STORAGE_BUCKET}" ]]; then
        echo "    type: s3"
        echo "    s3:"
        echo "      bucket: $(yq_str "${STORAGE_BUCKET}")"
        if [[ -n "${KESTRA_STORAGE_ENDPOINT:-}" ]]; then
            echo "      endpoint: $(yq_str "${KESTRA_STORAGE_ENDPOINT}")"
        fi
        echo "      region: $(yq_str "${KESTRA_STORAGE_REGION:-auto}")"
        if [[ -n "${KESTRA_STORAGE_ACCESS_KEY:-}" ]]; then
            echo "      access-key: $(yq_str "${KESTRA_STORAGE_ACCESS_KEY}")"
        fi
        if [[ -n "${KESTRA_STORAGE_SECRET_KEY:-}" ]]; then
            echo "      secret-key: $(yq_str "${KESTRA_STORAGE_SECRET_KEY}")"
        fi
        echo "      force-path-style: ${KESTRA_STORAGE_PATH_STYLE:-true}"
    else
        echo "    type: local"
        echo "    local:"
        echo "      base-path: ${KESTRA_STORAGE_LOCAL_PATH:-/app/storage}"
    fi

    if [[ "${DEFAULT_RUNNER}" == "process" ]]; then
        echo "  plugins:"
        echo "    defaults:"
        for group in shell python node; do
            echo "      - type: io.kestra.plugin.scripts.${group}"
            echo "        values:"
            echo "          taskRunner:"
            echo "            type: io.kestra.plugin.core.runner.Process"
        done
    fi
} > "${CONF_FILE}"

CONFIG_FILES="${CONF_FILE}"

# KESTRA_CONFIGURATION is upstream's own escape hatch for extra YAML. Kestra's
# launcher would write it over the top of our file and repoint
# MICRONAUT_CONFIG_FILES at it, so take it over here and append it instead —
# later files win, so an operator can still override anything above.
if [[ -n "${KESTRA_CONFIGURATION:-}" ]]; then
    printf '%s\n' "${KESTRA_CONFIGURATION}" > "${USER_CONF_FILE}"
    CONFIG_FILES="${CONFIG_FILES},${USER_CONF_FILE}"
    unset KESTRA_CONFIGURATION
    log "appended KESTRA_CONFIGURATION as ${USER_CONF_FILE}"
fi

export MICRONAUT_CONFIG_FILES="${CONFIG_FILES}"

log "component=${COMPONENT} database=${DB_URL} storage=${STORAGE_BUCKET:-local} runner=${DEFAULT_RUNNER}"
log "config=${MICRONAUT_CONFIG_FILES}"

# ------------------------------------------------------------------ start ----
set -- server "${COMPONENT}"

if [[ -n "${KESTRA_WORKER_THREADS:-}" ]]; then
    case "${COMPONENT}" in
        worker)     set -- "$@" "--thread=${KESTRA_WORKER_THREADS}" ;;
        standalone) set -- "$@" "--worker-thread=${KESTRA_WORKER_THREADS}" ;;
    esac
fi

exec /app/kestra "$@"
