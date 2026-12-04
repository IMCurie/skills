#!/bin/bash
# 在 ro-a 里装 Node 24、pi、dsh，并从本机复制模型配置（127.0.0.1 网关改成 host.docker.internal）。
# 凭据只放进容器，测完用 ./agents.sh --remove-creds 删掉。
set -euo pipefail
cd "$(dirname "$0")"
if [[ ${1:-} == --remove-creds ]]; then
  docker exec ro-a sh -c 'rm -f ~/.pi/agent/auth.json ~/.pi/agent/models.json ~/.dsh/.env ~/.dsh/.credentials.yaml'
  echo "==> 已删除容器里的凭据"; exit 0
fi
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
if ! docker exec ro-a test -x /usr/local/bin/node; then
  cid=$(docker create node:24-bookworm-slim)
  docker cp "$cid":/usr/local/bin/node "$T"/node; docker cp "$cid":/usr/local/lib/node_modules "$T"/node_modules; docker rm "$cid" >/dev/null
  docker cp "$T"/node ro-a:/usr/local/bin/node; docker cp "$T"/node_modules ro-a:/usr/local/lib/node_modules
  docker exec -u root ro-a sh -c 'ln -sf ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm'
  docker exec ro-a zsh -c 'npm config set prefix ~/.npm-global && npm i -g --no-fund --no-audit @earendil-works/pi-coding-agent@1.8.0 @deepseek-ai/dsh@0.2.2-rc.5 >/dev/null
    echo "export PATH=\$HOME/.npm-global/bin:\$PATH" >> ~/.zshenv'
fi
mkdir -p "$T"/pi
python3 - "$T" <<'PY'
import json, os, sys
t = sys.argv[1]
m = json.load(open(os.path.expanduser("~/.pi/agent/models.json")))
for p in m["providers"].values():
    if "baseUrl" in p:
        p["baseUrl"] = p["baseUrl"].replace("127.0.0.1", "host.docker.internal")
json.dump(m, open(f"{t}/pi/models.json", "w"))
json.dump({"quietStartup": True}, open(f"{t}/pi/settings.json", "w"))
PY
cp ~/.pi/agent/auth.json "$T"/pi/
docker exec ro-a mkdir -p /home/dev/.pi/agent /home/dev/.dsh
docker cp "$T"/pi/. ro-a:/home/dev/.pi/agent/
docker exec -u root ro-a sh -c 'chown -R dev: /home/dev/.pi /home/dev/.dsh; chmod 600 /home/dev/.pi/agent/*.json'
# dsh 的凭据库跨机器不可用，改用 DEEPSEEK_API_KEY（取自 pi 的 deepseek 配置）
docker exec ro-a python3 -c "
import json,os
k=json.load(open(os.path.expanduser('~/.pi/agent/auth.json')))['deepseek']['key']
open(os.path.expanduser('~/.dsh/.env'),'w').write('DEEPSEEK_API_KEY='+k+'\n')"
docker cp scripts/run_agent.sh ro-a:/home/dev/run_agent.sh
docker cp scripts/run_agent_flash.sh ro-a:/home/dev/run_agent_flash.sh
docker exec -u root ro-a chmod 755 /home/dev/run_agent.sh /home/dev/run_agent_flash.sh
echo "==> pi / dsh 已就绪（测完记得 ./agents.sh --remove-creds）"
