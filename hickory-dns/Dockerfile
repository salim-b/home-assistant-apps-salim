# Base image pinned to the bare Alpine branch tag + digest: the branch tag tracks the branch's newest point release
# (Renovate bumps it and the app version as a deliberate release), the digest is what makes the pin immutable –
# policy: repository-root KNOWLEDGE.md §"Base image version policy".
ARG BUILD_FROM=ghcr.io/home-assistant/base:3.24@sha256:5021aac8a4b7f2a1397e23a9749dfe9f736463ffa471df6b200216c68d530fe6
FROM ${BUILD_FROM}

# apk pins: repository-root KNOWLEDGE.md §"apk package version policy" (updates become deliberate app releases);
# facts: hickory-dns/KNOWLEDGE.md §"apk package pins and CA trust". ca-certificates-bundle: the rustls-platform-verifier
# trust store (floating). setpriv
# (util-linux, floats): the never-root launcher needs its uid options – the busybox applet has none; see
# hickory-dns/KNOWLEDGE.md §"Port 53 binding and privileges".
RUN apk add --no-cache \
  hickory-dns=0.26.4-r0 \
  hickory-dns-utils=0.26.4-r0 \
  ca-certificates-bundle \
  setpriv

COPY --link rootfs /

LABEL \
  org.opencontainers.image.title="Home Assistant app: Hickory DNS" \
  org.opencontainers.image.description="DNS server resolving via encrypted upstream DNS (DoT/DoH/DoQ) with DNSSEC validation." \
  org.opencontainers.image.source="https://github.com/salim-b/home-assistant-apps-salim" \
  org.opencontainers.image.licenses="Apache License 2.0"

# Real-query probe (socket + catalog + response, no upstream dependency): hickory-dns/KNOWLEDGE.md §"Healthcheck".
# Timeout > the probe's client-side query timeout.
HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
  CMD ["/usr/bin/hickory-dns-healthcheck"]
