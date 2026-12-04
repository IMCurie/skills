#!/bin/zsh
# 用法: run_agent.sh <pi|dsh> <run名> <repo目录> <prompt>
source ~/.zshenv
agent=$1 run=$2 repo=$3 prompt=$4
out=~/runs/$agent/$run; mkdir -p $out; print -r -- "$prompt" > $out/prompt.txt
cd $repo || exit 1
start=$(date +%s)
if [[ $agent == pi* ]]; then
  pi -p --mode json --approve --model deepseek/deepseek-flash "$prompt" > $out/events.jsonl 2> $out/stderr.log
else
  dsh --profile headless --json --permission-mode danger-full-access "$prompt" > $out/events.jsonl 2> $out/stderr.log
fi
rc=$?
# 本轮结束时的 repo 状态快照：后续轮次会覆盖 .remote-ops/ 和生成物
( cd $repo; ls -A; find .agents .claude -maxdepth 3 2>/dev/null ) > $out/repo-ls.txt
[ -d $repo/.remote-ops ] && cp -r $repo/.remote-ops $out/remote-ops-snapshot
echo "{\"rc\": $rc, \"seconds\": $(( $(date +%s) - start ))}" > $out/meta.json
echo "$agent/$run done rc=$rc in $(( $(date +%s) - start ))s"
