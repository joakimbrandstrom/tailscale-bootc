FROM quay.io/centos-bootc/centos-bootc:stream10

LABEL org.opencontainers.image.title="Tailscale bootc" \
      org.opencontainers.image.description="Image-mode CentOS Stream subnet router with Tailscale" \
      org.opencontainers.image.source="https://github.com/joakimbrandstrom/tailscale-bootc"

# All OS/package changes happen at build time. The official Tailscale RPM
# repository provides its upstream repository signing configuration.
RUN curl --fail --silent --show-error --location \
      https://pkgs.tailscale.com/stable/centos/10/tailscale.repo \
      --output /etc/yum.repos.d/tailscale.repo && \
    dnf -y install tailscale qemu-guest-agent cloud-init openssh-server sudo iproute iputils jq && \
    dnf clean all && rm -rf /var/cache/dnf

COPY config/90-tailscale-forwarding.conf /usr/lib/sysctl.d/90-tailscale-forwarding.conf
COPY config/99-appliance.cfg /etc/cloud/cloud.cfg.d/99-appliance.cfg
COPY config/00-appliance.conf /etc/ssh/sshd_config.d/00-appliance.conf

# cloud-init boot target is enabled explicitly; provisioning is instance-specific.
# Disable the upstream automatic apply/reboot timer: the VM is a network gateway.
RUN mkdir -p /usr/lib/systemd/system/default.target.wants && \
    ln -sfn /usr/lib/systemd/system/cloud-init.target /usr/lib/systemd/system/default.target.wants/cloud-init.target && \
    systemctl enable tailscaled.service sshd.service qemu-guest-agent.service && \
    systemctl mask bootc-fetch-apply-updates.timer && \
    bootc container lint
