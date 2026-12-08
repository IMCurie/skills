#!/usr/bin/env bash
# {{SERVICE}} 的部署与排查入口，由 ops-skill-gen 于 {{GEN_DATE}} 生成。子命令见 deploy.sh help。
# 本机编译或打包 → ssh 到 {{B_NAME}} 用 kubectl exec 推进 Pod → 容器内 systemctl 重启 → 看日志。
# 每个副本只发起一次 kubectl exec（上传、校验、备份、替换、重启、检查合在一个容器内脚本里），多副本并行。
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

# ===== 目标配置 =====
SSH_HOST='{{SSH_HOST}}'           # {{B_NAME}} 的 ssh 别名
B_NAME='{{B_NAME}}'
B_ARCH='{{B_ARCH}}'
K3S_VERSION='{{K3S_VERSION}}'
PERSISTENT='{{PERSISTENT}}'
NS='{{NS}}'
SELECTOR='{{SELECTOR}}'
CONTAINER='{{CONTAINER}}'         # 单容器 Pod 为空
SERVICE='{{SERVICE}}'
SERVICE_PEERS='{{SERVICE_PEERS}}' # 随主服务联动重启的伴随服务（空格分隔）；没有时为空
LANG_KIND='{{LANG}}'              # go 或 py
REMOTE_BIN='{{REMOTE_BIN}}'       # Go：容器内二进制
GO_PKG='{{GO_PKG}}'
GOARCH='{{GOARCH}}'
REMOTE_SRC='{{REMOTE_SRC}}'       # Python：容器内代码目录
PY_SRC='{{PY_SRC}}'
PY_BIN='{{PY_BIN}}'               # Python：本机语法检查用解释器（如 python3 或 python2 路径）
PY_UNPACK='{{PY_UNPACK}}'         # 容器内解包 Python 代码用 tar 还是 python
EXEC_QUIET='{{EXEC_QUIET}}'       # kubectl >= 1.28 时为 --quiet，低版本为空
API_PORT=${API_PORT:-{{API_PORT}}}
WAIT=${WAIT:-3}                   # 重启后等几秒再判断存活
DB_VIA='{{DB_VIA}}'               # host（在 {{B_NAME}} 宿主机执行）或 pod（在目标 Pod 容器内执行）
DB_HOST='{{DB_HOST}}'             # MySQL 地址；走 socket 时留空或 localhost
DB_PORT='{{DB_PORT}}'             # MySQL 端口；为空走默认端口
DB_SOCKET='{{DB_SOCKET}}'         # MySQL Unix socket 路径；为空走客户端默认配置
DB_USER='{{DB_USER}}'             # MySQL 用户；为空走 ~/.my.cnf 或默认用户
DB_PASS_CMD={{DB_PASS_CMD_SH}}    # 动态取密码命令（在 DB_VIA 对应环境执行）；为空走 ~/.my.cnf 或免密
DB_NAME='{{DB_NAME}}'             # MySQL 库名；为空表示本服务不涉及数据库
DB_TABLES='{{DB_TABLES}}'         # 本服务的表（不含迁移元表），写操作只允许动这些表
DB_SEED='{{DB_SEED}}'
DB_MOCK_DIR='{{DB_MOCK_DIR}}'
# ====================

if [[ $LANG_KIND == go ]]; then TARGET=$REMOTE_BIN; VERSION_FILE="$REMOTE_BIN.version"
else TARGET=$REMOTE_SRC; VERSION_FILE="$REMOTE_SRC/VERSION"; fi

MODE=${1:-help}
log() { echo "==> $*"; }
die() { echo "!! $*" >&2; exit 1; }

# ssh 连接复用：连续调用只握手一次
SSH=(ssh -o ControlMaster=auto -o "ControlPath=$HOME/.ssh/cm-ops-%C" -o ControlPersist=10m "$SSH_HOST")
rsh()  { "${SSH[@]}" "$(printf '%q ' "$@")"; }   # 在 {{B_NAME}} 上执行，参数逐个转义，stdin 透传
kctl() { rsh kubectl "$@"; }
Q_OPT=(); [[ -n "$EXEC_QUIET" ]] && Q_OPT=("$EXEC_QUIET")
C_OPT=(); [[ -n "$CONTAINER" ]] && C_OPT=(-c "$CONTAINER")
kx()  { local p=$1; shift; kctl -n "$NS" exec ${Q_OPT[@]+"${Q_OPT[@]}"}    "$p" ${C_OPT[@]+"${C_OPT[@]}"} -- "$@" </dev/null; }
kxi() { local p=$1; shift; kctl -n "$NS" exec ${Q_OPT[@]+"${Q_OPT[@]}"} -i "$p" ${C_OPT[@]+"${C_OPT[@]}"} -- "$@"; }

# ---------- 版本与部署来源 ----------
# 本地版本：HEAD 短哈希；工作区有会被部署的改动时加 -dirty.<改动指纹>，两份不同的改动版本号也不同
local_version() {
  local h untracked fp
  h=$(git rev-parse --short HEAD)
  if [[ $LANG_KIND == go ]]; then untracked=$(git ls-files --others --exclude-standard -- '*.go' ':!*_test.go' go.mod go.sum)
  else untracked=$(git ls-files --others --exclude-standard -- "$PY_SRC"); fi
  if git diff --quiet HEAD && [[ -z $untracked ]]; then echo "$h"; return; fi
  fp=$( { git diff HEAD; while IFS= read -r f; do [[ -n $f ]] && cat "$f"; done <<<"$untracked"; } | cksum | cut -d' ' -f1)
  printf '%s-dirty.%06x\n' "$h" "$((fp % 16777216))"
}

CUR_BRANCH=$(git symbolic-ref --short -q HEAD) || CUR_BRANCH=""
SRC_REF=""; [[ $MODE == go || $MODE == py ]] && SRC_REF=${2:-}
[[ -n $SRC_REF && $SRC_REF == "$CUR_BRANCH" ]] && SRC_REF=""   # 指定的就是当前分支：部署工作区
if [[ -n $SRC_REF ]]; then
  SRC_COMMIT=$(git rev-parse --verify -q "$SRC_REF^{commit}" || git rev-parse --verify -q "origin/$SRC_REF^{commit}") \
    || die "找不到分支或提交：${SRC_REF}（本地和 origin/${SRC_REF} 都没有；远端新推的分支先 git fetch）"
  VERSION=$(git rev-parse --short "$SRC_COMMIT"); BRANCH=$SRC_REF
else
  VERSION=$(local_version); BRANCH=${CUR_BRANCH:-"(detached)"}
fi

# 部署指定分支：原地切过去构建，构建完立即切回（失败也切回）。工作区必须干净，否则改动会被带进这次部署
BACK=""
switch_source() {
  if [[ -z $SRC_REF ]]; then log "部署来源：当前分支 ${BRANCH} 的工作区 @ ${VERSION}"; return; fi
  [[ $(local_version) != *-dirty* ]] || die "工作区有未提交的改动或会被部署的未跟踪文件，切到 ${SRC_REF} 会把它们带进这次部署。
   先提交或 git stash -u；或者不指定分支，直接部署当前工作区"
  if [[ -n $CUR_BRANCH ]]; then BACK="git switch -q $(printf %q "$CUR_BRANCH")"; else BACK="git switch -q --detach $(git rev-parse HEAD)"; fi
  if git show-ref -q --verify "refs/heads/$SRC_REF" || git show-ref -q --verify "refs/remotes/origin/$SRC_REF"; then
    git switch -q "$SRC_REF"            # 只有 origin 上有时，git 自动建同名跟踪分支
  else
    git switch -q --detach "$SRC_COMMIT"
  fi
  trap switch_back EXIT
  log "部署来源：分支 ${SRC_REF} @ $(git log -1 --format='%h %s' | cut -c1-80)（构建后切回 ${CUR_BRANCH:-原来的提交}）"
}
switch_back() {
  [[ -n $BACK ]] || return 0
  if eval "$BACK"; then log "已切回 ${CUR_BRANCH:-原来的提交}"; else echo "!! 切回失败，请手动执行：$BACK" >&2; fi
  BACK=""; trap - EXIT
}

# ---------- Pod ----------
declare -A POD_IP
find_pods() {
  PODS=()
  local name ip phase
  while read -r name ip phase; do
    [[ $phase == Running ]] || continue
    [[ -z ${POD:-} || $name == *"$POD"* ]] || continue
    PODS+=("$name"); POD_IP[$name]=$ip
  done < <(kctl -n "$NS" get pods -l "$SELECTOR" \
             -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.podIP}{" "}{.status.phase}{"\n"}{end}')
  [[ ${#PODS[@]} -gt 0 ]] || die "没有${POD:+名字包含 '$POD' 的} Running Pod：-n $NS -l ${SELECTOR}（$0 pods 看全部）"
  log "目标 Pod：${PODS[*]}"
}

# 对每个目标 Pod 并行执行同一个函数；多个 Pod 时输出按 Pod 分段打印，任一失败则返回非 0
on_pods() {
  [[ -n ${PODS+x} ]] || find_pods
  if [[ ${#PODS[@]} -eq 1 ]]; then "$@" "${PODS[0]}"; return; fi
  local tmp i rc=0 pids=()
  tmp=$(mktemp -d)
  for i in "${!PODS[@]}"; do "$@" "${PODS[$i]}" >"$tmp/$i" 2>&1 & pids+=($!); done
  for i in "${!PODS[@]}"; do
    wait "${pids[$i]}" || rc=1
    echo "----- ${PODS[$i]} -----"; cat "$tmp/$i"
  done
  rm -rf "$tmp"
  return $rc
}

# ---------- 容器内脚本（sh -c 的位置参数在各脚本开头说明） ----------
# 重启并判断存活。参数：主服务 等待秒数 [伴随服务（空格分隔）]
# 先 reset-failed：崩溃循环触发的启动频率限制不清掉的话，restart 会直接失败，回滚也救不回来
# 主服务起不来时不动伴随服务，避免把两个服务一起带进崩溃循环
RESTART_SH='svc=$1; wait=$2; peers=${3:-}
systemctl reset-failed "$svc" 2>/dev/null
t=$(date +%s)
systemctl restart "$svc" || echo "!! systemctl restart 返回失败"
sleep "$wait"
if ! systemctl is-active --quiet "$svc"; then
  echo "!! 服务没起来"; systemctl status "$svc" --no-pager -l; journalctl -u "$svc" --no-pager -n 100; exit 3
fi
echo "==> 服务运行中，重启后的日志："; journalctl -u "$svc" --no-pager --since "@$t" | tail -n 30
if [ -n "$peers" ]; then
  for p in $peers; do
    systemctl reset-failed "$p" 2>/dev/null
    systemctl restart "$p" || echo "!! systemctl restart $p 返回失败"
  done
  sleep "$wait"
  for p in $peers; do
    if ! systemctl is-active --quiet "$p"; then
      echo "!! 伴随服务 $p 没起来"; systemctl status "$p" --no-pager -l; journalctl -u "$p" --no-pager -n 50; exit 4
    fi
  done
  echo "==> 伴随服务运行中：$peers"
fi
exit 0
'
# Go：stdin 是二进制。参数：路径 字节数 版本 时间 分支，之后接 RESTART_SH 的参数
# 备份使用专属 .ops-prev 后缀，不覆盖容器里可能已存在的 .prev；这次没改到的 Pod 回滚时跳过
GO_SWAP_SH='bin=$1; size=$2
rm -f "$bin.ops-prev" "$bin.version.ops-prev"
cat > "$bin.new" || exit 1
got=$(wc -c < "$bin.new")
[ "$got" -eq "$size" ] || { echo "!! 上传不完整：$got/$size 字节"; rm -f "$bin.new"; exit 2; }
chmod 755 "$bin.new"
[ -f "$bin" ] && cp -f "$bin" "$bin.ops-prev"
[ -f "$bin.version" ] && cp -f "$bin.version" "$bin.version.ops-prev"
mv -f "$bin.new" "$bin"
printf "%s\n" "$3" "$4" "$5" > "$bin.version"
shift 5
'
# Python：stdin 是 tar.gz。参数：目录 解包方式 版本 时间 分支，之后接 RESTART_SH 的参数
PY_SWAP_SH='src=$1
rm -rf "$src.ops-prev"; mkdir -p "$src" && cp -a "$src" "$src.ops-prev" || exit 1
if [ "$2" = tar ]; then tar -C "$src" --no-same-owner -xzf - || exit 1
else
  py=$(command -v python3 || command -v python) || { echo "!! 容器里没有 tar 也没有 python"; exit 1; }
  "$py" -c "import sys,tarfile; tarfile.open(fileobj=getattr(sys.stdin,\"buffer\",sys.stdin), mode=\"r|gz\").extractall(sys.argv[1])" "$src" || exit 1
fi
find "$src" \( -name "*.pyc" -o -name "*.pyo" \) -delete 2>/dev/null || true
printf "%s\n" "$3" "$4" "$5" > "$src/VERSION"
shift 5
'
# 回滚。参数：部署路径 语言，之后接 RESTART_SH 的参数；这次部署没改到的 Pod 以 10 退出
ROLLBACK_SH='t=$1
if [ "$2" = go ]; then
  [ -f "$t.ops-prev" ] || { echo "最近一次部署没有改动这个 Pod，跳过"; exit 10; }
  mv -f "$t.ops-prev" "$t"
  if [ -f "$t.version.ops-prev" ]; then mv -f "$t.version.ops-prev" "$t.version"; else rm -f "$t.version"; fi
else
  [ -d "$t.ops-prev" ] || { echo "最近一次部署没有改动这个 Pod，跳过"; exit 10; }
  rm -rf "$t" && mv "$t.ops-prev" "$t"
fi
echo "==> 已换回上一版"
shift 2
'
# 状态快照。参数：主服务 版本文件 [伴随服务]
STATUS_SH='systemctl show "$1" --no-pager -p ActiveState -p SubState -p NRestarts -p ExecMainStatus -p ActiveEnterTimestamp -p MainPID
echo "online_version=$(sed -n 1p "$2" 2>/dev/null)"
echo "deployed=$(sed -n 2,3p "$2" 2>/dev/null | tr "\n" " ")"
for p in ${3:-}; do
  echo "peer[$p]: $(systemctl show "$p" --no-pager -p ActiveState -p SubState -p NRestarts -p MainPID | tr "\n" " ")"
done
echo "---- 最近 20 行日志"; journalctl -u "$1" --no-pager -n 20
'

# ---------- 会改动线上的子命令 ----------
deploy_go() {
  switch_source
  log "编译 ${GO_PKG}（${VERSION}，linux/${GOARCH}）"
  mkdir -p dist
  CGO_ENABLED=0 GOOS=linux GOARCH=$GOARCH go build -trimpath -ldflags "-s -w -X main.version=$VERSION" -o dist/app "$GO_PKG"
  switch_back
  SIZE=$(wc -c < dist/app)
  on_pods push_go
  log "完成，版本 $VERSION"
}
push_go() {
  log "[$1] 上传 → ${REMOTE_BIN}，替换并重启"
  kxi "$1" sh -c "$GO_SWAP_SH$RESTART_SH" sh "$REMOTE_BIN" "$SIZE" "$VERSION" "$(date '+%F %T')" "$BRANCH" "$SERVICE" "$WAIT" "$SERVICE_PEERS" \
    < dist/app || die "[$1] 部署失败。代码问题先修代码；需要先恢复服务：$0 rollback"
}

# 推送的 Python 文件（相对 PY_SRC）：git 跟踪的 + 未跟踪但没被 .gitignore 忽略的；排除字节码和被忽略文件
py_files() {
  local f
  git -C "$PY_SRC" ls-files -z -co --exclude-standard -- . | while IFS= read -r -d '' f; do
    if [[ -f "$PY_SRC/$f" && $f != *__pycache__/* && $f != *.pyc && $f != *.pyo ]]; then printf '%s\n' "$f"; fi
  done
}
deploy_py() {
  switch_source
  local pybin=${PY_BIN:-python3}
  log "语法检查并打包 ${PY_SRC}（${VERSION}，解释器 ${pybin}）"
  if "$pybin" -c 'import sys; sys.exit(0 if sys.version_info[0] >= 3 else 1)' 2>/dev/null; then
    PYTHONPYCACHEPREFIX=/tmp/pycache "$pybin" -m compileall -q "$PY_SRC" >/dev/null
  else
    "$pybin" -B -c 'import os, py_compile, sys
for r, _, fs in os.walk(sys.argv[1]):
  for f in fs:
    if f.endswith(".py"): py_compile.compile(os.path.join(r, f), "/tmp/py2check.pyc", doraise=True)' "$PY_SRC"
  fi
  mkdir -p dist
  py_files | tar -C "$PY_SRC" -czf dist/py.tgz -T -
  switch_back
  on_pods push_py
  log "完成，版本 $VERSION"
}
push_py() {
  log "[$1] 同步 → ${REMOTE_SRC}（覆盖写入，不删除多出的文件），重启"
  kxi "$1" sh -c "$PY_SWAP_SH$RESTART_SH" sh "$REMOTE_SRC" "$PY_UNPACK" "$VERSION" "$(date '+%F %T')" "$BRANCH" "$SERVICE" "$WAIT" "$SERVICE_PEERS" \
    < dist/py.tgz || die "[$1] 部署失败。代码问题先修代码；需要先恢复服务：$0 rollback"
}

rollback_one() {
  local rc=0
  kx "$1" sh -c "$ROLLBACK_SH$RESTART_SH" sh "$TARGET" "$LANG_KIND" "$SERVICE" "$WAIT" "$SERVICE_PEERS" || rc=$?
  [[ $rc == 0 || $rc == 10 ]] || die "[$1] 回滚后服务仍没起来：问题不在这次部署的代码，看上面的日志查环境"
}
restart_one() { kx "$1" sh -c "$RESTART_SH" sh "$SERVICE" "$WAIT" "$SERVICE_PEERS" || die "[$1] 服务没起来，看上面的日志"; }

# ---------- 只读子命令 ----------
show_status() {
  local out v
  out=$(kx "$1" sh -c "$STATUS_SH" sh "$SERVICE" "$VERSION_FILE" "$SERVICE_PEERS")
  printf '%s\n' "$out"
  v=$(sed -n 's/^online_version=//p' <<<"$out")
  if [[ $v == "$VERSION" ]]; then echo "版本：线上与本地一致（${VERSION}）"
  else echo "版本：线上 ${v:-无标记（还没用本脚本部署过）} ≠ 本地 ${VERSION}（分支 ${BRANCH}）"; fi
}
show_logs()  { kx "$1" journalctl -u "$SERVICE" --no-pager -n "$NLINES"; }
show_since() { kx "$1" journalctl -u "$SERVICE" --no-pager --since "$SINCE" ${UNTIL:+--until "$UNTIL"}; }
show_grep()  { kx "$1" journalctl -u "$SERVICE" --no-pager --since "$SINCE" | grep -i -- "$PATTERN" || echo "（没有匹配）"; }
show_unit()  { kx "$1" systemctl cat "$SERVICE" --no-pager; }
show_describe() { kctl -n "$NS" describe pod "$1" | tail -40; }
run_exec()   { kx "$1" "${EXEC_ARGS[@]}"; }

# ---------- 调服务接口 ----------
# 先在 {{B_NAME}} 上 curl Pod IP（业务容器里常常没有 curl）；节点上没有 curl 时在容器里访问 127.0.0.1，
# 依次用 curl、python3、python、wget。API_VIA=node|pod 强制走某一条路
API_PY='import sys
try:
    import urllib.request as u, urllib.error as ue
except ImportError:
    import urllib2 as u
    ue = u
m, url, body, hdr, ctype = sys.argv[1:6]
data = body.encode("utf-8") if (body and sys.version_info[0] >= 3) else (body or None)
r = u.Request(url, data=data)
r.get_method = lambda: m
if hdr:
    k, _, v = hdr.partition(":"); r.add_header(k.strip(), v.strip())
if body:
    r.add_header("Content-Type", ctype)
try:
    resp = u.urlopen(r, timeout=10)
except ue.HTTPError as e:
    resp = e
code = getattr(resp, "code", None) or resp.getcode()
reason = getattr(resp, "msg", "") or getattr(resp, "reason", "")
print("HTTP %s %s" % (code, reason))
print(str(resp.headers).strip()); print("")
raw = resp.read()
if sys.version_info[0] >= 3:
    print(raw.decode("utf-8", "replace"))
else:
    print(raw)'

call_api() {
  local pod=$1 out="" rc=0 via=${API_VIA:-auto} tool
  local copts=(-sS -i --max-time 10 -X "$API_METHOD")
  [[ -n ${API_HEADER:-} ]] && copts+=(-H "$API_HEADER")
  [[ -n $API_BODY ]] && copts+=(-H "Content-Type: $API_CTYPE" --data-binary "$API_BODY")
  if [[ $via != pod ]]; then
    local url="http://${POD_IP[$pod]}:$API_PORT$API_PATH"
    out=$("${SSH[@]}" "command -v curl >/dev/null || exit 127; curl $(printf '%q ' "${copts[@]}" "$url")" 2>&1) || rc=$?
    if [[ $rc == 127 ]]; then
      [[ $via == auto ]] || die "{{B_NAME}} 上没有 curl，去掉 API_VIA=node"
      via=pod; rc=0
    else
      log "[$pod] $API_METHOD ${url}（{{B_NAME}} 上 curl）"
    fi
  fi
  if [[ $via == pod ]]; then
    local url="http://127.0.0.1:$API_PORT$API_PATH"
    tool=$(kx "$pod" sh -c 'for t in curl python3 python wget; do command -v $t >/dev/null 2>&1 && { echo $t; break; }; done; true')
    log "[$pod] $API_METHOD ${url}（容器内 ${tool:-无工具}）"
    case "$tool" in
      curl)           out=$(kx "$pod" curl "${copts[@]}" "$url" 2>&1) || rc=$? ;;
      python3|python) out=$(kx "$pod" "$tool" -c "$API_PY" "$API_METHOD" "$url" "$API_BODY" "${API_HEADER:-}" "$API_CTYPE" 2>&1) || rc=$? ;;
      wget)           [[ $API_METHOD == GET && -z $API_BODY && -z ${API_HEADER:-} ]] \
                        || die "容器里只有 wget，只支持不带请求头的 GET；在 {{B_NAME}} 上装 curl 后改走节点"
                      out=$(kx "$pod" wget -qS -O- "$url" 2>&1) || rc=$? ;;
      *)              [[ ${API_VIA:-} == pod ]] && die "容器里没有 curl / python / wget，去掉 API_VIA=pod 改走 {{B_NAME}}"
                      die "{{B_NAME}} 上没有 curl，容器里也没有 curl / python / wget。在 {{B_NAME}} 上装 curl 即可" ;;
    esac
  fi
  printf '%s\n' "${out:0:20000}"
  [[ ${#out} -le 20000 ]] || echo "…（已截断，共 ${#out} 字节）"
  [[ $rc == 0 ]] || die "[$pod] 请求失败（退出码 ${rc}）。连不上时先 $0 status 看服务是否在跑、端口是不是 $API_PORT"
}

api_cmd() {
  local m; m=$(tr '[:lower:]' '[:upper:]' <<<"${1:-}")
  case "$m" in
    GET|HEAD|OPTIONS|POST|PUT|PATCH|DELETE) API_METHOD=$m; shift ;;
    *) API_METHOD=GET ;;
  esac
  [[ -n ${1:-} ]] || die "用法: $0 api [方法] <路径> [请求体]，例如 $0 api /healthz"
  API_PATH=$1; API_BODY=${2:-}; API_CTYPE=${API_CTYPE:-application/json}
  [[ $API_PATH == /* ]] || API_PATH="/$API_PATH"
  [[ -n $API_PORT ]] || die "不知道服务端口。这样指定：API_PORT=8080 $0 api $API_PATH"
  find_pods
  case "$API_METHOD" in GET|HEAD|OPTIONS) ;; *)   # 写请求只发一次
    [[ ${#PODS[@]} -eq 1 ]] || { PODS=("${PODS[0]}"); log "写请求只发给 ${PODS[0]}（POD=<名字> 可指定）"; } ;;
  esac
  on_pods call_api
}

# ---------- 数据库 ----------
DB_SNAP_DIR='$HOME/.remote-ops/db-snapshots/{{SERVICE_SLUG}}'   # 快照存在 {{B_NAME}} 上，由远端 shell 展开
DB_OUT_MAX=20000
DB_POD=""

need_db() { [[ -n $DB_NAME ]] || die "本服务不涉及数据库。需要时先跑 ops-doctor 确定本服务的表，再用 ops-skill-gen 重新生成"; }
ensure_db_pod() {
  [[ $DB_VIA == pod && -z $DB_POD ]] || return 0
  [[ -n ${PODS+x} ]] || find_pods
  DB_POD=${PODS[0]}
}
# 单行 POSIX sh 包装：按需执行 DB_PASS_CMD 设置 MYSQL_PWD（不占 stdin），再 exec mysql / mysqldump
MYSQL_SH='p=""; [ -n "$1" ] && { p=$(sh -c "$1" </dev/null) || exit 1; MYSQL_PWD=$(printf "%s\n" "$p" | head -n 1 | tr -d "\r\n"); export MYSQL_PWD; }; shift; exec mysql "$@"'
DUMP_SH='p=""; [ -n "$1" ] && { p=$(sh -c "$1" </dev/null) || exit 1; MYSQL_PWD=$(printf "%s\n" "$p" | head -n 1 | tr -d "\r\n"); export MYSQL_PWD; }; shift; cs=$(mysqldump --help 2>/dev/null | grep -q column-statistics && echo --column-statistics=0); exec mysqldump $cs --single-transaction --no-tablespaces --skip-comments "$@"'

# 生成在 {{B_NAME}} 上执行的数据库命令（按 DB_VIA 走宿主机或 kubectl exec 进容器），stdin/stdout 透传
db_b_cmd() {
  local sh_body=$1; shift
  local args=()
  [[ -n $DB_HOST ]] && args+=(-h "$DB_HOST")
  [[ -n $DB_PORT ]] && args+=(-P "$DB_PORT")
  [[ -n $DB_SOCKET ]] && args+=(-S "$DB_SOCKET")
  [[ -n $DB_USER ]] && args+=(-u "$DB_USER")
  args+=("$@")
  if [[ $DB_VIA == pod ]]; then
    printf '%q ' kubectl -n "$NS" exec ${Q_OPT[@]+"${Q_OPT[@]}"} -i "$DB_POD" ${C_OPT[@]+"${C_OPT[@]}"} -- sh -c "$sh_body" sh "$DB_PASS_CMD" "${args[@]}"
  else
    printf '%q ' sh -c "$sh_body" sh "$DB_PASS_CMD" "${args[@]}"
  fi
}
dbq() { "${SSH[@]}" "$(db_b_cmd "$MYSQL_SH" "$@")"; }
in_list() { local t out=""; for t in $DB_TABLES; do out+="${out:+,}'$t'"; done; echo "$out"; }
print_capped() {
  printf '%s\n' "${1:0:$DB_OUT_MAX}"
  [[ ${#1} -le $DB_OUT_MAX ]] || echo "…（已截断，共 ${#1} 字节。用 LIMIT 或更具体的 WHERE 缩小结果）"
}

# 只读查询：只接受一条 SELECT / SHOW / DESCRIBE / EXPLAIN / WITH，在只读事务里执行
db_query() {
  need_db; ensure_db_pod
  local sql=${1:-} kw out rc=0
  [[ -n $sql ]] || die "用法: $0 db \"SELECT … LIMIT 20\""
  sql=$(sed -E 's/[[:space:]]*;[[:space:]]*$//' <<<"$sql")
  [[ $sql != *";"* ]] || die "一次只执行一条语句（语句里不能有分号）"
  kw=$(awk 'NF {print toupper($1); exit}' <<<"$sql")
  case "$kw" in
    SELECT|SHOW|DESC|DESCRIBE|EXPLAIN|WITH) ;;
    *) die "db 只做只读查询。导入数据用 db-mock，清空重来用 db-reset" ;;
  esac
  out=$(dbq --table "$DB_NAME" -e "SET SESSION TRANSACTION READ ONLY; START TRANSACTION READ ONLY; $sql; ROLLBACK" </dev/null 2>&1) || rc=$?
  print_capped "$out"
  return $rc
}

db_tables() {
  need_db; ensure_db_pod
  local t sql="" fk
  for t in $DB_TABLES; do sql+="${sql:+ UNION ALL }SELECT '$t' AS 表, COUNT(*) AS 行数 FROM \`$t\`"; done
  dbq --table "$DB_NAME" -e "$sql" </dev/null
  fk=$(dbq -N "$DB_NAME" -e "SELECT CONCAT(table_schema,'.',table_name,'.',column_name,' -> ',referenced_table_name) FROM information_schema.key_column_usage WHERE referenced_table_schema='$DB_NAME' AND referenced_table_name IN ($(in_list)) AND NOT (table_schema='$DB_NAME' AND table_name IN ($(in_list)))" </dev/null)
  [[ -z $fk ]] || log "注意：其他服务或其他库的表有外键指向本服务的表，清空本服务的表会让它们失去关联：$fk"
}

# SQL 文件里会被写的表必须都是本服务的表
check_sql_file() {
  local f=$1 targets bad=() t
  [[ -f $f ]] || die "找不到 ${f}（路径相对 repo 根目录）"
  if grep -qiE '\b(drop|create|alter)[[:space:]]+(database|schema|user)\b|\bgrant\b|\brevoke\b|^[[:space:]]*use[[:space:]]' "$f"; then
    die "$f 里有库级或账号级语句（DROP/CREATE DATABASE、GRANT、USE 等），超出本服务的范围"
  fi
  # 去掉注释和 ON DUPLICATE KEY UPDATE，再抓写入关键字后面的表名
  targets=$(sed -E 's/--.*$//' "$f" | tr '\n' ' ' | sed -E 's#/\*([^*]|\*+[^*/])*\*+/##g; s/on[[:space:]]+duplicate[[:space:]]+key[[:space:]]+update//Ig' \
    | grep -oiE '\b(insert([[:space:]]+ignore)?([[:space:]]+into)?|replace([[:space:]]+into)?|update([[:space:]]+ignore)?|delete([[:space:]]+ignore)?[[:space:]]+from|truncate([[:space:]]+table)?|alter[[:space:]]+table|drop[[:space:]]+table([[:space:]]+if[[:space:]]+exists)?|create[[:space:]]+table([[:space:]]+if[[:space:]]+not[[:space:]]+exists)?|into[[:space:]]+table|rename[[:space:]]+table)[[:space:]]+`?[A-Za-z0-9_$.`]+' \
    | awk '{print $NF}' | tr -d '`' | sort -u)
  for t in $targets; do
    if [[ $t == *.* ]]; then [[ ${t%%.*} == "$DB_NAME" ]] || { bad+=("$t"); continue; }; t=${t#*.}; fi
    [[ " $DB_TABLES " == *" $t "* ]] || bad+=("$t")
  done
  [[ ${#bad[@]} -eq 0 ]] || die "$f 会写入不属于本服务的表：${bad[*]}。本服务的表只有：$DB_TABLES"
  [[ -n $targets ]] || log "注意：$f 里没有找到写入语句"
}

db_snapshot() {  # 参数：快照名
  need_db; ensure_db_pod
  local name f dump_cmd
  name=$(tr -c 'A-Za-z0-9_-' '_' <<<"${1:-manual}" | sed 's/_*$//')
  f="$DB_SNAP_DIR/$(date +%Y%m%d-%H%M%S)-$name.sql"
  log "[$DB_NAME] 快照本服务的表"
  # shellcheck disable=SC2086  # DB_TABLES 按空格拆成表名参数
  dump_cmd=$(db_b_cmd "$DUMP_SH" "$DB_NAME" $DB_TABLES)
  # shellcheck disable=SC2029  # 故意在远端展开 $HOME
  "${SSH[@]}" "mkdir -p $DB_SNAP_DIR && { $dump_cmd </dev/null > $f || { rm -f $f; exit 1; }; } \
    && ls -1t $DB_SNAP_DIR/*.sql | tail -n +21 | xargs -r rm -f && ls -lh $f | awk '{print \$5, \$9}'"
}

db_snapshots() { need_db; "${SSH[@]}" "ls -1t $DB_SNAP_DIR/*.sql 2>/dev/null | head -20" || true; }

db_restore() {  # 参数：快照文件名的一部分（默认最近一个）
  need_db; ensure_db_pod
  local f restore_cmd
  f=$("${SSH[@]}" "ls -1t $DB_SNAP_DIR/*.sql 2>/dev/null | grep -F -- $(printf '%q' "${1:-.sql}") | grep -v before-restore | head -1") || true
  [[ -n $f ]] || die "没有找到快照${1:+（匹配 $1）}。$0 db-snapshots 看全部快照"
  db_snapshot before-restore
  log "[$DB_NAME] 恢复快照 $f"
  restore_cmd=$(db_b_cmd "$MYSQL_SH" "$DB_NAME")
  "${SSH[@]}" "$restore_cmd < $(printf '%q' "$f")"
  db_tables
}

db_reset() {
  need_db; ensure_db_pod
  [[ -z $DB_SEED ]] || check_sql_file "$DB_SEED"
  db_snapshot before-reset
  log "[$DB_NAME] 清空本服务的表：$DB_TABLES"
  local t sql="SET FOREIGN_KEY_CHECKS=0;"
  for t in $DB_TABLES; do sql+=" TRUNCATE TABLE \`$t\`;"; done
  dbq "$DB_NAME" -e "$sql SET FOREIGN_KEY_CHECKS=1;" </dev/null
  if [[ -n $DB_SEED ]]; then
    log "[$DB_NAME] 导入种子数据 $DB_SEED"
    dbq "$DB_NAME" < "$DB_SEED" || die "导入失败（上面是 MySQL 的报错），表已清空。恢复到清空之前：$0 db-restore before-reset"
  fi
  db_tables
}

db_mock() {  # 参数：repo 里的 SQL 文件
  need_db
  local f=${1:-}
  if [[ -z $f ]]; then
    echo "可用的 mock 数据：$(ls -1 ${DB_MOCK_DIR:+"$DB_MOCK_DIR"/*.sql} ${DB_SEED:+"$DB_SEED"} 2>/dev/null | tr '\n' ' ')"
    echo "用法: $0 db-mock <文件>"; return 0
  fi
  ensure_db_pod
  check_sql_file "$f"
  db_snapshot "before-mock-$(basename "$f" .sql)"
  log "[$DB_NAME] 导入 $f"
  dbq "$DB_NAME" < "$f" || die "导入失败（上面是 MySQL 的报错），报错前的语句已生效。撤销：$0 db-restore before-mock-$(basename "$f" .sql)"
  db_tables
}

usage() {
  cat <<EOF
用法: [POD=<Pod 名片段>] $0 <子命令>      POD= 只作用于名字含该片段的副本

改动线上:
  $LANG_KIND [分支]        部署当前工作区（含未提交和未跟踪的改动）；给分支名则部署该分支最新提交
  rollback          撤销最近一次部署
  restart           只重启服务
  api <方法> <路径> [请求体]   POST/PUT/PATCH/DELETE 只发给一个副本

只读:
  status            服务状态、重启次数、退出码、线上版本 vs 本地版本、最近 20 行日志
  logs [行数]       最近日志，默认 200 行
  since <起> [止]   按时间段看日志，如 since "10 min ago"
  grep <关键字> [起]  在日志里搜关键字（不区分大小写），默认最近 1 小时
  api [GET] <路径>  每个副本各调一次。环境变量 API_HEADER、API_CTYPE、API_VIA=node|pod、API_PORT
  pods | describe | events | unit | exec <命令...>
EOF
  [[ -n $DB_NAME ]] && cat <<EOF

数据库 ${DB_NAME}（本服务的表：${DB_TABLES}）:
  db "<SQL>"        只读查询    db-tables  本服务各表行数
  db-mock [文件]    导入 mock SQL（不带参数列出文件）
  db-reset          清空本服务的表并导入 ${DB_SEED:-（无种子数据）}
  db-restore [快照] 恢复快照，默认最近一个    db-snapshot [名字] / db-snapshots
  写命令执行前自动快照，只允许写本服务的表
EOF
  return 0
}

case "$MODE" in
  go|py)    [[ $MODE == "$LANG_KIND" ]] || die "这是 $LANG_KIND 项目：$0 $LANG_KIND"
            "deploy_$MODE" ;;
  rollback) on_pods rollback_one ;;
  restart)  on_pods restart_one ;;
  status)   on_pods show_status ;;
  logs)     NLINES=${2:-200}; on_pods show_logs ;;
  since)    SINCE=${2:?用法: $0 since <起> [止]}; UNTIL=${3:-}; on_pods show_since ;;
  grep)     PATTERN=${2:?用法: $0 grep <关键字> [起]}; SINCE=${3:-1 hour ago}; on_pods show_grep ;;
  pods)     kctl -n "$NS" get pods -l "$SELECTOR" -o wide ;;
  describe) on_pods show_describe ;;
  events)   kctl -n "$NS" get events --sort-by=.lastTimestamp | tail -20 ;;
  unit)     on_pods show_unit ;;
  exec)     shift; [[ $# -gt 0 ]] || die "用法: $0 exec <命令...>"; EXEC_ARGS=("$@"); on_pods run_exec ;;
  api)      shift; api_cmd "$@" ;;
  db)            db_query "${2:-}" ;;
  db-tables)     db_tables ;;
  db-snapshot)   db_snapshot "${2:-manual}" ;;
  db-snapshots)  db_snapshots ;;
  db-mock)       db_mock "${2:-}" ;;
  db-reset)      db_reset ;;
  db-restore)    db_restore "${2:-}" ;;
  help|-h|--help) usage ;;
  *)        usage; exit 1 ;;
esac
