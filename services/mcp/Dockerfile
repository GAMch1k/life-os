FROM golang:1.27.4-alpine@sha256:70bd7ddea8b6cbe5d6943cde279d6b67feb10cc924fb9100d1d8757c1575b280 AS build
WORKDIR /src
COPY . .
WORKDIR /src/services/mcp
RUN go build -trimpath -ldflags="-s -w" -o /out/service ./cmd/server
RUN go build -trimpath -ldflags="-s -w" -o /out/processor ./cmd/processor

FROM alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc AS service
# The image's source and license; on ghcr.io this links its package to the
# repository (docs/operations/releases.md).
LABEL org.opencontainers.image.source="https://github.com/GAMch1k/life-os" \
      org.opencontainers.image.licenses="AGPL-3.0-only"
# The base image is pinned by digest and moves only when Dependabot bumps it;
# Alpine's security fixes land in between, and the release's Trivy gate fails
# on a HIGH or CRITICAL vulnerability that has a fix: the build upgrades the
# packages (SEC-IMG).
# lifeos is uid 100, gid 101 in every image: existing volumes hold files
# owned by 100:101, and compose's LIFE_OS_INBOX_MEDIA_GID defaults to 101.
# It is made before apk runs, which may add system users of its own
# (busybox 1.37.0-r32 adds klogd), and the build fails if the ids move.
RUN addgroup -S -g 101 lifeos && adduser -S -u 100 -G lifeos lifeos \
    && apk upgrade --no-cache \
    && test "$(id -u lifeos):$(id -g lifeos)" = 100:101
USER lifeos
COPY --from=build /out/service /service
EXPOSE 8080
ENTRYPOINT ["/service"]

# Claude Code, when LIFE_OS_AI_PROVIDERS names claude (a source build only:
# the published images never contain it). services/mcp/claude-code/install.sh
# installs the official npm package at the version and integrity its
# package-lock.json pins, and only its native binary goes on to the processor.
# A release install adds the same binary on the owner's server with
# ./setup.sh claude (services/mcp/claude-code/Dockerfile). Without claude, /out
# stays empty.
FROM node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a AS claude-code
ARG LIFE_OS_AI_PROVIDERS=codex
COPY services/mcp/claude-code/package.json services/mcp/claude-code/package-lock.json services/mcp/claude-code/install.sh /opt/claude-code/
RUN set -eu; mkdir -p /out; \
    for provider in $(echo "$LIFE_OS_AI_PROVIDERS" | tr ',' ' '); do \
      if [ "$provider" = claude ]; then sh /opt/claude-code/install.sh /out; fi; \
    done

# The worker needs the Codex CLI or, with LIFE_OS_AI_PROVIDER=claude, the
# Claude Code CLI. LIFE_OS_AI_PROVIDERS (comma-separated: codex, the default,
# claude, or both) chooses which CLIs the image has; the release builds the
# default, so its image has Codex alone. The entrypoint refuses to start a
# provider whose CLI is not installed.
# Authentication is never part of this image: Compose mounts the Codex home
# read-only and the entrypoint copies it to tmpfs, or passes Claude Code's
# token or API key. tzdata lets TZ (the owner's LIFE_OS_TIMEZONE) take effect
# for the runs.
# npm only installs Codex, whose launcher needs node alone. npm, npx,
# corepack, and yarn are then removed, as nothing runs them and their bundled
# packages were all of the image's HIGH findings (SEC-AUDIT). Each CLI's
# --version fails the build if it needed one of them. The base image is
# pinned by digest and moves only when Dependabot bumps it; Alpine's security
# fixes land in between, and the release's Trivy gate fails on a HIGH or
# CRITICAL vulnerability that has a fix: the build upgrades the packages
# (SEC-IMG).
FROM node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a AS processor
# The image's source and license; on ghcr.io this links its package to the
# repository (docs/operations/releases.md).
LABEL org.opencontainers.image.source="https://github.com/GAMch1k/life-os" \
      org.opencontainers.image.licenses="AGPL-3.0-only"
ARG LIFE_OS_AI_PROVIDERS=codex
# lifeos is uid 100, gid 101, as in the service stage above, made before apk
# runs; compose.yaml runs the processor as LIFE_OS_CODEX_RUNTIME_UID instead.
RUN set -eu; \
    packages=""; clis=""; \
    for provider in $(echo "$LIFE_OS_AI_PROVIDERS" | tr ',' ' '); do \
      case "$provider" in \
        codex) packages="$packages @openai/codex@0.160.0"; clis="$clis codex" ;; \
        claude) clis="$clis claude" ;; \
        *) echo "LIFE_OS_AI_PROVIDERS: unknown provider '$provider' (codex, claude)" >&2; exit 1 ;; \
      esac; \
    done; \
    if [ -z "$clis" ]; then echo "LIFE_OS_AI_PROVIDERS names no provider (codex, claude)" >&2; exit 1; fi; \
    addgroup -S -g 101 lifeos; adduser -S -u 100 -G lifeos lifeos; \
    apk upgrade --no-cache; \
    apk add --no-cache tzdata; \
    if [ -n "$packages" ]; then npm install --global $packages; fi; \
    rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
        /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
        /opt/yarn-* /usr/local/bin/yarn /usr/local/bin/yarnpkg /root/.npm; \
    mkdir -p /workspace; \
    test "$(id -u lifeos):$(id -g lifeos)" = 100:101
# Claude Code's binary, when the claude-code stage installed it.
COPY --from=claude-code /out/ /usr/local/bin/
RUN set -eu; \
    for provider in $(echo "$LIFE_OS_AI_PROVIDERS" | tr ',' ' '); do \
      HOME=/tmp/lifeos-build "$provider" --version; \
    done; \
    rm -rf /tmp/lifeos-build
COPY --from=build /out/processor /processor
COPY services/mcp/docker-processor-entrypoint.sh /docker-processor-entrypoint
RUN chmod 0755 /docker-processor-entrypoint
ENV CODEX_HOME=/tmp/lifeos-codex
EXPOSE 8081
ENTRYPOINT ["/docker-processor-entrypoint"]
