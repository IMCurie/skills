---
name: ops-skill-gen
description: 为当前 repo 生成或更新 k3s Pod 内 systemd 服务的专用运维 skill（.agents/skills/服务名-ops/）。当用户要求为项目生成部署或运维 skill，或目标环境、端口、数据库变化后需要更新已有项目运维 skill 时自动触发。
compatibility: 开发机和 k3s 节点均为 Linux；开发机需要 bash、ssh、git、python3（Go 项目另需 Go）；节点用户需免 sudo 执行 kubectl。
---

# 生成项目专用运维 skill

把目标环境直接渲染成 repo 内的专用运维 skill（`.agents/skills/<服务名>-ops/`），不写 `.remote-ops/` 中间文件，也不修改 `AGENTS.md`、`CLAUDE.md` 等指令文件。

`<skill-dir>` 指本文件所在目录；同级诊断脚本位于 `<ops-doctor>/scripts/doctor.py`（通常是 `<skill-dir>/../ops-doctor/scripts/doctor.py`）。

## 生成流程

### 1. 取得就绪的目标配置

- 若当前会话尚未运行 `ops-doctor`，或目标环境、代码依赖、数据库刚有变化，先运行 `doctor.py` 确认环境就绪：
  ```bash
  python3 <ops-doctor>/scripts/doctor.py --repo . [--host <SSH_HOST>] --json
  ```
- 若返回 `need_host` 或 `need_choice`，先向用户确认，绝不自行猜测节点。
- 若返回 `blocked`（如 SSH 连不上、端口不通、kubectl 不可用等阻塞项），**立刻停止本轮，不生成 skill 也不做任何额外测试**，直接向用户说明阻塞原因与修复方式。

**完成标准。** 已取得 `status=ready` 的目标配置（或在阻塞/待确认时明确停下）。

### 2. 渲染并保护用户手改内容

将 `doctor.py --json` 直接管道传给渲染脚本（无需落盘 `target.json`）：

```bash
python3 <ops-doctor>/scripts/doctor.py --repo . [--host <SSH_HOST>] --json \
  | python3 <skill-dir>/scripts/render_ops_skill.py --repo . --from - [--set K=V ...] [--link .claude/skills]
```

- **目录已存在时先看差异**：先加 `--diff` 运行一次。差异仅来自目标配置或模板升级时，再加 `--force` 覆盖；差异里包含用户手改过的内容时，**立刻停下来展示 diff 并征求用户同意——本轮不执行 `--force`，也不手工编辑或回填生成目录里的文件**。
- **`--link`**：当前 Agent 是 Claude Code 或 repo 已有 `.claude/skills/` 时加上 `--link .claude/skills`；其他 Agent 按需指定。
- **`CHECK_CMD`**：默认按本机已装工具生成；repo 有自己的测试/检查入口（如 `Makefile`）时，用 `--set CHECK_CMD="..."` 传入。

**完成标准。** 渲染脚本以退出码 0 完成，且未未经同意覆盖用户手改内容。

### 3. 只读自检

仅运行只读命令验证生成的 skill 是否可用；除非用户本轮明确要求部署，否则**不执行 `deploy.sh go` / `deploy.sh py` 等改动线上的命令**：

```bash
D=.agents/skills/<服务名>-ops/scripts/deploy.sh
$D status       # 确认每个副本 ActiveState=active
$D api /        # 配了 API_PORT 时执行：收到任意 HTTP 响应即通
$D db-tables    # 配了 DB_TABLES 时执行：列出本服务各表行数
```

自检失败时，按报错核对参数，用 `--set` 修正并重新渲染后再测；若属环境阻塞，停下并告知用户原因。

**完成标准。** 适用的只读自检命令全部通过。

## 输出格式

按用户语言简洁回复，结构清晰、说人话（同轮跑过 `ops-doctor` 时，简要合并结论即可，不重复贴两遍）：

- **首行结论**：`**已生成**`、`**已更新**` 或 `**未生成**` + 生成路径与自检通过数（建了链接时顺带说明）。
- **目标一行**：真实节点名（附 ssh 别名）、Namespace/Selector/副本数、systemd 服务、部署路径。
- **自检清单**：用表格或列表逐项写明结果，状态直接用中文词：**通过**、**失败**、**不适用**，不用 `[✓]`/`[✗]`/`[–]` 等括号符号。
- **怎么用**：3–4 行自然口语示例（部署、指定分支部署、回滚、查日志/调接口、查表/导 mock）。
- **留意项**：列出未处理风险及临时部署路径提醒（Pod 重建会回到镜像版本）；如适用，提示把 `dist/` 加入 `.gitignore`。没有时省略。
