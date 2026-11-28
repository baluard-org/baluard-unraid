# Self-contained Baluard vault backup box for Unraid.
# Pulls the official baluard CLI + daemon binaries from the pinned GitHub
# release (baluard.version is the single version source) and runs the
# daemon + a cron scheduler to back up vaults to a mounted share.
# amd64 only: Unraid is amd64 and the upstream CLI tarball is amd64-only.

ARG BALUARD_VERSION=0.9.5

# trixie, not bookworm: the release binaries need GLIBC 2.39 (bookworm has 2.36).
FROM debian:trixie-slim

# OCI labels: Unraid's CA update check reads the version; source grounds the
# ghcr package page.
ARG BALUARD_VERSION
LABEL org.opencontainers.image.title="baluard-unraid" \
      org.opencontainers.image.description="Scheduled Baluard vault backups for Unraid" \
      org.opencontainers.image.licenses="GPL-3.0" \
      org.opencontainers.image.source="https://github.com/baluard-org/baluard-unraid"

ARG BALUARD_VERSION

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git openssh-client zip unzip cron tzdata tini gosu \
      libdbus-1-3 libudev1 \
 && rm -rf /var/lib/apt/lists/*

# Verify the tarball against the release SHA256SUMS before installing:
# a compromised download must not become the thing that holds your backups.
RUN set -eu; \
    url="https://github.com/baluard-org/baluard/releases/download/${BALUARD_VERSION}"; \
    asset=Baluard-cli-amd64.tar.gz; \
    curl -fsSL -o "/tmp/$asset" "${url}/$asset"; \
    curl -fsSL -o /tmp/SHA256SUMS "${url}/SHA256SUMS"; \
    grep "$asset" /tmp/SHA256SUMS | (cd /tmp && sha256sum -c -); \
    tar -xzf "/tmp/$asset" -C /usr/local/bin; \
    chmod 755 /usr/local/bin/baluard /usr/local/bin/baluard-daemon; \
    echo "$BALUARD_VERSION" > /usr/local/bin/.baluard-version; \
    rm -f "/tmp/$asset" /tmp/SHA256SUMS

COPY entrypoint.sh /entrypoint.sh
COPY scripts/ /scripts/

RUN chmod 755 /entrypoint.sh /scripts/backup.sh \
 && mkdir -p /config/vaults.d /backups

ENV BALUARD_DATA_DIR=/config/data \
    BALUARD_SOCKET=/config/run/baluard.sock \
    BALUARD_LOG_DIR=/config/logs \
    PUID=99 \
    PGID=100 \
    TZ=Etc/UTC \
    BALUARD_SCHEDULE=daily \
    BALUARD_RETENTION=5 \
    BALUARD_AUTO_UPDATE=true \
    BALUARD_RUN_ON_START=false

HEALTHCHECK --interval=5m --timeout=10s CMD baluard ping >/dev/null 2>&1 || exit 1

ENTRYPOINT ["/usr/bin/tini", "--", "/entrypoint.sh"]
