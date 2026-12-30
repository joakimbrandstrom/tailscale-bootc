# The base digest is resolved once per build by scripts/build.sh.
ARG BASE_IMAGE=quay.io/fedora/fedora-bootc:45
FROM docker.io/library/golang:1.27.5 AS tailscale-builder
ARG TAILSCALE_VERSION=v1.106.6
ARG TAILSCALE_COMMIT=bd219a1824803eebe7d61aa7454d94c684f2d22d
ARG XNET_VERSION=v0.64.0
ARG SFTP_VERSION=v1.13.13
ENV GOTOOLCHAIN=local CGO_ENABLED=0
WORKDIR /src
COPY build/build-tailscale.sh /build-tailscale.sh
RUN bash /build-tailscale.sh "$TAILSCALE_VERSION" "$TAILSCALE_COMMIT" "$XNET_VERSION" "$SFTP_VERSION"

FROM ${BASE_IMAGE}
ARG BASE_IMAGE
LABEL org.opencontainers.image.title="Tailscale bootc" \
      org.opencontainers.image.description="Fedora bootc subnet router with Tailscale built from upstream source" \
      org.opencontainers.image.source="https://github.com/joakimbrandstrom/tailscale-bootc" \
      org.opencontainers.image.base.name="${BASE_IMAGE}"

# All OS/package changes happen at build time. Refresh the OS packages as well
# as installing runtime dependencies; no compiler or module cache is shipped.
# BIOS installation is part of the QCOW2 build and the Proxmox/CI boot path.
# Fedora ships grub2-install in /usr/bin; bootc expects /usr/sbin/grub2-install.
RUN dnf -y upgrade --refresh && \
    dnf -y install qemu-guest-agent cloud-init openssh-server sudo iproute iputils jq nftables iptables-nft \
      grub2-pc grub2-pc-modules grub2-tools && \
    if ! test -x /usr/bin/grub2-install || ! test -f /usr/lib/grub/i386-pc/modinfo.sh; then \
      dnf -y reinstall grub2-pc grub2-pc-modules grub2-tools; \
    fi && \
    test -x /usr/bin/grub2-install && test -f /usr/lib/grub/i386-pc/modinfo.sh && \
    dnf clean all && rm -rf /var/cache/dnf /var/cache/libdnf5

# Do not COPY a staged rootfs containing /usr/sbin onto Fedora's merged
# /usr/sbin -> bin symlink. Install the two binaries into /usr/bin and copy
# only the files/directories we own, preserving upstream filesystem layout.
COPY --from=tailscale-builder /out/root/usr/bin/tailscale /usr/bin/tailscale
COPY --from=tailscale-builder /out/root/usr/bin/tailscaled /usr/bin/tailscaled
COPY --from=tailscale-builder /out/root/usr/lib/systemd/system/tailscaled.service /usr/lib/systemd/system/tailscaled.service
COPY --from=tailscale-builder /out/root/etc/default/tailscaled /etc/default/tailscaled
COPY --from=tailscale-builder /out/root/usr/share/licenses/tailscale/ /usr/share/licenses/tailscale/
COPY --from=tailscale-builder /out/root/usr/share/tailscale-build/ /usr/share/tailscale-build/
COPY config/90-tailscale-forwarding.conf /usr/lib/sysctl.d/90-tailscale-forwarding.conf
COPY config/99-appliance.cfg /etc/cloud/cloud.cfg.d/99-appliance.cfg
COPY config/90-appliance-install.toml /usr/lib/bootc/install/90-appliance-install.toml
COPY config/00-appliance.conf /etc/ssh/sshd_config.d/00-appliance.conf

# The upstream systemd unit is kept, including persistent /var/lib/tailscale.
# Preserve the legacy executable paths used by bootupd and the service.
# Check AFTER all COPY steps, also when the base has an unmerged sbin directory.
RUN set -eux; \
    for binary in grub2-install tailscaled; do \
      if ! test -x "/usr/sbin/$binary"; then \
        test -x "/usr/bin/$binary" && ln -s "../bin/$binary" "/usr/sbin/$binary"; \
      fi; \
      test "/usr/sbin/$binary" -ef "/usr/bin/$binary"; \
    done; \
    test -f /usr/lib/grub/i386-pc/modinfo.sh; \
    /usr/sbin/grub2-install --version; \
    mkdir -p /usr/lib/systemd/system/default.target.wants && \
    ln -sfn /usr/lib/systemd/system/cloud-init.target /usr/lib/systemd/system/default.target.wants/cloud-init.target && \
    systemctl enable tailscaled.service sshd.service qemu-guest-agent.service && \
    systemctl mask bootc-fetch-apply-updates.timer && \
    bootc container lint
