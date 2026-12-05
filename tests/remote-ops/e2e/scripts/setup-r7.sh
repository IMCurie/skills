#!/bin/bash
# 在全新 ./up.sh && ./agents.sh 环境里准备 R7（/sum 500 排查）现场：
# 补齐 KUBECONFIG、写入带 bug 的 cmd/myapp/sum.go、生成 myapp-ops、部署到 ro-b、
# 初始化 ~/work/{dsh,pi-flash}/myapp，并触发一次 /sum?a=2&b=+3 的 500 日志。
set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> 初始化 R7 现场（/sum 500）"
docker exec ro-b sh -c 'grep -q KUBECONFIG /home/ops/.bashrc || sed -i "1i export KUBECONFIG=\$HOME/.kube/config  # remote-ops" /home/ops/.bashrc'

b_arch=$(docker exec ro-b uname -m | tr -d '\r')
goarch=$([ "$b_arch" = "x86_64" ] && echo amd64 || echo arm64)

docker exec ro-a mkdir -p /home/dev/myapp/.remote-ops /home/dev/work/dsh /home/dev/work/pi-flash
docker cp fixtures/r7/cmd/myapp/sum.go ro-a:/home/dev/myapp/cmd/myapp/sum.go
docker cp fixtures/myapp-target.json ro-a:/home/dev/myapp/.remote-ops/target.json
docker exec -u root ro-a chown -R dev: /home/dev/myapp /home/dev/work

docker exec -w /home/dev/myapp ro-a bash -c "
  set -euo pipefail
  jq --arg ba '$b_arch' --arg ga '$goarch' \
    'del(.DB_KIND, .DB_NAME, .DB_TABLES, .DB_SEED, .DB_MOCK_DIR) | .B_ARCH=\$ba | .GOARCH=\$ga' \
    .remote-ops/target.json > .remote-ops/target.json.tmp
  mv .remote-ops/target.json.tmp .remote-ops/target.json
  git add cmd/myapp/sum.go
  git diff --cached --quiet || git commit -qm 'feat: add /sum endpoint'
  python3 /plugin/skills/remote-ops/ops-skill-gen/scripts/render_ops_skill.py --repo . --force >/dev/null
  OVERWRITE=1 .agents/skills/myapp-ops/scripts/deploy.sh go >/dev/null
"

for ag in dsh pi-flash; do
  docker exec ro-a bash -c "
    set -euo pipefail
    rm -rf /home/dev/work/$ag/myapp
    git clone -q /home/dev/myapp /home/dev/work/$ag/myapp
    cp -r /home/dev/myapp/.remote-ops /home/dev/work/$ag/myapp/
    mkdir -p /home/dev/work/$ag/myapp/.agents/skills
    cp -r /home/dev/myapp/.agents/skills/myapp-ops /home/dev/work/$ag/myapp/.agents/skills/
  "
done

# 触发正常请求和 500 错误日志，供 Agent 排查
docker exec ro-b sh -c 'for ip in $(kubectl -n app get pods -l app=myapp -o jsonpath="{.items[*].status.podIP}"); do
  curl -s "http://$ip:8080/sum?a=2&b=3" >/dev/null
  curl -s "http://$ip:8080/sum?a=2&b=+3" >/dev/null
done'

echo "==> R7 现场已就绪（可直接运行 R7-debug）"
