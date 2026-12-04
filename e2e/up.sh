#!/bin/bash
# 搭起 e2e 环境：ro-b（Ubuntu + sshd + k3s，扮演 B）和 ro-a（Ubuntu，扮演 A，hostname dev-01）。
# 初始状态：A 的公钥已授权；B 上 ops 的 ~/.kube/config 已复制但没导出 KUBECONFIG（kubectl 只能 sudo）。
set -euo pipefail
cd "$(dirname "$0")"
PLUGIN=$(cd .. && pwd)/remote-ops

docker build -q -t ro-a:test a >/dev/null
docker build -q -t ro-b:test b >/dev/null
docker build -q -f svc/Dockerfile --target go -t ro-svc-go:test repos >/dev/null
docker build -q -f svc/Dockerfile --target py -t ro-svc-py:test repos >/dev/null
echo "==> 镜像已构建"

docker rm -f ro-a ro-b >/dev/null 2>&1 || true
docker volume rm ro-b-rancher >/dev/null 2>&1 || true
docker network create ro-net >/dev/null 2>&1 || true
docker run -d --name ro-b --hostname k3s-node-2 --network ro-net --privileged --cgroupns=host \
  -v ro-b-rancher:/var/lib/rancher -v /var/lib/kubelet --tmpfs /run --tmpfs /var/run ro-b:test >/dev/null
until docker exec ro-b kubectl get nodes 2>/dev/null | grep -q ' Ready'; do sleep 3; done
for i in go py; do docker save "ro-svc-${i}:test" | docker exec -i ro-b k3s ctr -n k8s.io images import - >/dev/null; done
docker exec -i ro-b kubectl apply -f - < workloads.yaml >/dev/null
until [ "$(docker exec ro-b kubectl -n app get pods --no-headers 2>/dev/null | grep -c ' Running')" = 3 ]; do sleep 3; done
echo "==> ro-b：k3s 就绪，3 个 Pod Running"

docker run -d --name ro-a --hostname dev-01 --network ro-net -v "$PLUGIN":/plugin:ro ro-a:test >/dev/null
docker cp repos/. ro-a:/home/dev/
docker exec -u root ro-a chown -R dev: /home/dev
docker exec ro-a zsh -c '
  git config --global user.email dev@dev-01; git config --global user.name dev
  for r in myapp pyapp; do (cd ~/$r && git init -q && git add -A && git commit -qm init); done
  ssh-keygen -q -t ed25519 -f ~/.ssh/id_ed25519_b -N ""
  printf "Host b\n  HostName ro-b\n  User ops\n  IdentityFile ~/.ssh/id_ed25519_b\n  BatchMode yes\n  ConnectTimeout 5\n  StrictHostKeyChecking accept-new\n  ControlMaster auto\n  ControlPath ~/.ssh/cm-%%r@%%h-%%p\n  ControlPersist 10m\n" > ~/.ssh/config
  chmod 600 ~/.ssh/config
  mkdir -p ~/.agents/skills
  ln -sfn /plugin/skills/remote-ops-audit ~/.agents/skills/remote-ops-audit
  ln -sfn /plugin/skills/deploy-skill-gen ~/.agents/skills/deploy-skill-gen'
docker exec ro-a cat /home/dev/.ssh/id_ed25519_b.pub | docker exec -i ro-b sh -c \
  'cat >> /home/ops/.ssh/authorized_keys && chown ops: /home/ops/.ssh/authorized_keys && chmod 600 /home/ops/.ssh/authorized_keys'
docker exec ro-b sh -c 'mkdir -p /home/ops/.kube && cp /etc/rancher/k3s/k3s.yaml /home/ops/.kube/config && chown -R ops: /home/ops/.kube && chmod 600 /home/ops/.kube/config'
echo "==> ro-a：repo、SSH、skills 已就绪。下一步：./agents.sh 安装 pi 和 dsh"
