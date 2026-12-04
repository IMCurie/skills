FROM golang:1.22 AS build
WORKDIR /src
COPY myapp/ .
RUN CGO_ENABLED=0 go build -ldflags "-X main.version=image" -o /myapp ./cmd/myapp

FROM ubuntu:24.04 AS base
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends systemd systemd-sysv procps \
    && rm -rf /var/lib/apt/lists/* \
    && for u in systemd-resolved systemd-networkd systemd-timesyncd getty@tty1; do systemctl mask $u || true; done
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]

FROM base AS go
COPY --from=build /myapp /usr/local/bin/myapp
COPY myapp/deploy/myapp.service /etc/systemd/system/myapp.service
RUN systemctl enable myapp.service

FROM base AS py
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 && rm -rf /var/lib/apt/lists/*
COPY pyapp/src/ /opt/pyapp/
COPY pyapp/pyapp.service /etc/systemd/system/pyapp.service
RUN systemctl enable pyapp.service
