# https://contributors.home-assistant.io/apps/guides/dockerfile/
# Base image pinned to the bare Alpine branch tag + digest: the branch tag tracks the branch's newest point release
# (Renovate bumps it and the app version as a deliberate release), the digest is what makes the pin immutable –
# policy: repository-root KNOWLEDGE.md §"Base image version policy".
ARG BUILD_FROM=ghcr.io/home-assistant/base:3.24@sha256:5021aac8a4b7f2a1397e23a9749dfe9f736463ffa471df6b200216c68d530fe6
FROM ${BUILD_FROM}

# Pinned apk versions: the app's runtime logic encodes nfs-utils's interface (exportfs's export-table/fsid semantics
# in nfsd-apply, the rpc.nfsd CLI in nfsd-start, nfsdcld's client-tracking store format), so package changes must be
# explicit app releases (nfs-server/KNOWLEDGE.md §"Export-cache and fsid semantics", §"`rpc.nfsd` is not a daemon",
# §"NFSv4 client state recovery (nfsdcld + per-netns rpc_pipefs)"; policy: repository-root KNOWLEDGE.md §"apk package version policy").
RUN apk add --no-cache \
  nfs-utils=2.6.4-r6

# Create necessary system directories (exportfs keeps its export table state in /var/lib/nfs)
RUN mkdir -p /var/lib/nfs

# Copy root filesystem
COPY --link rootfs /

LABEL \
  org.opencontainers.image.title="Home Assistant app: NFS Server" \
  org.opencontainers.image.description="Network File System (NFS) server for Home Assistant." \
  org.opencontainers.image.source="https://github.com/salim-b/home-assistant-apps-salim" \
  org.opencontainers.image.licenses="Apache License 2.0"

# Health check: rpc.nfsd only configures the in-kernel server and then exits, hence probe the kernel's NFS
# listener on TCP port 2049 (rootfs/usr/bin/nfsd-healthcheck; nfs-server/KNOWLEDGE.md §"`rpc.nfsd` is not a daemon").
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD ["/usr/bin/nfsd-healthcheck"]
