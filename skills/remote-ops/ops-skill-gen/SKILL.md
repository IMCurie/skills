---
name: ops-skill-gen
description: 为当前 repo 生成或更新 k3s systemd 服务的专用运维 skill（部署、排查、MySQL 表操作）。适用于首次生成，或目标环境、数据库变化后重新生成。
compatibility: 开发机和 k3s 节点均为 Linux。开发机需要 bash、ssh、git、python3，Go 项目另需 Go；节点登录用户需免 sudo 执行 kubectl。
---

# 生成项目专用运维 skill

把目标环境写成 repo 里的专用运维 skill `.agents/skills/<服务名>-ops/`。`<skill-dir>` 指本文件所在目录。向用户提到 k3s 节点时用交接文件里的 `B_NAME`，没有时用 `SSH_HOST`。

## 1. 取得目标信息

交接文件在 `.remote-ops/target.json`。没有交接文件、要走最小探查，或要核对字段含义和必填项时，读 `references/handoff.md`。

| 情况 | 处理 |
|---|---|
| 交接文件 `status` 为 `ready` | 直接使用，进入第 2 步 |
| 交接文件 `status` 为 `blocked` | 按第 4 节的“未生成”格式回复，到此为止 |
| 没有交接文件 | 建议先跑 ops-doctor；用户明确只要快速生成时，做下面的最小探查 |
| 用户说目标变了 | 以用户说的为准，生成时用 `--set KEY=VALUE` 覆盖 |

最小探查只采集生成必需的值：

1. 节点别名 `<SSH_HOST>` 由用户指定。`~/.ssh/config` 里可能有多台主机，不要自己推断。用户没说时先问，得到回答前不继续：有提问工具（如 Claude Code 的 `AskUserQuestion`）就用工具问，可以把 `~/.ssh/config` 里的 Host 列为选项；没有工具就在回复里问，并结束本轮。然后测试免密登录：`ssh -o BatchMode=yes -o ConnectTimeout=5 <SSH_HOST> true`，连不上就停止，建议先跑 ops-doctor。
2. 列出 Pod：`ssh <SSH_HOST> 'kubectl get pods -A --show-labels'`。按 repo 名、Go module 名或 `*.service` 文件名匹配目标 Pod，拿不准时把候选列给用户选。
3. 探查 Pod 里在跑的服务和它的 `ExecStart`：`ssh <SSH_HOST> "bash -s -- <ns> <pod>" < <skill-dir>/scripts/probe_pod.sh`。
4. 从 repo 判断语言和入口：有 `go.mod` 是 Go，含 `package main` 的目录就是 `GO_PKG`；Python 根据 `pyproject.toml` 或 `requirements.txt` 确定源码目录。

**完成标准**：`references/handoff.md` 第 3 节的必填字段都有值。

## 2. 渲染

```bash
python3 <skill-dir>/scripts/render_ops_skill.py --repo . [--set K=V ...] [--link .claude/skills]
```

- **目录已存在**：先加 `--diff` 看差异。差异只来自模板或目标的变化时，直接加 `--force` 重新生成；差异里有人手改过的内容时，先列给用户，用户同意后再加 `--force`。
- **`--link`**：当前 Agent 是 Claude Code，或 repo 里已有 `.claude/skills/` 时，加 `--link .claude/skills`；用户要适配其他 Agent 时，按需加如 `--link .gemini/skills`。
- **`CHECK_CMD`**：默认按本机当前装了哪些工具生成，Go 是 `go vet`、golangci-lint（装了才加）、`go test`，Python 是 `compileall`、ruff（装了才加）。repo 有自己的检查入口时用它，例如 `--set CHECK_CMD="make test"`。

**完成标准**：渲染脚本以 0 退出。

## 3. 只读自检

```bash
D=.agents/skills/<服务名>-ops/scripts/deploy.sh
$D status       # 每个副本 ActiveState=active，说明 SSH、kubectl、selector、服务名都对
$D api /        # 配了 API_PORT 时执行：收到任何 HTTP 响应就说明端口对
$D db-tables    # 配了 DB_TABLES 时执行：列出各表行数，说明数据库登录和表名都对
```

自检失败时，对照现场修正参数：

```bash
ssh <SSH_HOST> 'kubectl -n <NS> get pods -l <SELECTOR> -o name'
ssh <SSH_HOST> "bash -s -- <NS> <pod> <SERVICE> [CONTAINER]" < <skill-dir>/scripts/probe_pod.sh
```

找不到 Pod、PID 1 不是 systemd、服务不是 active 时停下，建议先跑 ops-doctor。路径、端口、挂载、容器工具和探查结果对不上时，用 `--set` 传新值，重新渲染，再自检。

**完成标准**：适用的自检命令全部通过；没有执行 `deploy.sh go` / `deploy.sh py` 这类改动线上的命令，什么时候部署由用户决定。

## 4. 交付

用用户的语言回复，照下面的示例写；同一轮还跑了 ops-doctor 时，诊断摘要放在前面。

- 第一行是结论：`**已生成**`、`**已更新**`（重新生成）或 `**未生成**`，接自检通过数。
- 自检每条命令一行，用 `[✓]` 通过、`[✗]` 失败、`[–]` 不适用。
- “怎么用”每行一句话，用户照着说就行。
- “还没处理”逐条列出交接文件 `risks` 里的风险，没有时去掉这一节；部署路径临时（`PERSISTENT=no`）时加一条“Pod 重建后线上回到镜像版本，需重新部署”。

```markdown
**已生成** `.agents/skills/myapp-ops/` — 只读自检 2/2 通过，已链接到 `.claude/skills/`。

目标：k3s-node-2（ssh `b`）· `app` / `app=myapp`，2 个副本 · `myapp.service` → `/usr/local/bin/myapp`

[✓] `D status`     2 个副本 active，NRestarts 0
[✓] `D api /`      HTTP/1.1 200 OK
[–] `D db-tables`  不涉及数据库

**怎么用**
- “部署”：部署当前工作区，含未提交和未跟踪的改动
- “部署 xx 分支”：部署该分支的最新提交
- “回滚”“看看最近的报错”“调一下 /xxx 接口”“查一下为什么 xx”

**还没处理**
- R1 repo 的 deploy/myapp.service 与容器内 unit 的 ExecStart 不一致
- Pod 重建后线上回到镜像版本，需重新部署

建议把 `.remote-ops/` 和 `dist/` 加进 .gitignore。
```

没有链接时去掉“已链接到…”。

交接文件为 `blocked` 时：

```markdown
**未生成** — 诊断时还有 1 个阻塞项，生成的 skill 跑不通。

- B1 在 k3s-node-2 的 ~/.bashrc 第 1 行导出 KUBECONFIG

修复命令见 `.remote-ops/audit.md`。修好后说“重新检查部署环境”，结论变成就绪后再生成。
```
