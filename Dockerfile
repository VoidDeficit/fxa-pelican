# Pelican Panel image for self-hosted Mozilla Accounts (Firefox Accounts, FxA).
#
# Runs the Mozilla Accounts services, MySQL, Redis and nginx in one container.
# The public accounts pages, API and profile server are served by nginx on the
# single Pelican allocation and routed by Host header.
#
# Base image: Mozilla's fxa-mono release (all FxA services and their
# dependencies). The official image is linux/amd64 only.
#
# Build:
#   docker build -f Dockerfile -t ghcr.io/voiddeficit/fxa-pelican:latest .
#
# See README.md.

ARG FXA_IMAGE=docker.io/mozilla/fxa-mono:v1.350.0
ARG CHANNELSERVER_IMAGE=ghcr.io/porelli/firefox-sync:fxa-channelserver-1.6.0

# The pairing (channelserver) WebSocket service, so QR device pairing works
# without a second container. This is a small static Rust service that speaks
# the FxA pairing protocol; the official fxa-mono image does not include it.
FROM ${CHANNELSERVER_IMAGE} AS channelserver

FROM ${FXA_IMAGE}

LABEL org.opencontainers.image.source="https://github.com/VoidDeficit/fxa-pelican" \
      org.opencontainers.image.description="Self-hosted Mozilla Accounts (Firefox Accounts) for Pelican Panel with MySQL, Redis and nginx" \
      org.opencontainers.image.licenses="MPL-2.0"

USER root

# MySQL 8.4 LTS from MySQL's Debian repository: this base is Debian 12
# (bookworm), whose own MariaDB 10.11 is too old for current FxA releases.
# Redis, nginx and supervisor come from Debian.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        ca-certificates wget gnupg procps tini \
        redis-server nginx supervisor; \
    wget -qO /etc/apt/trusted.gpg.d/mysql.asc https://repo.mysql.com/RPM-GPG-KEY-mysql-2025; \
    echo 'deb https://repo.mysql.com/apt/debian/ bookworm mysql-8.4-lts' > /etc/apt/sources.list.d/mysql.list; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends mysql-server; \
    rm -rf /var/lib/apt/lists/* /var/lib/mysql /var/lib/mysql-files /var/cache/apt/archives/*; \
    # Pelican/Wings runs containers as UID 999 (GID 987) with a read-only root.
    # Bake a passwd entry for initdb/MySQL, and leave /etc/passwd writable in
    # case the panel uses another UID.
    echo 'container:x:999:987::/home/container:/bin/sh' >> /etc/passwd; \
    echo 'container:x:987:' >> /etc/group; \
    chmod 666 /etc/passwd; \
    mkdir -p /home/container; \
    chown 999:987 /home/container; \
    chmod 755 /home/container

# The content server rewrites asset URLs in dist/settings/prod at startup
# (Mozilla's CDN -> this deployment). The root filesystem is read-only under
# Pelican, so move the directory into the image and point the package at the
# server volume. The entrypoint seeds the volume on first start.
RUN set -eux; \
    mv /fxa/packages/fxa-content-server/dist/settings/prod /fxa-content-settings; \
    ln -s /home/container/fxa-content-settings /fxa/packages/fxa-content-server/dist/settings/prod; \
    mv /fxa/packages/fxa-profile-server/var/public /fxa-profile-public; \
    ln -s /home/container/fxa-profile-public /fxa/packages/fxa-profile-server/var/public

COPY config /fxa-pelican/config
COPY entrypoint.sh /fxa-pelican/entrypoint.sh
COPY ready.sh /fxa-pelican/ready.sh
COPY --from=channelserver /app/bin/channelserver /fxa-pelican/channelserver
COPY --from=channelserver /app/version.json /fxa-pelican/channelserver-version.json
# The channelserver loads mmdb/latest/GeoLite2-City.mmdb relative to its
# working directory even when IP reputation lookups are disabled. Ship an
# empty database instead of redistributing MaxMind's GeoLite2 data.
COPY config/GeoLite2-City.mmdb /fxa-pelican/mmdb/latest/GeoLite2-City.mmdb
RUN chmod 755 /fxa-pelican/entrypoint.sh /fxa-pelican/ready.sh /fxa-pelican/channelserver

ENV HOME=/home/container \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

WORKDIR /home/container
STOPSIGNAL SIGTERM
USER 999:987
ENTRYPOINT ["/usr/bin/tini", "--", "/fxa-pelican/entrypoint.sh"]
