# https://contributors.home-assistant.io/apps/guides/dockerfile/
# Base image pinned to the bare Alpine branch tag + digest: the branch tag tracks the branch's newest point release
# (Renovate bumps it and the app version as a deliberate release), the digest is what makes the pin immutable –
# policy: repository-root KNOWLEDGE.md §"Base image version policy".
ARG BUILD_FROM=ghcr.io/home-assistant/base:3.24@sha256:5021aac8a4b7f2a1397e23a9749dfe9f736463ffa471df6b200216c68d530fe6
FROM ${BUILD_FROM}

# Pinned apk versions: the app's argument generation encodes hd-idle's CLI, so package changes must be explicit app
# releases (hd-idle/KNOWLEDGE.md §"CLI-only configuration"; policy: repository-root KNOWLEDGE.md §"apk package version policy").
RUN apk add --no-cache \
  hd-idle=1.22-r8 \
  smartmontools=7.5-r0

# Copy root filesystem
COPY --link rootfs /

LABEL \
  org.opencontainers.image.title="Home Assistant app: hd-idle" \
  org.opencontainers.image.description="Spin down idle hard disks (USB, SATA) automatically using hd-idle." \
  org.opencontainers.image.source="https://github.com/salim-b/home-assistant-apps-salim" \
  org.opencontainers.image.licenses="Apache License 2.0"

# hd-idle log.Fatals when it loses /proc/diskstats OR cannot open/write its activity log (hdidle.go logToFile): the
# probe checks the stats file and the daemon process (the process probe covers both crash loops).
# hd-idle/KNOWLEDGE.md §"Daemon failure semantics".
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD ["/usr/bin/hd-idle-healthcheck"]
