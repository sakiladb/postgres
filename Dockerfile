# check=skip=SecretsUsedInArgOrEnv
# ^ The *_PASSWORD values below are the public, documented Sakila fixture
#   credential (p_ssW0rd) — these are throwaway test-fixture images with a
#   fixed, published password, not a secret. This lint rule is skipped.

# PostgreSQL major version to build. The CI release workflow overrides this per
# release, deriving it from the git tag (e.g. v14.0.1 -> 14). The default is the
# newest version, for convenient local `docker build`.
ARG PG_VERSION=18

FROM postgres:${PG_VERSION}-alpine AS dumper

COPY ./0-postgres-sakila-setup.sql /docker-entrypoint-initdb.d/step_0.sql
COPY ./1-postgres-sakila-schema.sql /docker-entrypoint-initdb.d/step_1.sql
COPY ./2-postgres-sakila-insert-data.sql /docker-entrypoint-initdb.d/step_2.sql
COPY ./3-postgres-sakila-user.sql /docker-entrypoint-initdb.d/step_3.sql

# From: https://cadu.dev/creating-a-docker-image-with-database-preloaded/
RUN ["sed", "-i", "s/exec \"$@\"/echo \"skipping...\"/", "/usr/local/bin/docker-entrypoint.sh"]

ENV POSTGRES_PASSWORD="p_ssW0rd"
ENV POSTGRES_DB="sakila"
ENV POSTGRES_USER=sakila
ENV PGDATA=/data

RUN ["/usr/local/bin/docker-entrypoint.sh", "postgres"]

# Fail the build unless the baked data dir holds the Sakila this image promises:
# exactly 16 tables + 7 views, with data in them. This restarts Postgres on the
# finished $PGDATA (as the postgres OS user, unix socket only, so the platforms
# of a multi-platform build can't reach each other's server) and queries it as
# the sakila user. `set -eu` and ON_ERROR_STOP make any failing command fail
# the build; nothing here may be followed by `|| true`.
USER postgres
RUN set -eu; \
    pg_ctl -D "$PGDATA" -o "-c listen_addresses=''" -w start; \
    q() { psql -v ON_ERROR_STOP=1 --no-psqlrc -U sakila -d sakila -At -F, -c "$1"; }; \
    objects="$(q "SELECT count(CASE WHEN table_type = 'BASE TABLE' THEN 1 END), count(CASE WHEN table_type = 'VIEW' THEN 1 END) FROM information_schema.tables WHERE table_schema = 'public'")"; \
    rows="$(q "SELECT (SELECT count(*) FROM public.actor), (SELECT count(*) FROM public.film_text)")"; \
    echo "sakila tables,views: ${objects} (expected 16,7); actor,film_text rows: ${rows} (expected 200,1000)"; \
    [ "${objects}" = "16,7" ] || { echo "unexpected sakila object count" >&2; exit 1; }; \
    [ "${rows}" = "200,1000" ] || { echo "unexpected sakila row counts" >&2; exit 1; }; \
    pg_ctl -D "$PGDATA" -m fast -w stop

# final build stage
FROM postgres:${PG_VERSION}-alpine

COPY --from=dumper /data $PGDATA

# Report readiness once Postgres is accepting connections, so consumers can wait
# on `healthy` (docker inspect / compose `service_healthy`) instead of grepping
# logs. pg_isready can exit 2 or 3, which Docker reserves, so normalize any
# failure to exit 1. The sakila user/db are hardcoded (the final stage doesn't
# carry the build-stage POSTGRES_* env vars).
HEALTHCHECK --interval=10s --timeout=5s --start-period=10s --retries=3 \
  CMD pg_isready -U sakila -d sakila || exit 1
