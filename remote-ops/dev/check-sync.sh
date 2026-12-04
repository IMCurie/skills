#!/usr/bin/env bash
# 检查两个 skill 里应当相同的文件是否一致。只供维护者使用，Agent 运行时不需要。
set -u
cd "$(dirname "$0")/../skills" || exit 1
rc=0
for f in scripts/probe_pod.sh references/handoff.md; do
  if cmp -s "remote-ops-audit/$f" "deploy-skill-gen/$f"; then echo "ok    $f"
  else echo "DIFF  $f"; rc=1; fi
done
exit $rc
