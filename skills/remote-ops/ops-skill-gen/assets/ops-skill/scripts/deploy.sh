#!/usr/bin/env bash
# 由 ops-skill-gen 于 {{GEN_DATE}} 生成，变量为当时探查到的实际值。本机和 {{B_NAME}} 都是 Linux。
# 本机编译 -> 推进 {{B_NAME}} 上 Pod 的容器里 -> 容器内 systemctl 重启服务 -> 看日志
# 默认通过 ssh 在 {{B_NAME}} 上执行 kubectl；若本机已配好 kubectl，运行时设 KUBE_HOST= 改用本地。
# 任意目录下执行都会先切到 repo 根目录。子命令见文件末尾的 usage，或执行 deploy.sh help。
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel 2>/dev/null || pwd)"

# ===== 探查得到的配置 =====
NS='{{NS}}'                       # Pod 所在 namespace
SELECTOR='{{SELECTOR}}'           # 用 label 找 Pod（Pod 重建后名字会变）
CONTAINER='{{CONTAINER}}'         # Pod 里只有一个容器时为空
SERVICE='{{SERVICE}}'             # 容器内 systemd 的服务名
LANG_KIND='{{LANG}}'              # go 或 py
REMOTE_BIN='{{REMOTE_BIN}}'       # Go：容器内二进制路径
REMOTE_SRC='{{REMOTE_SRC}}'       # Python：容器内代码目录
GO_PKG='{{GO_PKG}}'               # Go main 包路径
PY_SRC='{{PY_SRC}}'               # 本地 Python 源码目录
GOARCH=${GOARCH:-{{GOARCH}}}      # {{B_NAME}} 的架构
SUM_CMD='{{SUM_CMD}}'             # 容器里用来校验上传结果的命令；为空表示容器里没有，跳过校验
PY_SYNC='{{PY_SYNC}}'             # Python 同步方式：tar（容器有 tar）或 cat（逐个文件写入）
API_PORT=${API_PORT:-{{API_PORT}}}  # 服务监听的端口（探查自服务进程的 socket），api 子命令用
WAIT=${WAIT:-3}                   # 重启后等几秒再检查状态
# 数据库：{{B_NAME}} 本机上的 MySQL 5.7 / 8.0（不在 Pod 里），所有服务的表都在同一个库里
DB_NAME='{{DB_NAME}}'             # 为空表示本服务不涉及数据库
DB_TABLES='{{DB_TABLES}}'         # 本服务的表，空格分隔。写操作只允许动这些表
DB_SEED='{{DB_SEED}}'             # db-reset 清空后导入的种子数据（repo 里的 SQL 文件）
DB_MOCK_DIR='{{DB_MOCK_DIR}}'     # db-mock 用的 mock 数据目录（repo 里的 SQL 文件）
DB_SSH=${DB_SSH:-{{SSH_HOST}}}    # 数据库所在机器的 ssh 别名；账号密码来自那台机器上的 ~/.my.cnf
# ==========================

# 线上版本标记：部署时写入，version 子命令读取
if [[ $LANG_KIND == go ]]; then VERSION_FILE="$REMOTE_BIN.version"; else VERSION_FILE="$REMOTE_SRC/VERSION"; fi

MODE=${1:-help}
log() { echo "==> $*"; }
die() { echo "!! $*" >&2; exit 1; }

# 部署来源：默认是当前分支的工作区，已提交、未提交和未跟踪（未被 .gitignore 忽略）的改动一起部署；
# go|py 后面跟分支名时，原地切到该分支部署它的最新提交，结束后（含失败）切回原分支
SRC_REF=""; [[ $MODE == go || $MODE == py ]] && SRC_REF=${2:-}
SRC_COMMIT=""

# 本地版本：HEAD 短哈希。编译和打包用的是工作区，有未提交的改动（含会被打包的新文件）时
# 加 -dirty.<改动指纹>：内容不同的两份未提交改动，版本号也不同
local_version() {
  local h untracked fp
  h=$(git rev-parse --short HEAD 2>/dev/null) || { date +%Y%m%d%H%M%S; return; }
  if [[ $LANG_KIND == go ]]; then untracked=$(git ls-files --others --exclude-standard -- '*.go' ':!*_test.go' go.mod go.sum)
  else untracked=$(git ls-files --others --exclude-standard -- "$PY_SRC"); fi
  if git diff --quiet HEAD && [[ -z "$untracked" ]]; then echo "$h"; return; fi
  fp=$( { git diff HEAD; while IFS= read -r f; do [[ -n "$f" ]] && cat "$f"; done <<<"$untracked"; } | cksum | cut -d' ' -f1)
  printf '%s-dirty.%06x\n' "$h" "$((fp % 16777216))"
}
CUR_BRANCH=$(git symbolic-ref --short -q HEAD 2>/dev/null) || CUR_BRANCH=""
[[ -n "$SRC_REF" && "$SRC_REF" == "$CUR_BRANCH" ]] && SRC_REF=""   # 指定的就是当前分支：按默认方式部署工作区
if [[ -n "$SRC_REF" ]]; then
  SRC_COMMIT=$(git rev-parse --verify -q "$SRC_REF^{commit}" || git rev-parse --verify -q "origin/$SRC_REF^{commit}") \
    || die "找不到分支或提交：${SRC_REF}（本地和 origin/${SRC_REF} 都没有；远端新推的分支先执行 git fetch）"
  VERSION=$(git rev-parse --short "$SRC_COMMIT")
  BRANCH=$SRC_REF
else
  VERSION=$(local_version)
  BRANCH=${CUR_BRANCH:-"(detached)"}
fi
DEPLOYER="$(git config user.email 2>/dev/null || id -un)/$(hostname)"

# 部署指定分支：原地切过去，只改写两个分支间不同的文件，Go 的增量编译缓存照常命中；退出时（含失败）切回原分支。
# 工作区必须是干净的，否则未提交的改动会被带进这次部署
prepare_source() {
  if [[ -z "$SRC_REF" ]]; then
    if [[ $VERSION == *-dirty* ]]; then log "部署来源：当前分支 ${BRANCH} 的工作区，含未提交的改动，线上版本记为 ${VERSION}"
    else log "部署来源：当前分支 ${BRANCH} @ ${VERSION}"; fi
    return 0
  fi
  [[ $(local_version) != *-dirty* ]] || die "工作区有未提交的改动或会被部署的未跟踪文件，切到 ${SRC_REF} 会把它们带进这次部署。
   先提交或 git stash -u；或者不指定分支，直接部署当前工作区"
  local back
  if [[ -n "$CUR_BRANCH" ]]; then back="git switch -q $(printf %q "$CUR_BRANCH")"
  else back="git switch -q --detach $(git rev-parse HEAD)"; fi
  if git show-ref -q --verify "refs/heads/$SRC_REF" || git show-ref -q --verify "refs/remotes/origin/$SRC_REF"; then
    git switch -q "$SRC_REF" || die "切换到分支 ${SRC_REF} 失败"   # 只有 origin 上有时，git 会自动建同名跟踪分支
  else
    git switch -q --detach "$SRC_COMMIT" || die "切换到 ${SRC_REF} 失败"
  fi
  trap "$back && echo '==> 已切回 ${CUR_BRANCH:-原来的提交}' || echo '!! 切回 ${CUR_BRANCH:-原来的提交} 失败，请手动执行：$back' >&2" EXIT
  log "部署来源：分支 ${SRC_REF} @ $(git log -1 --format='%h %s' | cut -c1-80)（已临时切换，部署后切回 ${CUR_BRANCH:-原来的提交}）"
}

# kubectl 在哪执行：KUBE_HOST=<ssh 别名> 表示通过 ssh 在 {{B_NAME}} 上执行；留空则用本机的 kubectl
KUBE_HOST=${KUBE_HOST-{{KUBE_HOST}}}
kctl() {
  if [[ -n "$KUBE_HOST" ]]; then
    # printf %q 逐个转义参数，防止经过 ssh 时被远端 shell 拆错；stdin 会透传给远端
    ssh "$KUBE_HOST" "kubectl $(printf '%q ' "$@")"
  else
    kubectl "$@"
  fi
}

C_OPT=(); [[ -n "$CONTAINER" ]] && C_OPT=(-c "$CONTAINER")
# --quiet 去掉 kubectl 自己的提示（例如 Pod 有 init 容器时的 Defaulted container…），报错和退出码照常
kx()  { local p=$1; shift; kctl -n "$NS" exec --quiet    "$p" ${C_OPT[@]+"${C_OPT[@]}"} -- "$@" </dev/null; }  # 不带 stdin
kxi() { local p=$1; shift; kctl -n "$NS" exec --quiet -i "$p" ${C_OPT[@]+"${C_OPT[@]}"} -- "$@"; }             # 带 stdin（传文件）

find_pods() {
  PODS=()
  local p
  while IFS= read -r p; do [[ -n "$p" ]] && PODS+=("$p"); done < <(kctl -n "$NS" get pods -l "$SELECTOR" \
    --field-selector=status.phase=Running -o name)
  [[ ${#PODS[@]} -gt 0 ]] || die "没找到 Running 的 Pod：-n $NS -l ${SELECTOR}（执行 $0 pods 看全部 Pod）"
  if [[ -n "${POD:-}" ]]; then  # POD=<名字的一部分>：只针对这一个 Pod
    local keep=()
    for p in "${PODS[@]}"; do [[ $p == *"$POD"* ]] && keep+=("$p"); done
    [[ ${#keep[@]} -gt 0 ]] || die "没有名字包含 '$POD' 的 Running Pod（执行 $0 pods 看全部 Pod）"
    PODS=("${keep[@]}")
  fi
  log "目标 Pod：${PODS[*]}"
}

# 对每个 Running 的 Pod 执行同一个函数
each_pod() { find_pods; local pod; for pod in "${PODS[@]}"; do "$@" "$pod"; done; }

# 线上版本标记：第 1 行版本，第 2 行部署人，第 3 行部署时间，第 4 行分支
write_marker() { printf '%s\n%s\n%s\n%s\n' "$VERSION" "$DEPLOYER" "$(date '+%F %T %Z')" "$BRANCH" | kxi "$1" sh -c "cat > '$VERSION_FILE'"; }
read_marker()  { kx "$1" cat "$VERSION_FILE" 2>/dev/null || true; }

# 线上跑的是别人部署的、这次要部署的代码里没有的版本时（同事没推送的提交、同事带未提交改动的构建、
# 同事别的分支），部署会把它覆盖掉。先停下来让用户确认。自己部署过的版本（包括切分支前的）随时可覆盖。
check_overwrite() {
  [[ "${OVERWRITE:-}" == 1 ]] && return 0
  local pod m remote by base foreign=()
  for pod in "${PODS[@]}"; do
    m=$(read_marker "$pod"); remote=$(sed -n 1p <<<"$m" | tr -d '[:space:]'); by=$(sed -n 2p <<<"$m")
    [[ -z "$remote" || "$remote" == "$VERSION" ]] && continue
    [[ -n "$by" && "$by" == "$DEPLOYER" ]] && continue
    base=${remote%%-dirty*}
    if [[ $remote == *-dirty* ]]; then
      [[ -z "$by" ]] && continue
    elif git merge-base --is-ancestor "$base" "${SRC_COMMIT:-HEAD}" 2>/dev/null; then
      continue
    fi
    foreign+=("${pod}：${remote}（${by:-部署人未知}）")
  done
  [[ ${#foreign[@]} -eq 0 ]] || die "线上是别人部署的版本，且不包含在这次要部署的代码里（同事没推送的提交、未提交的改动，或别的分支），这次部署会覆盖它：
     ${foreign[*]}
   先告诉用户；用户确认要覆盖时执行：OVERWRITE=1 $0 $LANG_KIND"
}

restart_svc() {
  local pod=$1
  log "[$pod] systemctl restart $SERVICE"
  # 之前的崩溃循环可能已触发 systemd 的启动频率限制（Start request repeated too quickly），
  # 不清掉的话 restart 会直接失败，回滚也救不回来
  kx "$pod" systemctl reset-failed "$SERVICE" 2>/dev/null || true
  kx "$pod" systemctl restart "$SERVICE" || log "[$pod] systemctl restart 返回失败，下面检查服务状态"
  sleep "$WAIT"
  if kx "$pod" systemctl is-active --quiet "$SERVICE"; then
    log "[$pod] 服务运行中，最近日志："
    kx "$pod" journalctl -u "$SERVICE" --no-pager -n 30 || true
  else
    log "[$pod] 服务没起来"
    kx "$pod" systemctl status "$SERVICE" --no-pager -l || true
    kx "$pod" journalctl -u "$SERVICE" --no-pager -n 100 || true
    if [[ $MODE == rollback ]]; then
      die "回滚后服务仍没起来（${pod}）：问题不在这次部署的代码，看上面的日志排查环境，或者告诉用户"
    fi
    die "服务没起来（${pod}）。代码问题先修代码；需要先恢复服务时执行：$0 rollback"
  fi
}

# ---------- 会改动线上的子命令 ----------

# 回滚的语义是“撤销最近一次部署”。部署开始前清掉所有 Pod 上旧的备份，
# 这样中途失败时，没被这次部署改动的 Pod 不会在回滚时被换成更早的版本。
clear_prev() {
  local pod
  for pod in "${PODS[@]}"; do
    if [[ $LANG_KIND == go ]]; then kx "$pod" rm -f "$REMOTE_BIN.prev" "$VERSION_FILE.prev"
    else kx "$pod" rm -rf "$REMOTE_SRC.prev"; fi
  done
}

deploy_go() {
  prepare_source
  log "编译 Go ($VERSION, linux/$GOARCH)"
  mkdir -p dist
  CGO_ENABLED=0 GOOS=linux GOARCH="$GOARCH" \
    go build -trimpath -ldflags "-s -w -X main.version=$VERSION" -o dist/app "$GO_PKG"
  local sum=""; [[ -n "$SUM_CMD" ]] && sum=$("$SUM_CMD" dist/app | cut -d' ' -f1)
  find_pods
  check_overwrite
  clear_prev
  local pod
  for pod in "${PODS[@]}"; do
    log "[$pod] 上传 → $REMOTE_BIN"
    kxi "$pod" sh -c "cat > '$REMOTE_BIN.new' && chmod 755 '$REMOTE_BIN.new'" < dist/app
    if [[ -n "$SUM_CMD" ]]; then
      [[ $(kx "$pod" "$SUM_CMD" "$REMOTE_BIN.new" | cut -d' ' -f1) == "$sum" ]] \
        || die "[$pod] 上传后校验不一致"
    else
      log "[$pod] 容器里没有 sha256sum / md5sum，跳过校验"
    fi
    # 先备份，再用 mv 原子替换（直接覆盖正在运行的二进制会报 Text file busy）
    kx "$pod" sh -c "[ -f '$REMOTE_BIN' ] && cp -f '$REMOTE_BIN' '$REMOTE_BIN.prev'; \
      [ -f '$VERSION_FILE' ] && cp -f '$VERSION_FILE' '$VERSION_FILE.prev'; mv -f '$REMOTE_BIN.new' '$REMOTE_BIN'"
    write_marker "$pod"
    restart_svc "$pod"
  done
  log "完成，版本 $VERSION"
}

# 要推送的 Python 文件（相对 PY_SRC）：git 跟踪的 + 未跟踪但没被 .gitignore 忽略的，与版本号统计的改动范围一致。
# 被忽略的文件（.env、日志、本地配置等）不会推进容器。不是 git repo 时退回目录下的全部文件
py_files() {
  local d="$PY_SRC" f
  if git -C "$d" rev-parse >/dev/null 2>&1; then
    git -C "$d" ls-files -z -co --exclude-standard -- . | while IFS= read -r -d '' f; do
      [[ -f "$d/$f" && $f != *__pycache__/* ]] && printf '%s\n' "$f"   # -c 会列出已删除的跟踪文件，跳过
    done
  else
    (cd "$d" && find . -type f -not -path '*/__pycache__/*' -not -path './.venv/*' -not -path './.git/*' | sed 's#^\./##')
  fi
}

deploy_py() {
  prepare_source
  log "语法检查（用本机的 python3）"
  PYTHONPYCACHEPREFIX=/tmp/pycache python3 -m compileall -q "$PY_SRC"   # .pyc 不写进 repo
  find_pods
  check_overwrite
  clear_prev
  local pod
  for pod in "${PODS[@]}"; do
    log "[$pod] 备份 $REMOTE_SRC → $REMOTE_SRC.prev"
    kx "$pod" sh -c "rm -rf '$REMOTE_SRC.prev'; mkdir -p '$REMOTE_SRC' && cp -a '$REMOTE_SRC' '$REMOTE_SRC.prev'"
    log "[$pod] 同步代码（覆盖写入，不删除容器里多出的文件）"
    if [[ $PY_SYNC == tar ]]; then
      py_files | tar -C "$PY_SRC" -czf - -T - \
        | kxi "$pod" tar -C "$REMOTE_SRC" --no-same-owner -xzf -
    else
      # 容器里没有 tar：逐个文件流式写入，文件多时较慢
      local f
      while IFS= read -r f; do
        kxi "$pod" sh -c "mkdir -p \"\$(dirname '$REMOTE_SRC/$f')\" && cat > '$REMOTE_SRC/$f'" < "$PY_SRC/$f"
      done < <(py_files)
    fi
    write_marker "$pod"
    restart_svc "$pod"
  done
  log "完成，版本 $VERSION"
}

rollback() {
  local what=${1:-$LANG_KIND} pod done_n=0
  [[ $what == go || $what == py ]] || die "用法: $0 rollback [go|py]"
  find_pods
  for pod in "${PODS[@]}"; do
    if [[ $what == go ]]; then
      kx "$pod" test -f "$REMOTE_BIN.prev" || { log "[$pod] 最近一次部署没有改动这个 Pod，跳过"; continue; }
      kx "$pod" sh -c "mv -f '$REMOTE_BIN.prev' '$REMOTE_BIN' && \
        { [ -f '$VERSION_FILE.prev' ] && mv -f '$VERSION_FILE.prev' '$VERSION_FILE' || rm -f '$VERSION_FILE'; }"
    else
      kx "$pod" test -d "$REMOTE_SRC.prev" || { log "[$pod] 最近一次部署没有改动这个 Pod，跳过"; continue; }
      kx "$pod" sh -c "rm -rf '$REMOTE_SRC' && mv '$REMOTE_SRC.prev' '$REMOTE_SRC'"
    fi
    log "[$pod] 已换回上一版"
    restart_svc "$pod"
    done_n=$((done_n + 1))
  done
  [[ $done_n -gt 0 ]] || die "没有可回滚的 Pod：最近一次部署之后已经回滚过，或者还没用本脚本部署过"
}

# ---------- 只读子命令 ----------

show_status() {
  local pod=$1
  kx "$pod" systemctl status "$SERVICE" --no-pager -l || true
  kx "$pod" systemctl show "$SERVICE" -p ActiveState -p NRestarts -p ActiveEnterTimestamp -p MainPID --no-pager || true
}

show_version() {
  local pod=$1 m remote who br
  m=$(read_marker "$pod"); remote=$(sed -n 1p <<<"$m" | tr -d '[:space:]')
  who=$(sed -n '2,3p' <<<"$m" | paste -sd ' ' -); br=$(sed -n 4p <<<"$m")
  echo "[$pod] 线上版本：${remote:-未知（没有版本标记：还没用本脚本部署过，或者已回滚到首次部署之前）}${br:+，分支 $br}${who:+（$who 部署）}；本地：${VERSION}，分支 ${BRANCH:-?}（-dirty 表示有未提交的改动）"
  if [[ -n "$remote" && "$remote" == "$VERSION" ]]; then echo "[$pod] 一致"; else echo "[$pod] 不一致"; fi
}

show_logs()  { log "[$1] journalctl -u $SERVICE -n $NLINES"; kx "$1" journalctl -u "$SERVICE" --no-pager -n "$NLINES"; }
show_since() {
  local args=(--since "$SINCE"); [[ -n "$UNTIL" ]] && args+=(--until "$UNTIL")
  log "[$1] journalctl -u $SERVICE --since '$SINCE'${UNTIL:+ --until '$UNTIL'}"
  kx "$1" journalctl -u "$SERVICE" --no-pager "${args[@]}"
}
show_grep()  {
  log "[$1] 日志中包含“${PATTERN}”的行（--since '$SINCE'）"
  # grep 在本机执行，容器里不需要有 grep
  kx "$1" journalctl -u "$SERVICE" --no-pager --since "$SINCE" | grep -i -- "$PATTERN" || echo "（没有匹配）"
}
# ---------- 调服务接口 ----------
# 优先在 {{B_NAME}} 上用 curl 访问 Pod IP：业务容器里常常没有 curl。
# 不行时在容器里访问 127.0.0.1，依次用 curl、python3、wget。API_VIA=node|pod 可以强制走某一条路。
API_FAILED=0
API_PY='import sys, urllib.request as u
m, url, body, hdr, ctype = sys.argv[1:6]
r = u.Request(url, data=body.encode() if body else None, method=m)
if hdr:
    k, _, v = hdr.partition(":"); r.add_header(k.strip(), v.strip())
if body:
    r.add_header("Content-Type", ctype)
try:
    resp = u.urlopen(r, timeout=10)
except u.HTTPError as e:
    resp = e
print("HTTP", resp.getcode(), resp.reason)
print(str(resp.headers).strip()); print()
print(resp.read().decode(errors="replace"))'

call_api() {
  local pod=$1 path=$API_PATH out rc=0 via=${API_VIA:-auto} tool ip
  [[ $path == /* ]] || path="/$path"
  local copts=(-sS -i --max-time 10 -X "$API_METHOD")
  [[ -n "${API_HEADER:-}" ]] && copts+=(-H "$API_HEADER")
  [[ -n "$API_BODY" ]] && copts+=(-H "Content-Type: $API_CTYPE" --data-binary "$API_BODY")

  if [[ $via != pod && -n "$KUBE_HOST" ]] && ssh "$KUBE_HOST" 'command -v curl' >/dev/null 2>&1; then
    ip=$(kctl -n "$NS" get "$pod" -o jsonpath='{.status.podIP}')
    log "[$pod] $API_METHOD http://$ip:$API_PORT${path}（在 {{B_NAME}} 上用 curl）"
    out=$(ssh "$KUBE_HOST" "curl $(printf '%q ' "${copts[@]}" "http://$ip:$API_PORT$path")" 2>&1) || rc=$?
  elif [[ $via == node ]]; then
    die "API_VIA=node 需要 {{B_NAME}} 上有 curl，且 KUBE_HOST 不为空"
  else
    tool=$(kx "$pod" sh -c 'for t in curl python3 wget; do command -v $t >/dev/null 2>&1 && { echo $t; exit; }; done' 2>/dev/null) || true
    local url="http://127.0.0.1:$API_PORT$path"
    if [[ -z "$tool" ]]; then
      if [[ $via == pod ]]; then die "容器里没有 curl / python3 / wget，没法在容器里调用接口。去掉 API_VIA=pod，改走 {{B_NAME}}"
      else die "{{B_NAME}} 上没有 curl，容器里也没有 curl / python3 / wget，没法调用接口。在 {{B_NAME}} 上装 curl 即可"; fi
    fi
    log "[$pod] $API_METHOD ${url}（在容器里用 ${tool}）"
    case "$tool" in
      curl)    out=$(kx "$pod" curl "${copts[@]}" "$url" 2>&1) || rc=$? ;;
      python3) out=$(kx "$pod" python3 -c "$API_PY" "$API_METHOD" "$url" "$API_BODY" "${API_HEADER:-}" "$API_CTYPE" 2>&1) || rc=$? ;;
      wget)    [[ $API_METHOD == GET && -z "$API_BODY" && -z "${API_HEADER:-}" ]] \
                 || die "容器里只有 wget，只支持不带请求头的 GET；在 {{B_NAME}} 上装 curl 后改走节点"
               out=$(kx "$pod" wget -qS -O- "$url" 2>&1) || rc=$? ;;
    esac
  fi
  printf '%s\n' "${out:0:20000}"
  [[ ${#out} -le 20000 ]] || echo "…（已截断，共 ${#out} 字节）"
  if [[ $rc -ne 0 ]]; then
    API_FAILED=1
    log "[$pod] 请求失败（退出码 ${rc}）。连不上时先看 $0 status 服务是否在跑、端口是不是 $API_PORT"
  fi
}

api_cmd() {
  shift
  local write=0 m
  [[ ${1:-} == --write ]] && { write=1; shift; }
  m=$(printf '%s' "${1:-}" | tr '[:lower:]' '[:upper:]')
  case "$m" in
    GET|HEAD|OPTIONS|POST|PUT|PATCH|DELETE) API_METHOD=$m; shift ;;
    *) API_METHOD=GET ;;
  esac
  [[ -n "${1:-}" ]] || die "用法: $0 api [--write] [方法] <路径> [请求体]，例如 $0 api /healthz"
  API_PATH=$1; API_BODY=${2:-}
  API_CTYPE=${API_CTYPE:-application/json}
  [[ -n "$API_PORT" ]] || die "不知道服务端口（生成时没探查到）。这样指定：API_PORT=8080 $0 api $API_PATH"
  local writes=0
  if [[ $API_METHOD != GET && $API_METHOD != HEAD && $API_METHOD != OPTIONS ]]; then
    writes=1
    [[ $write == 1 ]] || die "$API_METHOD 可能改动线上数据。先向用户说明要调用什么、会改什么，用户同意后加 --write：$0 api --write $API_METHOD $API_PATH ..."
  fi
  find_pods
  if [[ $writes == 1 ]]; then
    # 写请求只发一次，不在每个副本上重复
    [[ ${#PODS[@]} -eq 1 ]] || { PODS=("${PODS[0]}"); log "写请求只发给一个 Pod：${PODS[0]}（POD=<名字> 可以指定）"; }
  fi
  local pod; for pod in "${PODS[@]}"; do call_api "$pod"; done
  [[ $API_FAILED == 0 ]]
}

# ---------- 数据库 ----------
DB_SNAP_DIR='$HOME/.remote-ops/db-snapshots/{{SERVICE_SLUG}}'   # 快照存在数据库那台机器上（由远端 shell 展开）
DB_OUT_MAX=20000

need_db() {
  [[ -n "$DB_NAME" ]] || die "本服务不涉及数据库（生成时没有确定本服务的表）。确实要用时，先跑 ops-doctor 确定本服务的表，再重新生成"
}
# 在 DB_SSH 上执行 mysql；参数逐个转义，stdin 透传（导入 SQL 文件用）
dbq() { ssh "$DB_SSH" "mysql $(printf '%q ' "$@")"; }
in_list() { local t out=""; for t in $DB_TABLES; do out+="${out:+,}'$t'"; done; echo "$out"; }
is_own_table() { [[ " $DB_TABLES " == *" $1 "* ]]; }
print_capped() {
  printf '%s\n' "${1:0:$DB_OUT_MAX}"
  [[ ${#1} -le $DB_OUT_MAX ]] || echo "…（已截断，共 ${#1} 字节。用 LIMIT 或更具体的 WHERE 缩小结果）"
}

# 只读查询：只接受一条 SELECT / SHOW / DESCRIBE / EXPLAIN，并在只读事务里执行
db_query() {
  need_db
  local sql=${1:-} kw out rc=0
  [[ -n "$sql" ]] || die "用法: $0 db \"SELECT … LIMIT 20\""
  sql=$(sed -E 's/[[:space:]]*;[[:space:]]*$//' <<<"$sql")
  [[ $sql != *";"* ]] || die "一次只执行一条语句（语句里不能有分号）"
  kw=$(awk 'NF {print toupper($1); exit}' <<<"$sql")
  case "$kw" in
    SELECT|SHOW|DESC|DESCRIBE|EXPLAIN|WITH) ;;
    *) die "db 只做只读查询（SELECT / SHOW / DESCRIBE / EXPLAIN）。导入数据用 db-mock，清空重来用 db-reset，见 $0 help" ;;
  esac
  log "[$DB_NAME] ${sql}（只读事务）"
  out=$(dbq --table "$DB_NAME" -e "SET SESSION TRANSACTION READ ONLY; START TRANSACTION READ ONLY; $sql; ROLLBACK" 2>&1) || rc=$?
  print_capped "$out"
  return $rc
}

db_tables() {
  need_db
  log "[$DB_NAME] 本服务的表（行数是精确计数）"
  local t sql=""
  for t in $DB_TABLES; do sql+="${sql:+ UNION ALL }SELECT '$t' AS 表, COUNT(*) AS 行数 FROM \`$t\`"; done
  dbq --table "$DB_NAME" -e "$sql"
  log "库里其他服务的表（只读，写操作不允许动）：$(dbq -N "$DB_NAME" -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$DB_NAME' AND table_name NOT IN ($(in_list))") 张"
  local fk
  fk=$(dbq -N "$DB_NAME" -e "SELECT CONCAT(table_name,'.',column_name,' -> ',referenced_table_name) FROM information_schema.key_column_usage
        WHERE table_schema='$DB_NAME' AND referenced_table_name IN ($(in_list)) AND table_name NOT IN ($(in_list))")
  [[ -z "$fk" ]] || log "注意：其他服务的表有外键引用本服务的表，清空本服务的表会让它们的数据失去关联：$fk"
}

# 写操作之前的检查：SQL 文件里会被写的表必须都是本服务的表
check_sql_file() {
  local f=$1 targets bad=() t
  [[ -f "$f" ]] || die "找不到 ${f}（路径相对 repo 根目录）"
  if grep -qiE '\b(drop|create|alter)[[:space:]]+(database|schema|user)\b|\bgrant\b|\brevoke\b|^[[:space:]]*use[[:space:]]' "$f"; then
    die "$f 里有库级或账号级的语句（DROP/CREATE DATABASE、GRANT、USE 等），超出本服务的范围"
  fi
  # 去掉注释和 ON DUPLICATE KEY UPDATE，再抓关键字后面的表名
  targets=$(sed -E 's/--.*$//' "$f" | tr '\n' ' ' | sed -E 's#/\*([^*]|\*+[^*/])*\*+/##g; s/on[[:space:]]+duplicate[[:space:]]+key[[:space:]]+update//Ig' \
    | grep -oiE '\b(insert([[:space:]]+ignore)?([[:space:]]+into)?|replace([[:space:]]+into)?|update([[:space:]]+ignore)?|delete([[:space:]]+ignore)?[[:space:]]+from|truncate([[:space:]]+table)?|alter[[:space:]]+table|drop[[:space:]]+table([[:space:]]+if[[:space:]]+exists)?|create[[:space:]]+table([[:space:]]+if[[:space:]]+not[[:space:]]+exists)?|into[[:space:]]+table|rename[[:space:]]+table)[[:space:]]+`?[A-Za-z0-9_$.`]+' \
    | awk '{print $NF}' | tr -d '`' | sort -u)
  for t in $targets; do
    if [[ $t == *.* ]]; then [[ ${t%%.*} == "$DB_NAME" ]] || { bad+=("$t"); continue; }; t=${t#*.}; fi
    is_own_table "$t" || bad+=("$t")
  done
  [[ ${#bad[@]} -eq 0 ]] || die "$f 会写入不属于本服务的表：${bad[*]}。本服务的表只有：$DB_TABLES"
  [[ -n "$targets" ]] || log "注意：$f 里没有找到写入语句"
}

need_write() {
  [[ $DB_WRITE == 1 ]] || die "$1 会改动库 $DB_NAME 里的数据（这个库所有服务共用）。先告诉用户要做什么、影响哪些表，用户同意后加 --write：$0 $MODE --write ${2:-}"
}

db_snapshot() {  # 参数：快照名
  need_db
  local name f
  name=$(tr -c 'A-Za-z0-9_-' '_' <<<"${1:-manual}" | sed 's/_*$//')
  f="$DB_SNAP_DIR/$(date +%Y%m%d-%H%M%S)-$name.sql"
  log "[$DB_NAME] 快照本服务的表（存到 $DB_SSH 上）"
  # shellcheck disable=SC2029  # 故意在远端展开 $HOME
  # 8.0 的 mysqldump 连 5.7 服务端时要关掉列统计（5.7 的 mysqldump 不认识这个选项，所以按需加）
  ssh "$DB_SSH" "cs=\$(mysqldump --help 2>/dev/null | grep -q column-statistics && echo --column-statistics=0); mkdir -p $DB_SNAP_DIR \
    && mysqldump \$cs --single-transaction --no-tablespaces --skip-comments $(printf '%q ' "$DB_NAME" $DB_TABLES) > $f \
    && ls -1t $DB_SNAP_DIR/*.sql | tail -n +21 | xargs -r rm -f && ls -lh $f | awk '{print \$5, \$9}'"
}

db_snapshots() { need_db; ssh "$DB_SSH" "ls -1t $DB_SNAP_DIR/*.sql 2>/dev/null | head -20" || true; }

db_restore() {  # 参数：快照文件名的一部分（默认最近一个）
  need_db; need_write db-restore "${1:-}"
  local f
  f=$(ssh "$DB_SSH" "ls -1t $DB_SNAP_DIR/*.sql 2>/dev/null | grep -F -- $(printf '%q' "${1:-.sql}") | grep -v before-restore | head -1") || true
  [[ -n "$f" ]] || die "没有找到快照${1:+（匹配 $1）}。$0 db-snapshots 看全部快照"
  db_snapshot before-restore
  log "[$DB_NAME] 恢复快照 $f"
  ssh "$DB_SSH" "mysql $(printf '%q' "$DB_NAME") < $(printf '%q' "$f")"
  db_tables
}

db_reset() {
  need_db; need_write db-reset
  [[ -z "$DB_SEED" ]] || check_sql_file "$DB_SEED"
  db_snapshot before-reset
  log "[$DB_NAME] 清空本服务的表：$DB_TABLES"
  local t sql="SET FOREIGN_KEY_CHECKS=0;"
  for t in $DB_TABLES; do sql+=" TRUNCATE TABLE \`$t\`;"; done
  dbq "$DB_NAME" -e "$sql SET FOREIGN_KEY_CHECKS=1;"
  if [[ -n "$DB_SEED" ]]; then
    log "[$DB_NAME] 导入种子数据 $DB_SEED"
    dbq "$DB_NAME" < "$DB_SEED" || die "导入失败（上面是 MySQL 的报错），表已清空。恢复到清空之前：$0 db-restore --write before-reset"
  else
    log "没有配置种子数据（DB_SEED），表已清空"
  fi
  db_tables
}

db_mock() {  # 参数：repo 里的 SQL 文件
  need_db
  local f=${1:-}
  if [[ -z "$f" ]]; then
    echo "可用的 mock 数据：$(ls -1 ${DB_MOCK_DIR:+"$DB_MOCK_DIR"/*.sql} ${DB_SEED:+"$DB_SEED"} 2>/dev/null | tr '\n' ' ')"
    echo "用法: $0 db-mock --write <文件>"; return 0
  fi
  check_sql_file "$f"
  need_write db-mock "$f"
  db_snapshot "before-mock-$(basename "$f" .sql)"
  log "[$DB_NAME] 导入 $f"
  dbq "$DB_NAME" < "$f" || die "导入失败（上面是 MySQL 的报错）。报错之前的语句已经生效；撤销这次导入：$0 db-restore --write before-mock-$(basename "$f" .sql)"
  db_tables
}

show_unit()     { log "[$1] systemctl cat $SERVICE"; kx "$1" systemctl cat "$SERVICE" --no-pager; }
show_describe() { log "kubectl describe $1（最后 40 行）"; kctl -n "$NS" describe "$1" | tail -40; }
run_exec()      { log "[$1] ${EXEC_ARGS[*]}"; kx "$1" "${EXEC_ARGS[@]}"; }

usage() {
  cat <<EOF
用法: $0 <子命令>

会改动线上（会重启 ${SERVICE}）:
  $LANG_KIND [分支]             编译 / 打包并部署。默认部署当前分支的工作区（含未提交和未跟踪的改动）；
                        给出分支名时部署该分支的最新提交，不影响当前工作区。
                        线上是别人部署的版本时会停下，确认后加 OVERWRITE=1
  rollback [$LANG_KIND]         换回上一版并重启
  restart               只重启服务，不换代码

只读:
  status                服务状态、重启次数、启动时间
  version               线上运行的版本和本地 HEAD 是否一致
  logs [行数]           最近的日志，默认 200 行
  since <起> [止]       按时间段看日志，例如 since "10 min ago"，或 since "2026-12-04 10:00" "2026-12-04 10:30"
  grep <关键字> [起]    在日志里搜关键字（不区分大小写），默认最近 1 小时
  pods                  所有匹配 $SELECTOR 的 Pod，含节点、重启次数、存活时间
  describe              Pod 详情（含 Events）的最后 40 行
  events                namespace $NS 里最近 20 条事件
  unit                  容器内 $SERVICE 的 unit 文件
  exec <命令...>        在容器里执行一条只读命令，例如 exec cat /etc/hosts
  api [方法] <路径> [请求体]
                        调用服务的 HTTP 接口（端口 ${API_PORT}），每个副本各调一次，例如 api /healthz
                        GET 以外的方法要加 --write，且只发给一个 Pod，例如 api --write POST /jobs '{"id":1}'
                        环境变量：API_HEADER='Authorization: …'、API_CTYPE、API_VIA=node|pod、API_PORT
EOF
  [[ -n "$DB_NAME" ]] && cat <<EOF

数据库（{{B_NAME}} 本机上的库 ${DB_NAME}，所有服务共用；本服务的表：${DB_TABLES}）:
  db "<SQL>"            只读查询，只接受一条 SELECT / SHOW / DESCRIBE / EXPLAIN，在只读事务里执行
  db-tables             本服务各表的行数，以及其他服务的表是否有外键指向本服务的表
  db-snapshot [名字]    把本服务的表导出成快照（存在数据库那台机器上，保留最近 20 个）
  db-snapshots          列出快照
  db-mock --write <文件>      导入 repo 里的 mock SQL（只允许写本服务的表；不带参数时列出可用文件）
  db-reset --write            清空本服务的表，再导入种子数据 $DB_SEED
  db-restore --write [快照]   恢复到某个快照（默认最近一个）
  三个 --write 命令执行前都会自动快照，可以用 db-restore 撤销
EOF
  cat <<EOF

所有子命令都可以加 POD=<Pod 名的一部分> 只针对一个 Pod，例如 POD=7x9k $0 logs 50（部署和回滚除外）
EOF
}

case "$MODE" in
  go|py|rollback) [[ -z "${POD:-}" ]] || die "部署和回滚总是作用于全部副本（避免副本之间版本不一致），去掉 POD= 再执行" ;;
esac

case "$MODE" in
  go|py)    [[ $MODE == "$LANG_KIND" ]] || die "这个服务是 $LANG_KIND 项目，请执行：$0 $LANG_KIND"
            "deploy_$MODE" ;;
  rollback) rollback "${2:-}" ;;
  restart)  each_pod restart_svc ;;
  status)   each_pod show_status ;;
  version)  each_pod show_version ;;
  logs)     NLINES=${2:-200}; each_pod show_logs ;;
  since)    SINCE=${2:?用法: $0 since <起> [止]}; UNTIL=${3:-}; each_pod show_since ;;
  grep)     PATTERN=${2:?用法: $0 grep <关键字> [起]}; SINCE=${3:-1 hour ago}; each_pod show_grep ;;
  pods)     kctl -n "$NS" get pods -l "$SELECTOR" -o wide ;;
  describe) each_pod show_describe ;;
  events)   kctl -n "$NS" get events --sort-by=.lastTimestamp | tail -20 ;;
  unit)     each_pod show_unit ;;
  api)      api_cmd "$@" ;;
  db)            db_query "${2:-}" ;;
  db-tables)     db_tables ;;
  db-snapshot)   db_snapshot "${2:-manual}" ;;
  db-snapshots)  db_snapshots ;;
  db-mock|db-reset|db-restore)
                 shift; DB_WRITE=0; [[ ${1:-} == --write ]] && { DB_WRITE=1; shift; }
                 case "$MODE" in db-mock) db_mock "${1:-}" ;; db-reset) db_reset ;; db-restore) db_restore "${1:-}" ;; esac ;;
  exec)     shift; [[ $# -gt 0 ]] || die "用法: $0 exec <命令...>"; EXEC_ARGS=("$@"); each_pod run_exec ;;
  help|-h|--help) usage ;;
  *)        usage; exit 1 ;;
esac
