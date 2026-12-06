# remote-ops：远程部署与调试

> 本仓库 `remote-ops` 分组的使用说明，包含 `ops-doctor` 和 `ops-skill-gen` 两个 skill。安装方式见[仓库 README](../../README.md#安装)。

在 A 机器上让 Coding Agent 替你完成这一整套工作：编译代码、替换 B 上 k3s Pod 里的服务、重启、看日志、调试。

适用环境：A 和 B 都是 Linux，在同一内网；B 运行 k3s；业务服务跑在某个 Pod 里，由容器内的 systemd 管理。

本文档用 A 指运行 Agent 的开发机，用 B 指 k3s 节点。实际使用时，Agent 提问、写清单、生成运维 skill 都会改用具体名字：开发机用它的 hostname，k3s 节点用它的 hostname 加 SSH 别名，例如“dev-01 → k3s-node-2（ssh 别名 b）”。生成的 skill 里把开发机统一称为“本机”。

两个 skill 都遵循 [Agent Skills 规范](https://agentskills.io/specification)（`SKILL.md` + `scripts/` / `references/` / `assets/`），不依赖任何一种 Agent 专有的工具。Claude Code、Codex、Cursor、Gemini CLI 等支持 skill 的 Agent 都能用。

## 包含的 skill

| skill | 作用 | 产出 |
|---|---|---|
| `ops-doctor` | 只读探查 A、当前 repo、B 和目标 Pod，对照推荐基线给出结论（就绪 / 阻塞）和分级清单（阻塞 / 风险 / 建议） | `.remote-ops/audit.md`（清单）、`.remote-ops/target.json`（交接文件） |
| `ops-skill-gen` | 读交接文件，为当前 repo 生成项目专用的运维 skill（部署 + 排查） | `.agents/skills/<服务名>-ops/` |

两个 skill 都不会修改 AGENTS.md、CLAUDE.md 这类 Agent 指令文件。

## 两者怎么配合

```
ops-doctor ──写──▶ .remote-ops/target.json ──读──▶ ops-skill-gen ──生成──▶ .agents/skills/<服务名>-ops/
   （只读探查）           status: ready | blocked          （先验证再生成）              （日常部署 / 回滚 / 看日志）
```

- 交接文件的字段和判定规则写在 `references/handoff.md`。两个 skill 各带一份，内容相同。
- `status: blocked` 时，生成器会把阻塞项原样告诉你并停下，不会生成跑不通的 skill。
- 没有交接文件时，生成器也能自己做一次最小探查，但查不出 A 和 B 上缺的配置。所以推荐先诊断。

## 第一次怎么用

在 repo 根目录打开 Agent，按顺序说：

**1. 诊断。** 能给多少信息就给多少，其余的 Agent 会自己探查：

```
检查一下从这台机器部署到 B 的环境。
B：192.168.1.20，登录用户 ops（或者 ssh 别名 b）
服务：myapp.service（不确定可以不写）
```

只有 B 的 SSH 地址是必需的，Pod、服务、容器、入口都由 Agent 探查。`~/.ssh/config` 里配了 B 的别名也要说出来：Agent 分不清 config 里哪台是 B，没给就会先问你。Agent 回复一份不超过 20 行的摘要：第一行是结论，接着是每个检查范围一行的 `[✓] [!] [✗]` 状态，再列出要处理的阻塞和风险。按阻塞项（`B1`、`B2`…）逐个修复，然后再诊断一次，直到结论是**就绪**。风险项（`R1`…）不挡生成，会写进生成的 skill，部署和排查时提醒。完整清单在 `.remote-ops/audit.md`。

**2. 生成。** “为这个 repo 生成运维 skill。”

**3. 日常使用。** 部署、回滚、重启，或者“看看最近的报错”“调一下 /healthz 接口”“线上是不是最新版本”，直接说就行，Agent 会使用生成的 `<服务名>-ops` skill。服务用到 k3s 节点本机上的 MySQL 时，还可以“查一下 xx 表”“导一批 mock 数据”“把测试数据重置一下”：只能写诊断时确认的本服务的表，写之前自动快照，可以撤销。部署默认取当前分支的工作区，已提交、未提交和未跟踪的改动一起上线（Python 项目不推送被 `.gitignore` 忽略的文件）；说“部署 xx 分支”则原地切到该分支构建它的最新提交，构建完马上切回（要求工作区没有未提交的改动）。部署前不跑测试和 lint，需要时说“跑一下本地检查”。你要求的操作（部署、回滚、重启、调写接口、导数据、重置）直接执行；Agent 排查途中想改动线上时会先问你。建议把 `.remote-ops/` 和 `dist/` 加进 `.gitignore`。

## 安装

两个 skill 要一起装。按 Agent 选一种方式，见[仓库 README](../../README.md#安装)，例如 Claude Code 用 `claude plugin install remote-ops@imcurie-skills`，dsh 用 `scripts/install.sh -a agents -p remote-ops`。

生成运维 skill 时，生成器会加上 `--link .claude/skills`，让 Claude Code 也能在业务 repo 里发现它；其他 Agent 读 `.agents/skills/`。

## 前提

- **A：** Linux，装有 bash、ssh、git、python3；Go 项目还需要 Go。只支持 Linux，macOS 和 Windows 不在支持范围内（Windows 可以在 WSL2 里运行）。A 上不需要装 kubectl，它通过 ssh 在 B 上执行。
- **B：** A 能用密钥免密登录 B，B 上的登录用户不用 sudo 就能执行 kubectl。诊断清单会告诉你怎么配。
- **Pod：** 容器的 PID 1 是 systemd。如果不是，诊断会说明替代方案。

## 安全性

- **诊断只读。** 探查过程不在 B 上安装、修改或重启任何东西，只写 A 本地 repo 里的 `.remote-ops/` 目录。面向开发环境，允许读取容器内配置、初始化脚本和凭据工具来定位连库方式与排查问题。
- **生成器不覆盖手改内容。** 重新生成前先看差异，有手改过的内容时先问你。生成后只跑只读自检；真正会重启线上服务的部署，由你决定什么时候执行。
- **生成物不固化明文私钥/密码。** 生成的 skill 只引用 SSH 别名，数据库凭据通过 `~/.my.cnf` 或 `DB_PASS_CMD` 动态获取。

## 维护

`probe_pod.sh` 和 `references/handoff.md` 在两个 skill 里各有一份，这样每个 skill 单独安装也能用。以 `ops-doctor` 里的那份为准：改完后在仓库根目录运行 `python3 scripts/check.py --fix`，把它同步到 `ops-skill-gen`。

端到端测试（Docker 里搭开发机、k3s 节点和 MySQL 5.7，让 pi 和 dsh 实际跑一遍）在 `tests/remote-ops/e2e/`，结果和复现步骤见那里的 `RESULTS.md`。
