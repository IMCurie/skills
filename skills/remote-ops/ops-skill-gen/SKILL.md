---
name: ops-skill-gen
description: 为当前 repo 生成或更新 k3s systemd 项目的专用运维 skill（部署、排查、MySQL 表操作）。适用于首次生成运维 skill，或目标环境、数据库变更后重新生成。
compatibility: 开发机和 k3s 节点均为 Linux。开发机需要 bash、ssh、git、python3，Go 项目另需 Go；节点登录用户需免 sudo 执行 kubectl。
---

# 生成项目专用运维 skill

将目标环境的真实配置固化为 repo 内的专用运维 skill `.agents/skills/<服务名>-ops/`，供 Coding Agent 直接调用。

`<skill-dir>` 指本文件所在目录。对用户汇报时使用具体主机名：本机称"本机"或其 hostname，k3s 节点使用交接文件中的 `B_NAME`，缺失时回退为 `SSH_HOST`。

## 1. 读取交接文件，获取目标信息

交接文件位于 `.remote-ops/target.json`。无交接文件走最小探查，或需要核对字段定义与必填项时，读取 `references/handoff.md`。

| 情况 | 处理方式 |
|---|---|
| 存在交接文件且 `status` 为 `ready` | 直接采用，进入第 2 步 |
| 存在交接文件且 `status` 为 `blocked` | 原样列出 `blockers`，建议修复后重跑 ops-doctor，流程到此停止 |
| 无交接文件 | 优先建议先跑 ops-doctor 排查环境缺项；若用户明确只要快速生成，执行下方最小探查 |
| 用户指出目标已变更 | 以用户输入为准，生成时用 `--set KEY=VALUE` 覆盖对应字段 |

最小探查仅采集生成必需的值，不做完整环境诊断：

1. k3s 节点别名 `<SSH_HOST>` 由用户指定，不从 `~/.ssh/config` 推断，因为其中可能配了多台主机。用户未指明时先提问，得到回答前不继续：Agent 有提问工具（如 Claude Code 的 `AskUserQuestion`）就用工具问，可把 `~/.ssh/config` 中的 Host 列为选项；没有就在回复中提问并结束本轮。随后测试免密登录：`ssh -o BatchMode=yes -o ConnectTimeout=5 <SSH_HOST> true`。连不上则停止并建议先跑 ops-doctor。
2. 列出 Pod：`ssh <SSH_HOST> 'kubectl get pods -A --show-labels'`，按 repo 名、Go module 名或 `*.service` 文件名匹配目标 Pod；不确定时列出候选问用户。
3. 不带服务名探查 Pod，获取运行中的服务及其 `ExecStart`：`ssh <SSH_HOST> "bash -s -- <ns> <pod>" < <skill-dir>/scripts/probe_pod.sh`。
4. 从 repo 识别语言与入口：含 `go.mod` 为 Go，含 `package main` 的目录为 `GO_PKG`；Python 依据 `pyproject.toml` 或 `requirements.txt` 确定源码目录。

**完成标准**：`references/handoff.md` 第 3 节的必填字段全部有值。

## 2. 现场校验目标仍然成立

即使已有交接文件，生成前仍须现查一次以防环境漂移。先实时获取 Pod 名，再带上服务名探查：

```bash
ssh <SSH_HOST> 'kubectl -n <NS> get pods -l <SELECTOR> -o name'
ssh <SSH_HOST> "bash -s -- <NS> <pod> <SERVICE> [CONTAINER]" < <skill-dir>/scripts/probe_pod.sh
```

逐项核对以下条目：

- [ ] 本机必需工具齐全：`command -v ssh bash git python3`，Go 项目加 `go` 和 `sha256sum`（容器只有 md5sum 时为 `md5sum`），Python 项目加 `tar`
- [ ] 能匹配到目标 Pod
- [ ] PID 1 为 systemd
- [ ] 目标服务处于 active 状态
- [ ] `REMOTE_BIN` 或 `REMOTE_SRC` 与 `ExecStart`、`WorkingDirectory` 等路径一致
- [ ] 挂载点与 `PERSISTENT` 一致
- [ ] `tool[tar]`、`tool[sha256sum]`、`tool[md5sum]` 与 `HAS_*` 一致
- [ ] 若配置了 `DB_TABLES`：`ssh <SSH_HOST> 'mysql -N <DB_NAME> -e "SHOW TABLES"'` 可列出表且包含 `DB_TABLES` 中所有表；数据库连不上不阻塞生成，交付时告知即可
- [ ] `service_listen_ports` 包含 `API_PORT`；交接文件缺失 `API_PORT` 时用 `--set API_PORT=端口` 补齐，监听多端口时向用户确认 HTTP 端口

前四项任意一条不满足时停止生成，告知缺失项并建议先运行 ops-doctor；其余项与交接文件不一致时，告知用户变更点并用 `--set` 传入新值。

**完成标准**：前四项全部通过，所有变更字段均已确定 `--set` 覆盖值。

## 3. 渲染生成

若生成目录（默认 `.agents/skills/<服务名>-ops`）已存在，先对比差异并展示给用户，获得同意后再加 `--force` 覆盖：

```bash
python3 <skill-dir>/scripts/render_ops_skill.py --repo . [--set K=V ...] --diff
```

目标不存在或用户同意覆盖后执行生成：

```bash
python3 <skill-dir>/scripts/render_ops_skill.py --repo . [--set K=V ...] [--link <DIR> ...] [--force]
```

关键选项与交付注意事项：

- **`--link`**：供读取专属目录的 Agent 发现该 skill。当前 Agent 是 Claude Code，或 repo 已有 `.claude/skills/` 时，附加 `--link .claude/skills`；用户要求适配其他 Agent 时按需添加如 `--link .gemini/skills`。
- **`CHECK_CMD`**：仅在 repo 有自定义检查入口（如 Makefile 的 test/lint 目标）时用 `--set CHECK_CMD="make test"` 替换；否则保留默认值，不必手动覆盖：Go 默认 `go vet` + `golangci-lint` + `go test`，repo 无 `.golangci` 配置时 lint 只报相对 HEAD 新增的问题；Python 默认 `compileall` + `ruff`，`.pyc` 用 `PYTHONPYCACHEPREFIX` 隔离。两者在使用者本机缺 lint 工具时都自动跳过。
- **工具降级提示**：脚本输出缺少 `sha256sum` 或 `tar` 的降级说明时，交付时如实转告用户。

**完成标准**：渲染脚本正常退出，`.agents/skills/<服务名>-ops/` 已生成且无报错。

## 4. 只读自检

```bash
D=.agents/skills/<服务名>-ops/scripts/deploy.sh
$D status
$D api /        # 仅在配置了 API_PORT 时执行
$D db-tables    # 仅在配置了 DB_TABLES 时执行
```

- `status` 返回目标 Pod 且服务为 active，说明 SSH、kubectl、Pod 选择器与服务名正确。
- `api /` 收到任意 HTTP 响应即说明端口正确；连不上时核对 `service_listen_ports`。
- `db-tables` 列出各表行数即说明数据库登录与表名无误。

自检失败时读取报错，回到第 2 步修正对应参数，重新生成并自检直至通过。

**完成标准**：上述适用的只读自检命令全部通过；未执行 `deploy.sh go` / `deploy.sh py` 等线上变更命令，留待用户决定何时部署。

## 5. 向用户交付

使用用户的语言，按以下结构回复：

```text
已生成 .agents/skills/<服务名>-ops/
另有链接：<链接位置，无则省略此行>
- 目标：<B_NAME>，SSH 别名 <SSH_HOST> · <NS>/<SELECTOR> · <SERVICE> · <部署路径>，<持久 / 临时>
- 自检：deploy.sh status → <结果>；deploy.sh api / → <HTTP 状态行，无端口写“未配置端口”>；deploy.sh db-tables → <各表行数，无数据库写“无”>
- 自动调整：<sha256sum / tar 替代方案，无写“无”>
- 怎么用：直接调用 <服务名>-ops 或说“部署”即部署当前分支（含未提交和未跟踪的改动），说“部署 xx 分支”则临时切过去部署该分支最新提交、部署后切回；也可以说“回滚”“看看最近的报错”“调一下 /xxx 接口”。对应命令：.agents/skills/<服务名>-ops/scripts/deploy.sh <go|py> [分支]
- 建议：将 .agents/skills/<服务名>-ops/ 提交到 git 供团队共用；将 .remote-ops/ 和 dist/ 加入 .gitignore；每位成员在本地 ~/.ssh/config 配置同名别名 <SSH_HOST>
```
