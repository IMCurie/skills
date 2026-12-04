#!/usr/bin/env bash
# 由 deploy-skill-gen 于 {{GEN_DATE}} 生成，变量为当时探查到的实际值。本机和 {{B_NAME}} 都是 Linux。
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
WAIT=${WAIT:-3}                   # 重启后等几秒再检查状态
# ==========================

# 线上版本标记：部署时写入，version 子命令读取
if [[ $LANG_KIND == go ]]; then VERSION_FILE="$REMOTE_BIN.version"; else VERSION_FILE="$REMOTE_SRC/VERSION"; fi

MODE=${1:-help}
VERSION=$(git rev-parse --short HEAD 2>/dev/null || date +%Y%m%d%H%M%S)
log() { echo "==> $*"; }
die() { echo "!! $*" >&2; exit 1; }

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
kx()  { local p=$1; shift; kctl -n "$NS" exec    "$p" ${C_OPT[@]+"${C_OPT[@]}"} -- "$@" </dev/null; }  # 不带 stdin
kxi() { local p=$1; shift; kctl -n "$NS" exec -i "$p" ${C_OPT[@]+"${C_OPT[@]}"} -- "$@"; }             # 带 stdin（传文件）

find_pods() {
  PODS=()
  local p
  while IFS= read -r p; do [[ -n "$p" ]] && PODS+=("$p"); done < <(kctl -n "$NS" get pods -l "$SELECTOR" \
    --field-selector=status.phase=Running -o name)
  [[ ${#PODS[@]} -gt 0 ]] || die "没找到 Running 的 Pod：-n $NS -l $SELECTOR（执行 $0 pods 看全部 Pod）"
  log "目标 Pod：${PODS[*]}"
}

# 对每个 Running 的 Pod 执行同一个函数
each_pod() { find_pods; local pod; for pod in "${PODS[@]}"; do "$@" "$pod"; done; }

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
      die "回滚后服务仍没起来（$pod）：问题不在这次部署的代码，看上面的日志排查环境，或者告诉用户"
    fi
    die "服务没起来（$pod）。代码问题先修代码；需要先恢复服务时执行：$0 rollback"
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
  log "编译 Go ($VERSION, linux/$GOARCH)"
  mkdir -p dist
  CGO_ENABLED=0 GOOS=linux GOARCH="$GOARCH" \
    go build -trimpath -ldflags "-s -w -X main.version=$VERSION" -o dist/app "$GO_PKG"
  local sum=""; [[ -n "$SUM_CMD" ]] && sum=$("$SUM_CMD" dist/app | cut -d' ' -f1)
  find_pods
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
    echo "$VERSION" | kxi "$pod" sh -c "cat > '$VERSION_FILE'"
    restart_svc "$pod"
  done
  log "完成，版本 $VERSION"
}

deploy_py() {
  log "语法检查（用本机的 python3）"
  PYTHONPYCACHEPREFIX=/tmp/pycache python3 -m compileall -q "$PY_SRC"   # .pyc 不写进 repo
  find_pods
  clear_prev
  local pod
  for pod in "${PODS[@]}"; do
    log "[$pod] 备份 $REMOTE_SRC → $REMOTE_SRC.prev"
    kx "$pod" sh -c "rm -rf '$REMOTE_SRC.prev'; mkdir -p '$REMOTE_SRC' && cp -a '$REMOTE_SRC' '$REMOTE_SRC.prev'"
    log "[$pod] 同步代码（覆盖写入，不删除容器里多出的文件）"
    if [[ $PY_SYNC == tar ]]; then
      tar -C "$PY_SRC" --exclude='__pycache__' --exclude='.venv' --exclude='.git' -czf - . \
        | kxi "$pod" tar -C "$REMOTE_SRC" --no-same-owner -xzf -
    else
      # 容器里没有 tar：逐个文件流式写入，文件多时较慢
      local f
      while IFS= read -r f; do
        f=${f#./}
        kxi "$pod" sh -c "mkdir -p \"\$(dirname '$REMOTE_SRC/$f')\" && cat > '$REMOTE_SRC/$f'" < "$PY_SRC/$f"
      done < <(cd "$PY_SRC" && find . -type f -not -path '*/__pycache__/*' -not -path './.venv/*' -not -path './.git/*')
    fi
    echo "$VERSION" | kxi "$pod" sh -c "cat > '$VERSION_FILE'"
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
  local pod=$1 remote dirty=""
  remote=$(kx "$pod" cat "$VERSION_FILE" 2>/dev/null | tr -d '[:space:]') || true
  git diff --quiet HEAD 2>/dev/null || dirty="（本地有未提交的改动）"
  echo "[$pod] 线上版本：${remote:-未知（没有版本标记：还没用本脚本部署过，或者已回滚到首次部署之前）}；本地 HEAD：$VERSION$dirty"
  if [[ -n "$remote" && "$remote" == "$VERSION" ]]; then echo "[$pod] 一致"; else echo "[$pod] 不一致"; fi
}

show_logs()  { log "[$1] journalctl -u $SERVICE -n $NLINES"; kx "$1" journalctl -u "$SERVICE" --no-pager -n "$NLINES"; }
show_since() {
  local args=(--since "$SINCE"); [[ -n "$UNTIL" ]] && args+=(--until "$UNTIL")
  log "[$1] journalctl -u $SERVICE --since '$SINCE'${UNTIL:+ --until '$UNTIL'}"
  kx "$1" journalctl -u "$SERVICE" --no-pager "${args[@]}"
}
show_grep()  {
  log "[$1] 日志中包含“$PATTERN”的行（--since '$SINCE'）"
  # grep 在本机执行，容器里不需要有 grep
  kx "$1" journalctl -u "$SERVICE" --no-pager --since "$SINCE" | grep -i -- "$PATTERN" || echo "（没有匹配）"
}
show_unit()     { log "[$1] systemctl cat $SERVICE"; kx "$1" systemctl cat "$SERVICE" --no-pager; }
show_describe() { log "kubectl describe $1（最后 40 行）"; kctl -n "$NS" describe "$1" | tail -40; }
run_exec()      { log "[$1] ${EXEC_ARGS[*]}"; kx "$1" "${EXEC_ARGS[@]}"; }

usage() {
  cat <<EOF
用法: $0 <子命令>

会改动线上（会重启 $SERVICE）:
  $LANG_KIND                    编译 / 打包并部署当前代码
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
EOF
}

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
  exec)     shift; [[ $# -gt 0 ]] || die "用法: $0 exec <命令...>"; EXEC_ARGS=("$@"); each_pod run_exec ;;
  help|-h|--help) usage ;;
  *)        usage; exit 1 ;;
esac
