---
name: ops-skill-gen
description: 为当前 repo 生成或更新项目专用的运维 skill（写到 .agents/skills/服务名-ops/），部署和排查都在里面。它封装了 k3s 节点上 Pod 内 systemd 服务的全套操作：本机编译 Go 或打包 Python、推进容器、systemctl 重启、确认版本、回滚；看 journald 日志、调用服务的 HTTP 接口、在容器里执行只读命令；查询节点本机共用 MySQL 库里本服务的表、导入 mock 数据、重置测试数据。读取 remote-ops-doctor 写的 .remote-ops/target.json，生成前验证目标，生成后只读自检。适用于：生成部署或运维 skill；重新生成；服务名、路径、端口或 namespace 变了；把旧版 deploy-服务名 升级成新版。
compatibility: 开发机和 k3s 节点都是 Linux。开发机需要 bash、ssh、git、python3（Go 项目还需要 Go），节点上的登录用户能免 sudo 执行 kubectl。
---

# 生成项目专用的运维 skill（部署 + 排查）

诊断做一次，部署和排查却要做很多次。这个 skill 把目标环境的真实值（SSH 别名、namespace、label、服务名、部署路径、架构、端口）固化成 repo 里的一个专用 skill。之后 Agent 一听到“部署、回滚”或者“报错了、看日志、接口不对”，就直接用它，不用每次重新探查，也不用自己拼多层引号的命令。部署和排查放在同一个 skill 里，是因为两者共用同一份目标配置，而且实际工作是“部署 → 观察 → 排查 → 修复 → 再部署”的循环。

**生成物：** `.agents/skills/<服务名>-ops/`。Codex、Cursor 等 Coding Agent 都从这里读取 skill。

- `SKILL.md`：目标环境表、子命令速查、部署流程和失败处理、排查的入口、操作规则。
- `references/debug.md`：按现象分类的排查步骤、`api` 子命令的用法、直接用 kubectl 的退路。排查时才读。
- `references/db.md`：只在本服务有数据库表（`DB_TABLES`）时生成。查询、mock、重置、快照的用法和安全检查。
- `scripts/deploy.sh`：变量已经填好。部署流程是：编译或打包 → `kubectl exec` 流式写入容器 → 校验 → 备份旧版本 → `mv` 原子替换 → `systemctl restart` → 检查服务是否起来 → 打印日志。另有只读子命令（status、version、logs、since、grep、api、exec 等）。

生成器只写这个 skill 目录，以及第 3 步里的符号链接。AGENTS.md、CLAUDE.md 这类 Agent 指令文件不在它的产出范围内。

`<skill-dir>` 指本文件所在的目录。

本文件用 A 指运行 Agent 的本机，用 B 指 k3s 节点。对用户说话时换成具体名字：A 说“本机”或它的 hostname，B 用交接文件里的 `B_NAME`（没有时用 `SSH_HOST`）。生成的 skill 会提交到 git、给团队共用，每个人的本机都不同，所以模板里称 A 为“本机”，称 B 为 `B_NAME`。

## 进度清单

```
- [ ] 1. 读交接文件，拿到目标信息
- [ ] 2. 验证目标仍然成立
- [ ] 3. 生成（已有旧版时，先看差异）
- [ ] 4. 只读自检：deploy.sh status
- [ ] 5. 向用户交付
```

## 1. 读交接文件，拿到目标信息

交接文件是 remote-ops-doctor 写的 `.remote-ops/target.json`。旧版写在 `.claude/remote-ops/target.json`，同样可以读。字段和 `status` 的规则见 `references/handoff.md`。

| 情况 | 怎么处理 |
|---|---|
| 有交接文件，`status` 为 `ready` | 直接用，进入第 2 步 |
| 有交接文件，`status` 为 `blocked` | 把 `blockers` 原样告诉用户，建议修复后重新跑 remote-ops-doctor。到此停止 |
| 没有交接文件 | 建议用户先跑 remote-ops-doctor：它能顺带查出 A 和 B 上缺的配置。用户只想快速生成时，做下面的最小探查 |
| 用户说目标变了 | 以用户说的为准，用 `--set KEY=VALUE` 覆盖交接文件里的对应值 |

**最小探查**只查生成需要的值，不做完整诊断：

1. 从 `~/.ssh/config` 里找 B 的别名，然后测试免密登录：`ssh -o BatchMode=yes -o ConnectTimeout=5 <B> true`。连不上就停下，建议先跑 remote-ops-doctor。
2. 列出 Pod：`ssh <B> 'kubectl get pods -A --show-labels'`。用 repo 名、Go module 名、`*.service` 文件名去匹配目标 Pod。不确定时，把候选列出来问用户。
3. 不带服务名探查 Pod，拿到正在运行的服务和它们的 ExecStart：`ssh <B> "bash -s -- <ns> <pod>" < <skill-dir>/scripts/probe_pod.sh`
4. 从 repo 读语言和入口：有 go.mod 就是 Go，含 `package main` 的目录就是 `GO_PKG`；Python 看 pyproject.toml 或 requirements.txt。

**完成标准：** `references/handoff.md` 第 3 节的必填字段都有值。

## 2. 验证目标仍然成立

交接文件是现成的也要验证一次，因为环境可能在诊断之后变过。先现取 Pod 名，再带上服务名探查：

```bash
ssh <B> 'kubectl -n <NS> get pods -l <SELECTOR> -o name'
ssh <B> "bash -s -- <NS> <pod> <SERVICE> [CONTAINER]" < <skill-dir>/scripts/probe_pod.sh
```

逐项核对：

- [ ] 能找到 Pod
- [ ] PID 1 是 systemd
- [ ] 服务是 active 状态
- [ ] `REMOTE_BIN` 或 `REMOTE_SRC` 出现在 ExecStart、WorkingDirectory 或相关路径里
- [ ] 这些路径的挂载点和 `PERSISTENT` 一致
- [ ] `tool[tar]`、`tool[sha256sum]`、`tool[md5sum]` 和 `HAS_*` 一致
- [ ] 有 `DB_TABLES` 时：`ssh <B> 'mysql -N <DB_NAME> -e "SHOW TABLES"'` 能列出表，`DB_TABLES` 里的表都在其中。连不上数据库不阻止生成，在交付时告诉用户
- [ ] `service_listen_ports` 包含 `API_PORT`（交接文件没有 `API_PORT` 时，用 `--set API_PORT=端口` 补上；监听多个端口时问用户哪个是 HTTP 接口）

和交接文件对不上时，告诉用户哪里变了，用 `--set` 传入新值。前三项任何一项不满足，生成出来的 skill 都跑不通：停下来，建议先跑 remote-ops-doctor。

## 3. 生成

已经有生成过的 skill 时（`<服务名>-ops`，或旧版的 `deploy-<服务名>`，在 `.agents/skills/` 或 `.claude/skills/` 下），先看差异：

```bash
python3 <skill-dir>/scripts/render_ops_skill.py --repo . [--set K=V ...] --diff
```

把差异给用户看，用户同意后再加 `--force`。没有旧版时直接生成：

```bash
python3 <skill-dir>/scripts/render_ops_skill.py --repo . [--set K=V ...] [--link <DIR> ...]
```

- 不传 `--from` 时，脚本会依次找 `.remote-ops/target.json` 和 `.claude/remote-ops/target.json`。交接文件的 `status` 不是 `ready` 时，脚本会直接报错退出。
- **`--link`：** 让只读自己专属目录的 Agent 也能发现这个 skill。当前 Agent 是 Claude Code，或者 repo 里已经有 `.claude/skills/` 时，加 `--link .claude/skills`；用户要求让其他 Agent 也能用时，按它们的目录添加（例如 `--link .gemini/skills`）。链接是相对路径，repo 被别人 clone 后仍然有效。
- **旧版迁移：** 旧版生成的 skill 叫 `deploy-<服务名>`。脚本发现它时会报冲突；看过差异、用户同意后加 `--force`，会删除旧目录和指向它的链接，再生成 `<服务名>-ops`。两个都留着的话，Agent 可能触发旧的那个。不是 ops-skill-gen 生成的同名目录（没有生成标记）不会被删，脚本会提示，由用户决定。
- **`CHECK_CMD`：** 部署前在本地运行的检查命令。默认是 `go vet` + `go test`，或者 `compileall` + `ruff`（本机没装 ruff 时自动跳过，不用为此改命令）。repo 的 Makefile 里有 test / lint 目标时，用 `--set CHECK_CMD="make test"` 换成更贴合项目的命令。
- 容器里没有 sha256sum 或 tar 时，脚本会自动换成 md5sum 校验、逐个文件写入，并在输出里说明。把这些说明转告用户。

脚本遇到缺少必填项、残留占位符、`deploy.sh` 语法错误时会报错退出，不会写出半成品。报错时按提示补上值，然后重跑。

## 4. 只读自检

```bash
D=.agents/skills/<服务名>-ops/scripts/deploy.sh
$D status
$D api /        # 有 API_PORT 时
$D db-tables    # 有 DB_TABLES 时
```

`status` 只在容器里查看服务状态。它能找到 Pod 并显示服务为 active，就说明 SSH、kubectl、Pod 匹配和服务名都对上了。`api /` 有 HTTP 响应（哪怕是 404），就说明端口对了；连不上时核对 `service_listen_ports`。`db-tables` 能列出本服务各表的行数，就说明数据库登录和表名都对。失败时，读报错，回到第 2 步核对对应的值，修正后重新生成，再自检，直到通过。

真正的部署（`deploy.sh go` 或 `py`）会重启线上服务，由用户决定什么时候执行。

## 5. 向用户交付

用用户的语言，按这个结构回复：

```
已生成 .agents/skills/<服务名>-ops/（另有链接：<链接位置，没有就省略这一行>）
- 目标：<B_NAME>（ssh 别名 <SSH_HOST>）· <NS>/<SELECTOR> · <SERVICE> · <部署路径>（<持久 / 临时>）
- 自检：deploy.sh status → <结果>；deploy.sh api / → <HTTP 状态行，没有端口就写“未配置端口”>；deploy.sh db-tables → <各表行数，不涉及数据库就写“无”>
- 自动调整：<sha256sum / tar 的替代做法，没有就写“无”>
- 怎么用：直接说“部署”“回滚”“看看最近的报错”“调一下 /xxx 接口”，Agent 会用这个 skill。第一次部署：.agents/skills/<服务名>-ops/scripts/deploy.sh <go|py>
- 建议：把 .agents/skills/<服务名>-ops/ 提交到 git，团队成员都能用；
  .remote-ops/ 和 dist/ 加进 .gitignore；
  每个使用者在自己的 ~/.ssh/config 里配一个名为 <SSH_HOST> 的别名
```

## 文件

- `scripts/render_ops_skill.py`：渲染模板。选项：`--from`、`--set`、`--skills-dir`、`--link`、`--diff`、`--force`。
- `scripts/probe_pod.sh`：在 B 上执行，只读探查 Pod 内部。
- `references/handoff.md`：交接文件的字段和 `status` 的判定规则。
- `assets/ops-skill/`：生成物的模板：`SKILL.md.tmpl`、`references/debug.md.tmpl`、`references/db.md.tmpl`（生成时去掉 `.tmpl` 后缀）和 `scripts/deploy.sh`。
