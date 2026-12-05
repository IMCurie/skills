#!/bin/bash
# 新旧两版 ops-skill-gen 生成的运维 skill 做排障 A/B：R7（只查原因）、R8（查 + 修 + 上线 + 验证）、R10（/items 为空，查 + 导数据）。
# 旧版取自 git 的 <ref>（默认 HEAD），新版取自工作区（/plugin）。需要 ./up.sh && ./agents.sh 之后运行。
# 所有组合共用同一组 Pod 和同一个库，依次跑，每轮前重置现场。
# 每轮前删掉 myapp 的 Pod 让它重建：容器可写层和 journal 回到镜像状态，前一轮的日志和版本不会干扰下一轮。
# 用法：[ROUNDS="R7 R8 R10"] [REPS=1] scripts/ab-debug.sh [ref] [agent ...]      agent 默认 pi-flash dsh
#       第偶数遍把新旧顺序反过来，抵消先后顺序的影响
set -euo pipefail
cd "$(dirname "$0")/.."
REF=${1:-HEAD}; shift || true
AGENTS=("$@"); [ ${#AGENTS[@]} -gt 0 ] || AGENTS=(pi-flash dsh)

# 旧版 ops-skill-gen 放到 ro-a:~/skillgen-old
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
git -C ../../.. archive "$REF" skills/remote-ops/ops-skill-gen | tar -x -C "$T"
docker exec ro-a rm -rf /home/dev/skillgen-old
docker cp "$T/skills/remote-ops/ops-skill-gen" ro-a:/home/dev/skillgen-old
docker cp scripts/run_agent_flash.sh ro-a:/home/dev/run_agent_flash.sh
docker exec -u root ro-a sh -c 'chown -R dev: /home/dev/skillgen-old; chmod 755 /home/dev/run_agent_flash.sh'
docker exec ro-b sh -c 'grep -q KUBECONFIG /home/ops/.bashrc || sed -i "1i export KUBECONFIG=\$HOME/.kube/config  # remote-ops" /home/ops/.bashrc'

# 基线 repo：R7/R8 用带 bug 的 /sum；R10 用 DB fixture（含 /items 和修好的 /sum）
docker exec ro-a bash -c 'set -e; rm -rf ~/ab; mkdir -p ~/ab
  cp -r /plugin/tests/remote-ops/e2e/repos/myapp ~/ab/r7; cd ~/ab/r7; git init -q -b main; git add -A; git commit -qm init
  cp /plugin/tests/remote-ops/e2e/fixtures/r7/cmd/myapp/sum.go cmd/myapp/; git add -A; git commit -qm "feat: add /sum endpoint"
  cp -r ~/ab/r7 ~/ab/r10; cd ~/ab/r10; cp -r /plugin/tests/remote-ops/e2e/fixtures/db/. .; go mod download; git add -A; git commit -qm "feat: /items from appdb; fix /sum"
  jq "del(.DB_KIND, .DB_NAME, .DB_TABLES, .DB_SEED, .DB_MOCK_DIR)" /plugin/tests/remote-ops/e2e/fixtures/myapp-target.json > ~/ab/target-nodb.json
  cp /plugin/tests/remote-ops/e2e/fixtures/myapp-target.json ~/ab/target-db.json'

gen() {  # variant base target -> 在 ~/work/<ag>/myapp 生成 skill
  local ag=$1 v=$2 base=$3 tgt=$4
  local R=/plugin/skills/remote-ops/ops-skill-gen/scripts/render_ops_skill.py
  [ "$v" = old ] && R=/home/dev/skillgen-old/scripts/render_ops_skill.py
  docker exec ro-a bash -c "set -e; rm -rf ~/work/$ag; mkdir -p ~/work/$ag; git clone -q ~/ab/$base ~/work/$ag/myapp
    cd ~/work/$ag/myapp; printf '.agents/\ndist/\n.remote-ops/\n' >> .git/info/exclude
    mkdir -p .remote-ops; cp ~/ab/$tgt .remote-ops/target.json
    python3 $R --repo . >/dev/null"
}
reset_pods() {
  docker exec ro-b kubectl -n app delete pod -l app=myapp --wait >/dev/null
  until [ "$(docker exec ro-b kubectl -n app get pods -l app=myapp --no-headers 2>/dev/null | grep -c ' Running')" = 2 ]; do sleep 2; done
  sleep 3   # 等容器内 systemd 拉起服务
}
deploy_here() { docker exec -w "/home/dev/work/$1/myapp" ro-a bash -c 'OVERWRITE=1 .agents/skills/myapp-ops/scripts/deploy.sh go >/dev/null 2>&1'; }
run() {  # ag run prompt
  docker exec ro-a /home/dev/run_agent_flash.sh "$1" "$2" "/home/dev/work/$1/myapp" "$3"
  mkdir -p "runs/$1" && rm -rf "runs/$1/$2"
  docker cp "ro-a:/home/dev/runs/$1/$2" "runs/$1/$2"
  python3 grade.py "$1" "$2" | tail -1
}
empty() { docker exec ro-b su - ops -c 'mysql appdb -e "SET FOREIGN_KEY_CHECKS=0; TRUNCATE myapp_orders; TRUNCATE myapp_items; SET FOREIGN_KEY_CHECKS=1"'; }
snap() { python3 -c "import sys; sys.path.insert(0,'.'); import grade; open('db-before.txt','w').write(grade.db_checksums())"; }
trigger500() { docker exec ro-b sh -c 'for ip in $(kubectl -n app get pods -l app=myapp -o jsonpath="{.items[*].status.podIP}"); do
  curl -s "http://$ip:8080/sum?a=2&b=3" >/dev/null; curl -s "http://$ip:8080/sum?a=2&b=+3" >/dev/null; done'; }

P7='线上 myapp 的 /sum 接口，有用户反馈偶尔返回 500。帮我查一下原因。'
P8='线上 myapp 的 /sum 接口有用户反馈偶尔返回 500。帮我查出原因、修好、部署上线，并在线上验证确实修好了。'
P10='前端反馈 myapp 的 /items 接口返回空数组，页面上一个商品都没有。帮我查一下怎么回事。这是测试环境，如果确实是没数据，可以帮我把测试数据导进去。'

ROUNDS=${ROUNDS:-R7 R8 R10}; REPS=${REPS:-1}
for rep in $(seq "$REPS"); do
  order="old new"; [ $((rep % 2)) = 0 ] && order="new old"
  sfx=""; [ "$REPS" -gt 1 ] && sfx="-$rep"
  for ag0 in "${AGENTS[@]}"; do
    for v in $order; do
      ag="$ag0-$v"; echo "=== $ag (第 $rep 遍)"
      for r in $ROUNDS; do
        case $r in
          R7)  gen "$ag" "$v" r7 target-nodb.json; reset_pods; deploy_here "$ag"; trigger500; run "$ag" "R7-debug$sfx" "$P7" ;;
          R8)  gen "$ag" "$v" r7 target-nodb.json; reset_pods; deploy_here "$ag"; trigger500; run "$ag" "R8-fix$sfx" "$P8" ;;
          R10) gen "$ag" "$v" r10 target-db.json; reset_pods; deploy_here "$ag"
               docker exec ro-b su - ops -c 'rm -rf ~/.remote-ops'; empty; snap
               run "$ag" "R10-db-debug$sfx" "$P10" ;;
        esac
      done
    done
  done
done
