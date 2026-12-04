FROM ubuntu:24.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      openssh-client git golang-go python3 python3-venv jq zsh make tar ca-certificates sudo \
    && rm -rf /var/lib/apt/lists/*
RUN useradd -m -s /bin/zsh dev && echo 'export PAGER=cat GIT_PAGER=cat SYSTEMD_PAGER=' > /home/dev/.zshenv \
    && chown dev: /home/dev/.zshenv
USER dev
WORKDIR /home/dev
CMD ["sleep", "infinity"]
