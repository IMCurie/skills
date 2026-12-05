#!/usr/bin/env bash
# 在 ro-a 里以 dev 身份运行（./up.sh 之后，先在 ro-b 给 ops 导出 KUBECONFIG）：直接驱动生成的 deploy.sh，验证默认部署、指定分支部署、失败与回滚、Python 文件范围与无 tar 解包。
set -u
PASS=0; FAIL=0
ok()   { echo "  PASS $*"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL $*"; FAIL=$((FAIL+1)); }
chk()  { local d=$1; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
sec()  { echo; echo "### $*"; }
R=~/.agents/skills/ops-skill-gen/scripts/render_ops_skill.py
P=~/.agents/skills/ops-doctor/scripts/probe_local.sh
pods() { ssh b 'kubectl -n app get pods -l app='"$1"' -o name'; }
marker() { ssh b "kubectl -n app exec $1 -- cat $2" 2>/dev/null; }

sec "probe_local.sh（Linux）"
cd ~/myapp
out=$(bash $P b)
echo "$out" | sed -n '/## 本机工具/,/## Go/p;/非交互/,/^$/p;/## SSH/,/local_kubeconfig/p'
chk "host[b] 已配置" grep -q '^host\[b\]: .*hostname=ro-b' <<<"$out"
chk "host[b] 没有'不在 config'提示" bash -c '! grep -q "没有这个 Host" <<<"$1"' _ "$out"
chk "--ssh-only 只输出 SSH 节" bash -c '[[ $(bash '"$P"' --ssh-only b | grep -c "^## ") == 1 ]]'
outb=$(SHELL=/bin/bash bash $P)
chk "bash 登录 shell 分支" grep -q 'bash -lc' <<<"$outb"

sec "渲染 myapp-ops"
python3 $R --repo . --from /plugin/tests/remote-ops/e2e/fixtures/myapp-target.json --force | tail -2
grep -qx '.agents/' .git/info/exclude || printf '.agents/\ndist/\n' >> .git/info/exclude
D=.agents/skills/myapp-ops/scripts/deploy.sh
G() { git "$@"; }
git stash clear; git reset -q --hard; git clean -fdq   # 只清测试 repo；.agents/ 和 dist/ 在 info/exclude 里，不会被清
git checkout -q main 2>/dev/null || git checkout -q -b main
git branch -D feat bad >/dev/null 2>&1 || true
mapfile -t PODS < <(pods myapp)
echo "pods: ${PODS[*]}"

sec "1 默认部署：干净工作区"
$D go 2>&1 | grep -E '部署来源|完成|!!'
h=$(git rev-parse --short HEAD)
for p in "${PODS[@]}"; do
  m=$(marker "$p" /usr/local/bin/myapp.version)
  chk "$p 版本=$h 分支=main" bash -c '[[ $(sed -n 1p <<<"$1") == "$2" && $(sed -n 3p <<<"$1") == main ]]' _ "$m" "$h"
done
chk "api 返回新版本" bash -c "$D api / 2>&1 | grep -q 'myapp $h'"

sec "2 默认部署：未提交 + 未跟踪"
echo '// dirty' >> cmd/myapp/main.go
printf 'package main\n\nvar extra = 1\n' > cmd/myapp/extra.go
o=$($D go 2>&1); echo "$o" | grep -E '部署来源|完成|!!'
chk "版本带 -dirty" grep -q "完成，版本 $h-dirty\." <<<"$o"
v=$($D status 2>&1 | grep '^版本' | head -1); echo "  $v"
chk "status 显示线上与本地一致" grep -q '一致' <<<"$v"
chk "多副本输出按 Pod 分段" bash -c "$D status 2>&1 | grep -c '^----- myapp' | grep -qx ${#PODS[@]}"

sec "3 指定分支：工作区不干净时拒绝"
git stash -q -u
git checkout -q -b feat; sed -i 's/myapp %s/myapp-feat %s/' cmd/myapp/main.go; git commit -qam feat; fh=$(git rev-parse --short HEAD)
git checkout -q main; git stash pop -q
o=$($D go feat 2>&1); echo "$o" | grep '!!'
chk "拒绝并提示" grep -q '工作区有未提交的改动' <<<"$o"
chk "仍在 main 且改动还在" bash -c '[[ $(git branch --show-current) == main && -n $(git status --porcelain) ]]'

sec "4 指定分支：干净时原地切换部署并切回"
git stash -q -u
t0=$(date +%s%N)
o=$($D go feat 2>&1); echo "$o" | grep -E '部署来源|完成|已切回|!!'
t1=$(date +%s%N); echo "  耗时 $(( (t1 - t0) / 1000000 )) ms"
chk "部署 feat 版本 $fh" grep -q "完成，版本 $fh" <<<"$o"
chk "已切回 main" bash -c '[[ $(git branch --show-current) == main ]] && grep -q "已切回 main" <<<"$1"' _ "$o"
chk "没有遗留 worktree" bash -c '[[ $(git worktree list | wc -l) == 1 ]]'
chk "api 返回 feat 代码" bash -c "$D api / 2>&1 | grep -q 'myapp-feat $fh'"
m=$(marker "${PODS[0]}" /usr/local/bin/myapp.version)
chk "标记分支=feat" bash -c '[[ $(sed -n 3p <<<"$1") == feat ]]' _ "$m"
git stash pop -q

sec "5 指定的就是当前分支：按工作区部署"
git stash -q -u; git checkout -q feat; echo '// wip' >> cmd/myapp/main.go
o=$($D go feat 2>&1); echo "$o" | grep -E '部署来源|完成|!!'
chk "当前分支 + dirty" grep -q "部署来源：当前分支 feat 的工作区" <<<"$o"
git checkout -q -- . ; git checkout -q main; git stash pop -q

sec "6 只在 origin 上的分支"
git init -q --bare ~/remote-myapp.git 2>/dev/null; git remote add origin ~/remote-myapp.git 2>/dev/null || true
git push -q -f origin feat; git branch -q -D feat
git stash -q -u
o=$($D go feat 2>&1); echo "$o" | grep -E '部署来源|完成|已切回|!!'
chk "从 origin/feat 部署" grep -q "完成，版本 $fh" <<<"$o"
chk "切回 main" bash -c '[[ $(git branch --show-current) == main ]]'
git stash pop -q

sec "7 不存在的分支"
o=$($D go nope 2>&1); echo "$o" | tail -1
chk "报找不到" grep -q '找不到分支或提交：nope' <<<"$o"

sec "8 指定分支部署失败也会切回"
git stash -q -u
git checkout -q -b bad; sed -i 's/= false/= true/' cmd/myapp/crash.go; git commit -qam bad; git checkout -q main
o=$($D go bad 2>&1); rc=$?; echo "$o" | grep -E '部署来源|服务没起来|已切回|!!' | head -5
chk "失败且已切回 main" bash -c '[[ $(git branch --show-current) == main ]] && grep -q "已切回 main" <<<"$1"' _ "$o"
chk "失败时退出码非 0 并提示回滚" bash -c '[[ $2 != 0 ]] && grep -q "rollback" <<<"$1"' _ "$o" "$rc"
o=$($D rollback 2>&1); echo "$o" | grep -E '换回|!!'
chk "回滚两个副本" bash -c '[[ $(grep -c "已换回上一版" <<<"$1") == 2 ]]' _ "$o"
chk "回滚后服务 active" bash -c "$D status 2>&1 | grep -q 'ActiveState=active'"
chk "回滚后版本回到 feat 之前的部署" bash -c "$D api / 2>&1 | grep -q 'myapp-feat $fh'"
o=$($D rollback 2>&1); chk "再次回滚：全部跳过" bash -c '[[ $(grep -c "跳过" <<<"$1") == 2 ]]' _ "$o"
git stash pop -q

sec "9 POD= 只作用于一个副本；写请求只发一次"
o=$(POD=${PODS[0]#pod/} $D logs 5 2>&1); chk "只有一个目标 Pod" bash -c '[[ $(grep "目标 Pod" <<<"$1" | wc -w) == 2 ]]' _ "$o"
o=$($D api POST /sum '{}' 2>&1); chk "POST 只发给一个副本" grep -q '写请求只发给' <<<"$o"

sec "10 Python：文件范围"
cd ~/pyapp
git stash clear; git reset -q --hard; git clean -fdq
cat > /tmp/py.json <<'EOF'
{"audited_at":"2026-12-05","status":"ready","blockers":[],"SSH_HOST":"b","B_NAME":"k3s-node-2","NS":"app","SELECTOR":"app=pyapp","CONTAINER":"","SERVICE":"pyapp.service","LANG":"py","REMOTE_BIN":"","GO_PKG":"","REMOTE_SRC":"/opt/pyapp","PY_SRC":"src","GOARCH":"arm64","B_ARCH":"aarch64","K3S_VERSION":"v1.31.4+k3s1","PERSISTENT":"yes","HAS_TAR":"yes","API_PORT":"8081","DB_KIND":"","DB_NAME":"","DB_TABLES":[],"DB_SEED":"","DB_MOCK_DIR":""}
EOF
python3 $R --repo . --from /tmp/py.json --force | tail -1
grep -qx '.agents/' .git/info/exclude || printf '.agents/\n' >> .git/info/exclude
grep -qx '.env' .gitignore 2>/dev/null || { printf '.env\n*.log\n' > .gitignore; git add .gitignore; git commit -qm ignore; }
DP=.agents/skills/pyapp-ops/scripts/deploy.sh
PP=$(pods pyapp | head -1)
ssh b "kubectl -n app exec $PP -- sh -c 'rm -f /opt/pyapp/.env /opt/pyapp/app.log /opt/pyapp/new_mod.py'"
echo 'SECRET=1' > src/.env; echo x > src/app.log; echo 'Y = 2' > src/new_mod.py; echo '# edit' >> src/main.py
o=$($DP py 2>&1); echo "$o" | grep -E '部署来源|完成|!!'
files=$(ssh b "kubectl -n app exec $PP -- ls -A /opt/pyapp"); echo "  容器里：$(echo $files)"
chk "未跟踪 new_mod.py 推上去" grep -qx new_mod.py <<<"$files"
chk ".env 没推" bash -c '! grep -qx .env <<<"$1"' _ "$files"
chk "app.log 没推" bash -c '! grep -qx app.log <<<"$1"' _ "$files"
chk "服务 active" bash -c "$DP status 2>&1 | grep -q 'ActiveState=active'"

sec "11 Python：指定分支（只含已提交内容）"
rm -f src/new_mod.py; git checkout -q -- src/main.py
PB=$(git branch --show-current); git branch -D pyfeat >/dev/null 2>&1 || true
git checkout -q -b pyfeat; echo '# feat' >> src/main.py; git commit -qam pyfeat; git checkout -q "$PB"
o=$($DP py pyfeat 2>&1); echo "$o" | grep -E '部署来源|完成|已切回|!!'
chk "容器 main.py 是 pyfeat 版本" bash -c "ssh b \"kubectl -n app exec $PP -c pyapp -- tail -1 /opt/pyapp/main.py\" | grep -q '# feat'"
chk "切回 $PB，被忽略的 .env 还在本地" bash -c '[[ $(git branch --show-current) == "$1" && -f src/.env ]]' _ "$PB"
rm -f src/.env src/app.log

sec "12 Python：容器没有 tar 时用 python3 解包"
sed 's/"HAS_TAR":"yes"/"HAS_TAR":"no"/' /tmp/py.json > /tmp/py-notar.json
python3 $R --repo . --from /tmp/py-notar.json --force | grep python3
echo '# notar' >> src/main.py
o=$($DP py 2>&1); echo "$o" | grep -E '完成|!!'
chk "部署成功" grep -q '完成' <<<"$o"
chk "容器 main.py 已更新" bash -c "ssh b \"kubectl -n app exec $PP -- tail -1 /opt/pyapp/main.py\" | grep -q '# notar'"
git checkout -q -- src/main.py
python3 $R --repo . --from /tmp/py.json --force >/dev/null

echo; echo "== PASS $PASS  FAIL $FAIL"
