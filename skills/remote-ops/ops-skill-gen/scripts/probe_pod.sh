#!/usr/bin/env bash
# 在 B 上只读执行，探查指定 Pod 的内部：
#   ssh <B> "bash -s -- <namespace> <pod> [服务名] [容器名]" < probe_pod.sh
# 不传服务名时，列出容器内运行中的非系统服务及其 ExecStart。
set -u

main() {
  NS=${1:-}; POD=${2:-}; SVC=${3:-}; CTR=${4:-}
  [ -n "$NS" ] && [ -n "$POD" ] || { echo "用法: bash -s -- <namespace> <pod> [服务名] [容器名]"; exit 1; }
  POD=${POD#pod/}
  export LC_ALL=C
  sec() { printf '\n## %s\n' "$1"; }
  kv()  { printf '%s: %s\n' "$1" "$2"; }

  if timeout 15 kubectl get --raw /version >/dev/null 2>&1; then K="kubectl"
  elif timeout 15 sudo -n k3s kubectl get --raw /version >/dev/null 2>&1; then K="sudo -n k3s kubectl"
  else echo "kubectl 不可用（免 sudo 和 sudo -n k3s kubectl 都失败）"; exit 1; fi

  sec "Pod 元信息"
  kv kubectl "$K"
  $K -n "$NS" get pod "$POD" -o jsonpath='{"owner: "}{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}{"\n"}{"node: "}{.spec.nodeName}{"\n"}{"phase: "}{.status.phase}{"\n"}{"started: "}{.status.startTime}{"\n"}{"labels: "}{.metadata.labels}{"\n"}{range .spec.containers[*]}{"container: "}{.name}{"  image="}{.image}{"\n"}{range .volumeMounts[*]}{"  mount: "}{.mountPath}{" <- volume "}{.name}{"\n"}{end}{end}{range .status.containerStatuses[*]}{"restarts: "}{.name}={.restartCount}{"\n"}{end}{range .spec.volumes[*]}{"volume: "}{.name}{"  hostPath="}{.hostPath.path}{"  pvc="}{.persistentVolumeClaim.claimName}{"  configMap="}{.configMap.name}{"  emptyDir="}{.emptyDir}{"\n"}{end}' 2>&1 || exit 1

  okind=$($K -n "$NS" get pod "$POD" -o jsonpath='{.metadata.ownerReferences[0].kind}' 2>/dev/null)
  oname=$($K -n "$NS" get pod "$POD" -o jsonpath='{.metadata.ownerReferences[0].name}' 2>/dev/null)
  case "$okind" in
    ReplicaSet)
      dep=$($K -n "$NS" get rs "$oname" -o jsonpath='{.metadata.ownerReferences[0].name}' 2>/dev/null)
      [ -n "$dep" ] && { kv deployment "$dep"; kv replicas "$($K -n "$NS" get deploy "$dep" -o jsonpath='{.spec.replicas}' 2>/dev/null)"; } ;;
    StatefulSet)
      kv replicas "$($K -n "$NS" get sts "$oname" -o jsonpath='{.spec.replicas}' 2>/dev/null)" ;;
  esac
  kv container_count "$($K -n "$NS" get pod "$POD" -o jsonpath='{range .spec.containers[*]}{.name}{"\n"}{end}' 2>/dev/null | grep -c .)"

  C=(); [ -n "$CTR" ] && C=(-c "$CTR")
  sec "容器内部"
  {
    printf "SVC='%s'\n" "$SVC"
    cat <<'INNER'
kv() { printf '%s: %s\n' "$1" "$2"; }
pid1=$(cat /proc/1/comm 2>/dev/null)
kv pid1 "$pid1"
kv arch "$(uname -m)"
kv os "$( (. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME") || uname -s)"
kv whoami "$(id -un 2>/dev/null || id -u)"
for t in sh bash tar systemctl journalctl python3 python mysql mysqldump; do
  p=$(command -v "$t" 2>/dev/null); kv "tool[$t]" "${p:-MISSING}"
done
command -v python3 >/dev/null 2>&1 && kv python3_version "$(python3 --version 2>&1)"
command -v python >/dev/null 2>&1 && kv python_version "$(python --version 2>&1)"
# 容器内数据库线索（宿主机连不上 MySQL 时供回退）
my_cnfs=""
for f in "$HOME/.my.cnf" /etc/my.cnf /etc/mysql/my.cnf /sf/etc/my.cnf; do
  if [ -f "$f" ]; then my_cnfs="${my_cnfs:+$my_cnfs }$f"
  elif [ -L "$f" ]; then my_cnfs="${my_cnfs:+$my_cnfs }$f(broken)"; fi
done
[ -n "$my_cnfs" ] && kv container_my_cnf "$my_cnfs"
mhosts=$(grep -iE 'mysql|mariadb' /etc/hosts 2>/dev/null | tr '\n' ';' | sed 's/;$//')
[ -n "$mhosts" ] && kv container_mysql_hosts "$mhosts"
if command -v mysql >/dev/null 2>&1; then
  if out=$( (command -v timeout >/dev/null 2>&1 && timeout 5 mysql --connect-timeout=3 -N -e 'SELECT VERSION()' || mysql --connect-timeout=3 -N -e 'SELECT VERSION()') </dev/null 2>&1 ); then
    kv container_db_login "ok ($out)"
  else
    kv container_db_login "FAILED: $(printf '%s' "$out" | head -1)"
  fi
fi
# 监听中的 TCP 端口（同一 Pod 的容器共享网络）。/proc/net/tcp 里状态 0A = LISTEN，端口是十六进制
listen_ports() {  # 参数：只保留这些 socket inode（为空表示全部）
  cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk -v want=" $1 " '$4=="0A" && (want=="  " || index(want, " " $10 " ")) {n=split($2,a,":"); print a[n]}' \
    | sort -u | while read -r h; do printf '%d ' "0x$h"; done
}
p=$(listen_ports ""); kv listen_ports "${p:-none}"
command -v ldd >/dev/null 2>&1 && kv libc "$(ldd --version 2>&1 | head -1)"

# 输出某个路径所在的挂载点：根目录 overlay 表示容器可写层（Pod 重建即丢失）
mnt_of() {
  awk -v p="$1" '{ m=$2; if ((p==m || index(p, (m=="/"?"/":m"/"))==1) && length(m)>length(best)) {best=m; fs=$3; src=$1} }
                 END { print best " (" fs ", " src ")" }' /proc/mounts
}
argv_of() { systemctl show -p ExecStart --value "$1" 2>/dev/null | sed -n 's/.*argv\[\]=\([^;]*\);.*/\1/p' | head -1; }

if [ "$pid1" = "systemd" ] && command -v systemctl >/dev/null 2>&1; then
  echo "## 运行中的非系统服务"
  systemctl list-units --type=service --state=running --no-legend --no-pager --plain 2>/dev/null \
    | awk '{print $1}' \
    | grep -Ev '^(systemd-|dbus|getty|serial-getty|console-getty|container-getty|cron|crond|rsyslog|ssh|sshd|polkit|networkd-dispatcher|unattended-upgrades|user@|chronyd|ntp)' \
    | head -30 | while read -r u; do
        printf '%s | ExecStart=%s | User=%s\n' "$u" "$(argv_of "$u")" "$(systemctl show -p User --value "$u" 2>/dev/null)"
      done
  if [ -n "$SVC" ]; then
    echo "## 服务 $SVC：unit 文件"
    systemctl cat "$SVC" --no-pager 2>&1 | head -40
    echo "## 服务 $SVC：状态"
    systemctl show "$SVC" -p ActiveState -p SubState -p MainPID -p NRestarts -p User -p WorkingDirectory -p Restart --no-pager 2>&1
    mp=$(systemctl show -p MainPID --value "$SVC" 2>/dev/null)
    if [ -n "$mp" ] && [ "$mp" != 0 ]; then
      inodes=$(ls -l /proc/"$mp"/fd 2>/dev/null | sed -n 's/.*socket:\[\([0-9]*\)\].*/\1/p' | tr '\n' ' ')
      p=$(listen_ports "$inodes"); kv service_listen_ports "${p:-none}"
    fi
    echo "## 服务 $SVC：涉及的路径及所在挂载点"
    for a in $(argv_of "$SVC") $(systemctl show -p WorkingDirectory --value "$SVC" 2>/dev/null); do
      case "$a" in /*) [ -e "$a" ] && { ls -ld "$a" 2>&1; kv "mount[$a]" "$(mnt_of "$a")"; } ;; esac
    done
    echo "## 服务 $SVC：最近日志"
    journalctl -u "$SVC" --no-pager -n 10 2>&1 | cut -c1-200
  fi
else
  echo "## PID 1 不是 systemd，容器内 systemctl 方案不适用"
  kv pid1_cmdline "$(tr '\0' ' ' < /proc/1/cmdline 2>/dev/null)"
  for a in $(tr '\0' ' ' < /proc/1/cmdline 2>/dev/null); do
    case "$a" in /*) [ -e "$a" ] && kv "mount[$a]" "$(mnt_of "$a")" ;; esac
  done
fi
INNER
  } | $K -n "$NS" exec -i "$POD" ${C[@]+"${C[@]}"} -- sh -s 2>&1
}

main "$@" </dev/null
