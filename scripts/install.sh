#!/usr/bin/env bash
# 把本仓库 skills/<分组>/<skill>/ 下的 skill 装到各 Coding Agent 的用户级 skill 目录（默认软链接，改仓库即生效）。
#
#   scripts/install.sh                       # 全部 skill → ~/.agents/skills 和 ~/.claude/skills
#   scripts/install.sh -p remote-ops         # 只装 marketplace.json 里 remote-ops 这组
#   scripts/install.sh -a claude ops-skill-gen
#   scripts/install.sh --copy                # 复制而不是软链（比如要拷到别的机器）
#   scripts/install.sh --uninstall           # 只删除指向本仓库的链接和本仓库装的副本
#   scripts/install.sh --list                # 列出 skill、所属分组和各目录的安装状态
#
# 目标（-a，逗号分隔）：
#   agents  ~/.agents/skills                  Codex、pi、dsh 等读这个公共目录（默认）
#   claude  ${CLAUDE_CONFIG_DIR:-~/.claude}/skills   Claude Code 只读这个（默认）
#   codex   ${CODEX_HOME:-~/.codex}/skills    只在不想用公共目录时
#   pi      ~/.pi/agent/skills                同上
#   dsh     ~/.dsh/skills                     同上
# 同一个 Agent 读到两份同名 skill 会报冲突，所以默认只装 agents 和 claude 两处。
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC="$ROOT/skills"
MARKER=.installed-from

die() { echo "错误：$*" >&2; exit 1; }
usage() { sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

dir_for() {
  case $1 in
    agents) echo "$HOME/.agents/skills" ;;
    claude) echo "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills" ;;
    codex)  echo "${CODEX_HOME:-$HOME/.codex}/skills" ;;
    pi)     echo "$HOME/.pi/agent/skills" ;;
    dsh)    echo "$HOME/.dsh/skills" ;;
    *) die "未知目标 '$1'，可选：agents claude codex pi dsh" ;;
  esac
}

plugin_skills() {  # marketplace.json 里某个分组的 skill 名
  python3 - "$ROOT/.claude-plugin/marketplace.json" "$1" <<'PY'
import json, os, sys
m = json.load(open(sys.argv[1]))
for p in m["plugins"]:
    if p["name"] == sys.argv[2]:
        print("\n".join(os.path.basename(s.rstrip("/")) for s in p["skills"])); break
else:
    sys.exit(f"marketplace.json 里没有分组 {sys.argv[2]}")
PY
}

group_of() {
  python3 - "$ROOT/.claude-plugin/marketplace.json" "$1" <<'PY'
import json, os, sys
m = json.load(open(sys.argv[1]))
print(",".join(p["name"] for p in m["plugins"]
               if sys.argv[2] in (os.path.basename(s.rstrip("/")) for s in p["skills"])) or "-")
PY
}

# 目标路径是不是本仓库装的：指向本仓库的链接，或者带本仓库标记的副本
ours() {
  local t=$1 name=$2
  if [ -L "$t" ]; then
    [ "$(readlink "$t")" = "$(path_of "$name")" ]
  else
    [ -f "$t/$MARKER" ] && [ "$(head -1 "$t/$MARKER")" = "$ROOT" ]
  fi
}

AGENTS=agents,claude MODE=link ACTION=install PLUGIN="" DRY=""
NAMES=()
while [ $# -gt 0 ]; do
  case $1 in
    -a|--agent) AGENTS=${2:?-a 需要参数}; shift ;;
    -p|--plugin) PLUGIN=${2:?-p 需要参数}; shift ;;
    --copy) MODE=copy ;;
    --uninstall) ACTION=uninstall ;;
    --list) ACTION=list ;;
    -n|--dry-run) DRY=1 ;;
    -h|--help) usage ;;
    -*) echo "未知选项 $1" >&2; usage 2 ;;
    *) NAMES+=("$1") ;;
  esac
  shift
done

# skill 可以在 skills/ 下任意深度（目前是 skills/<分组>/<skill>/），按目录名找；
# 找到 SKILL.md 就不再往下找，所以 assets 里的模板不会被当成 skill
ALL=() PATHS=()
while IFS= read -r f; do
  d=$(dirname "$f"); ALL+=("$(basename "$d")"); PATHS+=("$d")
done < <(cd "$SRC" && find "$PWD" -name SKILL.md -not -path '*/assets/*' | sort)
path_of() {
  local i
  for i in "${!ALL[@]}"; do [ "${ALL[$i]}" = "$1" ] && { echo "${PATHS[$i]}"; return 0; }; done
  return 1
}
if [ -n "$PLUGIN" ]; then
  group=$(plugin_skills "$PLUGIN") || exit 1
  while IFS= read -r n; do NAMES+=("$n"); done <<< "$group"
fi
[ ${#NAMES[@]} -gt 0 ] || NAMES=("${ALL[@]}")
for n in "${NAMES[@]}"; do path_of "$n" >/dev/null || die "没有这个 skill：${n}（可选：${ALL[*]}）"; done

IFS=, read -r -a TARGETS <<< "$AGENTS"

if [ $ACTION = list ]; then
  printf "%-22s %-12s" skill group; for a in "${TARGETS[@]}"; do printf ' %-8s' "$a"; done; echo
  for n in "${NAMES[@]}"; do
    printf '%-22s %-12s' "$n" "$(group_of "$n")"
    for a in "${TARGETS[@]}"; do
      t="$(dir_for "$a")/$n"
      if [ ! -e "$t" ] && [ ! -L "$t" ]; then s=-
      elif ours "$t" "$n"; then { [ -L "$t" ] && s=link; } || s=copy
      else s=other; fi
      printf ' %-8s' "$s"
    done; echo
  done
  echo; echo "link / copy：本仓库装的；other：同名但不是本仓库装的；-：未安装"
  exit 0
fi

run() { if [ -n "$DRY" ]; then echo "  (dry-run) $*"; else "$@"; fi; }
rc=0
for a in "${TARGETS[@]}"; do
  dest=$(dir_for "$a")
  echo "==> ${a}：$dest"
  for n in "${NAMES[@]}"; do
    t="$dest/$n"
    if [ $ACTION = uninstall ]; then
      if ours "$t" "$n"; then run rm -rf "$t"; echo "  删除 $n"
      elif [ -e "$t" ] || [ -L "$t" ]; then echo "  跳过 ${n}：不是本仓库装的"; fi
      continue
    fi
    if [ -e "$t" ] || [ -L "$t" ]; then
      if [ $MODE = link ] && [ -L "$t" ] && [ "$(readlink "$t")" = "$(path_of "$n")" ]; then echo "  已是最新 $n"; continue; fi
      # 可以替换：本仓库装的；或者一个失效的链接（比如仓库搬过家）
      if ours "$t" "$n" || { [ -L "$t" ] && [ ! -e "$t" ]; }; then run rm -rf "$t"
      else echo "  跳过 ${n}：$t 已存在且不是本仓库装的，请自己处理" >&2; rc=1; continue; fi
    fi
    run mkdir -p "$dest"
    if [ $MODE = link ]; then
      run ln -s "$(path_of "$n")" "$t"; echo "  链接 $n"
    else
      run cp -R "$(path_of "$n")" "$t"
      [ -n "$DRY" ] || printf '%s\n%s\n' "$ROOT" "$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)" > "$t/$MARKER"
      echo "  复制 $n"
    fi
  done
done
[ $ACTION = uninstall ] || echo "完成。已在运行的 Agent 会话需要重开才能看到新 skill。"
exit $rc
