# The runtime stage is the PostgreSQL image itself, so pg_dump and pg_restore
# are exactly the server's version. compose.yaml passes its PostgreSQL image
# (LIFE_OS_POSTGRES_IMAGE, else its pinned default); keep this default equal
# to that one, digest included, for a build without compose.
ARG POSTGRES_IMAGE=postgres:18.7-alpine@sha256:8b91ad9fee480dd9c050dd82285299bd6922db2a7cf19afb00fdb936ec561ce5

# Build from the repository root so the service can use the local shared
# infrastructure module.
FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build

WORKDIR /src
COPY . .

ARG SERVICE_DIR=services/backup
WORKDIR /src/${SERVICE_DIR}
RUN go build -trimpath -ldflags="-s -w" -o /out/service ./cmd/server

FROM ${POSTGRES_IMAGE}
# The image's source and license; on ghcr.io this links its package to the
# repository (docs/operations/releases.md).
LABEL org.opencontainers.image.source="https://github.com/GAMch1k/life-os" \
      org.opencontainers.image.licenses="AGPL-3.0-only"
# The base image is pinned by digest and moves only when Dependabot bumps it;
# Alpine's security fixes land in between, and the release's Trivy gate fails
# on a HIGH or CRITICAL vulnerability that has a fix: the build upgrades the
# packages. gosu is the PostgreSQL entrypoint's, which this image never runs;
# its old Go standard library was all of the image's remaining findings
# (SEC-IMG).
# lifeos is uid 100, gid 101 in every image: existing volumes hold files
# owned by 100:101, and compose's LIFE_OS_INBOX_MEDIA_GID defaults to 101.
# It is made before apk runs, which may add system users of its own
# (busybox 1.37.0-r32 adds klogd), and the build fails if the ids move.
# compose.yaml runs this service as LIFE_OS_BACKUP_RUNTIME_UID instead.
RUN addgroup -S -g 101 lifeos && adduser -S -u 100 -G lifeos lifeos \
    && apk upgrade --no-cache \
    && rm /usr/local/bin/gosu \
    && mkdir -p /etc/lifeos/postgres \
    && test "$(id -u lifeos):$(id -g lifeos)" = 100:101
USER lifeos
COPY --from=build /out/service /service
# The registry of the databases to back up (BACKUP_DATABASES_FILE), as
# postgres-provision provisions them: built in, so a server needs no
# checkout (P20-02).
COPY --chmod=0644 infra/postgres/service-databases.conf /etc/lifeos/postgres/service-databases.conf

# The PostgreSQL image stops its server with SIGINT and starts it by default;
# this image runs only the service, which stops on SIGTERM.
STOPSIGNAL SIGTERM
EXPOSE 8080
ENTRYPOINT ["/service"]
CMD []
