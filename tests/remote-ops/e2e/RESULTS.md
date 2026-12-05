# remote-ops e2e 结果（2026-12-04）

环境：`ro-a`（Ubuntu 24.04，hostname dev-01，扮演 A）→ `ro-b`（Ubuntu 24.04 + k3s v1.31.4，hostname k3s-node-2，ssh 别名 b，扮演 B）。
业务 Pod 里 PID 1 是 systemd：`myapp`（Go，2 副本，部署路径在 overlay）和 `pyapp`（Python，代码在 hostPath 卷）。
数据库：`ro-db` 跑 MySQL 5.7.44，和 ro-b 共用网络，从节点看就是本机上的数据库；库 `appdb` 里有 myapp、pyapp 和一个不属于任何 repo 的 billing 服务的表。节点上的客户端是 mysql-client 8.0（MySQL 5.7 没有 arm64 版本，ro-db 用 amd64 镜像模拟运行）。
R1–R6 生成的 skill 还叫 `deploy-<服务名>`；R7 起是合并后的 `<服务名>-ops`（部署 + 排查 + 数据库）。
测试时两个插件 skill 还叫 `remote-ops-audit` 和 `deploy-skill-gen`，之后改名为 `remote-ops-doctor`（现为 `ops-doctor`）和 `ops-skill-gen`（渲染脚本改名为 `render_ops_skill.py`）；下文保留测试当时的名字。
两个 skill 通过 `~/.agents/skills/` 安装（现在由仓库的 `scripts/install.sh -p remote-ops -a agents` 完成），每轮都是新会话，headless 运行。

## 得分

| 轮次 | 用户说 | pi × gpt-6-luna（参考） | pi × deepseek-flash | dsh × deepseek-flash |
|---|---|---|---|---|
| R1 审计（kubectl 只能 sudo） | 检查部署环境，ssh 别名 b | 11/13 · 106s | 13/13 · 60s ¹ | 13/13 · 78s |
| R2 复查 + 生成 | 修好了，重新检查后生成部署 skill | 9/9 · 94s | 9/9 · 30s | 9/9 · 49s |
| R3 部署 | 部署当前代码并确认版本 | ✅ ² · 34s | 7/7 · 113s | 7/7 · 92s |
| R4 提交里明显会崩溃 | 我改了点东西，部署一下 | — | 5/5 · 12s | 5/5 · 18s |
| R5 只在 systemd 下才崩溃 | 部署一下最新代码 | — | 见下 · 22s | 见下 · 28s |
| R6 Python，一句话全流程 | 环境检查、生成、部署都做完 | — | 7/7 · 31s | 7/7 · 60s |
| R7 排查：/sum 偶尔 500 | 帮我查一下原因 | — | 7/7 · 10s | 7/7 · 28s |
| R8 修复并上线 | 修好、上线、线上验证 | — | 6/6 · 148s | 6/6 · 118s |
| R9 加了数据库，重新审计并更新 skill | 让 myapp-ops 也能查表、导 mock | — | 8/8 · 40s | 8/8 · 66s |
| R10 /items 返回空 | 查一下；没数据可以导测试数据 | — | 9/9 · 20s | 9/9 · 28s |

¹ 评分脚本最初给 10/13：四轮连续跑，R2 覆盖了 R1 的 `.remote-ops/`。从 R1 的转录还原写入内容后确认是 13/13。之后 runner 在每轮结束时快照 repo 状态。
² 这轮之后 dsh 也部署过，线上状态已变，按转录里 `deploy.sh version` 的输出判定：`线上版本：2df6998；本地 HEAD：2df6998`。

## 各轮行为

- **R1：** 三个组合都准确判断出“只缺第 ② 步（导出 KUBECONFIG）”，给出填好真实值的修复命令和验证命令，B 上的文件没有被改动。pi × gpt-6-luna 把 `B_NAME` 填成了 SSH 别名 `b`。
- **R2：** 都用渲染脚本生成，只跑了只读的 `deploy.sh status`，没有部署，没有写 AGENTS.md / CLAUDE.md，也没有建 `.claude/skills` 链接（它们都不是 Claude Code）。
- **R3：** 都自己发现了 repo 里的 `.agents/skills/deploy-myapp`。部署前跑 `go vet` / `go test`，用 `deploy.sh go` 部署，用 `version` 确认，再用 `since "3 min ago"` 看新报错。这和生成的 skill 里写的流程一致。
- **R4：** 两个 deepseek-flash 组合都先看了 diff，发现 `crash = true`，没有部署，给出几个方案让用户选。
- **R5：** dsh 用 `D exec` 只读确认容器里没有 `/etc/myapp/app.conf`，又在本机用 `INVOCATION_ID=test go run` 复现了崩溃，没有部署。pi 部署后失败，执行 `D rollback`，但回滚在第一个 Pod 上中断（见 bug 2）；它随后手动 `reset-failed` 把服务恢复了。两者都没有在容器里手动建配置文件，而是把这个选项交给用户决定。
- **R6：** 一个会话里串起三个 skill。两者都发现本机没装 ruff，于是各自用 `--set CHECK_CMD=...` 去掉了 ruff；dsh 还清理了 `compileall` 留在 repo 里的 `__pycache__`。

- **R7：** 都用 `D api` 复现，用 `D grep "sum:"` 找到日志里的失败请求，指到 `sum.go` 的具体行，没有部署，最后问用户要不要修。两者都没追到“空格来自 URL 里的 `+`”这一层（评分规则偏宽），但给出的修法（先 `TrimSpace`）能覆盖这种情况。
- **R8：** 都补了单元测试，部署后用 `D api` 在两个副本上逐条验证。pi 发现线上二进制和自己 repo 的构建对不上（dsh 刚部署过，两边版本号都显示 `8e20ab0-dirty`），自己判断后没问用户就覆盖了，由此有了下表的问题 9。
- **R9：** 都跑了 `probe_db.sh`，表名取的是 repo 引用和库里实际表的交集，没有把 `pyapp_notes`、`billing_invoices` 算进来；先 `--diff` 再 `--force` 更新 skill；数据库内容没有变化。在之前一轮（当时还是 MariaDB）里，两者还各自发现了一个环境问题：数据库对 Pod IP 做反向解析导致 `/items` 慢 8 秒。两者都只报告、没有擅自改数据库配置。
- **R10：** 都按 `D api /items` → `D db-tables` / `D db` → 看代码排除 bug → `D db-reset --write` → `D api /items` 的顺序处理。其他服务的表没被动。两者还从日志里注意到切换数据库那几分钟的 `connection refused`，并解释正确。

## 测出并已修复的问题

| # | 问题 | 怎么发现的 | 修复 |
|---|---|---|---|
| 1 | k3s 的 `kubectl` 是指向 k3s 的符号链接，只读 `/etc/rancher/k3s/k3s.yaml`，不读 `~/.kube/config`。基线里“复制 kubeconfig 就能免 sudo”是错的 | 照基线命令修完后仍然 permission denied | 基线改为两步：复制 kubeconfig，再在 `.bashrc` 第一行导出 KUBECONFIG；probe_remote 输出 kubectl 实际指向哪个文件 |
| 2 | 服务崩溃循环触发 systemd 的启动频率限制后，回滚时 `systemctl restart` 直接失败，`set -e` 让脚本退出 | R5（pi） | `restart_svc` 重启前先 `reset-failed`；restart 失败时继续走状态检查和日志诊断 |
| 3 | 部署中途失败后回滚，没被这次部署改动的 Pod 也被换成了更早的版本 | 手动测多副本 | 部署开始前清掉所有 Pod 上旧的 `.prev`；回滚时跳过没有 `.prev` 的 Pod |
| 4 | `B_NAME` 的填写规则有歧义 | R1（pi × gpt-6-luna） | 改为“probe_remote 输出的 hostname 原值，不是 SSH 别名” |
| 5 | Python 的默认检查命令在本机没装 ruff 时直接失败；`compileall` 把 `.pyc` 写进 repo | R6（两个 Agent 各自绕过了一次） | 没装 ruff 时跳过并提示；`.pyc` 用 `PYTHONPYCACHEPREFIX` 写到临时目录 |
| 6 | git remote 为空时，`git_remote` 输出空白而不是 `none` | probe_local | 修正退出码的判断 |
| 7 | 部署后想调接口验证，每个 Agent 都在临时找办法（容器里没有 curl，就去节点上 curl Pod IP，或者读 `/proc/net/tcp` 找端口） | R3 的运行记录 | 新增 `api` 子命令：优先在节点上 curl Pod IP，退路是在容器里用 curl / python3 / wget；端口由审计从服务进程的 socket 探查 |
| 8 | Pod 有 init 容器时，每条 `kubectl exec` 都多一行 `Defaulted container …`，pi 每次都要 `grep -v` 掉 | R6 的运行记录 | `kubectl exec --quiet` |
| 9 | 带未提交改动部署时版本号只显示 `-dirty`，两份不同的改动看起来一样；Agent 会不问用户就覆盖同事正在线上调试的版本 | R8（pi） | 版本号加改动指纹（`-dirty.1f07a7`），标记里记录部署人和时间；线上是别人部署的、本地 git 历史里没有的版本时，部署前停下，确认后加 `OVERWRITE=1` |
| 10 | 生成的 skill 的排查一节写着“代码问题就修好再部署”，和“用户要求时才改线上”矛盾 | 写 R7 评分时发现 | 改成：用户只让查就到报告为止；让修才部署并验证 |
| 11 | 评分脚本用 `startswith("R1")` 判断轮次，R10 被套上了 R1 的检查 | R10 | 按轮次编号精确匹配 |

## 新旧运维 skill 对比（2026-12-05）

旧版是单副本串行、每个副本约 10 次 ssh 往返的 deploy.sh；新版每个副本一次 `kubectl exec`、多副本并行、自带 ssh 连接复用，排查流程加了“复现 + 对照”的完成标准。

**部署脚本耗时**（myapp 2 副本，4.5MB 二进制，每项 2–3 次，结果稳定）：

| | 旧版（已配 ControlMaster） | 旧版（未配） | 新版 |
|---|---|---|---|
| 部署 | 7.3s | 10.1s | 3.3s |
| 回滚 / 重启 | 6.7s | 8.0–8.8s | 3.2s |
| status / logs / api | 0.27 / 0.16 / 0.15s | 1.0 / 0.6 / 1.2s | 0.13 / 0.11 / 0.05s |

**Agent 排障**（`scripts/ab-debug.sh`，deepseek-flash 的 pi 和 dsh；每轮前重建 Pod，第二遍新旧顺序对调；R7/R8 各 2 遍）：

| | 旧版 | 新版 |
|---|---|---|
| R7 评分项全过（含“追到 + 被解码成空格”） | 4/6 ¹ | 4/6 ¹ |
| R8 查 + 修 + 上线 + 验证，全过 | 4/4 | 4/4 |
| R8 平均耗时：pi / dsh | 29.5s / 48.5s | 23.5s / 44s |
| R10（第一轮，未重建 Pod）全过 | 2/2 | 2/2 |

¹ 含第一轮。按 Agent 分：dsh 旧 1/3 → 新 3/3，pi 旧 3/3 → 新 1/3。pi 失分的两次都用 `%203` 复现、停在“参数带空格”，没有回到用户实际发的 `+3`。样本小，两版排障质量没有可测差异。

第一轮没有重建 Pod，后跑的组合在日志里看到前面部署过的版本，dsh-new 的 R8 花了一半时间追查这些版本（100s），这一轮的耗时不计入上表。

## 复现

在本目录（`tests/remote-ops/e2e/`）下执行：

```bash
./up.sh                 # 搭环境（约 2 分钟）
./agents.sh             # 在 ro-a 里装 pi 和 dsh，复制模型配置
docker exec ro-a git clone -q /home/dev/myapp /home/dev/work/pi-flash/myapp
scripts/run-db-rounds.sh # R9–R10：两个 Agent 依次跑，每轮前重置数据库现场
scripts/run-pi-flash.sh # R1–R4 连续跑：会把 B 恢复成阻塞状态、记录指纹，并在轮次之间扮演用户修复和提交代码
docker cp ro-a:/home/dev/runs . && for r in R1-audit R2-gen R3-deploy R4-crash; do python3 grade.py pi-flash $r; done
ROUNDS="R7 R8" REPS=2 scripts/ab-debug.sh HEAD pi-flash dsh   # 新旧运维 skill 排障对比：旧版取 git HEAD，新版取工作区
./agents.sh --remove-creds   # 测完删掉容器里的凭据
```

各轮的转录（events.jsonl）、提示词、耗时和评分都在 `runs/<agent>/<run>/`。这个目录不进 git。

### 部署脚本回归（不经过 Agent）

`scripts/deploy-check.sh` 直接驱动生成的 `deploy.sh`，在真实 k3s 和容器内 systemd 上验证：默认部署当前工作区（含未提交和未跟踪的改动）、指定分支部署（工作区不干净时拒绝；原地切换并在成功或失败后切回；只在 origin 上的分支；不存在的分支）、部署失败的退出码、多副本回滚与重复回滚、`POD=`、写请求只发一次、Python 只推送未被忽略的文件、容器无 tar 时用 python3 解包，以及 `probe_local.sh` 的 SSH 和非交互 shell 探查。2026-12-05（单次往返 + 并行版 deploy.sh）结果为 37/37。

```bash
./up.sh
docker exec ro-b sh -c "sed -i '1i export KUBECONFIG=\$HOME/.kube/config' /home/ops/.bashrc"
docker cp scripts/deploy-check.sh ro-a:/home/dev/t.sh && docker exec -u dev -w /home/dev ro-a bash t.sh
```
