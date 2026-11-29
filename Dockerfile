# Proxmox VE on Pterodactyl - QEMU/KVM + UEFI + Guacamole web VNC
# Build:  docker build -t ghcr.io/<you>/pterodactyl-pve-qemu:latest .
ARG UBUNTU=ubuntu:24.04
ARG GUAC_VERSION=1.6.0

# ---------------------------------------------------------------------------
# Stage 1: guacd (Apache Guacamole server), VNC support only
# Ubuntu's packaged guacd is 1.3.0 and crashes on QEMU display resizes,
# so the current upstream release is compiled here.
# ---------------------------------------------------------------------------
FROM ${UBUNTU} AS guacd-build
ARG GUAC_VERSION
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential autoconf automake libtool-bin pkg-config ca-certificates curl \
      libcairo2-dev libjpeg-turbo8-dev libpng-dev uuid-dev libvncserver-dev libssl-dev libwebp-dev \
 && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL "https://github.com/apache/guacamole-server/archive/refs/tags/${GUAC_VERSION}.tar.gz" | tar -xz -C /tmp \
 && cd "/tmp/guacamole-server-${GUAC_VERSION}" \
 && autoreconf -fi \
 && ./configure --prefix=/opt/guacamole CFLAGS="-O2 -Wno-error" \
      --disable-guacenc --disable-guaclog \
      --without-rdp --without-ssh --without-telnet --without-kubernetes \
      --without-pulse --without-vorbis --without-pango --without-libwebsockets \
      --without-libavcodec --without-libavformat --without-libavutil --without-libswscale \
 && make -j"$(nproc)" && make install \
 && test -f /opt/guacamole/lib/libguac-client-vnc.so \
 && rm -rf /opt/guacamole/include /opt/guacamole/share

# ---------------------------------------------------------------------------
# Stage 2: web VNC client node modules
# ---------------------------------------------------------------------------
FROM ${UBUNTU} AS web-build
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends nodejs npm ca-certificates && rm -rf /var/lib/apt/lists/*
WORKDIR /build
COPY webvnc/package.json webvnc/package-lock.json ./
RUN npm ci --omit=dev --no-audit --no-fund

# ---------------------------------------------------------------------------
# Stage 3: runtime
# ---------------------------------------------------------------------------
FROM ${UBUNTU}
LABEL org.opencontainers.image.title="pterodactyl-pve-qemu" \
      org.opencontainers.image.description="Run Proxmox VE (or any x86_64 ISO) in a QEMU/KVM UEFI VM on Pterodactyl, with a Guacamole web VNC console"
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      qemu-system-x86 qemu-utils ovmf seabios ipxe-qemu \
      nodejs socat curl ca-certificates jq tini procps iproute2 \
      libcairo2 libjpeg-turbo8 libpng16-16t64 libuuid1 libvncclient1 libssl3t64 libwebp7 \
 && rm -rf /var/lib/apt/lists/*

COPY --from=guacd-build /opt/guacamole /opt/guacamole
RUN echo /opt/guacamole/lib > /etc/ld.so.conf.d/guacamole.conf && ldconfig \
 && /opt/guacamole/sbin/guacd -v
ENV PATH=/opt/guacamole/sbin:$PATH

COPY --from=web-build /build/node_modules /opt/pve-vm/webvnc/node_modules
COPY webvnc/server.js /opt/pve-vm/webvnc/server.js
COPY webvnc/public /opt/pve-vm/webvnc/public
COPY vm/start.sh /opt/pve-vm/vm/start.sh
COPY entrypoint.sh /entrypoint.sh
RUN chmod 755 /entrypoint.sh /opt/pve-vm/vm/start.sh \
 && useradd -m -d /home/container -s /bin/bash container

USER container
ENV USER=container HOME=/home/container
WORKDIR /home/container
ENTRYPOINT ["/usr/bin/tini", "-g", "--", "/entrypoint.sh"]
