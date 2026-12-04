#!/bin/sh
# sshd 后台运行；k3s server 前台运行。k3s.yaml 默认 600 root，ops 只能 sudo 使用。
mkdir -p /run/sshd && chmod 755 /run/sshd && /usr/sbin/sshd
exec /usr/local/bin/k3s server --disable=traefik,metrics-server,servicelb --write-kubeconfig-mode=600 \
     --node-name=k3s-node-2
