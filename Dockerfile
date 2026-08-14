# Kestra on Railway
#
# The published kestra/kestra image already carries every plugin, so this image
# only adds what Railway needs: an entrypoint that renders the server config from
# the platform's own variables. See entrypoint.sh for why a config *file* is
# required rather than plain environment variables.
#
# Override the version by setting KESTRA_VERSION on the service (Railway passes
# service variables to the build as build args). Every Kestra service in a
# deployment must run the same version, so set it on all of them or on none.
ARG KESTRA_VERSION=v1.3.33
FROM kestra/kestra:${KESTRA_VERSION}

USER root

# openssl derives the AES encryption key from the shared secret seed.
RUN apt-get update \
    && apt-get install -y --no-install-recommends openssl \
    && rm -rf /var/lib/apt/lists/*

COPY entrypoint.sh /app/railway-entrypoint.sh

RUN chmod 0755 /app/railway-entrypoint.sh \
    && mkdir -p /app/confs /app/storage \
    && chown -R kestra:kestra /app/confs /app/storage

USER kestra

# Kestra reads its configuration from the files named here, later files winning.
# The entrypoint writes railway.yml on every boot, and user.yml only when the
# operator supplied KESTRA_CONFIGURATION.
ENV MICRONAUT_CONFIG_FILES=/app/confs/railway.yml

ENTRYPOINT ["/app/railway-entrypoint.sh"]
