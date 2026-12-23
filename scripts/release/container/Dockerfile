# syntax=docker/dockerfile:1
# Production runtime image for pgrust, packaged from a prebuilt release tarball.
#
# This Dockerfile is intentionally not built against the repository root. The
# validated packager (scripts/release/build_container_image.sh) verifies the
# release tarball and assembles a minimal build context:
#   bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump}
#   bin/share/...
#   docs/{README.md,LICENSE,NOTICE,ACKNOWLEDGEMENTS.md,CHANGELOG.md,
#         BUILD_INFO.json,SHA256SUMS}
#   entrypoint.sh   (copied from docker/entrypoint.sh)
#
# Runtime base: official PostgreSQL 18 image, digest-pinned. It supplies the
# Debian runtime libraries plus PostgreSQL 18 client tools (pg_dump,
# pg_restore, pg_basebackup, pg_isready, ...) that pgrust does not ship. The
# stock server-side binaries and the stock tools shadowed by pgrust's six
# binaries are removed below. The runtime is non-root (USER postgres).

ARG POSTGRES_BASE=postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579
FROM ${POSTGRES_BASE}

ARG SOURCE_DATE_EPOCH=0
ARG PGRUST_VERSION=0.0.0
ARG PGRUST_COMMIT=unknown
ARG PGRUST_BUILD_ID=unknown
ARG PGRUST_CREATED=1970-01-01T00:00:00Z
ARG PGRUST_PLATFORM=unknown
ARG PGRUST_ARCH=unknown
ARG PGRUST_BASE_DIGEST=sha256:unknown
ARG PGRUST_ARTIFACT_SHA256=unknown

LABEL org.opencontainers.image.title="pgrust" \
      org.opencontainers.image.description="pgrust PostgreSQL 18-compatible server packaged from a release tarball" \
      org.opencontainers.image.version="${PGRUST_VERSION}" \
      org.opencontainers.image.revision="${PGRUST_COMMIT}" \
      org.opencontainers.image.created="${PGRUST_CREATED}" \
      org.opencontainers.image.licenses="AGPL-3.0-or-later" \
      org.opencontainers.image.base.name="postgres:18" \
      dev.pgrust.build.id="${PGRUST_BUILD_ID}" \
      dev.pgrust.build.platform="${PGRUST_PLATFORM}" \
      dev.pgrust.build.arch="${PGRUST_ARCH}" \
      dev.pgrust.build.cargo-profile="dist" \
      dev.pgrust.build.features="main_main/full" \
      dev.pgrust.build.source-artifact-sha256="${PGRUST_ARTIFACT_SHA256}" \
      dev.pgrust.build.source-date-epoch="${SOURCE_DATE_EPOCH}" \
      dev.pgrust.runtime.base-digest="${PGRUST_BASE_DIGEST}"

# Copy the pgrust binaries, staged share tree, docs/license/source metadata and
# pgrust-compatible entrypoint/wrapper from the validated build context.
COPY bin/ /usr/local/bin/
COPY docs/ /usr/share/doc/pgrust/
COPY entrypoint.sh /usr/local/bin/docker-entrypoint.pgrust.sh
COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh

# Remove stock PostgreSQL binaries that would shadow or confuse pgrust, while
# keeping client-only tools (pg_dump, pg_restore, pg_basebackup, pg_isready,
# pgbench, ...). Then assert the packaged binaries and share tree are usable.
RUN set -eu; \
    for bin in \
        postgres \
        initdb \
        psql \
        pg_archivecleanup \
        pg_checksums \
        pg_controldata \
        pg_createsubscriber \
        pg_ctl \
        pg_resetwal \
        pg_rewind \
        pg_test_fsync \
        pg_test_timing \
        pg_upgrade \
        pg_waldump \
        pg_walsummary; \
    do \
        rm -f "/usr/lib/postgresql/18/bin/${bin}" "/usr/bin/${bin}"; \
    done; \
    chmod 0755 \
        /usr/local/bin/postgres \
        /usr/local/bin/initdb \
        /usr/local/bin/psql \
        /usr/local/bin/pg_controldata \
        /usr/local/bin/pg_checksums \
        /usr/local/bin/pg_waldump \
        /usr/local/bin/docker-entrypoint.pgrust.sh \
        /usr/local/bin/docker-entrypoint.sh; \
    ln -sfn /usr/local/bin/postgres /usr/local/bin/pgrust-postgres; \
    test -f /usr/local/bin/docker-entrypoint.pgrust.sh; \
    test -f /usr/local/bin/share/postgres.bki; \
    test -d /usr/local/bin/share/timezone; \
    test -d /usr/local/bin/share/extension; \
    /usr/local/bin/postgres --version; \
    /usr/local/bin/initdb --version; \
    /usr/local/bin/psql --version; \
    /usr/local/bin/pg_controldata --version; \
    /usr/local/bin/pg_checksums --version; \
    /usr/local/bin/pg_waldump --version

ENV PGRUST_PGSHAREDIR=/usr/local/bin/share \
    PGRUST_BIN=/usr/local/bin/pgrust-postgres \
    RUST_MIN_STACK=33554432

# Runtime is rootless/non-root by default (official postgres user, uid 999).
# Inherited PostgreSQL 18 base contract: PGDATA=/var/lib/postgresql/18/docker
# and VOLUME /var/lib/postgresql (mount /var/lib/postgresql, not the pre-PG18
# /var/lib/postgresql/data path).
USER postgres
EXPOSE 5432
STOPSIGNAL SIGINT
VOLUME /var/lib/postgresql
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
    CMD pg_isready -h /var/run/postgresql -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}" || exit 1
ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["postgres"]
