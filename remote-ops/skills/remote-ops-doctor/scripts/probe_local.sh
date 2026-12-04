#!/usr/bin/env bash
# 只读探查 A 本机和当前 repo。用法：在 repo 根目录执行 bash probe_local.sh
# 输出简短的 key: value 行，便于 Agent 阅读。不输出任何密钥或配置文件内容。
set -u
export LC_ALL=C

sec() { printf '\n## %s\n' "$1"; }
kv()  { printf '%s: %s\n' "$1" "$2"; }

# ---------- A 系统 ----------
sec "本机系统"
kv hostname "$(hostname -s 2>/dev/null || hostname)"
kv os "$( (. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME") || uname -s)"
kv kernel_arch "$(uname -rm)"
kv user "$(id -un)"
kv login_shell "${SHELL:-unknown}"
for f in "$HOME/.zshenv" "$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile" "$HOME/.profile"; do
  [ -f "$f" ] && kv rcfile "$f"
done

# ---------- A 工具 ----------
sec "本机工具"
for t in ssh bash zsh git go python3 jq ruff tar sha256sum timeout curl kubectl docker rsync make; do
  p=$(command -v "$t" 2>/dev/null) || { kv "$t" "MISSING"; continue; }
  case $t in
    go)      v=$(go version 2>&1) ;;
    ssh)     v=$(ssh -V 2>&1) ;;
    kubectl) v=$(timeout 5 kubectl version --client 2>&1 | head -1) ;;
    *)       v=$("$t" --version 2>&1 | head -1) ;;
  esac
  kv "$t" "$p | $(printf '%s' "$v" | cut -c1-80)"
done
[ -x .venv/bin/python ] && kv venv_python "$(.venv/bin/python --version 2>&1)"
[ -x .venv/bin/ruff ] && kv venv_ruff "$(.venv/bin/ruff --version 2>&1)"

if command -v go >/dev/null 2>&1; then
  sec "Go 环境"
  for k in GOPROXY GOOS GOARCH CGO_ENABLED GOFLAGS; do kv "$k" "$(go env "$k" 2>/dev/null)"; done
fi

# ---------- 环境变量 ----------
sec "当前进程的环境变量（Agent 实际看到的）"
for k in PAGER GIT_PAGER SYSTEMD_PAGER KUBECONFIG; do kv "$k" "${!k-<unset>}"; done
if command -v zsh >/dev/null 2>&1; then
  sec "从零启动的非交互 zsh（只读 ~/.zshenv）"
  env -i HOME="$HOME" USER="$(id -un)" PATH=/usr/local/bin:/usr/bin:/bin zsh -c \
    'echo "PAGER=${PAGER-<unset>}"; echo "GIT_PAGER=${GIT_PAGER-<unset>}"; echo "go=$(command -v go || echo MISSING)"' 2>&1 | head -5
fi

# ---------- SSH ----------
sec "SSH"
cfg="$HOME/.ssh/config"
if [ -f "$cfg" ]; then
  kv ssh_config "exists"
  hosts=$(awk 'tolower($1)=="host"{for(i=2;i<=NF;i++) if($i !~ /[*?!]/) print $i}' "$cfg" | sort -u | head -10)
  kv hosts "$(echo $hosts)"
  keys='hostname|user|port|batchmode|controlmaster|controlpersist|serveraliveinterval|stricthostkeychecking|identityfile'
  for h in $hosts; do
    if command -v ssh >/dev/null 2>&1; then
      # ssh -G 输出合并了所有匹配块和默认值之后的最终配置
      out=$(ssh -G "$h" 2>/dev/null | awk -v k="^($keys)$" '$1 ~ k {printf "%s=%s ", $1, $2}')
    else
      # 没有 ssh 时退而求其次：只读该 Host 块里显式写的项
      out=$(awk -v h="$h" -v k="^($keys)$" 'tolower($1)=="host"{inb=0; for(i=2;i<=NF;i++) if($i==h) inb=1; next}
             inb && tolower($1) ~ k {printf "%s=%s ", tolower($1), $2}' "$cfg")" (仅 Host 块内显式配置)"
    fi
    kv "host[$h]" "$out"
  done
else
  kv ssh_config "MISSING"
fi
kv pubkeys "$(cd "$HOME/.ssh" 2>/dev/null && ls *.pub 2>/dev/null | tr '\n' ' ')"
kv local_kubeconfig "$([ -f "$HOME/.kube/config" ] && echo exists || echo MISSING)"

# ---------- Repo ----------
sec "Repo"
root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
cd "$root" || exit 0
kv root "$root"
if git rev-parse >/dev/null 2>&1; then
  kv git_head "$(git --no-pager log -1 --format='%h %s' 2>/dev/null | cut -c1-80)"
  remote=$(git remote get-url origin 2>/dev/null) || remote=none
  kv git_remote "$(printf '%s' "$remote" | sed -E 's#//[^/@]*@#//***@#')"
  FILES=$(git ls-files -co --exclude-standard 2>/dev/null)
else
  kv git "not a git repo"
  FILES=$(find . -type f -not -path '*/.git/*' -not -path '*/node_modules/*' \
          -not -path '*/.venv/*' -not -path '*/vendor/*' 2>/dev/null | sed 's#^\./##')
fi
list() { printf '%s\n' "$FILES" | grep -E "$1" | head -"${2:-10}"; }

if [ -f go.mod ]; then
  sec "Repo: Go"
  kv module "$(awk '/^module/{print $2; exit}' go.mod)"
  kv go_directive "$(awk '/^go /{print $2; exit}' go.mod)"
  kv toolchain "$(awk '/^toolchain/{print $2; exit}' go.mod)"
  gofiles=$(printf '%s\n' "$FILES" | grep '\.go$' | grep -v '_test\.go$')
  kv main_pkgs "$(printf '%s\n' "$gofiles" | xargs -r grep -l '^package main' 2>/dev/null | xargs -r -n1 dirname | sort -u | head -10 | tr '\n' ' ')"
  kv cgo_files "$(printf '%s\n' "$gofiles" | xargs -r grep -l '^import "C"' 2>/dev/null | wc -l)"
  grep -qE 'mattn/go-sqlite3|confluent-kafka-go' go.mod && kv cgo_deps "$(grep -oE 'mattn/go-sqlite3|confluent-kafka-go' go.mod | sort -u | tr '\n' ' ')"
fi

markers=$(list '(^|/)(pyproject\.toml|requirements[^/]*\.txt|setup\.py|setup\.cfg|Pipfile|poetry\.lock|uv\.lock)$')
if [ -n "$markers" ]; then
  sec "Repo: Python"
  kv markers "$(echo $markers)"
  [ -f pyproject.toml ] && kv requires_python "$(grep -m1 -E '^\s*requires-python' pyproject.toml | sed -E 's/^[^=]*=[[:space:]]*//; s/^["'"'"']//; s/["'"'"'][[:space:]]*$//')"
  [ -f .python-version ] && kv python_version_file "$(cat .python-version)"
  kv py_files "$(printf '%s\n' "$FILES" | grep -c '\.py$')"
  kv entry_candidates "$(echo $(list '(^|/)(main|app|manage|wsgi|asgi|__main__|server|run)\.py$'))"
fi

sec "Repo: 数据库线索（用来确定本服务用哪些表）"
kv sql_files "$(echo $(list '\.sql$' 30))"
kv db_dirs "$(printf '%s\n' "$FILES" | grep -oE '^(.*/)?(migrations?|db|sql|schema|seeds?|fixtures|mocks?)/' | sort -u | head -10 | tr '\n' ' ')"
kv db_drivers "$(cat go.mod pyproject.toml requirements*.txt 2>/dev/null | grep -oiE 'go-sql-driver/mysql|gorm\.io/driver/mysql|jmoiron/sqlx|pymysql|mysqlclient|mysql-connector-python|aiomysql|sqlalchemy|django' | sort -u | tr '\n' ' ')"
# 代码和 SQL 里出现的表名候选（有噪声，和库里实际的表取交集后再请用户确认）
codefiles=$(list '\.(sql|go|py)$' 3000)
refs=$( { printf '%s\n' "$codefiles" | xargs -r grep -ohiE '\b(create table( if not exists)?|insert( ignore)? into|replace into|update|delete from|truncate( table)?|alter table)[[:space:]]+`?[A-Za-z_][A-Za-z0-9_]*' 2>/dev/null
          printf '%s\n' "$codefiles" | xargs -r grep -ohE '\b(FROM|JOIN)[[:space:]]+`?[A-Za-z_][A-Za-z0-9_]*' 2>/dev/null; } \
        | awk '{print tolower($NF)}' | tr -d '`' \
        | grep -vxE 'select|where|set|values|table|if|not|exists|dual|into|ignore|the|a|an' | sort | uniq -c | sort -rn | awk '{print $2}' | head -40 | tr '\n' ' ')
kv repo_table_refs "${refs:-none}"

sec "Repo: 部署相关文件"
for u in $(list '\.service$'); do
  kv "unit[$u]" "$(grep -E '^(ExecStart|User|WorkingDirectory)=' "$u" 2>/dev/null | tr '\n' ' ')"
done
for d in $(list '(^|/)Dockerfile[^/]*$' 5); do
  kv "dockerfile[$d]" "$(grep -iE '^FROM ' "$d" 2>/dev/null | head -3 | tr '\n' ' ')"
done
manifests=$(list '\.ya?ml$' 500 | xargs -r grep -lE '^kind: *(Deployment|StatefulSet|DaemonSet)' 2>/dev/null | head -10)
[ -n "$manifests" ] && kv k8s_manifests "$(echo $manifests)"
[ -f Makefile ] && kv make_targets "$(grep -oE '^[A-Za-z0-9_.-]+:' Makefile | tr -d ':' | head -20 | tr '\n' ' ')"
ds=$(list '(^|/)(scripts/)?deploy[^/]*\.sh$'); [ -n "$ds" ] && kv deploy_scripts "$(echo $ds)"
# Agent 指令文件：只报告是否存在、是否提到部署，不修改
for f in AGENTS.md CLAUDE.md GEMINI.md .cursorrules; do
  [ -f "$f" ] && kv "agent_doc[$f]" "exists, deploy_mentions=$(grep -ciE 'deploy|部署|kubectl|systemctl' "$f" 2>/dev/null)"
done
# 已生成的运维 skill（旧名 deploy-*）（.agents/skills 是跨 Agent 的位置；.claude/skills 是旧版生成位置）
for d in .agents/skills .claude/skills .cursor/skills; do
  for s in "$d"/deploy-* "$d"/*-ops; do
    { [ -e "$s" ] || [ -L "$s" ]; } && kv "deploy_skill[$s]" "$([ -L "$s" ] && echo "symlink -> $(readlink "$s")" || echo dir)"
  done
done
# 交接文件（新位置优先，旧位置兼容）
for f in .remote-ops/target.json .claude/remote-ops/target.json; do
  [ -f "$f" ] && kv "handoff[$f]" "$(grep -oE '"(audited_at|status)": *"[^"]*"' "$f" | tr '\n' ' ')"
done
exit 0
