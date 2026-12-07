# Build from the repository root so the template can use the local shared
# infrastructure module. Generated services pass their own path as SERVICE_DIR.
FROM golang:1.27.4-alpine@sha256:70bd7ddea8b6cbe5d6943cde279d6b67feb10cc924fb9100d1d8757c1575b280 AS build

WORKDIR /src
COPY . .

ARG SERVICE_DIR=services/inbox
WORKDIR /src/${SERVICE_DIR}
RUN go build -trimpath -ldflags="-s -w" -o /out/service ./cmd/server

FROM alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc
# The image's source and license; on ghcr.io this links its package to the
# repository (docs/operations/releases.md).
LABEL org.opencontainers.image.source="https://github.com/GAMch1k/life-os" \
      org.opencontainers.image.licenses="AGPL-3.0-only"
# The base image is pinned by digest and moves only when Dependabot bumps it;
# Alpine's security fixes land in between, and the release's Trivy gate fails
# on a HIGH or CRITICAL vulnerability that has a fix: the build upgrades the
# packages (SEC-IMG).
# The capture images directory belongs to the service user, so the
# inbox-media volume mounted there starts out writable.
# lifeos is uid 100, gid 101 in every image: existing volumes hold files
# owned by 100:101, and compose's LIFE_OS_INBOX_MEDIA_GID defaults to 101.
# It is made before apk runs, which may add system users of its own
# (busybox 1.37.0-r32 adds klogd), and the build fails if the ids move.
RUN addgroup -S -g 101 lifeos && adduser -S -u 100 -G lifeos lifeos \
    && apk upgrade --no-cache \
    && mkdir -p /var/lib/lifeos/inbox-media && chown -R lifeos:lifeos /var/lib/lifeos \
    && test "$(id -u lifeos):$(id -g lifeos)" = 100:101
USER lifeos
COPY --from=build /out/service /service

EXPOSE 8080
ENTRYPOINT ["/service"]

