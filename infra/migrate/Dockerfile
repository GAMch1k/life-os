# The migrations of every service, at /migrations/<service> (the
# Dashboard's auth_db at /migrations/auth), and
# golang-migrate to apply them: compose.yaml's <service>-migrate runs this
# image with -path /migrations/<service> (P20-02: no checkout needed). The
# migrate binary is built from source with only the PostgreSQL driver and the
# file source; the upstream image carries every driver and their
# vulnerabilities. go install checks the module against the Go checksum
# database. Update MIGRATE_VERSION deliberately, as a ticket.
# Built from the repository root (the services' migrations).
FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build
ARG MIGRATE_VERSION=v4.20.1
RUN CGO_ENABLED=0 GOBIN=/out go install -trimpath -ldflags="-s -w -X main.Version=${MIGRATE_VERSION}" -tags "postgres file" \
      "github.com/golang-migrate/migrate/v4/cmd/migrate@${MIGRATE_VERSION}"
# Every service with migrations, each into a directory of its own name; a new
# service's are picked up without a change here.
COPY services /src/services
# And the Dashboard's accounts database, auth_db, as "auth".
COPY apps/dashboard/db/migrations /src/auth-migrations
RUN mkdir /out/migrations \
    && for migrations in /src/services/*/db/migrations; do \
         service=${migrations#/src/services/}; service=${service%%/*}; \
         cp -R "$migrations" "/out/migrations/$service"; \
       done \
    && cp -R /src/auth-migrations /out/migrations/auth \
    && chmod -R a+rX,go-w /out/migrations

FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
# The image's source and license; on ghcr.io this links its package to the
# repository (docs/operations/releases.md).
LABEL org.opencontainers.image.source="https://github.com/GAMch1k/life-os" \
      org.opencontainers.image.licenses="AGPL-3.0-only"
# The base image is pinned by digest and moves only when Dependabot bumps it;
# Alpine's security fixes land in between, and the release's Trivy gate fails
# on a HIGH or CRITICAL vulnerability that has a fix: the build upgrades the
# packages (SEC-IMG).
RUN apk upgrade --no-cache
COPY --from=build /out/migrate /usr/local/bin/migrate
COPY --from=build /out/migrations /migrations
USER 65534:65534
ENTRYPOINT ["migrate"]
