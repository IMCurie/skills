---
name: ops-skill-gen
description: 为当前 repo 生成或更新项目专用的 k3s systemd 运维 skill，将目标节点、Pod、服务路径、端口和本服务 MySQL 表固化到 .agents/skills/ 下的服务专属目录。读取 ops-doctor 产出的交接文件，生成前校验目标并在生成后执行只读自检。适用于首次生成部署与排查 skill、目标环境变更后重新生成，或将旧版 deploy- 前缀 skill 迁移到新版时。
compatibility: 开发机和 k3s 节点均为 Linux。开发机需要 bash、ssh、git、python3，Go 项目另需 Go；节点登录用户需免 sudo 执行 kubectl。
---

# 生成项目专用运维 skill

将目标环境的真实配置固化为 repo 内的专用运维 skill `.agents/skills/<服务名>-ops/`，统一承载部署与排查操作，供 Codex、Cursor、Claude Code 等 Coding Agent 直接调用。

生成物结构如下，不包含也不修改 `AGENTS.md` 或 `CLAUDE.md`：

- `SKILL.md`：目标环境表、子命令速查、部署与失败处理流程、排查入口与安全规则。
- `references/debug.md`：按现象分类的排查步骤、`api` 子命令用法及 kubectl 退路，排查时按需读取。
- `references/db.md`：仅在存在 `DB_TABLES` 时生成，涵盖只读查询、mock、重置、快照与安全检查。
- `scripts/deploy.sh`：预填目标参数的部署与只读诊断脚本。

`<skill-dir>` 指本文件所在目录。对用户汇报时使用具体主机名：本机称"本机"或其 hostname，k3s 节点使用交接文件中的 `B_NAME`，缺失时回退为 `SSH_HOST`。生成的 skill 会提交到 git 供团队共用，因此模板内固定称开发机为"本机"、节点为 `B_NAME`。

## 进度清单

```markdown
- [ ] 1. 读取交接文件，获取目标信息
- [ ] 2. 现场校验目标仍然成立
- [ ] 3. 渲染生成，已有旧版时先看差异
- [ ] 4. 只读自检：deploy.sh status
- [ ] 5. 向用户交付
```

## 1. 读取交接文件，获取目标信息

交接文件默认位于 `.remote-ops/target.json`，同时兼容旧路径 `.claude/remote-ops/target.json`。字段与 `status` 规则见 `references/handoff.md`。

| 情况 | 处理方式 |
|---|---|
| 存在交接文件且 `status` 为 `ready` | 直接采用，进入第 2 步 |
| 存在交接文件且 `status` 为 `blocked` | 原样列出 `blockers`，建议修复后重跑 ops-doctor，流程到此停止 |
| 无交接文件 | 优先建议先跑 ops-doctor 排查环境缺项；若用户明确只要快速生成，执行下方最小探查 |
| 用户指出目标已变更 | 以用户输入为准，生成时用 `--set KEY=VALUE` 覆盖对应字段 |

最小探查仅采集生成必需的值，不做完整环境诊断：

1. 从 `~/.ssh/config` 找到 k3s 节点别名 `<SSH_HOST>` 并测试免密登录：`ssh -o BatchMode=yes -o ConnectTimeout=5 <SSH_HOST> true`。连不上则停止并建议先跑 ops-doctor。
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

- [ ] 能匹配到目标 Pod
- [ ] PID 1 为 systemd
- [ ] 目标服务处于 active 状态
- [ ] `REMOTE_BIN` 或 `REMOTE_SRC` 与 `ExecStart`、`WorkingDirectory` 等路径一致
- [ ] 挂载点与 `PERSISTENT` 一致
- [ ] `tool[tar]`、`tool[sha256sum]`、`tool[md5sum]` 与 `HAS_*` 一致
- [ ] 若配置了 `DB_TABLES`：`ssh <SSH_HOST> 'mysql -N <DB_NAME> -e "SHOW TABLES"'` 可列出表且包含 `DB_TABLES` 中所有表；数据库连不上不阻塞生成，交付时告知即可
- [ ] `service_listen_ports` 包含 `API_PORT`；交接文件缺失 `API_PORT` 时用 `--set API_PORT=端口` 补齐，监听多端口时向用户确认 HTTP 端口

前三项任意一条不满足时停止生成，建议先运行 ops-doctor；其余项与交接文件不一致时，告知用户变更点并用 `--set` 传入新值。

**完成标准**：前三项全部通过，所有变更字段均已确定 `--set` 覆盖值。

## 3. 渲染生成

若 `.agents/skills/` 或 `.claude/skills/` 下已存在 `<服务名>-ops` 或旧版 `deploy-<服务名>`，先对比差异：

```bash
python3 <skill-dir>/scripts/render_ops_skill.py --repo . [--set K=V ...] --diff
```

将差异展示给用户，获得同意后再加 `--force` 写入。不存在旧版时直接生成：

```bash
python3 <skill-dir>/scripts/render_ops_skill.py --repo . [--set K=V ...] [--link <DIR> ...]
```

关键选项与行为：

- **自动定位交接文件**：未传 `--from` 时依次查找 `.remote-ops/target.json` 与 `.claude/remote-ops/target.json`；`status` 非 `ready` 时脚本直接报错退出。
- **`--link`**：供读取专属目录的 Agent 发现该 skill。当前 Agent 是 Claude Code，或 repo 已有 `.claude/skills/` 时，附加 `--link .claude/skills`；用户要求适配其他 Agent 时按需添加如 `--link .gemini/skills`。链接采用相对路径，克隆后依然有效。
- **旧版迁移**：检测到旧版 `deploy-<服务名>` 时脚本会报冲突。展示差异并经用户同意后加 `--force`，脚本会清理旧目录及指向它的链接再生成 `<服务名>-ops`，避免新旧冲突。无生成标记的手写同名目录不会被删除，交由用户决定。
- **`CHECK_CMD`**：部署前本地检查命令，默认为 `go vet` 加 `go test`，或 `compileall` 加自动检测的 `ruff`。若 Makefile 已有 test/lint 目标，用 `--set CHECK_CMD="make test"` 替换。
- **工具降级提示**：容器缺少 `sha256sum` 或 `tar` 时，脚本自动切换为 `md5sum` 校验或逐文件写入并输出说明，交付时如实转告用户。

脚本在缺少必填项、残留占位符或 `deploy.sh` 语法错误时会中止且不写出半成品；按报错补齐参数重跑即可。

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

自检失败时读取报错，回到第 2 步修正对应参数，重新生成并自检直至通过。真正的线上部署 `deploy.sh go` 或 `deploy.sh py` 会重启服务，留待用户自行决定何时执行。

**完成标准**：上述适用的只读自检命令全部通过，且未执行任何线上变更命令。

## 5. 向用户交付

使用用户的语言，按以下结构回复：

```text
已生成 .agents/skills/<服务名>-ops/
另有链接：<链接位置，无则省略此行>
- 目标：<B_NAME>，SSH 别名 <SSH_HOST> · <NS>/<SELECTOR> · <SERVICE> · <部署路径>，<持久 / 临时>
- 自检：deploy.sh status → <结果>；deploy.sh api / → <HTTP 状态行，无端口写“未配置端口”>；deploy.sh db-tables → <各表行数，无数据库写“无”>
- 自动调整：<sha256sum / tar 替代方案，无写“无”>
- 怎么用：直接说“部署”“回滚”“看看最近的报错”“调一下 /xxx 接口”即可触发。首次部署命令：.agents/skills/<服务名>-ops/scripts/deploy.sh <go|py>
- 建议：将 .agents/skills/<服务名>-ops/ 提交到 git 供团队共用；将 .remote-ops/ 和 dist/ 加入 .gitignore；每位成员在本地 ~/.ssh/config 配置同名别名 <SSH_HOST>
```
