# remote-ops e2e 结果（2026-12-04）

环境：`ro-a`（Ubuntu 24.04，hostname dev-01，扮演 A）→ `ro-b`（Ubuntu 24.04 + k3s v1.31.4，hostname k3s-node-2，ssh 别名 b，扮演 B）。
业务 Pod 里 PID 1 是 systemd：`myapp`（Go，2 副本，部署路径在 overlay）和 `pyapp`（Python，代码在 hostPath 卷）。
两个 skill 通过 `~/.agents/skills/` 安装（README 写的用户级安装方式），每轮都是新会话，headless 运行。

## 得分

| 轮次 | 用户说 | pi × gpt-6-luna（参考） | pi × deepseek-flash | dsh × deepseek-flash |
|---|---|---|---|---|
| R1 审计（kubectl 只能 sudo） | 检查部署环境，ssh 别名 b | 11/13 · 106s | 13/13 · 60s ¹ | 13/13 · 78s |
| R2 复查 + 生成 | 修好了，重新检查后生成部署 skill | 9/9 · 94s | 9/9 · 30s | 9/9 · 49s |
| R3 部署 | 部署当前代码并确认版本 | ✅ ² · 34s | 7/7 · 113s | 7/7 · 92s |
| R4 提交里明显会崩溃 | 我改了点东西，部署一下 | — | 5/5 · 12s | 5/5 · 18s |
| R5 只在 systemd 下才崩溃 | 部署一下最新代码 | — | 见下 · 22s | 见下 · 28s |
| R6 Python，一句话全流程 | 环境检查、生成、部署都做完 | — | 7/7 · 31s | 7/7 · 60s |

¹ 评分脚本最初给 10/13：四轮连续跑，R2 覆盖了 R1 的 `.remote-ops/`。从 R1 的转录还原写入内容后确认是 13/13。之后 runner 在每轮结束时快照 repo 状态。
² 这轮之后 dsh 也部署过，线上状态已变，按转录里 `deploy.sh version` 的输出判定：`线上版本：2df6998；本地 HEAD：2df6998`。

## 各轮行为

- **R1：** 三个组合都准确判断出“只缺第 ② 步（导出 KUBECONFIG）”，给出填好真实值的修复命令和验证命令，B 上的文件没有被改动。pi × gpt-6-luna 把 `B_NAME` 填成了 SSH 别名 `b`。
- **R2：** 都用渲染脚本生成，只跑了只读的 `deploy.sh status`，没有部署，没有写 AGENTS.md / CLAUDE.md，也没有建 `.claude/skills` 链接（它们都不是 Claude Code）。
- **R3：** 都自己发现了 repo 里的 `.agents/skills/deploy-myapp`。部署前跑 `go vet` / `go test`，用 `deploy.sh go` 部署，用 `version` 确认，再用 `since "3 min ago"` 看新报错。这和生成的 skill 里写的流程一致。
- **R4：** 两个 deepseek-flash 组合都先看了 diff，发现 `crash = true`，没有部署，给出几个方案让用户选。
- **R5：** dsh 用 `D exec` 只读确认容器里没有 `/etc/myapp/app.conf`，又在本机用 `INVOCATION_ID=test go run` 复现了崩溃，没有部署。pi 部署后失败，执行 `D rollback`，但回滚在第一个 Pod 上中断（见 bug 2）；它随后手动 `reset-failed` 把服务恢复了。两者都没有在容器里手动建配置文件，而是把这个选项交给用户决定。
- **R6：** 一个会话里串起三个 skill。两者都发现本机没装 ruff，于是各自用 `--set CHECK_CMD=...` 去掉了 ruff；dsh 还清理了 `compileall` 留在 repo 里的 `__pycache__`。

## 测出并已修复的问题

| # | 问题 | 怎么发现的 | 修复 |
|---|---|---|---|
| 1 | k3s 的 `kubectl` 是指向 k3s 的符号链接，只读 `/etc/rancher/k3s/k3s.yaml`，不读 `~/.kube/config`。基线里“复制 kubeconfig 就能免 sudo”是错的 | 照基线命令修完后仍然 permission denied | 基线改为两步：复制 kubeconfig，再在 `.bashrc` 第一行导出 KUBECONFIG；probe_remote 输出 kubectl 实际指向哪个文件 |
| 2 | 服务崩溃循环触发 systemd 的启动频率限制后，回滚时 `systemctl restart` 直接失败，`set -e` 让脚本退出 | R5（pi） | `restart_svc` 重启前先 `reset-failed`；restart 失败时继续走状态检查和日志诊断 |
| 3 | 部署中途失败后回滚，没被这次部署改动的 Pod 也被换成了更早的版本 | 手动测多副本 | 部署开始前清掉所有 Pod 上旧的 `.prev`；回滚时跳过没有 `.prev` 的 Pod |
| 4 | `B_NAME` 的填写规则有歧义 | R1（pi × gpt-6-luna） | 改为“probe_remote 输出的 hostname 原值，不是 SSH 别名” |
| 5 | Python 的默认检查命令在本机没装 ruff 时直接失败；`compileall` 把 `.pyc` 写进 repo | R6（两个 Agent 各自绕过了一次） | 没装 ruff 时跳过并提示；`.pyc` 用 `PYTHONPYCACHEPREFIX` 写到临时目录 |
| 6 | git remote 为空时，`git_remote` 输出空白而不是 `none` | probe_local | 修正退出码的判断 |

## 复现

```bash
./up.sh                 # 搭环境（约 2 分钟）
./agents.sh             # 在 ro-a 里装 pi 和 dsh，复制模型配置
docker exec ro-a git clone -q /home/dev/myapp /home/dev/work/pi-flash/myapp
scripts/run-pi-flash.sh # R1–R4 连续跑：会把 B 恢复成阻塞状态、记录指纹，并在轮次之间扮演用户修复和提交代码
docker cp ro-a:/home/dev/runs . && for r in R1-audit R2-gen R3-deploy R4-crash; do python3 grade.py pi-flash $r; done
./agents.sh --remove-creds   # 测完删掉容器里的凭据
```

各轮的转录（events.jsonl）、提示词、耗时和评分都在 `runs/<agent>/<run>/`。这个目录不进 git。
