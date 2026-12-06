#!/usr/bin/env bash
# 在 B 上只读执行：ssh <B> 'bash -s' < probe_remote.sh
# 不安装、不修改、不重启任何东西；不输出 kubeconfig 等文件的内容。
set -u

main() {
  export LC_ALL=C PAGER=cat SYSTEMD_PAGER=
  sec() { printf '\n## %s\n' "$1"; }
  kv()  { printf '%s: %s\n' "$1" "$2"; }
  T()   { timeout 15 "$@"; }

  sec "远程节点系统"
  kv hostname "$(hostname)"
  kv os "$( (. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME") || uname -s)"
  kv arch "$(uname -m)"
  kv kernel "$(uname -r)"
  kv user "$(id -un)"
  kv groups "$(id -Gn)"
  kv login_shell "$(getent passwd "$(id -un)" | cut -d: -f7)"
  kv ip "$(hostname -I 2>/dev/null | awk '{print $1}')"
  kv uptime "$(uptime -p 2>/dev/null || uptime)"
  kv disk_root "$(df -h / 2>/dev/null | awk 'NR==2{print $4" free / "$2}')"
  [ -d /var/lib/rancher ] && kv disk_rancher "$(df -h /var/lib/rancher 2>/dev/null | awk 'NR==2{print $4" free / "$2}')"

  sec "远程节点权限"
  if ! command -v sudo >/dev/null 2>&1; then
    kv sudo_nopasswd "no (sudo command not found)"
  elif sudo -n true 2>/dev/null; then
    kv sudo_nopasswd "yes (all commands)"
  else
    kv sudo_nopasswd "no"
    rules=$(sudo -n -l 2>/dev/null | grep -i nopasswd | head -5 | tr '\n' ';')
    [ -n "$rules" ] && kv sudo_nopasswd_rules "$rules"
  fi

  sec "远程节点 Kubernetes"
  if command -v k3s >/dev/null 2>&1; then kv k3s "$(k3s --version 2>&1 | head -1)"; else kv k3s "MISSING"; fi
  for s in k3s k3s-agent; do st=$(systemctl is-active "$s" 2>/dev/null); kv "service[$s]" "${st:-unknown}"; done
  for t in kubeadm microk8s k0s rke2; do command -v "$t" >/dev/null 2>&1 && kv other_distro "$t"; done
  f=/etc/rancher/k3s/k3s.yaml
  [ -e "$f" ] && kv k3s_yaml "$(stat -c '%a %U:%G' "$f")"
  kp=$(command -v kubectl) && kv kubectl_path "$kp -> $(readlink -f "$kp")" || kv kubectl_path MISSING
  if [ -f "$HOME/.kube/config" ]; then kv user_kubeconfig "$(stat -c '%a %U' "$HOME/.kube/config")"; else kv user_kubeconfig "MISSING"; fi
  kv KUBECONFIG_env "${KUBECONFIG-<unset>}"

  K=""
  if T kubectl get --raw /version >/dev/null 2>&1; then
    K="kubectl"; kv kubectl_access "ok (no sudo)"
  elif T sudo -n k3s kubectl get --raw /version >/dev/null 2>&1; then
    K="sudo -n k3s kubectl"; kv kubectl_access "only via sudo k3s kubectl"
  else
    kv kubectl_access "FAILED: $(T kubectl get --raw /version 2>&1 | head -1)"
  fi

  if [ -n "$K" ]; then
    kv server_version "$($K version 2>/dev/null | grep -i '^server' | head -1)"
    sec "集群节点"
    $K get nodes -o wide 2>&1 | head -10
    sec "Pods（不含 kube-system）"
    $K get pods -A --no-headers -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase,RESTARTS:.status.containerStatuses[*].restartCount,OWNER:.metadata.ownerReferences[0].kind,LABELS:.metadata.labels' 2>&1 \
      | grep -v '^kube-system ' | head -80
    kv kube_system_pods "$($K get pods -n kube-system --no-headers 2>/dev/null | wc -l)"
  fi

  sec "数据库（宿主机侧探测；宿主机失败时在第 4b 步继续查 Pod 容器内）"
  cli=$(command -v mysql || true)
  kv mysql_client "${cli:-MISSING}${cli:+ ($("$cli" --version 2>&1 | head -1))}"
  kv mysqldump "$(command -v mysqldump || echo MISSING)"
  kv mysqld_process "$(pgrep -x mysqld >/dev/null 2>&1 && echo running || echo "none（也可能跑在别的命名空间里，以 db_login 为准）")"
  kv mysqld_listen "$(ss -ltn 2>/dev/null | awk '$4 ~ /:3306$/ {printf "%s ", $4}')"
  kv my_cnf "$([ -f "$HOME/.my.cnf" ] && stat -c '%a' "$HOME/.my.cnf" || echo MISSING)"
  if [ -n "$cli" ]; then
    # stdin 是 /dev/null，没有密码时 mysql 直接报错，不会卡在密码提示上
    if out=$(T "$cli" --connect-timeout=5 -N -e 'SELECT VERSION()' 2>&1); then
      kv db_login "ok (server version $out)"
      kv databases "$(T "$cli" -N -e "SELECT schema_name FROM information_schema.schemata WHERE schema_name NOT IN ('mysql','information_schema','performance_schema','sys')" 2>/dev/null | tr '\n' ' ')"
    else
      kv db_login "FAILED: $(printf '%s' "$out" | head -1)"
    fi
  fi

  sec "远程节点其他工具"
  for t in docker crictl tar rsync journalctl jq curl; do kv "$t" "$(command -v "$t" || echo MISSING)"; done
}

# 整个脚本放进函数里再调用，并把 stdin 接到 /dev/null：
# 经 bash -s 执行时，脚本本身来自 stdin，这样可以防止某条命令读走剩下的脚本内容。
main "$@" </dev/null
