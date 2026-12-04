FROM ubuntu:24.04
ARG K3S_VERSION=v1.31.4+k3s1
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      openssh-server sudo curl ca-certificates iptables tar jq iproute2 mysql-client \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL -o /usr/local/bin/k3s "https://github.com/k3s-io/k3s/releases/download/$(echo $K3S_VERSION | sed 's/+/%2B/')/k3s-arm64" \
    && chmod +x /usr/local/bin/k3s && ln -s /usr/local/bin/k3s /usr/local/bin/kubectl && ln -s /usr/local/bin/k3s /usr/local/bin/ctr
# ops：能 ssh 登录，sudo 免密（模拟“kubectl 只能 sudo”的初始状态）
RUN useradd -m -s /bin/bash ops && echo 'ops ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/ops \
    && mkdir -p /run/sshd /home/ops/.ssh && chmod 700 /home/ops/.ssh && chown -R ops: /home/ops/.ssh
COPY entrypoint.sh /entrypoint.sh
ENTRYPOINT ["/entrypoint.sh"]
