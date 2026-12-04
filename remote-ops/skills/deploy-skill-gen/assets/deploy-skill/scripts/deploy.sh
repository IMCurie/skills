#!/usr/bin/env bash
# 由 deploy-skill-gen 于 {{GEN_DATE}} 生成，变量为当时探查到的实际值。
# 兼容 macOS 自带的 bash 3.2 和 Linux 上的 bash 4/5。
# A 上编译 -> 推进 B 上 Pod 的容器里 -> 容器内 systemctl 重启服务 -> 看日志
# 默认通过 ssh 在 B 上执行 kubectl；若 A 本地已配好 kubectl，运行时设 KUBE_HOST= 改用本地。
# 用法（任意目录下执行都会先切到 repo 根目录）:
#   deploy.sh go | py           编译/同步并部署
#   deploy.sh rollback go|py    换回上一版并重启
#   deploy.sh logs [行数]       看容器内服务日志（journalctl）
#   deploy.sh status            看服务状态
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel 2>/dev/null || pwd)"

# ===== 探查得到的配置 =====
NS='{{NS}}'                       # Pod 所在 namespace
SELECTOR='{{SELECTOR}}'           # 用 label 找 Pod（Pod 重建后名字会变）
CONTAINER='{{CONTAINER}}'         # Pod 里只有一个容器时为空
SERVICE='{{SERVICE}}'             # 容器内 systemd 的服务名
REMOTE_BIN='{{REMOTE_BIN}}'       # Go：容器内二进制路径
REMOTE_SRC='{{REMOTE_SRC}}'       # Python：容器内代码目录
GO_PKG='{{GO_PKG}}'               # Go main 包路径
PY_SRC='{{PY_SRC}}'               # 本地 Python 源码目录
GOARCH=${GOARCH:-{{GOARCH}}}      # B 的架构
SUM_CMD='{{SUM_CMD}}'             # 容器里用来校验上传结果的命令；为空表示容器里没有，跳过校验
PY_SYNC='{{PY_SYNC}}'             # Python 同步方式：tar（容器有 tar）或 cat（逐个文件写入）
WAIT=${WAIT:-3}                   # 重启后等几秒再检查状态
# ==========================

MODE=${1:-}
VERSION=$(git rev-parse --short HEAD 2>/dev/null || date +%Y%m%d%H%M%S)
log() { echo "==> $*"; }
die() { echo "!! $*" >&2; exit 1; }

# kubectl 在哪执行：KUBE_HOST=<ssh 别名> 表示通过 ssh 在 B 上执行；留空则用 A 本地的 kubectl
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
  [[ ${#PODS[@]} -gt 0 ]] || die "没找到 Running 的 Pod：-n $NS -l $SELECTOR"
  log "目标 Pod：${PODS[*]}"
}

# A 本地算校验和：Linux 有 sha256sum/md5sum；macOS 没有，改用 shasum / md5
local_sum() {
  if command -v "$SUM_CMD" >/dev/null 2>&1; then "$SUM_CMD" "$1" | cut -d' ' -f1
  elif [[ $SUM_CMD == sha256sum ]]; then shasum -a 256 "$1" | cut -d' ' -f1
  else md5 -q "$1"; fi
}

restart_svc() {
  local pod=$1
  log "[$pod] systemctl restart $SERVICE"
  kx "$pod" systemctl restart "$SERVICE"
  sleep "$WAIT"
  if kx "$pod" systemctl is-active --quiet "$SERVICE"; then
    log "[$pod] 服务运行中，最近日志："
    kx "$pod" journalctl -u "$SERVICE" --no-pager -n 30 || true
  else
    log "[$pod] 服务没起来"
    kx "$pod" systemctl status "$SERVICE" --no-pager -l || true
    kx "$pod" journalctl -u "$SERVICE" --no-pager -n 100 || true
    die "部署失败（$pod），可执行：$0 rollback $MODE"
  fi
}

deploy_go() {
  log "编译 Go ($VERSION, linux/$GOARCH)"
  mkdir -p dist
  CGO_ENABLED=0 GOOS=linux GOARCH="$GOARCH" \
    go build -trimpath -ldflags "-s -w -X main.version=$VERSION" -o dist/app "$GO_PKG"
  local sum=""; [[ -n "$SUM_CMD" ]] && sum=$(local_sum dist/app)
  find_pods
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
    kx "$pod" sh -c "[ -f '$REMOTE_BIN' ] && cp -f '$REMOTE_BIN' '$REMOTE_BIN.prev'; mv -f '$REMOTE_BIN.new' '$REMOTE_BIN'"
    restart_svc "$pod"
  done
  log "完成，版本 $VERSION"
}

deploy_py() {
  log "语法检查（用 A 的 python3）"
  python3 -m compileall -q "$PY_SRC"
  find_pods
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
    echo "$VERSION" | kxi "$pod" sh -c "cat > '$REMOTE_SRC/VERSION'"
    restart_svc "$pod"
  done
  log "完成，版本 $VERSION"
}

rollback() {
  local what=${2:-}
  find_pods
  for pod in "${PODS[@]}"; do
    case "$what" in
      go) kx "$pod" sh -c "test -f '$REMOTE_BIN.prev' && mv -f '$REMOTE_BIN.prev' '$REMOTE_BIN'" \
            || die "[$pod] 没有 $REMOTE_BIN.prev" ;;
      py) kx "$pod" sh -c "test -d '$REMOTE_SRC.prev' && rm -rf '$REMOTE_SRC' && mv '$REMOTE_SRC.prev' '$REMOTE_SRC'" \
            || die "[$pod] 没有 $REMOTE_SRC.prev" ;;
      *)  die "用法: $0 rollback go|py" ;;
    esac
    log "[$pod] 已换回上一版"
    restart_svc "$pod"
  done
}

case "$MODE" in
  go)       deploy_go ;;
  py)       deploy_py ;;
  rollback) rollback "$@" ;;
  logs)     find_pods; for pod in "${PODS[@]}"; do
              log "[$pod] journalctl -u $SERVICE"
              kx "$pod" journalctl -u "$SERVICE" --no-pager -n "${2:-200}"
            done ;;
  status)   find_pods; for pod in "${PODS[@]}"; do
              kx "$pod" systemctl status "$SERVICE" --no-pager -l || true
            done ;;
  *)        echo "用法: $0 {go|py|rollback go|py|logs [行数]|status}"; exit 1 ;;
esac
